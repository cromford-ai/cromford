#!/bin/bash
# bin/hosted-board-intake.sh — the board-intake lane (BH-8922): it copies the
# tickets and comments of a project's connected tracker into the hosted board,
# and sends the writes that people made on those tickets. No LLM call.
#
#   hosted-board-intake.sh --box       every project bin/box-for.sh maps to this
#                                      box, one after the other (the cron line)
#   hosted-board-intake.sh <project>   one project (the wake)
#
# It runs on the box that owns the project, because the tracker credentials are
# in that box's env file. A project is copied only while its settings row
# tracker_mirror.<project> is 1. No row is off.
#
# ONE TICK of one project (bin/lib/hosted-board-intake.sh):
#   1. locks/board-intake-<project>.lock, flock -n. Held: leave.
#   2. the tracker context; for GitHub also the App's token and the budget. A
#      comment is posted on GitHub only as the App (bin/lib/board-relay.sh).
#   3. begin: the worker gives the tick its lease, or says why not.
#   4. the open writes, oldest first. Each is ONE call to the tracker, then the
#      ticket is read again: the row shows what the tracker has.
#   5. list: open tickets the first time, then all changes since the watermark.
#   6. diff names the tickets to read; each is read and applied.
#   7. end: the lease, the result and the watermark. The watermark moves only
#      when every named ticket was stored.
#   8. writes that came in during the tick go out under a new lease.
#
# LOG: logs/board-intake.log, one line per project and tick:
#   <time> <project> source=<s> listed=<n> read=<n> tickets=+<new>/~<changed>
#   comments=+<new>/~<changed> writes=<done>/<failed> left=<n> ok=<0|1> [error=<text>]
# or `<time> <project> not started: <why>`.
# ALERT: board-intake-<project>, after BOARD_INTAKE_ALERT_AFTER failed ticks in
# a row; the first good tick closes it.
# EXIT: 0; 2 usage. OFF: flags/lane-off-board-intake (0, before the usage check).
# Registry and knobs: catalog/lanes.d/board-intake.json. Doc: docs/HOSTED-BOARD.md.
set -uo pipefail
set +x
H="${HARNESS:-/root/harness}"
export HARNESS="$H"
SELF="$(cd "$(dirname "$0")" && pwd)"

# shellcheck disable=SC1091
. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$SELF/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
# The worker URL and secret, as every lane reads them (bin/secrets-apply.sh).
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }

# >>> lane gate: flags/lane-off-board-intake or all-off exits 0. Fails OPEN.
# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
# Without the project, so the switch of this box is read for a wake too.
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit board-intake
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    board-intake

P=""
case "${1:-}" in
  --box) [ $# -eq 1 ] || P=- ;;
  *) P="${1:--}"; [ $# -eq 1 ] || P=- ;;
esac
# The worker takes the same names (routes/hosted-board-intake.js).
[ -z "$P" ] || [[ "$P" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || { echo "usage: hosted-board-intake.sh --box | <project>" >&2; exit 2; }

mkdir -p "$H/logs" "$H/locks" 2>/dev/null
LOG="$H/logs/board-intake.log"
logline() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" >> "$LOG" 2>/dev/null || true; }

for f in jobs-client.sh lib/tracker.sh lib/hub-box.sh lib/board-relay.sh lib/hosted-board-intake.sh; do
  # shellcheck disable=SC1090
  . "$SELF/$f" >/dev/null 2>&1 || { logline "not started: bin/$f did not load"; exit 0; }
done
MYBOX=$(local_box_name)
[ -n "$MYBOX" ] || MYBOX=$(hostname 2>/dev/null)

if [ -n "$P" ]; then ( hbi_run "$P" "$MYBOX" ); exit 0; fi

# --box: bin/box-for.sh answers `local` for the hub's own projects and a box
# name for the rest (as bin/connection-probe.sh --box).
# project-loop-ok: each box copies only its own projects (at most 7), one after the other, each under its own lock; pl_dispatch starts every fleet project and does not filter by owning box.
while IFS= read -r p <&7; do
  [[ "$p" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || continue
  b=$("$SELF/box-for.sh" "$p" 2>/dev/null) || continue
  if [ "$b" = "$MYBOX" ] || { [ "$b" = local ] && is_hub_box "$MYBOX"; }; then ( hbi_run "$p" "$MYBOX" ); fi
done 7< <("$SELF/fleet-conf.sh" --projects 2>/dev/null)
exit 0
