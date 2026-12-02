#!/bin/bash
# tests/ci-repair-measure.bh-11124-test.sh — BH-11124 T2/T3: bin/ci-repair-measure.sh
# measures the cost per CI repair round and the repair success rate per
# project, sends a weekly report, and runs the stop rule.
#
#   M1   2 projects: one log line each, with the rates and the per-round costs
#        (the reader's cost goes to the rounds with the log handle).
#   M2   a failed read, a bad body and a body with no .projects: no write, no
#        alert, one status=unreadable line, rc 0.
#   M3   the windows: CUR = [now-14d, now), PREV = [now-28d, now-14d). A bad
#        CI_REPAIR_MEASURE_WINDOW_DAYS falls back to 14.
#   M4   on the report weekday: one report per knob-on project, none for
#        knob-off. Another weekday: none. Weekday knob 0: none.
#   M5   a second run the same day sends no second report; a 16-day-old
#        stamp is deleted, a 1-day-old one is kept (window W + 1 days; W=7
#        moves it).
#   M6   every knob unset: 14 / 5 / 10 / 1.
#   M7   0 vendor calls (claude, codex, gh, curl sentinels stay empty).
#   M8   flags/lane-off-ci-repair-measure: no read, no line.
#   S1   knob on, 80% (10) -> 70% (10): one setting_set of
#        ci_log_handles.P.enabled 0, readback 0, one ci-repair-stop line; after
#        it cilh_on P (the C0 fragment) is false. Also on through the global row.
#   S2   a drop of exactly 5.0: no write.
#   S3   the write fails, or the readback is 1: one stopfail line, no "set to 0".
#   S4   cur.decided 9 or prev.decided 9: no write.
#   S5   knob off, or project row 0 under global 1: no write.
#   S6   the rate rose, cur_rate null, or the project only in PREV: no write.
#   S7   cim_on == cilh_on on the parity table.
#   S8   truncated_attempts in CUR or PREV: no write, truncated=1 in the log.
#   S9   the run after a fired stop (the row is now 0): no write, no alert.
#   S11  two projects fire in one run, with a setting_set that reads stdin
#        (the real one calls curl): both rows are written.
#   S10  the stop alert fails to send: the knob stays 0, and the next run
#        sends the stop line once.
#
# 0 network calls: the jobs worker is a stubbed _jobs_req, the settings a file
# store, alert-line a stub.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LANE="$DIR/bin/ci-repair-measure.sh"
FRAG="$DIR/bin/blocked-resolver.d/bh-9045-ci-log-handle.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got [$2] want [$3]"; }

# The stub client: _jobs_req answers $FIX_DIR/cur.json for the CUR window
# (since=$CUR_SINCE) and $FIX_DIR/prev.json otherwise. setting_get/setting_set
# read and write one file per key under $SETTINGS (the knob store).
STUBS=$(mktemp -d "$T/stubs.XXXXXX")
cat > "$STUBS/jobs-client.sh" <<'EOF'
_jobs_req() {
  echo "$1 $2" >> "$JOBS_READS"
  [ "${READ_FAIL:-0}" = 1 ] && { JOBS_HTTP=503; return 1; }
  case "$2" in *"since=$CUR_SINCE&"*) cat "$FIX_DIR/cur.json" ;; *) cat "$FIX_DIR/prev.json" ;; esac
}
setting_get() {
  [ "${SETTING_GET_FAIL:-0}" = 1 ] && return 1
  [ -f "$SETTINGS/$1" ] || return 2
  cat "$SETTINGS/$1"
}
setting_set() {
  echo "$1 $2 :: ${3:-}" >> "$SETS_LOG"
  [ "${SETTING_SET_EATS_STDIN:-0}" = 1 ] && cat >/dev/null
  [ "${SETTING_SET_FAIL:-0}" = 1 ] && return 1
  [ "${SETTING_SET_IGNORE:-0}" = 1 ] && return 0
  printf '%s' "$2" > "$SETTINGS/$1"
}
EOF
cat > "$STUBS/alert-line.sh" <<'EOF'
#!/bin/bash
[ "${ALERT_FAIL:-0}" = 1 ] && exit 1
printf '%s\n' "$*" >> "$ALERT_SINK"
EOF
chmod +x "$STUBS/alert-line.sh"
mkdir -p "$STUBS/vendor"
for v in claude codex gh curl; do
  printf '#!/bin/bash\necho "%s $*" >> "$VENDOR_SINK"\nexit 0\n' "$v" > "$STUBS/vendor/$v"
  chmod +x "$STUBS/vendor/$v"
