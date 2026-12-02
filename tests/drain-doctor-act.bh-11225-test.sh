#!/bin/bash
# tests/drain-doctor-act.bh-11225-test.sh — BH-11225 slice 2: the drain doctor
# acts from an allowed list only, each action behind its own knob and capped
# per (PR, head, action) in the once-ledger; past the cap it escalates.
#
#   R1-R5  prequeue-red / queue-ejected with a named suite: one BR_ONLY_PR
#          resolver launch per run, at most DRAIN_DOCTOR_ACT_CAP (2) per head,
#          then the escalation; a new head starts again; no suite, knob 0 or
#          a ledger that does not answer: no launch
#   N1     a cause not on the list (render-clash, dep-hold, wait-lead,
#          unknown) never acts: no launch, no settings write, escalation only
#   B1-B4  prequeue-timeout: under the cap the escalation names the exact
#          settings command and NOTHING is written (DRAIN_DOCTOR_RAISE_BUDGET
#          defaults to 0); with the knob at 1 one write, capped per head; at
#          the cap no command
#   T1-T5  gate timeouts and every started host over its cores: ONE
#          bin/testhost-tick.sh start-one per hour, with the stop-after-idle
#          note; a calm host, too few timeouts or the knob at 0: no start
#   H1-H3  the REAL bin/testhost-tick.sh load and start-one over a fake
#          flyctl: start-one starts ONE stopped machine beside a started one
#          and stamps its idle clock; load prints each started machine
#   S1-S4  settings applied (REAL bin/lib/lane-gate.sh lane_knob): a
#          per-project row a lane never reads escalates once per row per UTC
#          day; a lane that reads per project is not flagged; a non-settable
#          knob row and a row for no knob are flagged
#
# Everything outside the repo is a fake: the once-ledger, lane-alert.sh,
# fleet-conf.sh, blocked-resolver.sh, harness-ctl.sh, testhost-tick.sh (T)
# and flyctl (H). 0 network.
# determinism: ok-file every time is DRAIN_DOCTOR_NOW (a fixed epoch) or a
# value made from it; the settings cache's fetched_at is the gate's own clock,
# pinned with LANE_GATE_NOW.
# Run: bash tests/drain-doctor-act.bh-11225-test.sh (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: drain-doctor-act: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

H="$T/h"; FX="$T/fx"
mkdir -p "$H/bin" "$H/logs" "$H/flags" "$H/state/merge-conductor" "$FX" || exit 1
export DD_FX="$FX"
stub() { # stub <name> <body>
  printf '#!/bin/bash\n%s\n' "$2" > "$H/bin/$1"; chmod +x "$H/bin/$1"
}
stub lane-alert.sh "printf '%s\n' \"\$*\" >> \"$FX/alerts\""
stub fleet-conf.sh 'case "$1" in --projects) printf "demo\nother\n" ;; demo) echo example-org/Demo ;; other) echo example-org/other ;; esac'
stub blocked-resolver.sh "printf '%s %s\n' \"\$BR_ONLY_PR\" \"\$1\" >> \"$FX/br\""
stub harness-ctl.sh "printf '%s\n' \"\$*\" >> \"$FX/ctl\""
stub testhost-tick.sh "printf '%s\n' \"\$1\" >> \"$FX/th\"; case \"\$1\" in load) cat \"$FX/load\" ;; start-one) echo 'start-one-result: started-now m2' ;; esac"

