#!/bin/bash
# tests/claude-cli-smoke.bh-9977-test.sh — BH-9977 item 3: a refusal or a
# vendor error in the canary smoke (bin/claude-cli-smoke.sh) is not red, and a
# forced run (--force) clears an old red for promote and for the hourly smoke.
#
# The smoke runs as shipped against the BH-9911 fake worker
# (tests/lib/claude-cli-pin-fakes.sh, read only) and stand-ins for agent-call
# and lane-probe (seams CCP_AGENT_CALL, CCP_LANE_PROBE). The agent-call
# stand-in counts its calls; for call N it plays a scripted answer when
# $FAKE_DIR/ac.N.rc exists (ac.N.out -> the answer file, ac.N.class -> the
# <out>.class sidecar, ac.N.err -> stderr), else it pipes the prompt into the
# fake `claude` on PATH. The lane-probe stand-in plays lp.rc / lp.out the same.
#
#   V1  each rc 74..79 on step 1 -> 0 rows, no pending/dead file, 0 ALERTS
#       lines, no POST, 1 call, log "run void at stdin (refused)"
#   V2  rc 1 with first line `AGENT_CALL_REFUSED runner-lock-wait` -> same
#   V3  .class transient(vendor), transient(rate_limited),
#       account-exhausted(credits) -> same, reason vendor
#   V4  "API Error: 529" on stderr -> same; V4b a void lane_tick: 4 rows, no
#       lane_tick/fail_classes row, 0 alerts
#   V5  stdin red, then late_stdin refused -> 1 row (stdin ok=0), 1 RED line
#   V6  negatives stay red: the 2.1.317 stdin timeout, rc 124,
#       class=transient(timeout), class=real-failure(agent), rc 73, rc 80;
#       V6b "API Error: 500" in a step that passed stays ok
#   V7  a red row, then a green --force run -> promote after the soak writes
#       the pin, and the hourly smoke runs again; V7n a forced run that a void
#       step ended does not clear the red
#   V8  the forced run_id ends in -force; a normal run_id does not
#   L1  the smoke's lane tick calls the lane probe with
#       LANE_PROBE_LANE=claude-cli-smoke (item 6)
#   L2  the real bin/lane-probe.sh claude, stand-in agent-call: a caller lane
#       LANE_PROBE_LANE=claude-cli-smoke is the billed AGENT_CALL_LANE
#   L3  no caller lane, and an inherited AGENT_CALL_LANE=orchestrator: the
#       billed lane stays claude-auth-check
# Zero real vendor calls: every call goes to a stand-in.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/claude-cli-smoke.bh-9977-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/claude-cli-pin-fakes.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
NOWE=1795000000
isoh() { date -u -d "@$((NOWE - $1 * 3600))" '+%Y-%m-%dT%H:%M:%SZ'; }