done

# case_dir — a fresh harness tree for one case: $C.
case_dir() {
  C=$(mktemp -d "$T/case.XXXXXX")
  mkdir -p "$C/bin" "$C/flags" "$C/logs" "$C/state" "$C/settings" "$C/fix"
  cp "$STUBS/jobs-client.sh" "$STUBS/alert-line.sh" "$C/bin/"
  : > "$C/reads"; : > "$C/alerts"; : > "$C/sets"; : > "$C/vendor"
}
# pj <project> <decided> <green> <rate|null> [pending] [off_calls off_usd handle_calls handle_usd raw_calls raw_usd reader_calls reader_usd]
#   One project object in the route's answer shape (src/routes/ci-repair.js).
pj() {
  jq -cn --arg p "$1" --argjson d "$2" --argjson g "$3" --argjson r "$4" --argjson pe "${5:-0}" \
    --argjson oc "${6:-0}" --argjson ou "${7:-0}" --argjson hc "${8:-0}" --argjson hu "${9:-0}" \
    --argjson rc "${10:-0}" --argjson ru "${11:-0}" --argjson dc "${12:-0}" --argjson du "${13:-0}" \
    '{project:$p, rounds:($d+$pe), green:$g, red:0, failed:($d-$g), pending:$pe, decided:$d, success_rate:$r,
      cost:{off:{calls:$oc,usd:$ou}, handle:{calls:$hc,usd:$hu}, raw:{calls:$rc,usd:$ru}, reader:{calls:$dc,usd:$du}}}'
}
# answer <file> [truncated_attempts] <project-json>... — the route's whole answer.
answer() {
  local f="$1" tr="$2"; shift 2
  printf '%s\n' "$@" | jq -s --argjson tr "$tr" '{since:"s",until:"u",settle_hours:24,projects:.,truncated_attempts:$tr,truncated_cost:false}' > "$f"
}
# knob <key> <value> — one row in the case's settings store.
knob() { printf '%s' "$2" > "$C/settings/$1"; }

NOW=2099-12-08T06:50:00Z           # a Tuesday (date +%u = 2)
MON=2099-12-07T06:50:00Z           # a Monday
CUR_TUE=2099-11-24T06:50:00Z       # NOW - 14 d
run() { # run <now> [ENV=...] — prints the lane's rc
  local now="$1" cs; shift
  cs=$(date -u -d "@$(( $(date -u -d "$now" +%s) - 14 * 86400 ))" '+%Y-%m-%dT%H:%M:%SZ')
  ( export HARNESS_TEST_SANDBOX=1 HARNESS="$C" JOBS_READS="$C/reads" FIX_DIR="$C/fix" CUR_SINCE="$cs" \
      SETTINGS="$C/settings" SETS_LOG="$C/sets" ALERT_SINK="$C/alerts" VENDOR_SINK="$C/vendor" \
      PATH="$STUBS/vendor:$PATH" CI_REPAIR_MEASURE_NOW="$now"
    env -u CI_REPAIR_MEASURE_WINDOW_DAYS -u CI_REPAIR_STOP_DROP_PTS -u CI_REPAIR_STOP_MIN_ROUNDS \
      -u CI_REPAIR_MEASURE_REPORT_WEEKDAY "$@" bash "$LANE" >/dev/null 2>&1 )
  echo $?
}
lines() { local n; n=$(grep -c . "$1" 2>/dev/null); echo "${n:-0}"; }
LOGF() { echo "$C/logs/ci-repair-measure.log"; }