job_ledger_get() { [ -f "$DD_FX/down" ] && return 1; grep -qxF "$1|$2" "$DD_FX/ledger" 2>/dev/null || return 2; printf "escalated"; }
# THE CLAIM ROUTE'S CONTRACT (BH-11225 fix): POST /api/ledger/claim answers
# HTTP 400 for a stale_s outside 30..max, and job_ledger_claim reads a 4xx as
# rc 1 (ledger down). The max is read from the route source, so the fake
# refuses exactly what the worker refuses. On the hub every act claim sent
# 31536000 and logged ledger-down(redispatch): 0 actions ran.
DD_STALE_MAX=$(grep -oE 'staleS > [0-9]+' "$DIR/worker/jobs/src/routes/ledger.js" | grep -oE '[0-9]+$')
[ "$DD_STALE_MAX" = 86400 ] && ok || bad "A0 the claim route's stale_s max is read from worker/jobs/src/routes/ledger.js (got '$DD_STALE_MAX'; pinned 86400)"
export DD_STALE_MAX
job_ledger_claim() { [ -f "$DD_FX/down" ] && return 1; printf '%s %s\n' "$1" "$4" >> "$DD_FX/stale"; [[ "$4" =~ ^[0-9]+$ ]] && [ "$4" -ge 30 ] && [ "$4" -le "${DD_STALE_MAX:-86400}" ] || return 1; grep -qxF "$1|$2" "$DD_FX/ledger" 2>/dev/null && return 3; printf '%s|%s\n' "$1" "$2" >> "$DD_FX/ledger"; printf '%s' "$3"; return 0; }
gh_rest() { return 44; }
trk_gh_comments_since() { echo '[]'; }
gh_auth_for() { return 1; }
gh_auth_reset() { return 0; }
export -f job_ledger_get job_ledger_claim gh_rest trk_gh_comments_since gh_auth_for gh_auth_reset

NOW=1796119200            # 2026-12-01T10:00:00Z
ROWS="$H/state/merge-conductor/pr-state.tsv"
MLOG="$H/logs/merge-conductor.log"
DL="$H/logs/drain-doctor.log"
iso() { date -u -d "@$1" '+%Y-%m-%d %H:%M:%SZ' 2>/dev/null || date -u -r "$1" '+%Y-%m-%d %H:%M:%SZ'; }
SHA=4b1d2e30bd1d2e30bd1d2e30bd1d2e30bd1d2e30
SHB=9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c9c
S0=$((NOW - 3 * 3600))
row() { # row <n> <state> <head> <reason>
  printf 'example-org/demo#%s\t%s\t%s\t%s\t%s\t-\t%s\t%s\n' "$1" "$2" "$S0" "$3" "$SHA" "$4" "https://github.com/example-org/demo/pull/$1"
}
mline() { printf '%s example-org/demo#%s %s\n' "$(iso $((S0 + 60)))" "$1" "$2"; }
reset() { : > "$FX/alerts"; : > "$FX/ledger"; : > "$FX/stale"; : > "$FX/br"; : > "$FX/ctl"; : > "$FX/th"; : > "$FX/load"; rm -f "$FX/down" "$DL"; : > "$ROWS"; : > "$MLOG"; }
doctor() { # doctor <now> [VAR=value ...]
  local n="$1"; shift
  env HARNESS="$H" HARNESS_TEST_SANDBOX=1 DRAIN_DOCTOR_NOW="$n" DRAIN_DOCTOR_SETTINGS_CHECK=0 "$@" \
    bash "$DIR/bin/drain-doctor.sh" >/dev/null 2>"$T/doctor.err" || echo "doctor rc=$? $(cat "$T/doctor.err")"
}
cnt() { local n; n=$(grep -c -- "$1" "$2" 2>/dev/null); printf '%s' "${n:-0}"; }
br_n() { cnt "^example-org/demo#$1 demo\$" "$FX/br"; }
esc_n() { cnt "--id drain-doctor-example-org_demo_$1-" "$FX/alerts"; }
# The resolver launch is detached: wait for the stub's line, bounded.
br_wait() { wait_for 5 grep -q "^example-org/demo#$1 demo\$" "$FX/br" 2>/dev/null; }

