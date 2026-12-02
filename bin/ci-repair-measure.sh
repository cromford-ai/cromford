#!/bin/bash
# bin/ci-repair-measure.sh — BH-11124 (slice C1 of BH-9045): measures the cost
# per CI repair round and the repair success rate per project, and runs the
# stop rule of the CI log handle (ci_log_handles.<project>.enabled).
#
# Daily at 06:50Z on the hub (cron/lanes/788-ci-repair-measure.cron).
#
# THE READS. Two jobs calls (src/routes/ci-repair.js):
#   GET /api/metrics/ci-repair?since=<now-W d>&until=<now>        CUR
#   GET /api/metrics/ci-repair?since=<now-2W d>&until=<now-W d>   PREV
# A failed read, a body that is not JSON or a body with no .projects array
# writes one status=unreadable line and takes no action.
#
# THE MEASUREMENT. One log line per project in CUR or PREV:
#   project=<p> cur_decided=<n> cur_green=<n> cur_rate=<x|na> prev_decided=<n>
#   prev_rate=<x|na> pending=<n> off_usd_per_round=<x|na> on_usd_per_round=<x|na> knob=<on|off>
# off_usd_per_round = off.usd / off.calls. on_usd_per_round = (handle.usd +
# raw.usd + reader.usd) / (handle.calls + raw.calls): the cheap reader's cost
# goes to the rounds that bought it.
#
# THE WEEKLY REPORT. When the UTC weekday of now (date +%u) is
# CI_REPAIR_MEASURE_REPORT_WEEKDAY, one warn line per knob-on project in CUR:
#   bin/alert-line.sh --severity warn --id ci-repair-report-<p>-<YYYYMMDD> --project <p> <text>
#
# THE STOP RULE (cim_stop). For a project in CUR with the knob on, when
# cur.decided and prev.decided are both >= CI_REPAIR_STOP_MIN_ROUNDS and
# prev_rate - cur_rate > CI_REPAIR_STOP_DROP_PTS (strict), and neither read
# was truncated:
#   1. setting_set ci_log_handles.<p>.enabled 0 (the project row only, never
#      the global row; a project row decides for its project, see cilh_on);
#   2. setting_get reads it back;
#   3. readback 0: one warn line, id ci-repair-stop-<p>-<YYYYMMDD>, that says
#      the rule set the row to 0. Else one warn line, id
#      ci-repair-stopfail-<p>-<YYYYMMDD>, that says it could not, and the
#      next run tries again.
#
# ONCE PER ID: state/ci-repair-measure/<id> is written only AFTER
# alert-line.sh returns 0. A stop line that failed to send is kept as
# state/ci-repair-measure/pending.<id> and sent by the next run (the row is 0
# by then, so the rule does not fire again). Stamps and pending files older
# than W + 1 days (15 at the default W) are deleted by the same run. Every path exits 0.
#
# Knobs (catalog/lanes.d/ci-repair-measure.json; settings rows via lane_env_apply):
#   CI_REPAIR_MEASURE_WINDOW_DAYS     14  W, 1..15
#   CI_REPAIR_STOP_DROP_PTS           5   points, 0..100, strict >
#   CI_REPAIR_STOP_MIN_ROUNDS         10  decided rounds in each window, 1..1000
#   CI_REPAIR_MEASURE_REPORT_WEEKDAY  1   1..7 (date +%u), 0 = no report
#   CI_REPAIR_MEASURE_NOW             (test seam) ISO now, only with HARNESS_TEST_SANDBOX=1
# Note: docs/notes/2026-11-30-BH-11124-ci-repair-measure.md.
set -uo pipefail
H="${HARNESS:-/root/harness}"

# cim_knob <name> — the value of settings row ci_log_handles.<name>, all
#   whitespace removed. rc 1 = no setting_get, no row, unreadable, empty.
#   The same rule as cilh_knob (bin/blocked-resolver.d/bh-9045-ci-log-handle.sh),
#   which this lane does not source (tests S7 pins the parity).
cim_knob() {
  local v
  command -v setting_get >/dev/null 2>&1 || return 1
  v=$(setting_get "ci_log_handles.$1" </dev/null 2>/dev/null 7>&- 8>&-) || return 1
  v=$(printf '%s' "$v" | tr -d '[:space:]')
  [ -n "$v" ] || return 1
  printf '%s' "$v"
}

