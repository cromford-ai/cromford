# shellcheck shell=bash
# bin/merge-conductor.d/bh-11928-specialists.sh - A HEAD WITH A PLANNED SPECIALIST
# LENS THAT DOES NOT STAND IS NOT READY (BH-11928). Sourced by
# bin/merge-conductor.sh (the BH-7453 fragment block).
#
# mc_specialists_hold — pr_worker calls it right after mc_lead_req_hold, with
# pr_worker's STATE, WHY, SLUG, NUM, KEY, HEAD, P, ACTIONS and KILL in scope. It
# asks rs_ready (bin/lib/review-ready.sh), the rule vs_publish has too. In
# review.specialists_mode=enforce a READY row whose head owes a lens is
# WAIT_SPECIALIST:
#   * the plan cannot be read and the mode is known to be enforce: held this tick,
#     no ask;
#   * a lens is planned, running or failed: held, no ask. The lead review lane
#     runs it and retries it (lg_tick_specialists);
#   * the head has no finished plan, or its lens answered BLOCK under a lead
#     MERGE: held, and ONE lead review request per (PR, head) carries RS_ASK_NOTE,
#     so on a head with a lead MERGE only the plan and the lenses run. A request
#     that already ended on this head is reset. The attempts mark `specreq <key>
#     <head>` is written BEFORE the ask.
# Off, shadow, a standing human MERGE, no jobs client, no such route: READY stays.
# A plan that cannot be read in off, shadow or an unknown mode: READY stays, one line.
# Observe mode or the kill switch: held, a WOULD line, no mark, no ask. No path
# asks a person. The row is re-derived every tick.
# mc_specialists_ask <slug> <num> <key> <head> — that one request, from RS_OWED. The
# external-PR enqueue (_ae_gates, bin/lib/autoenqueue.sh) calls it too: such a PR has no
# conductor row, so nothing else asks for its plan.
# shellcheck source=bin/lib/review-ready.sh
[ -r "$H/bin/lib/review-ready.sh" ] && . "$H/bin/lib/review-ready.sh"

mc_specialists_hold() {
  [ "${STATE:-}" = READY ] || return 0
  [ -n "${KEY:-}" ] && [ -n "${HEAD:-}" ] && [ -n "${SLUG:-}" ] && [ -n "${NUM:-}" ] || return 0
  command -v rs_ready >/dev/null 2>&1 || return 0
  command -v mc_step >/dev/null 2>&1 && mc_step specialists
  local h8="${HEAD:0:8}" rc=0
  rs_ready "$SLUG" "$HEAD" "$NUM" "${P:-}" || rc=$?
  case "$rc" in
    1|2) ;;
    3) [ -z "$RS_WHY" ] || mc_log "$KEY $h8: $RS_WHY"; return 0 ;;
    *) return 0 ;;
  esac
  STATE=WAIT_SPECIALIST
  WHY="WAIT_SPECIALIST $h8: $RS_WHY"
  mc_log "$KEY $WHY — held this tick"
  [ "$rc" = 1 ] || return 0
  mc_specialists_ask "$SLUG" "$NUM" "$KEY" "$HEAD"
}

mc_specialists_ask() {
  local SLUG="$1" NUM="$2" KEY="$3" HEAD="$4" h8="${4:0:8}" rc=0 out id
  jq -e 'any(.[]; .lens == "router" or .verdict == "BLOCK")' <<<"$RS_OWED" >/dev/null 2>&1 || return 0
  if [ "${ACTIONS:-0}" != 1 ] || [ "${KILL:-0}" = 1 ]; then
    mc_log "$KEY WOULD request the specialist lenses of $h8 (observe mode: nothing sent)"
    return 0
  fi
  mc_attempt_has "specreq $KEY $HEAD" 2>/dev/null && return 0
  # The mark before the send: a crash costs one ask, never a storm.
  mc_attempt_put "specreq $KEY $HEAD"
  rc=0; out=$("$H/bin/lead-verdict.sh" request "$SLUG" "$NUM" "$HEAD" --notes "$RS_ASK_NOTE on ${HEAD:0:12}" 2>&1) || rc=$?
  # The head has a request that ended: as text on rc 0, as the refused row on a 409.
  id=$(sed -nE 's/^requested lead review #([A-Za-z0-9._-]+) on .*\((done|failed|superseded)\)$/\1/p' <<<"$out" | head -n 1)
  [ -n "$id" ] || id=$(sed -n 's/^lead-verdict: request refused: //p' <<<"$out" \
    | jq -r '.request | select(.status | IN("done", "failed", "superseded")) | .id // empty' 2>/dev/null)
  if [[ "$id" =~ ^[A-Za-z0-9._-]+$ ]]; then
    rc=0; out=$("$H/bin/lead-verdict.sh" reset "$id" --notes "$RS_ASK_NOTE on ${HEAD:0:12}" 2>&1) || rc=$?
  fi
  out="${out%%$'\n'*}"; out="${out//[$'\t\r']/ }"
  if [ "$rc" = 0 ]; then mc_log "$KEY SPECIALISTS_REQUESTED on $h8: ${out:-no output}"
  else mc_log "$KEY SPECIALISTS_REQUEST_FAILED rc=$rc on $h8: ${out:-no output} — not retried on this head"; fi
  return 0
}