# ---------------------------------------------------------------------------
# R — re-dispatch the resolver for prequeue-red / queue-ejected with a suite.
# ---------------------------------------------------------------------------
reset
row 401 READY "$SHA" "prequeue red" > "$ROWS"
mline 401 "PREQUEUE_RED on 4b1d2e30: tests/foo-test.sh rc=1" > "$MLOG"
doctor "$NOW"; br_wait 401
[ "$(br_n 401)" = 1 ] && ok || bad "R1 one BR_ONLY_PR launch for #401 on the first run (got $(br_n 401): $(cat "$FX/br"))"
grep -qxF "drain_doctor_act|example-org/demo#401 ${SHA:0:12} redispatch 1" "$FX/ledger" && ok || bad "R1 attempt 1 is a once-ledger row ($(cat "$FX/ledger"))"
grep -q "act=ledger-down" "$DL" && bad "A1 a claim the route accepts never reads as ledger-down ($(grep 'row example-org/demo#401' "$DL"))" || ok
awk -v m="$DD_STALE_MAX" '$NF + 0 > m + 0 { bad = 1 } END { exit bad }' "$FX/stale" && ok || bad "A1 every claim's stale_s is within the route's limit $DD_STALE_MAX ($(cat "$FX/stale"))"
[ "$(esc_n 401)" = 0 ] && ok || bad "R1 an acted PR is not escalated in that run"
grep -q "row example-org/demo#401 .*esc=acted act=redispatch#1" "$DL" && ok || bad "R1 the row line says acted: $(grep 'row example-org/demo#401' "$DL")"
doctor $((NOW + 3600)); wait_for 5 test "$(br_n 401)" = 2
[ "$(br_n 401)" = 2 ] && [ "$(esc_n 401)" = 0 ] && ok || bad "R2 the second run is attempt 2 (launches $(br_n 401), escalations $(esc_n 401))"
doctor $((NOW + 7200))
[ "$(br_n 401)" = 2 ] && ok || bad "R2 past DRAIN_DOCTOR_ACT_CAP=2 no third launch (got $(br_n 401))"
L=$(grep -- "--id drain-doctor-example-org_demo_401-" "$FX/alerts")
[ "$(esc_n 401)" = 1 ] && [[ "$L" == *"re-dispatched the resolver 2 times"* && "$L" == *"tests/foo-test.sh"* ]] && ok || bad "R2 past the cap: one escalation that names the attempts (got: $L)"
# A new head starts its own attempts.
row 401 READY "$SHB" "prequeue red" > "$ROWS"
doctor $((NOW + 10800)); wait_for 5 test "$(br_n 401)" = 3
[ "$(br_n 401)" = 3 ] && ok || bad "R3 a new head gets a new attempt (got $(br_n 401))"
# No suite named / knob off / ledger down.
reset
{ row 402 READY "$SHA" "queue ejected"; row 403 READY "$SHA" "prequeue red"; } > "$ROWS"
{ mline 402 "queue-ejected by Mergify: batch failed"; mline 403 "PREQUEUE_RED on 4b1d2e30: tests/bar-test.sh rc=1"; } > "$MLOG"
doctor "$NOW" DRAIN_DOCTOR_REDISPATCH=0
[ ! -s "$FX/br" ] && ok || bad "R4 no suite named (#402) and DRAIN_DOCTOR_REDISPATCH=0 (#403): no launch ($(cat "$FX/br"))"
[ "$(esc_n 402)" = 1 ] && [ "$(esc_n 403)" = 1 ] && ok || bad "R4 both are escalated instead"
reset
row 403 READY "$SHA" "prequeue red" > "$ROWS"; mline 403 "PREQUEUE_RED on 4b1d2e30: tests/bar-test.sh rc=1" > "$MLOG"
touch "$FX/down"; doctor "$NOW"
[ ! -s "$FX/br" ] && ok || bad "R5 a ledger that does not answer: no launch"
# A queue ejection that names a failing CHECK, not a suite, and a second
# ejection: the resolver maps both (merged-tree-red, ci-red), so the doctor
# re-dispatches (BH-11225 fix; on the hub 16 rows were none(no-suite)).
reset
{ row 404 BLOCKED_HUMAN "$SHA" "queue-ejected — Tests, traced (shard 7/11) failed in draft #812 and only this PR reaches it (impact map)"
  row 405 BLOCKED_HUMAN "$SHA" "queue-ejected-twice: 2 checks (Pure-logic gate fixtures) on 4b1d2e30"; } > "$ROWS"
{ mline 404 "-> BLOCKED_HUMAN reason=queue-ejected — Tests, traced (shard 7/11) failed in draft #812 and only this PR reaches it (impact map)"
  mline 405 "BLOCKED_AGENT queue-ejected-twice — its batch build fails against current main"; } > "$MLOG"
