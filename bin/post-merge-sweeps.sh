#!/bin/bash
# bin/post-merge-sweeps.sh tick | report — BH-10702 (slice C0 of BH-9557 item 9):
# the three post-merge sweeps run from cron as one acting lane.
#
# WHY. bin/merged-build-closeout.sh, bin/builds-merged-sweep.sh and
# bin/lead-stale-review-sweep.sh were operator-run only. A ticket close that
# failed (403, 5xx: `skip:close-deferred`) was never tried again unless a hub
# build record held `issue-close-owed` (bin/merge-sweep.sh). merged-build-closeout
# reads GitHub's merge fact, so its retry needs no hub build record. This lane
# runs the three sweeps hourly in acting mode, so the next tick retries a
# failed close.
#
# tick (cron/lanes/788-post-merge-sweeps.cron, hourly at :41, hub only). Serial
# on purpose: each sweep spends the hub's GitHub budget, so one runs at a time.
#   1. builds        bin/builds-merged-sweep.sh --apply
#   2. closeout      bin/merged-build-closeout.sh --apply
#   3. stale-review  bin/lead-stale-review-sweep.sh <each distinct fleet repo>
#                    (no repo: `stale-review rc=0 skipped=no-repos`, no call)
# Each sweep keeps its own logic, caps and knobs. Per sweep the lane adds a
# kill flag, a wall-clock timeout, one log line with the exit code, and one
# deduplicated alert (id post-merge-sweeps-<kind>) when the exit code is not 0.
# The first 0 after a non-0 resolves that alert; a 0 after a 0 sends nothing.
# A failed sweep never stops the next one. tick exits 0 always.
#
# report. The last log line of each kind. No network.
#
# KNOBS (catalog/lanes.d/post-merge-sweeps.json, rows lane.post-merge-sweeps.<name>;
# each literal below is the documented fallback of its knob):
#   POST_MERGE_SWEEPS_BUILDS 1, POST_MERGE_SWEEPS_CLOSEOUT 1,
#   POST_MERGE_SWEEPS_STALE_REVIEW 1 (kill flags: 0 = that sweep off; any
#   other value than 0 or 1 reads as 1 and logs one line),
#   POST_MERGE_SWEEPS_TIMEOUT_S 900 (per sweep; 3 x 900 s < the 1-hour cadence;
#   not a positive integer reads as 900).
#
# LOGS. logs/post-merge-sweeps.log: `<UTC> <kind> rc=<n> secs=<n> [timeout]`,
# `<UTC> <kind> killed`, `<UTC> stale-review rc=0 skipped=no-repos`.
# logs/post-merge-sweeps.<kind>.out: the sweep's stdout and stderr, truncated
# at the start of each run of that kind.
# Hub only. Kill switch: flags/lane-off-post-merge-sweeps (bin/harness-ctl.sh off post-merge-sweeps).
# This script makes no gh call itself (the sweeps do), so it carries no gh-rest marker.
# Doc: docs/notes/2026-11-28-BH-10702-post-merge-sweeps-cron.md.
set -uo pipefail
H="${HARNESS:-/root/harness}"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")
set -a; . "$HENV/global.env" 2>/dev/null; set +a

CMD="${1:-tick}"
USAGE="usage: bin/post-merge-sweeps.sh tick | report"
case "$CMD" in
  tick|report) [ $# -le 1 ] || { echo "$USAGE" >&2; exit 2; } ;;
  *) echo "$USAGE" >&2; exit 2 ;;
esac

LOG="$H/logs/post-merge-sweeps.log"
KINDS="builds closeout stale-review"
mkdir -p "$H/logs" 2>/dev/null
# log <msg...> appends `<ISO time> <msg>` to $LOG (the standard one, BH-10695).
# shellcheck disable=SC1091
. "$H/bin/lib/std/log.sh"

# report: the last line of each kind, as the log holds it. Never inferred.
if [ "$CMD" = report ]; then
  for k in $KINDS; do
    l=$(grep -E "^[^ ]+ $k " "$LOG" 2>/dev/null | tail -n 1)
    printf '%s\n' "${l:-- $k never-run}"
  done
  exit 0
fi

# >>> lane gate (BH-1165). Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off post-merge-sweeps.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit post-merge-sweeps
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply post-merge-sweeps

