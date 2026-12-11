#!/bin/bash
# alert-critical-flush.sh — cron entry point for the alert-critical-flush lane
# (BH-9448). EVERY box, every minute (cron/lanes/666-alert-critical-flush.cron):
# send THIS box's critical spool (state/critical-spool/, written by
# bin/lane-alert.sh --critical while the monitor is off) once its oldest line
# is alert.critical_batch_s old, as one digest. An empty spool exits at once
# and sends nothing. The work is cb_flush in bin/lib/critical-batch.sh, the
# same call lane-alert.sh makes inline after each spooled line, under the same
# flock. docs/ALERTS-STATE-MACHINE.md "Critical batch while the monitor is off".
#
# OFF-SWITCH CAVEAT: flags/lane-off-alert-critical-flush stops this lane only.
# The inline flush in lane-alert.sh still sends a due spool on the next
# --critical line, so a lone line waits until then.
set -uo pipefail
HARNESS="${HARNESS:-/root/harness}"
export HARNESS

# >>> lane gate (BH-1165). Operator: bin/harness-ctl.sh off alert-critical-flush.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit alert-critical-flush
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    alert-critical-flush

BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)"
[ -n "$BIN" ] || BIN="$HARNESS/bin"
SP="$HARNESS/state/critical-spool"
compgen -G "$SP/pending/*.json" >/dev/null 2>&1 || compgen -G "$SP/inflight/*.json" >/dev/null 2>&1 || exit 0
# shellcheck source=bin/lib/critical-batch.sh
. "$BIN/lib/critical-batch.sh" || exit 0
cb_flush
exit 0