doctor "$NOW"; br_wait 404; br_wait 405
[ "$(br_n 404)" = 1 ] && ok || bad "R6 a named failing check re-dispatches the resolver (got $(br_n 404): $(grep 'row example-org/demo#404' "$DL"))"
grep -q "act example-org/demo#404 redispatch attempt 1 of 2: .*check Tests, traced (shard 7/11)" "$DL" && ok || bad "R6 the act line names the check ($(grep 'act example-org/demo#404' "$DL"))"
[ "$(br_n 405)" = 1 ] && ok || bad "R7 queue-ejected-twice re-dispatches the resolver (got $(br_n 405): $(grep 'row example-org/demo#405' "$DL"))"
grep -q "act=none(no-suite)" "$DL" && bad "R6 no row is none(no-suite) ($(grep 'no-suite' "$DL"))" || ok

# ---------------------------------------------------------------------------
# N — a cause not on the list never acts.
# ---------------------------------------------------------------------------
reset
{ row 501 READY "$SHA" "clean"; row 502 BLOCKED_HUMAN "$SHA" "dep-hold: waits on #9"; row 503 WAIT_LEAD "$SHA" "no verdict"; row 504 BLOCKED_HUMAN "$SHA" "stale-replan"; } > "$ROWS"
{ mline 501 "PREQUEUE_RENDER_CLASH hold head=4b1d2e30 with=#500 render=bin/x.sh tests/x-test.sh"
  mline 502 "HOLD_REASON dep-hold waits on #9 tests/y-test.sh"
  mline 503 "-> WAIT_LEAD head=4b1d2e30"
  mline 504 "-> BLOCKED_HUMAN reason=stale-replan tests/z-test.sh"; } > "$MLOG"
doctor "$NOW" DRAIN_DOCTOR_RAISE_BUDGET=1
[ ! -s "$FX/br" ] && [ ! -s "$FX/ctl" ] && ok || bad "N1 render-clash, dep-hold, wait-lead, unknown: no launch, no settings write ($(cat "$FX/br" "$FX/ctl"))"
for k in 501 502 503 504; do [ "$(esc_n $k)" = 1 ] && ok || bad "N1 #$k is escalated (got $(esc_n $k))"; done
grep -q "act_cap\|drain_doctor_act" "$FX/ledger" && bad "N1 no attempt row for a cause not on the list" || ok

# ---------------------------------------------------------------------------
# B — prequeue-timeout: the step budget.
# ---------------------------------------------------------------------------
reset
row 601 READY "$SHA" "clean" > "$ROWS"
mline 601 "PREQUEUE_CALL_TIMEOUT call=resolve budget=135s head=4b1d2e30" > "$MLOG"
doctor "$NOW" MC_STEP_TIMEOUT_S=180
L=$(grep -- "--id drain-doctor-example-org_demo_601-" "$FX/alerts")
[ ! -s "$FX/ctl" ] && ok || bad "B1 DRAIN_DOCTOR_RAISE_BUDGET defaults to 0: no settings write ($(cat "$FX/ctl"))"
[[ "$L" == *"bin/harness-ctl.sh set merge-conductor MC_STEP_TIMEOUT_S 360"* && "$L" == *"step budget 180s"* ]] && ok || bad "B1 the escalation names the exact settings command and the budget (got: $L)"
reset
row 601 READY "$SHA" "clean" > "$ROWS"; mline 601 "PREQUEUE_CALL_TIMEOUT call=resolve budget=135s head=4b1d2e30" > "$MLOG"
doctor "$NOW" MC_STEP_TIMEOUT_S=400 DRAIN_DOCTOR_RAISE_BUDGET=1
[ "$(cnt '^set merge-conductor MC_STEP_TIMEOUT_S 600$' "$FX/ctl")" = 1 ] && ok || bad "B2 knob 1: one write, doubled and held to the cap 600 ($(cat "$FX/ctl"))"
[ "$(esc_n 601)" = 0 ] && ok || bad "B2 the acted PR is not escalated that run"
doctor $((NOW + 3600)) MC_STEP_TIMEOUT_S=400 DRAIN_DOCTOR_RAISE_BUDGET=1
doctor $((NOW + 7200)) MC_STEP_TIMEOUT_S=400 DRAIN_DOCTOR_RAISE_BUDGET=1
[ "$(cnt 'MC_STEP_TIMEOUT_S' "$FX/ctl")" = 2 ] && [ "$(esc_n 601)" = 1 ] && ok || bad "B3 at most 2 writes per head, then one escalation (writes $(cnt 'MC_STEP_TIMEOUT_S' "$FX/ctl"), escalations $(esc_n 601))"
reset
row 601 READY "$SHA" "clean" > "$ROWS"; mline 601 "PREQUEUE_CALL_TIMEOUT call=resolve budget=135s head=4b1d2e30" > "$MLOG"
doctor "$NOW" MC_STEP_TIMEOUT_S=600 DRAIN_DOCTOR_RAISE_BUDGET=1
L=$(grep -- "--id drain-doctor-example-org_demo_601-" "$FX/alerts")
[ ! -s "$FX/ctl" ] && [[ "$L" == *"at or over the cap 600s"* && "$L" != *"harness-ctl.sh set"* ]] && ok || bad "B4 at the cap: no write and no command (got: $L)"