new_case() { # new_case <id>
  H="$T/$1"; mkdir -p "$H/logs" "$H/state" "$H/env" "$H/sbin"
  scratch_install_closure bin/claude-cli-smoke.sh "$H" >/dev/null || bad "$1: closure install"
  ccpf_new "$H/f"
  echo small > "$H/state/box-id"
  printf '#!/bin/bash\necho "$*" >> "$HARNESS/logs/ALERTS.log"\n' > "$H/bin/alert-line.sh"; chmod +x "$H/bin/alert-line.sh"
  cat > "$H/sbin/claude" <<'FAKE'
#!/bin/bash
[ "$1" = --version ] && { echo "$(cat "$FAKE_DIR/version") (Claude Code)"; exit 0; }
if ! IFS= read -r -t "${FAKE_STDIN_WAIT:-3}" -n 1 first; then echo "Error: Input must be provided through stdin within 3s" >&2; exit 1; fi
prompt="$first$(cat)"
cmd=$(sed -n 's/.*`\([^`]*\)`.*/\1/p' <<<"$prompt")
if [ -n "$cmd" ]; then bash -c "$cmd"; else echo OK; fi
FAKE
  echo 2.1.331 > "$H/sbin/version"
  cat > "$H/sbin/agent-call" <<'AC'
#!/bin/bash
echo "$1 $2 $3 $4 lane=${AGENT_CALL_LANE:-}" >> "$FAKE_DIR/ac.calls"
n=$(grep -c . "$FAKE_DIR/ac.calls")
if [ -f "$FAKE_DIR/ac.$n.rc" ]; then
  if [ -f "$FAKE_DIR/ac.$n.out" ]; then cat "$FAKE_DIR/ac.$n.out" > "$5"; else : > "$5"; fi
  [ -f "$FAKE_DIR/ac.$n.class" ] && cat "$FAKE_DIR/ac.$n.class" > "$5.class"
  [ -f "$FAKE_DIR/ac.$n.err" ] && cat "$FAKE_DIR/ac.$n.err" >&2
  exit "$(cat "$FAKE_DIR/ac.$n.rc")"
fi
printf '%s' "$6" | timeout "$4" claude -p > "$5"
AC
  cat > "$H/sbin/lane-probe" <<'LP'
#!/bin/bash
echo "lane-probe $* lane=${LANE_PROBE_LANE:-}" >> "$FAKE_DIR/lp.calls"
if [ -f "$FAKE_DIR/lp.rc" ]; then cat "$FAKE_DIR/lp.out" 2>/dev/null; exit "$(cat "$FAKE_DIR/lp.rc")"; fi
echo ok
LP
  chmod +x "$H/sbin/claude" "$H/sbin/agent-call" "$H/sbin/lane-probe"
  ccpf_set "$H/f" claude_cli.pin.enabled 1
  ccpf_set "$H/f" claude_cli.pinned_version 2.1.330
  ccpf_set "$H/f" claude_cli.canary_version 2.1.331
  ccpf_set "$H/f" claude_cli.smoke_late_stdin_s 1
  ccpf_set "$H/f" claude_cli.smoke_step_timeout_s 20
  echo fake-model-fixture > "$H/f/w/routes/claude-cli.smoke"
}
# play <n> <rc> [out] [class] [err] — script agent-call number n.
play() {
  echo "$2" > "$H/sbin/ac.$1.rc"
  [ -n "${3:-}" ] && printf '%s\n' "$3" > "$H/sbin/ac.$1.out"
  [ -n "${4:-}" ] && printf '%s\n' "$4" > "$H/sbin/ac.$1.class"
  [ -n "${5:-}" ] && printf '%s\n' "$5" > "$H/sbin/ac.$1.err"
  true
}
run_smoke() { # run_smoke [--force] -> OUT, RC
  OUT=$(env -i PATH="$H/sbin:$H/f/fakebin:/usr/bin:/bin" HOME="$H" HARNESS="$H" JOBS_URL=https://jobs.test \
        HARNESS_SECRET=tok-fixture-bh9977 HARNESS_TEST_SANDBOX=1 CCPF_W="$H/f/w" JOBS_RETRY_SLEEP=0 \
        JOBS_SETTINGS_CACHE_S=0 JOBS_OVERLOAD_RETRIES=0 CCP_NOW="${SMOKE_NOW:-$NOWE}" FAKE_DIR="$H/sbin" FAKE_STDIN_WAIT=15 \
        CCP_AGENT_CALL="$H/sbin/agent-call" CCP_LANE_PROBE="$H/sbin/lane-probe" \
        bash "$DIR/bin/claude-cli-smoke.sh" "$@" 2>&1); RC=$?
}
run_promote() { # run_promote <now-epoch> -> POUT
  scratch_install_closure bin/claude-cli-pin.sh "$H" >/dev/null
  POUT=$(env -i PATH="$H/f/fakebin:/usr/bin:/bin" HOME="$H" HARNESS="$H" JOBS_URL=https://jobs.test HARNESS_SECRET=tok-fixture-bh9977 \
         HARNESS_TEST_SANDBOX=1 CCPF_W="$H/f/w" JOBS_RETRY_SLEEP=0 JOBS_SETTINGS_CACHE_S=0 CCP_NOW="$1" \
         bash "$DIR/bin/claude-cli-pin.sh" promote 2>&1)
}
acn()    { cat "$H/sbin/ac.calls" 2>/dev/null | grep -c .; true; }
lpn()    { cat "$H/sbin/lp.calls" 2>/dev/null | grep -c .; true; }
nrows()  { jq -s 'length' "$H/f/w/smoke.jsonl"; }
rowv()   { jq -r --arg s "$1" --arg f "$2" 'select(.step == $s) | .[$f] | tostring' "$H/f/w/smoke.jsonl" | head -1; }
alerts() { cat "$H/logs/ALERTS.log" 2>/dev/null | grep -c .; true; }
reds()   { cat "$H/logs/ALERTS.log" 2>/dev/null | grep -c 'CLAUDE CLI CANARY RED'; true; }
posts()  { cat "$H/f/w/req.log" 2>/dev/null | grep -c '^POST /api/claude-cli/smoke'; true; }
pend()   { ls "$H/state/claude-cli-smoke/" 2>/dev/null | tr '\n' ' '; }
slog()   { cat "$H/logs/claude-cli-smoke.log" 2>/dev/null; }