# cim_on <project> — rc 0 when the CI log handle is on for this project:
#   the project row when it reads, else the global row, else 0 (cilh_on).
cim_on() {
  local v
  v=$(cim_knob "$1.enabled") || v=$(cim_knob enabled) || v=0   # fallback of ci_log_handles.enabled: 0
  [ "$v" = 1 ]
}

# A test sources this file for cim_on only.
[ "${BASH_SOURCE[0]}" = "$0" ] || return 0

# >>> lane gate. Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off ci-repair-measure.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit ci-repair-measure
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    ci-repair-measure
# <<< lane gate
# The switch, read here too through lane_switch (a settings row first, then the
# file), so the lane stops even where lane-gate.sh is not on the box.
# shellcheck source=bin/lib/lane-switch.sh
. "$H/bin/lib/lane-switch.sh" 2>/dev/null || true
command -v lane_switch >/dev/null 2>&1 || lane_switch() { [ -f "$H/flags/$1" ]; }   # no lib: the file
lane_switch lane-off-ci-repair-measure && exit 0

LOG="$H/logs/ci-repair-measure.log"
SD="$H/state/ci-repair-measure"
mkdir -p "$H/logs" 2>/dev/null
_cim_say() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >> "$LOG" 2>/dev/null || true; }

# _cim_int <name> <value> <fallback> <min> <max> — an integer knob; a bad value
#   prints the fallback and logs one line.
_cim_int() {
  local v="$2"
  case "$v" in ''|*[!0-9]*) ;; *)
    v=$((10#$v))
    if [ "$v" -ge "$4" ] && [ "$v" -le "$5" ]; then printf '%s' "$v"; return 0; fi ;;
  esac
  _cim_say "$1=$2 is not an integer in $4..$5, using $3"
  printf '%s' "$3"
}
# Fallbacks name their rows: lane.ci-repair-measure.ci_repair_measure_window_days,
# .ci_repair_stop_drop_pts, .ci_repair_stop_min_rounds and
# .ci_repair_measure_report_weekday (catalog/lanes.d/ci-repair-measure.json).
W=$(_cim_int CI_REPAIR_MEASURE_WINDOW_DAYS "${CI_REPAIR_MEASURE_WINDOW_DAYS:-14}" 14 1 15)
DROP="${CI_REPAIR_STOP_DROP_PTS:-5}"
if ! awk -v d="$DROP" 'BEGIN{exit !(d ~ /^[0-9]+(\.[0-9]+)?$/ && d+0 <= 100)}'; then
  _cim_say "CI_REPAIR_STOP_DROP_PTS=$DROP is not a number in 0..100, using 5"; DROP=5
fi
MIN=$(_cim_int CI_REPAIR_STOP_MIN_ROUNDS "${CI_REPAIR_STOP_MIN_ROUNDS:-10}" 10 1 1000)
WD=$(_cim_int CI_REPAIR_MEASURE_REPORT_WEEKDAY "${CI_REPAIR_MEASURE_REPORT_WEEKDAY:-1}" 1 0 7)

if [ -n "${CI_REPAIR_MEASURE_NOW:-}" ] && [ "${HARNESS_TEST_SANDBOX:-}" = 1 ]; then
  NOW_S=$(date -u -d "$CI_REPAIR_MEASURE_NOW" +%s 2>/dev/null) || { _cim_say "CI_REPAIR_MEASURE_NOW is not a time"; exit 0; }
else
  NOW_S=$(date -u +%s)
fi
iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }
CUR_S=$(( NOW_S - W * 86400 )); PREV_S=$(( NOW_S - 2 * W * 86400 ))
CUR="$(iso "$CUR_S")..$(iso "$NOW_S")"; PREV="$(iso "$PREV_S")..$(iso "$CUR_S")"
DAY=$(date -u -d "@$NOW_S" +%Y%m%d); DOW=$(date -u -d "@$NOW_S" +%u)
_cim_say "start window_days=$W drop_pts=$DROP min_rounds=$MIN report_weekday=$WD"

# _cim_send <id> <project> <text> — one warn line; the stamp only after rc 0.
_cim_send() {
  [ -e "$SD/$1" ] && return 0
  if HARNESS="$H" "$H/bin/alert-line.sh" --severity warn --id "$1" --project "$2" "$3" </dev/null >/dev/null 2>&1; then
    mkdir -p "$SD" 2>/dev/null && : > "$SD/$1"
    rm -f "$SD/pending.$1" 2>/dev/null
    return 0
  fi
  _cim_say "alert-line failed for $1; the next run tries again"
  return 1
}