# ── M1 / M7 two projects, the log line ─────────────────────────────────────
case_dir
knob ci_log_handles.alpha.enabled 1
answer "$C/fix/cur.json" false \
  "$(pj alpha 20 15 75 2 4 4.0 5 3.0 1 1.0 6 0.06)" \
  "$(pj beta 10 9 90 0 3 3.3)"
answer "$C/fix/prev.json" false "$(pj alpha 20 16 80)" "$(pj gamma 12 6 50)"
eq "M1 rc" "$(run "$NOW")" 0
L=$(LOGF)
grep -qx '.* project=alpha cur_decided=20 cur_green=15 cur_rate=75 prev_decided=20 prev_rate=80 pending=2 off_usd_per_round=1.0000 on_usd_per_round=0.6767 knob=on' "$L" && ok || bad "M1 alpha line: $(cat "$L")"
grep -qx '.* project=beta cur_decided=10 cur_green=9 cur_rate=90 prev_decided=0 prev_rate=na pending=0 off_usd_per_round=1.1000 on_usd_per_round=na knob=off' "$L" && ok || bad "M1 beta line: $(cat "$L")"
grep -qx '.* project=gamma cur_decided=0 cur_green=0 cur_rate=na prev_decided=12 prev_rate=50 pending=0 off_usd_per_round=na on_usd_per_round=na knob=off' "$L" && ok || bad "M1 gamma (prev only) line: $(cat "$L")"
grep -q 'status=ok cur=2099-11-24T06:50:00Z..2099-12-08T06:50:00Z prev=2099-11-10T06:50:00Z..2099-11-24T06:50:00Z projects=3 reports=0 stops=0 failed=0 truncated=0$' "$L" && ok || bad "M1 status: $(tail -1 "$L")"
eq "M1 no write (drop 5.0 is not more than 5)" "$(lines "$C/sets")" 0
eq "M7 vendor calls" "$(lines "$C/vendor")" 0

# ── M2 unreadable ──────────────────────────────────────────────────────────
for kind in read-failed bad-body no-projects; do
  case_dir
  knob ci_log_handles.alpha.enabled 1
  answer "$C/fix/prev.json" false "$(pj alpha 20 20 100)"
  answer "$C/fix/cur.json" false "$(pj alpha 20 0 0)"
  extra=()
  case $kind in
    read-failed) extra=(READ_FAIL=1) ;;
    bad-body) printf 'not json' > "$C/fix/cur.json" ;;
    no-projects) printf '{"since":"s","until":"u"}' > "$C/fix/prev.json" ;;
  esac
  eq "M2 $kind rc" "$(run "$MON" "${extra[@]}")" 0
  eq "M2 $kind writes" "$(lines "$C/sets")" 0
  eq "M2 $kind alerts" "$(lines "$C/alerts")" 0
  eq "M2 $kind unreadable line" "$(grep -c "status=unreadable why=$kind" "$(LOGF)")" 1
  eq "M2 $kind status lines" "$(grep -c " status=" "$(LOGF)")" 1
done

