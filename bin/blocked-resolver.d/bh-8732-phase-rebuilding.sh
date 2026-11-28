# shellcheck shell=bash
# bin/blocked-resolver.d/bh-8732-phase-rebuilding.sh — BH-8732 (lifecycle 2/6):
# br_rebuild_fresh moves the ticket phase to `building` BEFORE it closes the
# PR, so the jobs worker's close hook (worker/jobs/src/lib/pr-close-lifecycle.js)
# sees a live build and does not abandon a ticket that is being rebuilt.
#
# THE CALL SITE, one line in the driver:
#   br_rebuild_fresh, before br_close_pr -> br_phase_rebuilding
# br_phase_set (bin/lib/br/record.sh) makes the one lifecycle_transition call
# and always returns 0. BR_OPT_OFF=bh-8732-phase-rebuilding does not source
# this file, and the call site then moves no phase.

# br_phase_rebuilding <project> <ticket-key> <pr-url>
# A pre-move the worker refused or could not take is ONE lane alert (id per
# project and key): the close goes on, and the worker's close hook may then
# abandon a ticket that is being rebuilt, so a person has to know. rc 0 always.
br_phase_rebuilding() {
  br_phase_set "$1" "$2" building "rebuild-fresh: closing ${3:-the PR} for a fresh build" "${3:-}"
  [ -n "${BR_PHASE_SET_ERR:-}" ] || return 0
  [ -x "${H:-}/bin/lane-alert.sh" ] || return 0
  "$H/bin/lane-alert.sh" --id "phase-rebuilding-$1-$2" blocked-resolver \
    "$1/$2: the rebuild-fresh pre-move to building failed before the close of ${3:-the PR} ($BR_PHASE_SET_ERR). The close hook may move the ticket to abandoned; check its events (GET /api/lifecycle/history) after the rebuild starts." \
    >/dev/null 2>&1 || true
  return 0
}
