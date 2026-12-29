#!/bin/bash
# bin/deploy-stop.sh clear <project> "<reason>" — end the deploy stop of one
# project (BH-11925).
#
# bin/deploy-train.sh stops a project's deploys when a failed batch holds a
# migration that is not proven additive: a revert of the code is then not safe.
# The stop is the ledger row deploy_stop/<project>, a marker on the box that made
# it, and a `merges` pause. This command ends all three. A pause that another
# actor made stays. Run it on the project's box: the marker is there. On another
# box the row still ends the stop, and the train removes its own marker.
#
# There is no verb that makes a stop: bin/pause.sh pauses merges by hand.
#
# Exit: 0 cleared, or there is no stop; 1 the ledger did not answer or did not
# take the row (the stop is still on); 2 bad usage or an unknown project.
set -uo pipefail
HARNESS="${HARNESS:-/root/harness}"
usage() { echo 'usage: deploy-stop.sh clear <project> "<reason>"' >&2; exit 2; }
[ "${1:-}" = clear ] && [ $# -eq 3 ] && [ -n "$2" ] && [ -n "${3// /}" ] || usage
PROJECT="$2"
"$HARNESS/bin/fleet-conf.sh" "$PROJECT" repo >/dev/null 2>&1 || { echo "deploy-stop: '$PROJECT' is not a project in fleet.conf" >&2; exit 2; }
# shellcheck disable=SC2034 # LOG is read by dr_log
LOG="$HARNESS/logs/deploy-train.log"
# shellcheck source=/dev/null
. "$HARNESS/bin/jobs-client.sh" 2>/dev/null
# shellcheck source=bin/lib/deploy-revert.sh
. "$HARNESS/bin/lib/deploy-revert.sh" 2>/dev/null
command -v dr_clear_stop >/dev/null 2>&1 || { echo "deploy-stop: bin/lib/deploy-revert.sh did not load — nothing was changed" >&2; exit 1; }
dr_clear_stop "$PROJECT" "$3"