# ── M3 / M6 the windows and the defaults ───────────────────────────────────
case_dir
answer "$C/fix/cur.json" false; answer "$C/fix/prev.json" false
run "$NOW" >/dev/null
grep -qx 'GET /api/metrics/ci-repair?since=2099-11-24T06:50:00Z&until=2099-12-08T06:50:00Z' "$C/reads" && ok || bad "M3 cur read: $(cat "$C/reads")"
grep -qx 'GET /api/metrics/ci-repair?since=2099-11-10T06:50:00Z&until=2099-11-24T06:50:00Z' "$C/reads" && ok || bad "M3 prev read: $(cat "$C/reads")"
eq "M3 two reads" "$(lines "$C/reads")" 2
grep -q 'window_days=14 drop_pts=5 min_rounds=10 report_weekday=1' "$(LOGF)" && ok || bad "M6 defaults: $(cat "$(LOGF)")"
case_dir
answer "$C/fix/cur.json" false; answer "$C/fix/prev.json" false
run "$NOW" CI_REPAIR_MEASURE_WINDOW_DAYS=abc >/dev/null
grep -q 'since=2099-11-24T06:50:00Z&until=2099-12-08T06:50:00Z' "$C/reads" && ok || bad "M3 bad W falls back: $(cat "$C/reads")"
grep -q 'CI_REPAIR_MEASURE_WINDOW_DAYS=abc is not an integer in 1..15, using 14' "$(LOGF)" && ok || bad "M3 bad W log: $(cat "$(LOGF)")"
case_dir
answer "$C/fix/cur.json" false; answer "$C/fix/prev.json" false
run "$NOW" CI_REPAIR_MEASURE_WINDOW_DAYS=7 CUR_SINCE=2099-12-01T06:50:00Z >/dev/null
grep -qx 'GET /api/metrics/ci-repair?since=2099-12-01T06:50:00Z&until=2099-12-08T06:50:00Z' "$C/reads" && ok || bad "M3 W=7 cur: $(cat "$C/reads")"
grep -qx 'GET /api/metrics/ci-repair?since=2099-11-24T06:50:00Z&until=2099-12-01T06:50:00Z' "$C/reads" && ok || bad "M3 W=7 prev: $(cat "$C/reads")"

# ── M4 / M5 the weekly report ──────────────────────────────────────────────
m4_fixture() {
  knob ci_log_handles.alpha.enabled 1
  knob ci_log_handles.beta.enabled 0
  answer "$C/fix/cur.json" false "$(pj alpha 20 15 75 0 4 4.0 5 3.0 1 1.0 6 0.06)" "$(pj beta 10 9 90)"
  answer "$C/fix/prev.json" false "$(pj alpha 20 15 75)" "$(pj beta 10 9 90)"
}
case_dir; m4_fixture
run "$MON" >/dev/null
eq "M4 Monday reports" "$(lines "$C/alerts")" 1
grep -qF -- '--severity warn --id ci-repair-report-alpha-20991207 --project alpha [ci-repair] alpha: last 14d 20 CI repair rounds, 75% ended green (prev 14d: 75%). Cost per round: $0.68 with the log handle, $1.00 without (6 / 4 rounds).' "$C/alerts" && ok || bad "M4 report text: $(cat "$C/alerts")"
grep -q 'beta' "$C/alerts" && bad "M4 knob-off project reported" || ok
grep -q 'reports=1 ' "$(LOGF)" && ok || bad "M4 reports count: $(tail -1 "$(LOGF)")"
# M5 a second run the same day
run "$MON" >/dev/null
eq "M5 second run same day" "$(lines "$C/alerts")" 1
case_dir; m4_fixture
run "$NOW" >/dev/null
eq "M4 Tuesday reports" "$(lines "$C/alerts")" 0
case_dir; m4_fixture
run "$MON" CI_REPAIR_MEASURE_REPORT_WEEKDAY=0 >/dev/null
eq "M4 weekday 0 reports" "$(lines "$C/alerts")" 0
case_dir; m4_fixture
run "$NOW" CI_REPAIR_MEASURE_REPORT_WEEKDAY=2 CUR_SINCE="$CUR_TUE" >/dev/null
eq "M4 weekday 2 on a Tuesday" "$(lines "$C/alerts")" 1
# M5 prune
case_dir; m4_fixture
mkdir -p "$C/state/ci-repair-measure"
: > "$C/state/ci-repair-measure/ci-repair-report-alpha-20991122"   # 16 d before NOW
: > "$C/state/ci-repair-measure/ci-repair-report-alpha-20991207"   # 1 d before NOW
run "$NOW" >/dev/null
[ -e "$C/state/ci-repair-measure/ci-repair-report-alpha-20991122" ] && bad "M5 16-day-old stamp kept" || ok
[ -e "$C/state/ci-repair-measure/ci-repair-report-alpha-20991207" ] && ok || bad "M5 1-day-old stamp deleted"
# M5b the prune window is W + 1 days: with W=7 a 9-day-old stamp goes, a 7-day-old one stays.
case_dir; m4_fixture
mkdir -p "$C/state/ci-repair-measure"
: > "$C/state/ci-repair-measure/ci-repair-report-alpha-20991129"
: > "$C/state/ci-repair-measure/ci-repair-report-alpha-20991201"
run "$NOW" CI_REPAIR_MEASURE_WINDOW_DAYS=7 CUR_SINCE=2099-12-01T06:50:00Z >/dev/null
[ -e "$C/state/ci-repair-measure/ci-repair-report-alpha-20991129" ] && bad "M5b W=7: 9-day-old stamp kept" || ok
[ -e "$C/state/ci-repair-measure/ci-repair-report-alpha-20991201" ] && ok || bad "M5b W=7: 7-day-old stamp deleted"