# pms_flag <ENV> — a kill flag: 0 is off, 1 or unset is on, anything else is on with one log line.
pms_flag() {
  local v="${!1:-}"
  case "$v" in
    ''|1) printf 1 ;;
    0) printf 0 ;;
    *) log "knob $1='$v' is not 0 or 1: using 1"; printf 1 ;;
  esac
}
TIMEOUT_S="${POST_MERGE_SWEEPS_TIMEOUT_S:-}"
if ! [[ "$TIMEOUT_S" =~ ^[0-9]{1,6}$ ]] || [ "$((10#$TIMEOUT_S))" -lt 1 ]; then
  [ -n "$TIMEOUT_S" ] && log "knob POST_MERGE_SWEEPS_TIMEOUT_S='$TIMEOUT_S' is not a positive integer: using 900"
  TIMEOUT_S=900   # fallback of row lane.post-merge-sweeps.post_merge_sweeps_timeout_s
else
  TIMEOUT_S=$((10#$TIMEOUT_S))
fi

# pms_last_rc <kind> — the rc of the last `<kind> rc=` line in the log, empty when none.
pms_last_rc() {
  grep -E "^[^ ]+ $1 rc=" "$LOG" 2>/dev/null | tail -n 1 | sed -E 's/^[^ ]+ [^ ]+ rc=([0-9]+).*/\1/'
}

# pms_repos — each distinct owner/repo of the fleet, sorted; empty and `-` dropped.
# project-loop-ok: the loop only maps projects to unique repo slugs for one call of lead-stale-review-sweep.sh; the three sweeps run once per hub tick, one after the other, each under its own timeout, and pl_dispatch would run every sweep once per project and spend the hub's GitHub budget once per project.
pms_repos() {
  local p r
  "$H/bin/fleet-conf.sh" --projects 2>/dev/null | while IFS= read -r p; do
    [ -n "$p" ] || continue
    r=$("$H/bin/fleet-conf.sh" "$p" repo 2>/dev/null) || continue
    case "$r" in ''|-) continue ;; esac
    printf '%s\n' "$r"
  done | sort -u
}

# pms_run <kind> <flag 0|1> <cmd...> — kill flag, timeout, one log line, the alert rule.
pms_run() {
  local kind="$1" on="$2" out prev rc t0 secs tag=""
  shift 2
  if [ "$on" = 0 ]; then log "$kind killed"; return 0; fi
  out="$H/logs/post-merge-sweeps.$kind.out"
  prev=$(pms_last_rc "$kind")
  t0=$(date +%s)
  timeout "$TIMEOUT_S" "$@" > "$out" 2>&1 </dev/null; rc=$?
  secs=$(( $(date +%s) - t0 ))
  [ "$rc" = 124 ] && tag=" timeout"
  log "$kind rc=$rc secs=$secs$tag"
  if [ "$rc" != 0 ]; then
    "$H/bin/alert-line.sh" --id "post-merge-sweeps-$kind" \
      "[post-merge-sweeps] $kind exited $rc; see logs/post-merge-sweeps.$kind.out" >/dev/null 2>&1 || true
  elif [ -n "$prev" ] && [ "$prev" != 0 ]; then
    "$H/bin/alert-line.sh" --severity resolved --id "post-merge-sweeps-$kind" \
      "[post-merge-sweeps] $kind exited 0 again" >/dev/null 2>&1 || true
  fi
  return 0
}

# Each flag is read once per tick: the fallback 1 is the default of its row
# lane.post-merge-sweeps.post_merge_sweeps_<kind>.
ON_BUILDS=$(pms_flag POST_MERGE_SWEEPS_BUILDS)
ON_CLOSEOUT=$(pms_flag POST_MERGE_SWEEPS_CLOSEOUT)
ON_STALE=$(pms_flag POST_MERGE_SWEEPS_STALE_REVIEW)

pms_run builds "$ON_BUILDS" "$H/bin/builds-merged-sweep.sh" --apply
pms_run closeout "$ON_CLOSEOUT" "$H/bin/merged-build-closeout.sh" --apply
REPOS=()
[ "$ON_STALE" = 1 ] && mapfile -t REPOS < <(pms_repos)
if [ "$ON_STALE" = 1 ] && [ "${#REPOS[@]}" = 0 ]; then
  log "stale-review rc=0 skipped=no-repos"
else
  pms_run stale-review "$ON_STALE" "$H/bin/lead-stale-review-sweep.sh" "${REPOS[@]}"
fi
exit 0