# void_case <id> <reason> — the shared V1-V4 check: a void step 1.
void_case() {
  [ "$RC" = 0 ] || bad "$1 rc $RC: $OUT"
  [ "$(nrows)" = 0 ] && ok || bad "$1 want 0 rows, got $(nrows): $(cat "$H/f/w/smoke.jsonl")"
  [ -z "$(pend)" ] && ok || bad "$1 want no pending/dead file, got '$(pend)'"
  [ "$(alerts)" = 0 ] && ok || bad "$1 want 0 ALERTS lines, got: $(cat "$H/logs/ALERTS.log" 2>/dev/null)"
  [ "$(posts)" = 0 ] && ok || bad "$1 an empty run POSTed $(posts) time(s)"
  [ "$(acn)" = 1 ] && [ "$(lpn)" = 0 ] && ok || bad "$1 want 1 agent-call and no lane tick after the void step, got $(acn)/$(lpn)"
  grep -q "run void at stdin ($2)" <<<"$(slog)" && ok || bad "$1 want log 'run void at stdin ($2)': $(slog)"
}

# ---- V1: rc 74..79 ------------------------------------------------------------
for rc in 74 75 76 77 78 79; do
  new_case "v1-$rc"; play 1 "$rc"; run_smoke; void_case "V1 rc $rc" refused
done
echo "V1 done"

# ---- V2: AGENT_CALL_REFUSED first line, rc 1 -----------------------------------
new_case v2; play 1 1 "AGENT_CALL_REFUSED runner-lock-wait"; run_smoke; void_case V2 refused
echo "V2 done"

# ---- V3: vendor classes in <out>.class ------------------------------------------
i=0
for cl in 'transient(vendor)' 'transient(rate_limited)' 'account-exhausted(credits)'; do
  i=$((i+1)); new_case "v3-$i"
  play 1 1 "" "RUNNER_FAIL class=$cl seen=transient runner=claude rc=1"
  run_smoke; void_case "V3 $cl" vendor
done
echo "V3 done"

# ---- V4: API Error: 529 ----------------------------------------------------------
new_case v4; play 1 1 "" "" 'API Error: 529 {"type":"error","error":{"type":"overloaded_error"}}'
run_smoke; void_case V4 vendor
# V4b: a void lane_tick ends the run there: 4 model rows, no lane_tick row, no
# fail_classes row, no alert.
new_case v4b; echo 75 > "$H/sbin/lp.rc"; echo "AGENT_CALL_REFUSED runner-lock-wait" > "$H/sbin/lp.out"
run_smoke
[ "$(nrows)" = 4 ] && [ -z "$(rowv lane_tick ok)" ] && [ -z "$(rowv fail_classes ok)" ] && ok \
  || bad "V4b a void lane_tick: want 4 rows and no lane_tick/fail_classes row, got $(nrows): $(jq -c '[.step,.ok]' "$H/f/w/smoke.jsonl" | tr '\n' ' ')"
[ "$(alerts)" = 0 ] && [ -z "$(pend)" ] && ok || bad "V4b alerts=$(alerts) pending='$(pend)'"
grep -q 'run void at lane_tick (refused)' <<<"$(slog)" && ok || bad "V4b log: $(slog)"
echo "V4 done"