# ── M8 the switch ──────────────────────────────────────────────────────────
case_dir; m4_fixture
touch "$C/flags/lane-off-ci-repair-measure"
eq "M8 rc" "$(run "$MON")" 0
eq "M8 reads" "$(lines "$C/reads")" 0
eq "M8 log" "$(lines "$(LOGF)")" 0

# ── S1 the stop rule fires ─────────────────────────────────────────────────
s_fixture() { # s_fixture <prev_decided> <prev_rate> <cur_decided> <cur_rate> [truncated_cur] [truncated_prev]
  answer "$C/fix/prev.json" "${6:-false}" "$(pj alpha "$1" 0 "$2")"
  answer "$C/fix/cur.json" "${5:-false}" "$(pj alpha "$3" 0 "$4")"
}
case_dir
knob ci_log_handles.alpha.enabled 1
s_fixture 10 80 10 70
eq "S1 rc" "$(run "$NOW")" 0
eq "S1 one write" "$(lines "$C/sets")" 1
grep -qx 'ci_log_handles.alpha.enabled 0 :: BH-11124 stop rule: success 80% -> 70% over 14d' "$C/sets" && ok || bad "S1 write: $(cat "$C/sets")"
eq "S1 row" "$(cat "$C/settings/ci_log_handles.alpha.enabled")" 0
eq "S1 one alert" "$(lines "$C/alerts")" 1
grep -qF -- '--severity warn --id ci-repair-stop-alpha-20991208 --project alpha [ci-repair] alpha: CI repair success fell from 80% (10 rounds) to 70% (10 rounds) over 14d, more than 5 points. The stop rule set ci_log_handles.alpha.enabled to 0.' "$C/alerts" && ok || bad "S1 alert: $(cat "$C/alerts")"
grep -q 'stops=1 failed=0' "$(LOGF)" && ok || bad "S1 status: $(tail -1 "$(LOGF)")"
[ -e "$C/state/ci-repair-measure/ci-repair-stop-alpha-20991208" ] && ok || bad "S1 stamp"
# After the write, the C0 reader (cilh_on) says off on the same store.
( SETTINGS="$C/settings"; . "$C/bin/jobs-client.sh"; . "$FRAG" || exit 9; cilh_on alpha ) && bad "S1 cilh_on still on" || ok
# S9 the next run: the row is 0, no write and no alert.
run 2099-12-09T06:50:00Z >/dev/null
eq "S9 writes" "$(lines "$C/sets")" 1
eq "S9 alerts" "$(lines "$C/alerts")" 1
# S1b on through the global row only: the project row is written, the global is not.
case_dir
knob ci_log_handles.enabled 1
s_fixture 10 80 10 74
run "$NOW" >/dev/null
grep -qx 'ci_log_handles.alpha.enabled 0 :: .*' "$C/sets" && ok || bad "S1b project row write: $(cat "$C/sets")"
grep -q '^ci_log_handles.enabled ' "$C/sets" && bad "S1b global row written" || ok
eq "S1b global unchanged" "$(cat "$C/settings/ci_log_handles.enabled")" 1
eq "S1b alerts" "$(lines "$C/alerts")" 1

