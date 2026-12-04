# >>> terminal skip noted (BH-5006)
# pool_terminal_noted <key> <ticket> — the terminal gate's skip, said out loud.
# BH-4764: a push-rejected terminal on an unchanged branch was skipped here every
# tick with one fly-pool.log line and nothing else. The row was left `claimed`,
# the watchdog released it to `queued`, and fly-dispatch never re-claims a key
# whose hub file still exists, so the ticket read queued everywhere for 26h and
# never built. Now the skip:
#   - writes <KEY>.held (the BH-1461 shape) so the fleet page counts it held.
#     The HOLD gate's clear arm removes .held every tick before this gate runs,
#     so first_seen is the terminal's own created_at, which does not move;
#   - flag-off only (see below), closes the row `failed` with a reason that
#     is neither `died N times` nor `deferred N times` (br_from_queue reads
#     both as a rebuild trigger). The
#     queue FILE stays (Important-2) so a moved head can still re-arm. An
#     unreadable status (rc 1) or no row (rc 2) writes nothing: unknown is not
#     a state;
#   - pages ONCE (<KEY>.terminal-alerted) and comments ONCE (<KEY>.terminal-noted,
#     written only after the POST lands, so a failed POST retries next tick
#     without a second page). pool_terminal_check's re-arm removes all three
#     and puts a `failed` row back to `queued` (pool_terminal_rearm_row).
# Never fails the caller: this is evidence, not a gate.
pool_terminal_noted() {
  local key="${1:-}" ticket="${2:-}" tp base br sha created why mk now st body
  tp=$(pool_terminal_path "$key"); base="${tp%.terminal}"
  [ -f "$tp" ] || return 0
  br=$(jq -r '.branch // empty' "$tp" 2>/dev/null)
  sha=$(jq -r '.head_sha // empty' "$tp" 2>/dev/null)
  created=$(jq -r '.created_at // empty' "$tp" 2>/dev/null)
  now="$(STAMP)"
  why="terminal: push to ${br:-?} rejected at ${sha:-?} since ${created:-?}; head unchanged, no open PR"
  mk="$base.held"
  local had=0; [ -f "$mk" ] && had=1
  jq -nc --arg k "$key" --arg t "$ticket" --arg w "$why" --arg f "${created:-$now}" --arg s "$now" \
    '{key:$k,ticket_id:$t,why:$w,first_seen:$f,last_seen:$s}' > "$mk.$$" 2>/dev/null \
    && mv -f "$mk.$$" "$mk" 2>/dev/null || rm -f "$mk.$$"
  # BH-5001: the row the fleet page counts first (mirrors pool_hold_marked).
  # Once per hold (review of 72b69292): a marker already here means the row was
  # put on an earlier tick, and a re-put every tick is a DB write for nothing.
  [ "$had" = 1 ] || { command -v psr_hold_put >/dev/null 2>&1 && { psr_hold_put "$P" ticket "$key" "$ticket" "" "$why" "${created:-$now}" || true; }; }
  # ONLY WHEN A FILE CAN STILL RE-ARM IT. Under build_queue_rows_only the row
  # IS the queue: this tick's job file was materialised from `queue_list
  # queued`, so a row closed `failed` is never listed again, this gate never
  # runs for the key again, and the push or RETRY the note offers would re-arm
  # nothing. There the row stays `queued` and is re-checked every tick, which is
  # what it did before BH-5006; the .held marker and the notes still say why.
  if [ "${ROWS_ONLY:-0}" != 1 ] && command -v queue_status >/dev/null 2>&1; then
    st=$(queue_status "$P" "$key" 2>/dev/null) \
      && [ "$st" != failed ] \
      && QROW failed "$key" "terminal: push to ${br:-?} rejected at ${sha:-?}, head unchanged — not respawned until the branch moves or a RETRY comment (state/pool/$P/$key.terminal)"
  fi
  # BH-7431: a pool_markers row counts as the marker too (a failed-over hub).
  if ! { [ -f "$base.terminal-alerted" ] || { command -v psr_marker_has >/dev/null 2>&1 && psr_marker_has "$key" terminal-alerted "$base.terminal-alerted"; }; }; then
    HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" "[pool/$P] $key: queued but never spawned — push-rejected terminal on ${br:-?} at ${sha:-?} since ${created:-?}; the branch has no open PR and has not moved. Re-arm: push to the branch, or comment RETRY on the ticket (a deleted branch reads as unchanged). Evidence: state/pool/$P/$key.terminal"
    : > "$base.terminal-alerted"
    command -v psr_marker_put >/dev/null 2>&1 && { psr_marker_put "$P" "$key" terminal-alerted "" || true; }
  fi
  { [ -f "$base.terminal-noted" ] || { command -v psr_marker_has >/dev/null 2>&1 && psr_marker_has "$key" terminal-noted "$base.terminal-noted"; }; } && return 0
  [ -n "$POOL_SLUG" ] || return 0
  case "$ticket" in ''|*[!0-9]*) return 0 ;; esac
  body=$(mktemp "${TMPDIR:-/tmp}/pool-terminal-note.XXXXXX") || return 0
  {
    printf 'The build pool is not starting a build for this ticket right now.\n\n'
    printf 'An earlier attempt could not push to `%s` (the push was rejected at `%s`). That branch has no open PR and has not moved since, so another attempt would hit the same rejection.\n\n' "${br:-?}" "${sha:-?}"
    # "if needed, comment RETRY" ON PURPOSE: POOL_REARM_NEG_RE reads `if` within
    # three words of the word as a negation. This comment may go out on a PAT
    # (a User, not a Bot), and a bare "comment RETRY" would then re-arm the very
    # terminal it describes — the respawn loop BH-1075 closed.
    printf 'If needed, comment `RETRY` on this ticket, or push to `%s`, and the next pool tick picks it up.\n' "${br:-?}"
  } > "$body"
  if GH_TOKEN="${POOL_SLUG_TOK:-${GH_TOKEN:-}}" gh api "repos/$POOL_SLUG/issues/$ticket/comments" -F "body=@$body" >/dev/null 2>&1; then
    : > "$base.terminal-noted"
    command -v psr_marker_put >/dev/null 2>&1 && { psr_marker_put "$P" "$key" terminal-noted "" || true; }
  fi
  rm -f "$body"
  return 0
}
# <<< terminal skip noted (BH-5006)

