# pool_hold_check <ticket-id> -> cached hold_check, rc 0 clear / 1 held / 2 unreadable.
pool_hold_check() {
  local ticket="${1:-}" v
  [ -n "$ticket" ] && [ -n "$POOL_SLUG" ] || { printf 'unreadable\tmissing slug or ticket\n'; return 2; }
  # A BOARD TICKET HAS NO ISSUE TO READ (2026-09-21). The hold gate reads a
  # GitHub ISSUE (bin/lib/hold.sh: HOLD/lift comments on `repos/<slug>/issues/N`),
  # so it only applies to the GitHub-Issues projects (project-5, project-6,
  # cromford), whose ticket_id IS the issue number. On the in-app boards
  # (project-3, project-1, project-2, project-4, project-8) ticket_id is the
  # board's own row id — a cuid — and hold_check answers `unreadable / no issue
  # number to read` for it. BH-1075 read that as "could not read, retry next
  # tick", which froze every board project's pool from 2026-09-20 23:58Z: seven
  # rows across four projects skipped every two minutes for fifteen hours, no
  # machine ever spawned, and the only symptom was one log line per tick.
  # bin/blocked-resolver.sh's br_hold_gate already answers this case as "the
  # hold gate has nothing to read, proceeding as before" (rc 2 -> return 0); the
  # pool now says the same. A board ticket's holds live on the board (status,
  # the triage HOLD verdict), which the watcher applies before it ever enqueues.
  case "$ticket" in
    ''|*[!0-9]*)
      v='clear	board ticket: the hold gate reads GitHub issues, and this ticket lives on its board'
      _POOL_HOLD_CACHE[$ticket]="$v"; printf '%s\n' "$v"; return 0 ;;
  esac
  # bin/lib/hold.sh is sourced only when it is readable, so a box without it has
  # no hold reading to offer. bin/blocked-resolver.sh answers that the same way
  # (`command -v hold_check ... || return 0`): an absent library is a gate that
  # does not apply, not a ticket that could not be read. Said out loud here
  # because the previous spelling reached the same answer only by an empty
  # string falling off the end of a case, which is not a decision anyone wrote.
  command -v hold_check >/dev/null 2>&1 || { printf 'clear\tno hold library on this box\n'; return 0; }
  v="${_POOL_HOLD_CACHE[$ticket]:-}"
  if [ -n "$v" ]; then
    printf '%s\n' "$v"
    case "$v" in held*) return 1 ;; clear*) return 0 ;; *) return 2 ;; esac
  fi
  # BH-7942: a ticket the tick's ai-build listing carries is classified from
  # that listed object (one comments read, no issue GET); any other ticket
  # reads its own issue. Both are cut at POOL_HOLD_READ_TIMEOUT_S. The listed
  # one reads its comments through the issue record (BH-11117).
  local ij="${_POOL_HOLD_IJ[$ticket]:-}"
  if [ -n "$ij" ] && command -v hold_check_issue >/dev/null 2>&1; then
    v=$(POOL_GH_READ_TIMEOUT_S="${POOL_HOLD_READ_TIMEOUT_S:-45}" pool_hold_check_issue "$POOL_SLUG" "$ticket" "$ij" 2>/dev/null) || true
  else
    v=$(POOL_GH_READ_TIMEOUT_S="${POOL_HOLD_READ_TIMEOUT_S:-45}" hold_check "$POOL_SLUG" "$ticket" 2>/dev/null) || true
  fi
  # THE TOKEN GOES BACK. hold_check arms the App installation token for the repo
  # (hold__arm -> gh_auth_for) and says in its own header that the CALLER owns
  # the reset. Without one, every later read in this tick — the PR list, the
  # branch head, the reap-time pr_state_rest — runs on an identity other than
  # the one gh_default_auth_for_project declared for this project (BH-470), and
  # a lane that documents its identity this carefully must not quietly change it
  # halfway through a tick. The two-rung reset was the retired tier-2 sweep's
  # (BH-470): gh_default_auth_reset puts the PROJECT's identity back, which is
  # what line 178 installed; gh_auth_reset alone would put the BOX default back
  # and quietly undo it.
  if command -v gh_default_auth_reset >/dev/null 2>&1; then gh_default_auth_reset
  else command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset; fi
  _POOL_HOLD_CACHE[$ticket]="$v"
  printf '%s\n' "$v"
  case "$v" in held*) return 1 ;; clear*) return 0 ;; *) return 2 ;; esac
}

# pool_hold_read <ticket> (BH-7942) — pool_hold_check, in the CALLER's shell,
# with ONE retry inside the tick: a read that did not answer is read again
# before the row is skipped. The verdict is in _PHR_V; rc 0 always. A why that
# no second read can change (no slug, no number, no jq) is not retried. After
# one row's retry also fails, the rest of the tick reads once per row
# (_PHR_RETRY_OFF), so a GitHub that is down does not double every row's cost.
# A retry never touches a hold marker: the caller's unreadable arm still keeps
# the last known state.
pool_hold_read() {
  local t="${1:-}"
  case "$t" in ''|*[!0-9]*) ;; *)
    [ -n "${_POOL_HOLD_IJ[$t]:-}" ] && command -v hold_check_issue >/dev/null 2>&1 && _PHR_BATCHED=$((_PHR_BATCHED + 1)) ;;
  esac
  _PHR_V=$(pool_hold_check "$t" 2>/dev/null) || true
  case "$_PHR_V" in
    "unreadable	"*) ;;
    *) return 0 ;;
  esac
  case "${_PHR_V#unreadable	}" in
    "no owner/repo"*|"no issue number"*|"jq is not on PATH"*|"missing slug or ticket"*|"no issue json"*) return 0 ;;
  esac
  [ "$_PHR_RETRY_OFF" = 0 ] || return 0
  _PHR_RETRIES=$((_PHR_RETRIES + 1))
  say "hold read for ${KEY:-$t} unreadable (${_PHR_V#unreadable	}): retrying once"
  _PHR_V=$(pool_hold_check "$t" 2>/dev/null) || true
  case "$_PHR_V" in
    "unreadable	"*)
      _PHR_RETRY_OFF=1
      say "hold reads: retry off for the rest of this tick (the retry for ${KEY:-$t} did not answer either)" ;;
    *) _PHR_RETRY_OK=$((_PHR_RETRY_OK + 1)) ;;
  esac
  return 0
}