# ---- V5: a real red, then a void step ----------------------------------------------
new_case v5
play 1 1 "" "" "Error: Input must be provided through stdin within 3s"
play 2 75 "AGENT_CALL_REFUSED runner-lock-wait"
run_smoke
[ "$(nrows)" = 1 ] && [ "$(rowv stdin ok)" = 0 ] && ok || bad "V5 want 1 row (stdin ok=0), got $(nrows): $(cat "$H/f/w/smoke.jsonl")"
[ "$(reds)" = 1 ] && grep -q '2.1.331 on small failed stdin (rc 1)' "$H/logs/ALERTS.log" && ok \
  || bad "V5 want 1 RED line for stdin: $(cat "$H/logs/ALERTS.log" 2>/dev/null)"
[ "$(acn)" = 2 ] && [ "$(lpn)" = 0 ] && ok || bad "V5 want 2 calls and no lane tick, got $(acn)/$(lpn)"
[ -z "$(pend)" ] && ok || bad "V5 pending left: $(pend)"
echo "V5 done"

# ---- V6: the near misses stay red ---------------------------------------------------
neg() { # neg <id> <rc> [out] [class] [err]
  new_case "$1"; play 1 "${@:2}"; run_smoke
  [ "$(nrows)" = 6 ] && [ "$(rowv stdin ok)" = 0 ] && [ "$(rowv stdin rc)" = "$2" ] && ok \
    || bad "V6 $1: want 6 rows with stdin ok=0 rc=$2, got $(nrows): $(jq -c '[.step,.ok,.rc]' "$H/f/w/smoke.jsonl" | tr '\n' ' ')"
  [ "$(reds)" = 1 ] && ok || bad "V6 $1: want 1 RED line, got $(reds)"
  grep -q 'run void' <<<"$(slog)" && bad "V6 $1: logged a void run: $(slog)" || ok
}
neg v6-stdin  1 "" "" "Error: Input must be provided through stdin within 3s"
neg v6-124    124
neg v6-tmo    1 "" "RUNNER_FAIL class=transient(timeout) seen=transient runner=claude rc=124"
neg v6-agent  1 "some answer" "RUNNER_FAIL class=real-failure(agent) seen=real-failure runner=claude rc=1"
neg v6-73     73
neg v6-80     80
# V6b: an ok step is never classified, also when its text names an API error.
new_case v6b; play 1 0 "$(printf 'the log said API Error: 500 once\nOK')"
run_smoke
[ "$(nrows)" = 6 ] && [ "$(rowv stdin ok)" = 1 ] && [ "$(reds)" = 0 ] && ok \
  || bad "V6b a passing step with 'API Error: 500' text: rows $(nrows) stdin ok=$(rowv stdin ok) reds $(reds)"
echo "V6 done"

# ---- V7: red row, then a green forced run -------------------------------------------
new_case v7
ccpf_row "$H/f" small 2.1.331 old late_stdin 0 "$(isoh 30)"
run_smoke --force
[ "$(nrows)" = 7 ] && [ "$(reds)" = 0 ] && ok || bad "V7 the forced run: want 6 new rows and no RED, got $(nrows) rows, $(reds) reds: $OUT"
run_promote $((NOWE + 25 * 3600))
[ "$(ccpf_get "$H/f" claude_cli.pinned_version)" = 2.1.331 ] && ok \
  || bad "V7 promote after a green forced run past the soak: want the pin 2.1.331, got $(ccpf_get "$H/f" claude_cli.pinned_version): $POUT"
# The hourly smoke is no longer stopped by the old red.
new_case v7h
ccpf_row "$H/f" small 2.1.331 old late_stdin 0 "$(isoh 30)"
run_smoke --force; : > "$H/sbin/ac.calls"; : > "$H/sbin/lp.calls"
SMOKE_NOW=$((NOWE + 7 * 3600)) run_smoke
[ "$(acn)" = 4 ] && [ "$(lpn)" = 1 ] && ok || bad "V7 the hourly smoke after a green forced run: want 4+1 calls, got $(acn)/$(lpn): $(slog | tail -3)"
# V7n: a forced run that a void step ended is incomplete: the red stays.
new_case v7n
ccpf_row "$H/f" small 2.1.331 old late_stdin 0 "$(isoh 30)"
play 3 75
run_smoke --force
[ "$(nrows)" = 3 ] && ok || bad "V7n want the old row + 2 forced rows, got $(nrows)"
run_promote $((NOWE + 25 * 3600))
[ "$(ccpf_get "$H/f" claude_cli.pinned_version)" = 2.1.330 ] && ok \
  || bad "V7n an incomplete forced run cleared the red: pin $(ccpf_get "$H/f" claude_cli.pinned_version): $POUT"