# ── S2 / S4 / S5 / S6 / S8 the negatives ───────────────────────────────────
neg() { # neg <name> <knob-setup> <s_fixture args...>
  local name="$1" setup="$2"; shift 2
  case_dir; eval "$setup"; s_fixture "$@"
  run "$NOW" >/dev/null
  eq "$name writes" "$(lines "$C/sets")" 0
  eq "$name alerts" "$(lines "$C/alerts")" 0
}
neg "S2 drop exactly 5.0"     'knob ci_log_handles.alpha.enabled 1' 10 80 10 75
neg "S2 drop 5.0 decimals"    'knob ci_log_handles.alpha.enabled 1' 10 80.5 10 75.5
neg "S4 cur.decided 9"        'knob ci_log_handles.alpha.enabled 1' 10 80 9 70
neg "S4 prev.decided 9"       'knob ci_log_handles.alpha.enabled 1' 9 80 10 70
neg "S5 knob off (no rows)"   ':' 10 80 10 70
neg "S5 project 0 global 1"   'knob ci_log_handles.alpha.enabled 0; knob ci_log_handles.enabled 1' 10 80 10 70
neg "S6 rate rose"            'knob ci_log_handles.alpha.enabled 1' 10 70 10 80
neg "S6 cur_rate null"        'knob ci_log_handles.alpha.enabled 1' 10 80 10 null
neg "S8 truncated cur"        'knob ci_log_handles.alpha.enabled 1' 10 80 10 70 true false
grep -q 'truncated=1$' "$(LOGF)" && ok || bad "S8 log: $(tail -1 "$(LOGF)")"
neg "S8 truncated prev"       'knob ci_log_handles.alpha.enabled 1' 10 80 10 70 false true
# A project only in PREV is never stopped.
case_dir; knob ci_log_handles.alpha.enabled 1
answer "$C/fix/prev.json" false "$(pj alpha 10 8 80)"; answer "$C/fix/cur.json" false
run "$NOW" >/dev/null
eq "S6 prev-only writes" "$(lines "$C/sets")" 0
# The minimum and the drop are knobs.
case_dir; knob ci_log_handles.alpha.enabled 1; s_fixture 10 80 10 77
run "$NOW" CI_REPAIR_STOP_DROP_PTS=2 >/dev/null
eq "S2 knob DROP=2 fires on 3" "$(lines "$C/sets")" 1
case_dir; knob ci_log_handles.alpha.enabled 1; s_fixture 5 80 5 50
run "$NOW" CI_REPAIR_STOP_MIN_ROUNDS=5 >/dev/null
eq "S4 knob MIN=5 fires on 5" "$(lines "$C/sets")" 1

# ── S3 the write fails, or the readback is not 0 ───────────────────────────
for how in SETTING_SET_FAIL=1 SETTING_SET_IGNORE=1; do
  case_dir; knob ci_log_handles.alpha.enabled 1; s_fixture 10 80 10 70
  run "$NOW" "$how" >/dev/null
  eq "S3 $how row unchanged" "$(cat "$C/settings/ci_log_handles.alpha.enabled")" 1
  eq "S3 $how alerts" "$(lines "$C/alerts")" 1
  grep -qF -- '--id ci-repair-stopfail-alpha-20991208 --project alpha' "$C/alerts" && ok || bad "S3 $how id: $(cat "$C/alerts")"
  grep -qF 'could not set ci_log_handles.alpha.enabled to 0' "$C/alerts" && ok || bad "S3 $how text: $(cat "$C/alerts")"
  grep -qF 'Set it to 0 by hand.' "$C/alerts" && ok || bad "S3 $how hand step"
  grep -q 'The stop rule set' "$C/alerts" && bad "S3 $how claims the write" || ok
  grep -q 'stops=0 failed=1' "$(LOGF)" && ok || bad "S3 $how status: $(tail -1 "$(LOGF)")"
  # The same day: the write is tried again, the stopfail line is not repeated.
  run "$NOW" "$how" >/dev/null
  eq "S3 $how retried write" "$(lines "$C/sets")" 2
  eq "S3 $how one stopfail a day" "$(lines "$C/alerts")" 1
