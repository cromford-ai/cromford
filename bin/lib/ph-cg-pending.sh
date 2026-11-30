# shellcheck shell=bash
# bin/lib/ph-cg-pending.sh — a bin/pipeline-health.sh detector fragment
# (BH-10452, BH-9555.2). RUNS WHEN SOURCED, inside pipeline-health's PH_ALL
# block after the tickloop check, so `alert`, `$H` and `$PROJECTS` exist.
#
# A triage tick or shard that the call-guard refused while ready work was
# pending logs `rc=74 :: call-guard refused with work pending` (bin/lib/rt/launch.sh,
# bin/triage-shard.sh). When at least PH_CGPENDING_MIN (1) of a project's last
# PH_CGPENDING_WINDOW (6) `rc=` lines are one, the queue is not moving: one
# page, key cgpending:<project>, TTL PH_CGPENDING_TTL_S (10800, the tickloop
# detector's). The three are pipeline-health knobs
# (catalog/lanes.d/pipeline-health.knobs.d/PH_CGPENDING_*.json, applied by
# lane_env_apply at the top of bin/pipeline-health.sh); a value that is not a
# positive integer is its fallback. The namespace is in RETRACT_NS and
# PH_PROJ_NS, so the page retracts once the window holds no such refusal.
# A plain `rc=skip :: call-guard repeat` line (no pending work) never counts.
CGP_WIN="${PH_CGPENDING_WINDOW:-6}"; case "$CGP_WIN" in ''|*[!0-9]*|0) CGP_WIN=6 ;; esac
CGP_MIN="${PH_CGPENDING_MIN:-1}"; case "$CGP_MIN" in ''|*[!0-9]*|0) CGP_MIN=1 ;; esac
CGP_TTL="${PH_CGPENDING_TTL_S:-10800}"; case "$CGP_TTL" in ''|*[!0-9]*|0) CGP_TTL=10800 ;; esac
for P in $PROJECTS; do
  CGP_LOG="$H/logs/$P.log"; [ -f "$CGP_LOG" ] || continue
  CGP_N=$(tail -n 3000 "$CGP_LOG" 2>/dev/null | grep -aE ' rc=[^ ]+ :: ' | tail -n "$CGP_WIN" \
    | grep -acE ' rc=74 :: call-guard refused with work pending' || true)
  [ "${CGP_N:-0}" -ge "$CGP_MIN" ] && alert "$CGP_TTL" "cgpending:$P" \
    "$P: the call-guard refused paid calls with ready work pending ($CGP_N of the last $CGP_WIN ticks) — the queue is not moving"
done
unset CGP_LOG CGP_N CGP_WIN CGP_MIN CGP_TTL