echo "V7 done"

# ---- V8: the run_id shape ------------------------------------------------------------
new_case v8; run_smoke --force
[ "$(jq -r '.run_id' "$H/f/w/smoke.jsonl" | grep -vc -- '-force$')" = 0 ] && [ "$(nrows)" = 6 ] && ok \
  || bad "V8 forced run_ids: $(jq -r '.run_id' "$H/f/w/smoke.jsonl" | sort -u)"
new_case v8n; run_smoke
[ "$(jq -r '.run_id' "$H/f/w/smoke.jsonl" | grep -c -- 'force')" = 0 ] && [ "$(nrows)" = 6 ] && ok \
  || bad "V8n a normal run_id carries force: $(jq -r '.run_id' "$H/f/w/smoke.jsonl" | sort -u)"
echo "V8 done"

# ---- L1: the lane tick carries the smoke's lane ----------------------------------------
new_case l1; run_smoke
[ "$(lpn)" = 1 ] && grep -qx 'lane-probe claude lane=claude-cli-smoke' "$H/sbin/lp.calls" && ok \
  || bad "L1 the lane tick did not carry LANE_PROBE_LANE=claude-cli-smoke: $(cat "$H/sbin/lp.calls" 2>/dev/null)"
echo "L1 done"

# ---- L2/L3: the real bin/lane-probe.sh bills the caller's lane -------------------------
LPH="$T/lph"; mkdir -p "$LPH/bin/lib" "$LPH/env"
scratch_install_closure bin/lane-probe.sh "$LPH" >/dev/null || bad "L2 closure install lane-probe"
: > "$LPH/env/global.env"
printf 'lane_model() { echo m-test; }\nlane_role_model() { echo m-test; }\n' > "$LPH/bin/lib/lane-model.sh"
cat > "$LPH/bin/agent-call.sh" <<'SH'
#!/bin/bash
printf 'lane=%s\n' "${AGENT_CALL_LANE:-}" >> "$LOGD/ac.env"
printf 'ok\n' > "$5"
SH
chmod +x "$LPH/bin/"*.sh
lp_real() { # lp_real <id> [VAR=val ...] -> billed lane in $LPOUT
  local L="$T/$1"; shift; mkdir -p "$L"
  env -i PATH=/usr/bin:/bin HOME="$T" HARNESS="$LPH" HARNESS_ENV_DIR="$LPH/env" LOGD="$L" "$@" \
    bash "$LPH/bin/lane-probe.sh" claude >"$L/out" 2>"$L/err"; LPRC=$?
  LPOUT=$(cat "$L/ac.env" 2>/dev/null)
}
lp_real l2 LANE_PROBE_LANE=claude-cli-smoke
[ "$LPRC" = 0 ] && [ "$LPOUT" = lane=claude-cli-smoke ] && ok \
  || bad "L2 a caller lane was not billed: rc=$LPRC ac='$LPOUT' err=$(cat "$T/l2/err")"
lp_real l3
[ "$LPRC" = 0 ] && [ "$LPOUT" = lane=claude-auth-check ] && ok \
  || bad "L3 no caller lane: want claude-auth-check, rc=$LPRC ac='$LPOUT'"
lp_real l3b AGENT_CALL_LANE=orchestrator
[ "$LPRC" = 0 ] && [ "$LPOUT" = lane=claude-auth-check ] && ok \
  || bad "L3 an inherited AGENT_CALL_LANE moved the billing: rc=$LPRC ac='$LPOUT'"
echo "L2/L3 done"

echo "claude-cli-smoke.bh-9977-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
