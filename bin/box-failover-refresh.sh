#!/bin/bash
# bin/box-failover-refresh.sh [--alert] — lane box-failover-refresh, EVERY box,
# each minute (BH-10454, BH-9594.4). It writes state/box-failover.json, the
# file bin/box-for.sh reads through bf_read, so box-for.sh itself makes no
# request.
#
# One run: the lane gate (flag lane-off-box-failover-refresh), the lane's own
# rows (lane_env_apply; it has no knob today), the knobs of the shared lib (lib_env_apply box-failover: BOX_FAILOVER, BOX_FAILOVER_N,
# BOX_FAILOVER_CACHE_S, BOX_FAILOVER_MAX_AGE_S), then bf_refresh in
# bin/lib/box-failover.sh: at most one GET /api/box-failover (list form) per
# BOX_FAILOVER_CACHE_S, the pick per project, one atomic write of the file.
#
# --alert: only the hub's cron line passes it. A project that switched box
# then gets ONE bin/alert-line.sh --id box-failover:<project>:<cred_class>
# line per switch episode. Every other box writes the same file and no alert.
#
# Exit 0 on every path (the lane gate's own exit aside). A failed GET writes
# an empty, `unreadable` file, so box-for.sh prints the fleet.conf box.
# Test seams: HARNESS, BOX_FAILOVER_NOW. Never set these in cron.
# Doc: docs/ACCOUNT-ROUTING.md (Box failover on broken credentials).
set -uo pipefail
HARNESS="${HARNESS:-/root/harness}"
export HARNESS

# >>> lane gate (BH-1165): one off-switch and one source of numbers. Both fail
# OPEN: an unreachable worker leaves the knobs at their registry defaults.
# shellcheck disable=SC1091
. "$HARNESS/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit box-failover-refresh
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    box-failover-refresh
command -v lib_env_apply     >/dev/null 2>&1 && lib_env_apply     box-failover

# shellcheck source=bin/lib/box-failover.sh
. "$HARNESS/bin/lib/box-failover.sh" || exit 0
bf_refresh "${1:-}"
exit 0
