# shellcheck shell=bash
# bin/merge-conductor.d/bh-8732-phase-rebuilding.sh — BH-8732 (lifecycle 2/6):
# a PR the merge conductor closes FOR A REBUILD (mc_close_for_rebuild: a
# stacked child whose restack conflicts; the ticket stays open for a fresh
# build) first moves its ticket phase to `building`, as the resolver's
# rebuild-fresh does (bin/blocked-resolver.d/bh-8732-phase-rebuilding.sh). The
# jobs worker's close hook (worker/jobs/src/lib/pr-close-lifecycle.js) then
# skips the close (phase_building) and does not abandon a ticket that is due a
# rebuild. Sourced by bin/merge-conductor.sh (the BH-7453 fragment block);
# functions only, no side effect at source time.
#
# THE CALL SITE, one line in the driver, right before `if mc_close_for_rebuild`.
#
# mc_phase_rebuilding <project> <head-branch> <pr-url> — always rc 0.
#   The key comes from the branch (mc_ticket_of_branch); no key, no call. One
#   lifecycle_transition <p> <key> building resolver <reason> <pr>: the actor is
#   `resolver`, the owner of the rebuild edges into building (lib/lifecycle.js).
#   A 200, or rc 9 with current == building, is silent; any other answer is one
#   mc_log line and the close goes on (the next tick does not retry the move).
#   No jobs transport (_jobs_req) and no verb: no call.
mc_phase_rebuilding() {
  local p="${1:-}" br="${2:-}" url="${3:-}" key pr="" out rc cur
  [ -n "$p" ] || return 0
  key=$(mc_ticket_of_branch "$br" 2>/dev/null) && [ -n "$key" ] || return 0
  if ! declare -F lifecycle_transition >/dev/null 2>&1; then
    declare -F _jobs_req >/dev/null 2>&1 || return 0
    # shellcheck source=bin/lib/jobs/lifecycle.sh
    . "${H:-${HARNESS:-}}/bin/lib/jobs/lifecycle.sh" 2>/dev/null || return 0
    declare -F lifecycle_transition >/dev/null 2>&1 || return 0
  fi
  [[ $url =~ /pull/([1-9][0-9]{0,15})$ ]] && pr="${BASH_REMATCH[1]}"
  out=$(lifecycle_transition "$p" "$key" building resolver \
    "merge-conductor: closing ${url:-the PR} for a rebuild (the restack conflicts)" "$pr" 2>/dev/null); rc=$?
  [ "$rc" = 0 ] && return 0
  if [ "$rc" = 9 ]; then
    cur=$(jq -r '.current // empty' <<<"$out" 2>/dev/null)
    [ "$cur" = building ] && return 0
  fi
  declare -F mc_log >/dev/null 2>&1 \
    && mc_log "$p/$key: lifecycle building not recorded before the close-for-rebuild of ${url:-the PR} (rc $rc): $(printf '%s' "$out" | tr -d '\n' | cut -c1-200) — the close hook may move the ticket to abandoned"
  return 0
}