done

# ── S10 the stop alert fails to send: sent by the next run ─────────────────
case_dir; knob ci_log_handles.alpha.enabled 1; s_fixture 10 80 10 70
run "$NOW" ALERT_FAIL=1 >/dev/null
eq "S10 row is 0" "$(cat "$C/settings/ci_log_handles.alpha.enabled")" 0
eq "S10 no alert yet" "$(lines "$C/alerts")" 0
[ -e "$C/state/ci-repair-measure/ci-repair-stop-alpha-20991208" ] && bad "S10 stamp without a send" || ok
run "$NOW" >/dev/null
eq "S10 one write in all" "$(lines "$C/sets")" 1
eq "S10 the next run sends" "$(lines "$C/alerts")" 1
grep -qF -- '--id ci-repair-stop-alpha-20991208 --project alpha [ci-repair] alpha: CI repair success fell from 80% (10 rounds) to 70% (10 rounds)' "$C/alerts" && ok || bad "S10 text: $(cat "$C/alerts")"
run "$NOW" >/dev/null
eq "S10 sent once" "$(lines "$C/alerts")" 1

# ── S11 two projects fire; a setting_set that reads stdin eats no project ──
case_dir; knob ci_log_handles.enabled 1
answer "$C/fix/prev.json" false "$(pj alpha 10 8 80)" "$(pj beta 10 8 80)"
answer "$C/fix/cur.json" false "$(pj alpha 10 6 60)" "$(pj beta 10 6 60)"
run "$NOW" SETTING_SET_EATS_STDIN=1 >/dev/null
eq "S11 alpha row" "$(cat "$C/settings/ci_log_handles.alpha.enabled" 2>/dev/null)" 0
eq "S11 beta row" "$(cat "$C/settings/ci_log_handles.beta.enabled" 2>/dev/null)" 0
eq "S11 two stop lines" "$(grep -c 'ci-repair-stop-' "$C/alerts")" 2

# ── S7 cim_on == cilh_on ───────────────────────────────────────────────────
# Each row: <project row or -absent-> <global row or -absent-> <setting_get fails 0|1>
while read -r prow grow gfail; do
  case_dir
  [ "$prow" = -absent- ] || knob ci_log_handles.alpha.enabled "${prow//_/ }"
  [ "$grow" = -absent- ] || knob ci_log_handles.enabled "$grow"
  got=$( ( export SETTINGS="$C/settings" SETTING_GET_FAIL="$gfail" HARNESS="$C"
          . "$C/bin/jobs-client.sh"; . "$LANE" || exit 9
          cim_on alpha && echo on || echo off ) 2>/dev/null)
  want=$( ( export SETTINGS="$C/settings" SETTING_GET_FAIL="$gfail"
           . "$C/bin/jobs-client.sh"; . "$FRAG" || exit 9
           cilh_on alpha && echo on || echo off ) 2>/dev/null)
  eq "S7 project=[$prow] global=[$grow] fail=$gfail" "$got" "$want"
  case "$got" in on|off) ok ;; *) bad "S7 cim_on printed [$got]" ;; esac
done <<'EOF'
1 -absent- 0
0 1 0
_1_ -absent- 0
yes 1 0
2 1 0
-absent- 1 0
-absent- -absent- 0
1 1 1
EOF
# The table has both answers (a parity table of all "off" proves nothing).
case_dir; knob ci_log_handles.alpha.enabled ' 1 '
( export SETTINGS="$C/settings" HARNESS="$C"; . "$C/bin/jobs-client.sh"; . "$LANE" || exit 9; cim_on alpha ) && ok || bad "S7 ' 1 ' is on"
case_dir; knob ci_log_handles.alpha.enabled 0; knob ci_log_handles.enabled 1
( export SETTINGS="$C/settings" HARNESS="$C"; . "$C/bin/jobs-client.sh"; . "$LANE" || exit 9; cim_on alpha ) && bad "S7 project 0 under global 1 is on" || ok

echo "ci-repair-measure.bh-11124: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