# ---------------------------------------------------------------------------
# T — the test host.
# ---------------------------------------------------------------------------
tlines() { # tlines <n> <age-min> [base-epoch]
  local i b="${3:-$NOW}"; for i in $(seq 1 "$1"); do printf '%s selection-gate: rc=could-not-run suites=4 red=0 why=timeout (remote-gate rc 124)\n' "$(iso $((b - $2 * 60 - i)))"; done
}
reset
tlines 3 5 > "$H/logs/blocked-resolver.log"
printf 'TESTHOST_LOAD m1 39.5 16\n' > "$FX/load"
doctor "$NOW"
[ "$(cnt '^start-one$' "$FX/th")" = 1 ] && ok || bad "T1 timeouts and a host over its cores: one start-one ($(cat "$FX/th"))"
grep -q "^drain_doctor_testhost " "$FX/stale" && awk -v m="$DD_STALE_MAX" '$NF + 0 > m + 0 { bad = 1 } END { exit bad }' "$FX/stale" && ok || bad "A2 the test-host claim's stale_s is within the route's limit ($(cat "$FX/stale"))"
L=$(grep -- "--id drain-doctor-testhost-" "$FX/alerts")
[[ "$L" == *"started-now m2"* && "$L" == *"stops it again after TESTHOST_IDLE_STOP_MIN idle minutes"* && "$L" == *"m1 load 39.5 on 16 cores"* ]] && ok || bad "T1 the alert names the start, the load and the stop-after-idle note (got: $L)"
doctor $((NOW + 600))
[ "$(cnt '^start-one$' "$FX/th")" = 1 ] && ok || bad "T2 a second run in the same hour starts nothing (got $(cnt '^start-one$' "$FX/th"))"
tlines 3 5 $((NOW + 3600)) >> "$H/logs/blocked-resolver.log"
doctor $((NOW + 3600))
[ "$(cnt '^start-one$' "$FX/th")" = 2 ] && ok || bad "T2 the next hour may start one more (got $(cnt '^start-one$' "$FX/th"))"
reset; tlines 3 5 > "$H/logs/blocked-resolver.log"
printf 'TESTHOST_LOAD m1 39.5 16\nTESTHOST_LOAD m3 4.0 16\n' > "$FX/load"
doctor "$NOW"
[ "$(cnt '^start-one$' "$FX/th")" = 0 ] && ok || bad "T3 one started host is calm: no start"
reset; tlines 1 5 > "$H/logs/blocked-resolver.log"; tlines 4 90 >> "$H/logs/blocked-resolver.log"
printf 'TESTHOST_LOAD m1 39.5 16\n' > "$FX/load"
doctor "$NOW"
[ ! -s "$FX/th" ] && ok || bad "T4 one timeout in the window (four older): the load is not read ($(cat "$FX/th"))"
reset; tlines 3 5 > "$H/logs/blocked-resolver.log"; printf 'TESTHOST_LOAD m1 39.5 16\n' > "$FX/load"
doctor "$NOW" DRAIN_DOCTOR_START_TESTHOST=0
[ ! -s "$FX/th" ] && ok || bad "T5 DRAIN_DOCTOR_START_TESTHOST=0: nothing read, nothing started"
rm -f "$H/logs/blocked-resolver.log"

