#!/bin/bash
# bin/lane-starts-report.sh — the daily lane-starts report (BH-10421).
#
# Reads GET /api/lane-starts/report?day=<yesterday UTC> ONCE (every project)
# and writes, to logs/lane-starts-report.log, one line per (project, lane) and
# one TOTAL line per project:
#   <day> <project> <lane> starts=N event=E timer=T event_share=P% missed=M|n/a
# event_share is the share of starts a wake launched (bin/lib/lane-starts.sh).
# missed counts timer starts whose lane-wake gate found a webhook row an event
# start should have run; n/a means no start of that lane had a known answer
# (the lane has no catalog/lane-wakes.d file). A fleet lane's project is `-`.
#
# A worker that does not answer gives one `report unreachable` line and rc 0.
# No ALERTS line, no LLM call, no state/ or flags/ write. A truncated answer
# (more rows than the worker's settings row lane_starts.report_rows_max) gives
# one `truncated at <n> rows` line.
#
# Hub only, cron 40 5 * * * (cron/lanes/788-lane-starts-report.cron).
# Run by hand: bin/lane-starts-report.sh
set -uo pipefail
H="${HARNESS:-/root/harness}"

# >>> lane gate (BH-1165): flags/lane-off-lane-starts-report (or its row) stops
# it; both calls fail open. Registry: catalog/lanes.d/lane-starts-report.json.
# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit lane-starts-report
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    lane-starts-report

LOG="$H/logs/lane-starts-report.log"
mkdir -p "$H/logs" 2>/dev/null
# say <msg...> appends `<STAMP> <msg>` to $LOG (the standard one, BH-10695).
# shellcheck disable=SC1091
. "$H/bin/lib/std/log.sh"

# LANE_STARTS_REPORT_NOW (epoch) pins the clock for a test, read only with
# HARNESS_TEST_SANDBOX=1; else now.
now=""
[ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && now="${LANE_STARTS_REPORT_NOW:-}"
case "$now" in ''|*[!0-9]*) now=$(date -u +%s) ;; esac
day=$(date -u -d "@$((now - 86400))" +%Y-%m-%d 2>/dev/null || date -u -r "$((now - 86400))" +%Y-%m-%d)

command -v jq >/dev/null 2>&1 || { say "$day report unreachable (no jq)"; exit 0; }
command -v _jobs_req >/dev/null 2>&1 || . "$H/bin/jobs-client.sh" >/dev/null 2>&1 || true
command -v _jobs_req >/dev/null 2>&1 || { say "$day report unreachable (no jobs client)"; exit 0; }

resp=$(JOBS_ALERT=0 _jobs_req GET "/api/lane-starts/report?day=$day" 2>/dev/null) \
  || { say "$day report unreachable${JOBS_HTTP:+ (http $JOBS_HTTP)}"; exit 0; }
jq -e '(.lanes | type) == "array"' <<<"$resp" >/dev/null 2>&1 \
  || { say "$day report unreachable (bad answer)"; exit 0; }

# One line per (project, lane), then a TOTAL per project. P% is rounded.
lines=$(jq -r --arg d "$day" '
  def pct($e; $s): if $s > 0 then "\(($e * 100 / $s) | round)%" else "n/a" end;
  def miss($rows): ([$rows[] | .missed | select(. != null)]) as $k
    | if ($k | length) == 0 then "n/a" else ($k | add) end;
  (.lanes | sort_by(.project, .lane) | group_by(.project)[]) as $g
  | ($g[] | "\($d) \(.project) \(.lane) starts=\(.starts) event=\(.event) timer=\(.timer) event_share=\(pct(.event; .starts)) missed=\(.missed // "n/a")"),
    ("\($d) \($g[0].project) TOTAL starts=\([$g[].starts] | add) event=\([$g[].event] | add) timer=\([$g[].timer] | add) event_share=\(pct([$g[].event] | add; [$g[].starts] | add)) missed=\(miss($g))")
' <<<"$resp" 2>/dev/null) || { say "$day report unreachable (bad answer)"; exit 0; }

[ -n "$lines" ] || say "$day no lane starts recorded"
[ -z "$lines" ] || while IFS= read -r l; do say "$l"; done <<<"$lines"
if [ "$(jq -r '.truncated' <<<"$resp" 2>/dev/null)" = true ]; then
  say "$day truncated at $(jq -r '.lanes | length' <<<"$resp") rows (lane_starts.report_rows_max)"
fi
exit 0
