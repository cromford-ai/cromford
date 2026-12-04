# ── A HELD SKIP IS NOT A SILENT ONE (BH-1461) ────────────────────────────────
# 2026-09-22: BH-1325, BH-1381 and BH-1419 were skipped here every tick for four
# hours, and the only evidence anywhere was one line per tick in the hub's own
# fly-pool.log. Their authors saw a ticket that simply never built. Two things
# come out of the skip now, and both are cheap:
#
#   <KEY>.held       refreshed every held tick, deleted the moment the gate says
#                    clear. It is what bin/fleet-status-push.sh counts so the
#                    fleet page stops calling a held row "queued" (the same
#                    incident: 8 queued / oldest 265 min for a pool with nothing
#                    to do, which is also what the watchdog pages on).
#   <KEY>.hold-noted the once-sentinel for the comment, beside .pr-noted, so the
#                    ticket is told ONCE and not 120 times in four hours. It is
#                    removed with the marker, so a re-hold after a RESUME speaks
#                    again rather than staying mute for ever.
#
# The marker is written before the comment is attempted: a POST that fails on a
# rate limit must still leave the fleet page honest.
pool_hold_marker_path() { local p; p="$(pool_terminal_path "$1")"; printf '%s\n' "${p%.terminal}.held"; }

# pool_hold_marked <key> <ticket> <verdict> — write/refresh the marker, then say
# it on the ticket once. Never fails the caller: this is evidence, not a gate.
pool_hold_marked() {
  local key="${1:-}" ticket="${2:-}" v="${3:-}" mk line first now
  mk="$(pool_hold_marker_path "$key")"
  # The why's tail is the LINE that decided (bin/lib/hold.sh): `hold:body HOLD:
  # waiting on the client`. Keep the whole tail — the verdict word tells the
  # reader where it came from and the line tells them what to change.
  line="${v#*	}"
  now="$(STAMP)"
  first="$now"
  [ -f "$mk" ] && first=$(jq -r '.first_seen // empty' "$mk" 2>/dev/null)
  [ -n "$first" ] || first="$now"
  mkdir -p "$PDIR"
  jq -nc --arg k "$key" --arg t "$ticket" --arg w "$line" --arg f "$first" --arg s "$now" \
    '{key:$k,ticket_id:$t,why:$w,first_seen:$f,last_seen:$s}' > "$mk" 2>/dev/null
  # BH-5001: the row the fleet page counts first.
  command -v psr_hold_put >/dev/null 2>&1 && { psr_hold_put "$P" ticket "$key" "$ticket" "" "$line" "$first" || true; }
  pool_hold_comment_once "$key" "$ticket" "$line"
  return 0
}

# pool_hold_clear <key> — the gate answered clear: the row is not held any more,
# so neither the fleet page's count nor the once-sentinel may survive.
pool_hold_clear() {
  local p had=0; p="$(pool_terminal_path "$1")"; p="${p%.terminal}"
  [ -f "$p.held" ] && had=1
  rm -f "$p.held" "$p.hold-noted" 2>/dev/null
  # BH-5001: the row goes too — only when there is one to lift, because this
  # runs for every clear row on every tick.
  if command -v psr_hold_clear >/dev/null 2>&1 \
     && { [ "$had" = 1 ] || psr_held_keys 2>/dev/null | grep -qxF -- "$1"; }; then
    psr_hold_clear "$P" ticket "$1" || true
  fi
  return 0
}

# pool_hold_comment_once <key> <ticket> <why-tail> — REST, body by file, on the
# credential that can see the repo: the same three rules pool_pr_comment_once
# follows, and for the same reasons (never GraphQL, never argv, never the box
# default PAT on a repo it cannot see).
pool_hold_comment_once() {
  local key="${1:-}" ticket="${2:-}" why="${3:-}" sentinel body rc=1
  [ -n "$ticket" ] && [ -n "$POOL_SLUG" ] || return 1
  case "$ticket" in ''|*[!0-9]*) return 1 ;; esac
  sentinel="$(pool_terminal_path "$key")"; sentinel="${sentinel%.terminal}.hold-noted"
  [ -f "$sentinel" ] && return 0
  body=$(mktemp "${TMPDIR:-/tmp}/pool-hold-note.XXXXXX") || return 1
  {
    printf 'This ticket is on HOLD, so the build pool is not starting a build for it.\n\n'
    printf 'What it read as the hold:\n\n```\n%s\n```\n\n' "$why"
    # THE LIFT WORD, SPELLED OUT. bin/lib/hold.sh lifts on the capital words
    # RESUME or UNHOLD only — lower case is harness prose and never lifts — and
    # a negation in front of them ("do NOT RESUME yet") is not a lift either.
    # Saying so here is the difference between a park and a dead end.
    printf 'Comment `RESUME` (or `UNHOLD`) on this ticket to lift it and the next pool tick picks it up.\n'
    # WHERE IT WAS READ DECIDES THE REMEDY. The tail names the arm that decided
    # — `hold:title`, `hold:comment <at>`, `hold:body` — and "re-word the body"
    # is the wrong instruction for two of the three: a title hold survives every
    # edit to the body, and a comment hold is lifted by another comment, not by
    # editing anything. Sending the author to the wrong place is how a park
    # becomes a dead end, which is the whole thing this comment exists to stop.
    case "$why" in
      hold:title*)   printf 'That line is the TITLE: a title holds on `(HOLD)`, `(ON HOLD)` or `[HOLD]` anywhere, or on `HOLD:` / `HOLD —` / `ON HOLD:` opening it (after the ticket key). Retitle it, or comment `RESUME`.\n' ;;
      hold:comment*) printf 'That line is a COMMENT: the newest decisive comment on this thread says HOLD. Editing the ticket will not lift it — comment `RESUME`.\n' ;;
      *)             printf 'If that quoted line is ordinary prose rather than an instruction, a body hold has to be a line that BEGINS with `HOLD`, `HOLD:` or `HOLD —`; re-word it and the hold goes away.\n' ;;
    esac
  } > "$body"
  if GH_TOKEN="${POOL_SLUG_TOK:-${GH_TOKEN:-}}" gh api "repos/$POOL_SLUG/issues/$ticket/comments" -F "body=@$body" >/dev/null 2>&1; then
    : > "$sentinel"
    rc=0
  fi
  rm -f "$body"
  return "$rc"
}