# ---------------------------------------------------------------------------
# H — the REAL bin/testhost-tick.sh load and start-one over a fake flyctl.
# ---------------------------------------------------------------------------
. "$(dirname "$0")/lib/rendered.sh" || exit 1
TH="$T/th"; FLY="$T/fly"
mkdir -p "$TH/bin/lib" "$TH/catalog" "$TH/flags" "$TH/logs" "$TH/state" "$FLY/st" "$T/fakebin" "$T/home/.fly/bin" || exit 1
scratch_install_closure bin/testhost-tick.sh "$TH" >/dev/null || { echo "closure install of bin/testhost-tick.sh failed"; exit 1; }
cp "$(rendered_registry)" "$TH/catalog/lanes.json" || exit 1
cat > "$TH/bin/jobs-client.sh" <<STUB
JOBS_BOX=fixture
flag_sync() { return 1; }
setting_get() { [ -f "$FLY/set.\$1" ] || return 2; cat "$FLY/set.\$1"; }
setting_set() { printf '%s' "\$2" > "$FLY/set.\$1"; printf '%s\n' "\$1" >> "$FLY/set-writes"; return 0; }
STUB
cat > "$T/fakebin/flyctl" <<STUB
#!/bin/bash
echo "\$*" >> "$FLY/calls"
after() { local w="\$1" p="" a; shift; for a in "\$@"; do [ "\$p" = "\$w" ] && { printf '%s' "\$a"; return; }; p="\$a"; done; }
case "\$*" in
  *"machine list"*) printf '[{"id":"ma1","state":"%s"},{"id":"mb2","state":"%s"}]\n' "\$(cat "$FLY/st/ma1")" "\$(cat "$FLY/st/mb2")" ;;
  *"machine status"*) m=\$(after status "\$@"); printf 'Machine ID: %s\nState: %s\n' "\$m" "\$(cat "$FLY/st/\$m")" ;;
  *"ssh console"*) cat >/dev/null; echo "TESTHOST_LOAD 39.50 16" ;;
  *"machine start"*) m=\$(after start "\$@"); echo started > "$FLY/st/\$m" ;;
esac
exit 0
STUB
printf '#!/bin/bash\n: > "%s/REAL-FLY"\nexit 1\n' "$FLY" > "$T/home/.fly/bin/flyctl"
chmod +x "$T/fakebin/flyctl" "$T/home/.fly/bin/flyctl"
echo started > "$FLY/st/ma1"; echo stopped > "$FLY/st/mb2"
tt() { env -u FLY_API_TOKEN -u FLY_ACCESS_TOKEN -u FLY_API_TOKEN_TESTHOST PATH="$T/fakebin:/usr/bin:/bin:/usr/sbin:/sbin" \
  HOME="$T/home" HARNESS="$TH" FLY_SYSTEM_DIRS= FLY_BIN_DIR="$T/no-fly" LANE_START_SPREAD_S=0 TESTHOST_APP=bh-testhost-fixture \
  bash "$DIR/bin/testhost-tick.sh" "$@" 2>&1 </dev/null; }
OUT=$(tt load)
[ "$OUT" = "TESTHOST_LOAD ma1 39.50 16" ] && ok || bad "H1 load prints the one started machine with its load and cores (got: $OUT)"
OUT=$(tt start-one)
[[ "$OUT" == *"start-one-result: started-now mb2"* ]] && [ "$(cat "$FLY/st/mb2")" = started ] && ok || bad "H2 start-one starts the stopped machine beside the started one (got: $OUT)"
[ "$(cnt '^machine start' "$FLY/calls")" = 1 ] && grep -q "^testhost.last_used.mb2$" "$FLY/set-writes" && ok || bad "H2 one start, and the machine's idle clock is stamped ($(cat "$FLY/calls"))"
OUT=$(tt start-one)
[[ "$OUT" == *"start-one-result: none-stopped"* ]] && [ "$(cnt '^machine start' "$FLY/calls")" = 1 ] && ok || bad "H3 no stopped machine: nothing started (got: $OUT)"
[ ! -e "$FLY/REAL-FLY" ] && ok || bad "H the real flyctl was reached"

