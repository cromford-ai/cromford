#!/bin/bash
# bin/video-dedup-audit.sh — BH-8846: does the fleet pay twice for one video?
#
# Nightly at 04:50Z on the hub (cron/lanes/790-video-dedup-audit.cron). One jobs
# call, GET /api/metrics/video-dedup, for yesterday (UTC): the billed Deepgram
# requests, the distinct (media key, step) pairs and their ratio
# (worker/jobs/src/routes/video-dedup.js).
#
# Ratio ABOVE VIDEO_DEDUP_RATIO_MAX: one bin/lane-alert.sh warn, id
# video-dedup-ratio, held open by its id. Ratio at or under it, or a day with no
# request: the id is resolved. A read that failed or cannot be parsed says
# nothing about the ratio: it alerts nothing and resolves nothing.
# Every run writes one line to logs/video-dedup-audit.log; that log is the list
# of the ratio per day. Every path exits 0.
#
# Knob (catalog/lanes.d/video-dedup-audit.json; settings row
# lane.video-dedup-audit.video_dedup_ratio_max through lane_env_apply):
#   VIDEO_DEDUP_RATIO_MAX  1.2   (strict >)
# docs/VIDEO-CONTEXT.md, "Nightly audit".
set -uo pipefail
H="${HARNESS:-/root/harness}"

# >>> lane gate. Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off video-dedup-audit.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit video-dedup-audit
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    video-dedup-audit
# <<< lane gate
# The switch, read here too through lane_switch (a settings row first, then the
# file), so the lane stops even where lane-gate.sh is not on the box.
# shellcheck source=bin/lib/lane-switch.sh
. "$H/bin/lib/lane-switch.sh" 2>/dev/null || true
command -v lane_switch >/dev/null 2>&1 || lane_switch() { [ -f "$H/flags/$1" ]; }   # no lib: the file
lane_switch lane-off-video-dedup-audit && exit 0

mkdir -p "$H/logs" 2>/dev/null
LOG="$H/logs/video-dedup-audit.log"
# shellcheck source=bin/lib/std/log.sh
. "$H/bin/lib/std/log.sh" 2>/dev/null || exit 0

MAX="${VIDEO_DEDUP_RATIO_MAX:-1.2}"   # settings row lane.video-dedup-audit.video_dedup_ratio_max
[[ $MAX =~ ^[0-9]+(\.[0-9]+)?$ ]] || { say "VIDEO_DEDUP_RATIO_MAX=$MAX is not a number, using 1.2"; MAX=1.2; }

# shellcheck disable=SC1091
. "$H/bin/jobs-client.sh" 2>/dev/null || true
command -v _jobs_req >/dev/null 2>&1 || { say "status=unreadable why=no-jobs-client"; exit 0; }
RESP=$(_jobs_req GET /api/metrics/video-dedup 2>/dev/null) || { say "status=unreadable why=read-failed"; exit 0; }
ROW=$(jq -er 'select((.day | type) == "string" and (.requests | type) == "number" and (.distinct | type) == "number"
    and (.ratio == null or (.ratio | type) == "number"))
  | [.day, .requests, .distinct, (.ratio // "none"), .repeated // 0, (.worst.unit // "none"), (.worst.requests // 0)] | @tsv' <<<"$RESP" 2>/dev/null) \
  || { say "status=unreadable why=bad-body"; exit 0; }
IFS=$'\t' read -r DAY REQ DIST RATIO REP UNIT N <<<"$ROW"

OVER=0
if [ "$RATIO" != none ]; then
  # Compared before it is rounded: 1.2004 is above 1.2.
  awk -v r="$RATIO" -v m="$MAX" 'BEGIN { exit !(r + 0 > m + 0) }' && OVER=1
  RATIO=$(awk -v r="$RATIO" 'BEGIN { printf "%.4g", r }')
fi
if [ "$OVER" = 1 ]; then
  HARNESS="$H" "$H/bin/lane-alert.sh" --severity warn --id video-dedup-ratio video-dedup-audit \
    "$DAY: $REQ Deepgram requests for $DIST distinct (media key, step), ratio $RATIO, limit $MAX; worst $UNIT x$N" >/dev/null 2>&1 || say "lane-alert failed for $DAY"
else
  HARNESS="$H" "$H/bin/lane-alert.sh" --resolve --id video-dedup-ratio video-dedup-audit \
    "$DAY: ratio $RATIO, limit $MAX" >/dev/null 2>&1 || true
fi
say "status=ok day=$DAY requests=$REQ distinct=$DIST ratio=$RATIO repeated=$REP over=$OVER limit=$MAX"
exit 0