# Prune stamps and pending files older than W + 1 days (the day is in the
# name). A stamp guards only its own day, so the window knob bounds the dir.
if [ -d "$SD" ]; then
  CUT=$(date -u -d "@$(( NOW_S - (W + 1) * 86400 ))" +%Y%m%d)
  for f in "$SD"/ci-repair-* "$SD"/pending.ci-repair-*; do
    [ -f "$f" ] || continue
    d="${f##*-}"
    case "$d" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) [ "$d" -lt "$CUT" ] && rm -f "$f" ;; esac
  done
fi

FAILED=0
# A stop line that failed to send: its row is 0 already, so only this file
# carries it. Line 1 is the project, the rest the text.
for f in "$SD"/pending.ci-repair-stop-*; do
  [ -f "$f" ] || continue
  id="${f##*/pending.}"
  _cim_send "$id" "$(head -n 1 "$f")" "$(tail -n +2 "$f")" || FAILED=$((FAILED+1))
done

# shellcheck disable=SC1091
. "$H/bin/jobs-client.sh" 2>/dev/null || true
if ! command -v _jobs_req >/dev/null 2>&1; then
  _cim_say "status=unreadable why=no-jobs-client cur=$CUR prev=$PREV"; exit 0
fi
_cim_read() { # _cim_read <since_s> <until_s> — the body, rc 1 on a failed read
  _jobs_req GET "/api/metrics/ci-repair?since=$(iso "$1")&until=$(iso "$2")" 2>/dev/null
}
RC_BODY=$(_cim_read "$CUR_S" "$NOW_S") || { _cim_say "status=unreadable why=read-failed http=${JOBS_HTTP:-none} cur=$CUR prev=$PREV"; exit 0; }
RP_BODY=$(_cim_read "$PREV_S" "$CUR_S") || { _cim_say "status=unreadable why=read-failed http=${JOBS_HTTP:-none} cur=$CUR prev=$PREV"; exit 0; }
for b in "$RC_BODY" "$RP_BODY"; do
  if ! printf '%s' "$b" | jq -e 'type == "object"' >/dev/null 2>&1; then
    _cim_say "status=unreadable why=bad-body cur=$CUR prev=$PREV"; exit 0
  fi
  if ! printf '%s' "$b" | jq -e '(.projects | type) == "array"' >/dev/null 2>&1; then
    _cim_say "status=unreadable why=no-projects cur=$CUR prev=$PREV"; exit 0
  fi
done
# Any truncated read: the counts are not whole, so the stop rule does not act.
TRUNC=$(jq -rn --argjson c "$RC_BODY" --argjson p "$RP_BODY" \
  'if [$c, $p] | any(.truncated_attempts == true or .truncated_cost == true) then 1 else 0 end')