# ---------------------------------------------------------------------------
# S — settings applied, with the REAL lane_knob.
# ---------------------------------------------------------------------------
H2="$T/h2"
mkdir -p "$H2/bin" "$H2/logs" "$H2/state" "$H2/catalog" || exit 1
cp "$H/bin/lane-alert.sh" "$H/bin/fleet-conf.sh" "$H2/bin/" || exit 1
scratch_install_closure bin/lib/lane-gate.sh "$H2" >/dev/null || exit 1
printf '#!/bin/bash\ncommand -v lane_env_apply >/dev/null 2>&1 && lane_env_apply lane-a\n' > "$H2/bin/lane-a.sh"
printf '#!/bin/bash\nP="$1"\ncommand -v lane_env_apply >/dev/null 2>&1 && lane_env_apply lane-b "$P"\n' > "$H2/bin/lane-b.sh"
cat > "$H2/catalog/lanes.json" <<'JSON'
{"lanes":[
 {"id":"lane-a","script":"bin/lane-a.sh","knobs":[
   {"env":"LA_N","type":"int","default":3,"min":0,"max":100,"settable":true,"read_in":"bin/lane-a.sh"},
   {"env":"LA_PATH","type":"string","default":"/x","settable":false,"read_in":"bin/lane-a.sh"}]},
 {"id":"lane-b","script":"bin/lane-b.sh","knobs":[
   {"env":"LB_N","type":"int","default":3,"min":0,"max":100,"settable":true,"read_in":"bin/lane-b.sh"}]}
],"libs":[]}
JSON
GNOW=1796119200
jq -n --argjson f "$GNOW" '{fetched_at:$f,seeded:{},values:{
  "lane.lane-a.demo.la_n":"7", "lane.lane-b.demo.lb_n":"7", "lane.lane-a.demo.la_path":"/y",
  "lane.lane-a.demo.nope":"1", "lane.lane-a.la_n":"3", "lane.lane-b.demo.lb_n.unlimited":"1"}}' > "$H2/state/settings-cache.json"
sdoc() { # sdoc <now>
  env -u LA_N -u LB_N -u LA_PATH HARNESS="$H2" HARNESS_TEST_SANDBOX=1 DRAIN_DOCTOR_NOW="$1" LANE_GATE_NOW="$GNOW" LANE_GATE_DISABLE=1 \
    LANE_REGISTRY="$H2/catalog/lanes.json" LANE_GATE_SC_ENV=0 \
    bash "$DIR/bin/drain-doctor.sh" >/dev/null 2>"$T/sdoc.err" || echo "sdoc rc=$? $(cat "$T/sdoc.err")"
}
reset
sdoc "$NOW"
SL="$H2/logs/drain-doctor.log"
grep -q "setting lane.lane-a.demo.la_n value=7 effective=3 esc=sent why=lane-a reads LA_N with no project" "$SL" && ok || bad "S1 lane-a never reads its per-project row: one escalation ($(grep ' setting ' "$SL"))"
grep -q "setting lane.lane-b.demo.lb_n " "$SL" && bad "S2 lane-b reads per project (lane_env_apply lane-b \"\$P\"): not flagged" || ok
grep -q "setting lane.lane-a.demo.la_path .*not settable" "$SL" && ok || bad "S3 a row for a non-settable knob is flagged"
grep -q "setting lane.lane-a.demo.nope .*registers no knob" "$SL" && ok || bad "S3 a row for no knob is flagged"
grep -q "setting lane.lane-a.la_n \|lb_n.unlimited" "$SL" && bad "S3 fleet rows and .unlimited rows are not per-project rows" || ok
L=$(grep -- "--id drain-doctor-setting-lane_lane_a_demo_la_n-" "$FX/alerts")
[[ "$L" == *"settings row lane.lane-a.demo.la_n = 7 does not take effect: the lane reads 3"* ]] && ok || bad "S1 the alert names the row, its value and the value the lane reads (got: $L)"
sdoc $((NOW + 3600))
[ "$(cnt "--id drain-doctor-setting-" "$FX/alerts")" = 3 ] && ok || bad "S4 a second run that UTC day sends no more (got $(cnt "--id drain-doctor-setting-" "$FX/alerts"))"
sdoc $((NOW + 86400))
[ "$(cnt "--id drain-doctor-setting-" "$FX/alerts")" = 6 ] && ok || bad "S4 the next UTC day sends each again (got $(cnt "--id drain-doctor-setting-" "$FX/alerts"))"
grep -q "run status=ok .*settings=ok mismatches=3 .*rows=no-rows" "$SL" && ok || bad "S4 no conductor rows: the settings check still runs ($(grep ' run ' "$SL" | tail -1))"

echo "drain-doctor-act: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