pool_pr_comment_once() {
  local key="${1:-}" ticket="${2:-}" brarg="${3:-}" br owner sentinel body num url ref rc=1
  [ -n "$ticket" ] && [ -n "$POOL_SLUG" ] || return 1
  sentinel="$(pool_terminal_path "$key")"; sentinel="${sentinel%.terminal}.pr-noted"
  [ -f "$sentinel" ] && return 0
  # The branch to name: the wide gate's hit (BH-10730) passes its own ref.
  br="${brarg:-$(pool_key_branch "$key")}"
  owner="${POOL_SLUG%%/*}"
  num="${_POOL_PR_NUM[$key]:-}"; url="${_POOL_PR_URL[$key]:-}"
  if [ -n "$num" ]; then ref="#$num"; else ref="an open pull request"; fi
  body=$(mktemp "${TMPDIR:-/tmp}/pool-pr-note.XXXXXX") || return 1
  {
    printf 'This ticket already has an open pull request — %s, on branch `%s:%s`.\n\n' "$ref" "$owner" "$br"
    [ -n "$url" ] && printf '%s\n\n' "$url"
    printf 'So I have not started another build for it. Review and merge (or close) that PR; if it closes without merging, the next run picks this ticket up again.\n'
  } > "$body"
  # ...ON THE CREDENTIAL THAT CAN SEE THE REPO, like every read above: a POST
  # the box PAT cannot make 404s, the sentinel is never written, and the pair of
  # calls repeats every tick for ever.
  if GH_TOKEN="${POOL_SLUG_TOK:-${GH_TOKEN:-}}" gh api "repos/$POOL_SLUG/issues/$ticket/comments" -F "body=@$body" >/dev/null 2>&1; then
    : > "$sentinel"
    rc=0
  fi
  rm -f "$body"
  return "$rc"
}