# One TSV row per project in CUR or PREV, sorted:
# p, in_cur, cur_rounds, cur_decided, cur_green, cur_rate, pending, prev_decided, prev_rate,
# off_calls, off_usd, on_calls, on_usd
ROWS=$(jq -rn --argjson c "$RC_BODY" --argjson p "$RP_BODY" '
  def r: if . == null then "na" else tostring end;
  ($c.projects | map({key: .project, value: .}) | from_entries) as $cm
  | ($p.projects | map({key: .project, value: .}) | from_entries) as $pm
  | (($cm | keys) + ($pm | keys) | unique)[] as $k
  | ($cm[$k] // null) as $x | ($pm[$k] // null) as $y
  | [$k, (if $x == null then 0 else 1 end),
     ($x.rounds // 0), ($x.decided // 0), ($x.green // 0), ($x.success_rate | r), ($x.pending // 0),
     ($y.decided // 0), ($y.success_rate | r),
     ($x.cost.off.calls // 0), ($x.cost.off.usd // 0),
     (($x.cost.handle.calls // 0) + ($x.cost.raw.calls // 0)),
     (($x.cost.handle.usd // 0) + ($x.cost.raw.usd // 0) + ($x.cost.reader.usd // 0))]
  | map(tostring) | @tsv' 2>/dev/null)

per() { awk -v u="$1" -v n="$2" 'BEGIN{ if (n+0 > 0) printf "%.4f", u/n; else printf "na" }'; }
usd2() { case "$1" in na) printf 'n/a' ;; *) awk -v u="$1" 'BEGIN{printf "$%.2f", u}' ;; esac; }
pct() { case "$1" in na) printf 'n/a' ;; *) printf '%s%%' "$1" ;; esac; }

# cim_stop <p> <prev_rate> <prev_decided> <cur_rate> <cur_decided> — the stop
#   rule's write, readback and line. Called only when the rule fired.
cim_stop() {
  local p="$1" pr="$2" pd="$3" cr="$4" cd="$5" ps rc rb why id text
  ps=$(printf '%s' "$p" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-40)
  setting_set "ci_log_handles.$p.enabled" 0 "BH-11124 stop rule: success $pr% -> $cr% over ${W}d" </dev/null >/dev/null 2>&1 7>&- 8>&-; rc=$?
  rb=$(cim_knob "$p.enabled") || rb="unreadable"
  if [ "$rc" -eq 0 ] && [ "$rb" = 0 ]; then
    id="ci-repair-stop-$ps-$DAY"
    text="[ci-repair] $p: CI repair success fell from $pr% ($pd rounds) to $cr% ($cd rounds) over ${W}d, more than $DROP points. The stop rule set ci_log_handles.$p.enabled to 0."
    _cim_say "stop project=$p prev_rate=$pr cur_rate=$cr set=ok"
    STOPS=$((STOPS+1))
    if ! _cim_send "$id" "$p" "$text"; then
      mkdir -p "$SD" 2>/dev/null && printf '%s\n%s\n' "$p" "$text" > "$SD/pending.$id"
      FAILED=$((FAILED+1))
    fi
    return 0
  fi
  if [ "$rc" -ne 0 ]; then why="setting_set rc $rc"; else why="the row reads $rb"; fi
  id="ci-repair-stopfail-$ps-$DAY"
  text="[ci-repair] $p: CI repair success fell from $pr% ($pd rounds) to $cr% ($cd rounds) over ${W}d, more than $DROP points. The stop rule could not set ci_log_handles.$p.enabled to 0 ($why). Set it to 0 by hand."
  _cim_say "stop project=$p prev_rate=$pr cur_rate=$cr set=failed why=$why"
  FAILED=$((FAILED+1))
  _cim_send "$id" "$p" "$text" || true
  return 0
}

N=0 REPORTS=0 STOPS=0
while IFS=$'\t' read -r P INCUR CROUNDS CD CG CR PEND PD PR OFFC OFFU ONC ONU; do
  [ -n "$P" ] || continue
  N=$((N+1))
  KNOB=off; cim_on "$P" && KNOB=on
  OFFPR=$(per "$OFFU" "$OFFC"); ONPR=$(per "$ONU" "$ONC")
  _cim_say "project=$P cur_decided=$CD cur_green=$CG cur_rate=$CR prev_decided=$PD prev_rate=$PR pending=$PEND off_usd_per_round=$OFFPR on_usd_per_round=$ONPR knob=$KNOB"
  [ "$INCUR" = 1 ] && [ "$KNOB" = on ] || continue
  PS=$(printf '%s' "$P" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-40)
  if [ "$WD" != 0 ] && [ "$DOW" = "$WD" ]; then
    TEXT="[ci-repair] $P: last ${W}d $CD CI repair rounds, $(pct "$CR") ended green (prev ${W}d: $(pct "$PR")). Cost per round: $(usd2 "$ONPR") with the log handle, $(usd2 "$OFFPR") without ($ONC / $OFFC rounds)."
    if [ -e "$SD/ci-repair-report-$PS-$DAY" ]; then :
    elif _cim_send "ci-repair-report-$PS-$DAY" "$P" "$TEXT"; then REPORTS=$((REPORTS+1))
    else FAILED=$((FAILED+1))
    fi
  fi
  [ "$TRUNC" = 0 ] || continue
  [ "$CR" != na ] && [ "$PR" != na ] || continue
  [ "$CD" -ge "$MIN" ] && [ "$PD" -ge "$MIN" ] || continue
  awk -v a="$PR" -v b="$CR" -v d="$DROP" 'BEGIN{exit !((a - b) > d + 0)}' || continue
  cim_stop "$P" "$PR" "$PD" "$CR" "$CD"
done <<<"$ROWS"

_cim_say "status=ok cur=$CUR prev=$PREV projects=$N reports=$REPORTS stops=$STOPS failed=$FAILED truncated=$TRUNC"
exit 0