# NOT CONFIGURED IS NOT UNREADABLE. Every gate below reads GitHub, so all four
# need a repo to read and a client to read it with. When this project has no
# `owner/repo` in fleet.conf, or no `gh` on PATH, there is no read to fail: the
# gate does not apply and the tick spawns exactly as it did before BH-1075. Only
# a read that was ATTEMPTED and came back unusable fails closed. Collapsing the
# two turned the gate into a fleet-wide spawn freeze for any project without a
# slug, which is how tests/pool-autoscale-test.sh caught it (12 of 29 red, every
# one "got 0"). The same shape as the token-rotation gate above, which returns 0
# on an empty POOL_SLUG rather than refusing to rotate.
pool_gates_applicable() {
  [ -n "$POOL_SLUG" ] || return 1
  command -v gh >/dev/null 2>&1 || return 1
  # AND THE CLIENT MUST ACTUALLY BE ABLE TO ASK. `gh` on PATH is not the same
  # as `gh` that can reach GitHub: an unconfigured, logged-out or network-less
  # client exits non-zero with no output, and pool_rest_read hands that back as an
  # EMPTY status line — which every gate below then reads as "unreadable" and
  # fails closed on, freezing spawns for every project at once. A read that
  # came back 403 or 404 IS a read and still fails closed; one that never
  # produced a status line was never made. One probe per tick, cached.
  case "${_POOL_GATES_OK:-}" in y) return 0 ;; n) return 1 ;; esac
  # ...WITH THE CREDENTIAL THAT CAN SEE THIS REPO (review round 2, BLOCK-1).
  # Armed before the probe, so the probe itself is asked on the same identity
  # every gate below will use — otherwise a 404 from the box PAT counts as "the
  # client can ask" and the gates arm on precisely the repos that identity
  # cannot read.
  pool_slug_token_arm
  local _out _code
  # AND A REPO NO CREDENTIAL CAN SEE IS A PAGE, NOT A FROZEN PROJECT. When the
  # ladder answers `none` there is no read to make at all — the same class as no
  # slug and no gh — so the gates do not apply and the tick spawns as it did
  # before BH-1075. What must never happen is the silent version: every row
  # refused every tick as "unreadable" with nothing but a log line, which is the
  # 2026-09-12 project-5 shape gh-repo-token.sh exists to end ("a repo NO
  # credential can see is an ALERT, never a quiet skip"). Its alert is one line
  # per (lane, repo) per day and names which rung answered what.
  if [ "${POOL_SLUG_TOK_WHICH:-}" = none ]; then
    command -v gh_repo_invisible_alert >/dev/null 2>&1 \
      && gh_repo_invisible_alert "fly-pool/$P" "$POOL_SLUG" "the pool spawn gates (HOLD, open PR, push-rejected terminal, per-key cap) are not applied to any queued row of this project — it spawns ungated until a credential can see the repo"
    _POOL_GATES_OK=n; return 1
  fi
  _out=$(pool_rest_read "repos/$POOL_SLUG" "${POOL_SLUG_TOK:-}")
  _code=$(head -n 1 <<<"$_out")
  # A CUT probe is a slow hub, not "the client cannot ask": the gates apply
  # (HOLD, open PR, terminal, the per-key cap guard metered spend, BH-7421).
  if [ -z "$_code" ]; then _POOL_GATES_OK=n; return 1; fi
  _POOL_GATES_OK=y
  return 0
}

