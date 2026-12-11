#!/bin/bash
# tests/session-idle-stop.bh-11583-test.sh — BH-11583 slice 2b: a session of
# any stage that shows no activity for a rolling window is stopped, and its
# stage is called again from a checkpoint.
#
# Before: only the stage timeout (a limit on total time) ended a session that
# did nothing. A session that hung after its first minutes held its machine
# until that limit.
#
#   U   pure: np_idle_decide, np_idle_side, the effective window and its floor
#       (the default 2,400 s is above the fallback floor of 2,100 s and is
#       the value that runs; a project row of 7,200 gives 7,500 s; the margin
#       is a row).
#   A   the real bin/agent-call.sh with a fake claude and a clock file:
#       a still session is stopped (marker, rc 143, policy stop, 1 call);
#       tokens that grow, a tree that changes, a suite progress file that
#       grows and a meter read that fails are each activity (no stop);
#       the row value 0 turns it off.
#   K   the real CC(): checkpoint and the same stage again; a second idle stop
#       with the same tree and no new strong milestone returns the rc; a tree
#       change or a new milestone is progress; execute is left to its own loop.
# Run from anywhere: bash tests/session-idle-stop.bh-11583-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
NPL="$DIR/bin/lib/execute-no-progress.sh"
has() { grep -qF -- "$2" "$1" 2>/dev/null; }

# ══ U: the pure functions ═══════════════════════════════════════════════════
( . "$NPL"; declare -F np_idle_decide >/dev/null && declare -F np_idle_window >/dev/null && declare -F np_idle_side >/dev/null ) && ok \
  || { bad "U0: bin/lib/execute-no-progress.sh has no np_idle_decide / np_idle_window / np_idle_side (red on main)"; echo "session-idle-stop.bh-11583: PASS=$PASS FAIL=$FAIL"; exit 1; }
idd() { ( . "$NPL"; np_idle_decide "$1" "$2" | cut -f1,2 | tr '\t' ' ' ); }
[ "$(idd 1799 1800)" = "ok idle_s=1799" ] && ok || bad "U1: under the window is ok: $(idd 1799 1800)"
[ "$(idd 1800 1800)" = "stop rule=idle" ] && ok || bad "U2: at the window is a stop with rule=idle: $(idd 1800 1800)"
[ "$(idd 99999 0 | cut -d' ' -f1)" = ok ] && ok || bad "U3: window 0 never stops: $(idd 99999 0)"
[ "$(idd x 1800 | cut -d' ' -f1)" = ok ] && [ "$(idd 5000 x | cut -d' ' -f1)" = ok ] && ok || bad "U4: a value that is not a number never stops"
mkdir -p "$T/side"; printf '12345' > "$T/side/suite.txt.progress"; printf '123' > "$T/side/other.progress"; printf 'zz' > "$T/elsewhere.progress"
[ "$( . "$NPL"; unset HARNESS_SUITE_PROGRESS_FILE; np_idle_side "$T/side/review-run.txt")" = 8 ] && ok || bad "U5: the bytes of each *.progress in the directory of the outfile"
[ "$( . "$NPL"; HARNESS_SUITE_PROGRESS_FILE="$T/elsewhere.progress" np_idle_side "$T/side/review-run.txt")" = 10 ] && ok || bad "U6: plus the file HARNESS_SUITE_PROGRESS_FILE names"
[ "$( . "$NPL"; unset HARNESS_SUITE_PROGRESS_FILE; np_idle_side "$T/none/x.txt")" = 0 ] && ok || bad "U7: no side file is 0"
# win <idle-row> [project] [setting_get body] [margin-row] -> "<effective> <note>"
win() {
  ( . "$NPL"
    PROJECT="${2:-}"; eval "setting_get() { ${3:-return 2;} }"
    eval "np_knobs() { _NP_IDLE=$1; _NP_IDLE_MARGIN=${4:-300}; }"
    np_idle_window; printf '%s %s\n' "$_NP_IDLE_S" "$_NP_IDLE_NOTE" )
}
W=$(win 1800)
[ "${W%% *}" = 2100 ] && [[ "$W" == *"effective idle window is 2100s"* ]] && [[ "$W" == *"suite_stall_cpu_only_s 1800s"* ]] && ok \
  || bad "U8: the fallbacks (600, 1800) with the idle row 1800 give 2100 and one note that states it: '$W'"
W=$(win 3600)
[ "$W" = "3600 " ] && ok || bad "U9: a row value above both stall windows is used as it is, with no note: '$W'"
W=$(win 1800 project-6-os 'case "$1" in run_build.verify.suite_stall_cpu_only_s.project-6-os) echo 7200 ;; *) return 2 ;; esac')
[ "${W%% *}" = 7500 ] && [[ "$W" == *"effective idle window is 7500s"* ]] && ok || bad "U10: a project row suite_stall_cpu_only_s=7200 gives 7500, stated in the note: '$W'"
W=$(win 1800 project-5 'case "$1" in run_build.verify.suite_stall_cpu_only_s.project-6-os) echo 7200 ;; *) return 2 ;; esac')
[ "${W%% *}" = 2100 ] && ok || bad "U11: the row of another project is not read: '$W'"
W=$(win 1800 "" 'case "$1" in run_build.verify.suite_stall_s) echo 4000 ;; *) return 2 ;; esac')
[ "${W%% *}" = 4300 ] && ok || bad "U12: the larger of the two stall windows is the floor: '$W'"
W=$(win 0)
[ "$W" = "0 " ] && ok || bad "U13: the row value 0 is off (no floor, no note): '$W'"
W=$(win 7200 "" 'case "$1" in run_build.verify.suite_stall_cpu_only_s) echo 7200 ;; *) return 2 ;; esac')
[ "${W%% *}" = 7500 ] && ok || bad "U14: a row value equal to the stall window is raised too: '$W'"
W=$(win 2400)
[ "$W" = "2400 " ] && ok || bad "U15: the default 2400 is above the fallback floor (1800 + 300) and runs as it is, with no note: '$W'"
W=$(win 2099); W2=$(win 2100)
[ "${W%% *}" = 2100 ] && [[ "$W" == *"margin 300s"* ]] && [ "$W2" = "2100 " ] && ok || bad "U16: a value under the stall window plus the margin is raised to it; a value at it is not: '$W' / '$W2'"
W=$(win 1800 "" "" 900)
[ "${W%% *}" = 2700 ] && [[ "$W" == *"margin 900s"* ]] && [[ "$W" == *"session_idle_floor_margin_s"* ]] && ok || bad "U17: the margin row value changes the floor (1800 + 900 = 2700) and the note names the row: '$W'"
W=$(win 2400 "" "" 900)
[ "${W%% *}" = 2700 ] && ok || bad "U17b: with the margin row 900 the default 2400 is under the floor and is raised: '$W'"
W=$(win 1800 "" "" 5); W2=$(win 1800 "" "" 99999)
[ "${W%% *}" = 2100 ] && [ "${W2%% *}" = 2100 ] && ok || bad "U18: a margin value outside 60..3600 is read as the fallback 300: '$W' / '$W2'"
# The real np_knobs: the fallbacks in the code, then the knob values.
W=$( . "$NPL"; unset SESSION_IDLE_STOP_S SESSION_IDLE_FLOOR_MARGIN_S PROJECT; setting_get() { return 2; }; np_idle_window; printf '%s|%s' "$_NP_IDLE_S" "$_NP_IDLE_NOTE" )
[ "$W" = "2400|" ] && ok || bad "U19: with no row at all the code fallbacks give 2400 and no note: '$W'"
W=$( . "$NPL"; unset PROJECT; export SESSION_IDLE_STOP_S=1800 SESSION_IDLE_FLOOR_MARGIN_S=900; setting_get() { return 2; }; np_idle_window; printf '%s' "$_NP_IDLE_S" )
[ "$W" = 2700 ] && ok || bad "U20: np_knobs reads SESSION_IDLE_FLOOR_MARGIN_S: 1800 with margin 900 is 2700, got '$W'"
W=$( . "$NPL"; unset -f setting_get; unset PROJECT; np_idle_window; printf '%s|%s' "$_NP_IDLE_S" "$_NP_IDLE_NOTE" )
[[ "$W" == "0|session idle stop is OFF for this call"*"setting_get is not loaded"* ]] && ok || bad "U22: with no settings reader the stop is off and the note says why (no fallback floor): '$W'"
W=$(win 2400 testproj 'case "$1" in *.testproj) return 1 ;; *) return 2 ;; esac')
[[ "$W" == "0 session idle stop is OFF for this call"*"the settings read failed"* ]] && ok || bad "U23: a row read that ends in an outage (rc 1) is a doubt: off, with the note: '$W'"
W=$(win 2400 testproj 'case "$1" in run_build.verify.suite_stall_cpu_only_s.testproj) return 2 ;; run_build.verify.suite_stall_cpu_only_s) echo 5000 ;; *) return 2 ;; esac')
[ "${W%% *}" = 5300 ] && ok || bad "U24: no project row (rc 2) reads the fleet row, as sgp_int does: '$W'"
jq -e '.default == 4 and .min == 1 and .max == 40' "$DIR/catalog/lanes.d/_lib.execute-no-progress.knobs.d/SESSION_IDLE_CHECK_POLLS.json" >/dev/null 2>&1 && ok || bad "U25: the knob file SESSION_IDLE_CHECK_POLLS (default 4, 1..40)"
jq -e '.default == 300 and .min == 60 and .max == 3600 and .zero_means == null' "$DIR/catalog/lanes.d/_lib.execute-no-progress.knobs.d/SESSION_IDLE_FLOOR_MARGIN_S.json" >/dev/null 2>&1 \
  && jq -e '.default == 2400 and .zero_means == "off"' "$DIR/catalog/lanes.d/_lib.execute-no-progress.knobs.d/SESSION_IDLE_STOP_S.json" >/dev/null 2>&1 && ok \
  || bad "U21: the two knob files: SESSION_IDLE_FLOOR_MARGIN_S default 300 (60..3600), SESSION_IDLE_STOP_S default 2400"

# ══ A: the real agent-call, driven ══════════════════════════════════════════
# A case that does not end is a red result with its cause, not a silent wait:
# when one call is still running after WD_S seconds the suite prints the case
# and the processes of its scratch tree, and ends red.
WD_S="${SESSION_IDLE_TEST_CASE_MAX_S:-240}"
( while [ -d "$T" ] && kill -0 "$$" 2>/dev/null; do
    sleep 1  # determinism: ok the poll interval of the watchdog, not a wait for another step
    c=$(cat "$T/case" 2>/dev/null) || continue
    [ -n "$c" ] || continue
    [ $(( $(date +%s) - ${c%% *} )) -lt "$WD_S" ] && continue
    : > "$T/case"
    { echo "WATCHDOG: the case '${c#* }' was still running after ${WD_S}s. Processes:"
      ps -eo pid,ppid,etime,args 2>/dev/null | grep -F -e "$T" | grep -v "grep -F" | cut -c1-260 | head -40
      echo "--- jobs.log (last 15):"; tail -15 "$T/jobs.log" 2>/dev/null | cut -c1-220
      echo "--- claude-cost.log (last 5):"; tail -5 "$T/logs/claude-cost.log" 2>/dev/null | cut -c1-300; } >> "$T/wd.fired"
    # End the call that hangs (each process whose arguments name the scratch
    # tree), so the suite goes on and reports.
    for wp in $(ps -eo pid,args 2>/dev/null | grep -F -e "$T" | grep -v "grep -F" | awk '{ print $1 }'); do
      [ "$wp" = "$$" ] || [ "$wp" = "$BASHPID" ] || kill -TERM "$wp" 2>/dev/null
    done
  done ) &
WDP=$!
mkdir -p "$T/logs" "$T/locks" "$T/flags" "$T/state" "$T/bin" "$T/fakebin" "$T/.claude/projects/-work"
cat > "$T/budgets.json" <<'EOF'
{
  "_units": "input_toks + cache_read",
  "lanes": [
    {"lane":"id-exec","stage":"execute","project":"testproj","ceiling_tokens":2000000,
     "target_tokens":1000,"context_kill_tokens":1000000,"composition":[],
     "bounds":["[lane:context_kill] test fixture PENDING"]},
    {"lane":"id-review","stage":"review","project":"testproj","ceiling_tokens":2000000,
     "target_tokens":1000,"context_kill_tokens":1000000,"composition":[],
     "bounds":["[lane:context_kill] test fixture PENDING"]}
  ]
}
EOF
# The fake claude writes STUB_ENTRIES transcript entries (one every 0.2 s),
# then is STILL for STUB_STILL_S seconds (marker file hang.marker; 90 when not
# set, so a slow box has time for two meter polls), then ends.
# While still: STUB_TOUCH=tree changes a file in the cwd every 0.5 s,
# STUB_TOUCH=side makes a *.progress file beside the outfile larger,
# STUB_TOUCH=tokens writes one more transcript entry every 0.5 s.
# STUB_NO_TRANSCRIPT=1 writes no transcript at all (the meter cannot read).
cat > "$T/fakebin/claude" <<'EOF'
#!/bin/bash
sid=""; prev=""
for a in "$@"; do
  case "$prev" in --session-id|--resume) sid="$a" ;; esac
  prev="$a"
done
echo $$ > "$T_DIR/child.pid"
echo "claude $sid" >> "$T_DIR/claude-calls.log"
PROJ="$HOME/.claude/projects/-work"
mkdir -p "$PROJ"
n=0
entry() {
  n=$((n+1))
  [ -n "${STUB_NO_TRANSCRIPT:-}" ] && return 0
  printf '{"type":"assistant","uuid":"u-%s","timestamp":"2026-12-09T18:00:00Z","message":{"id":"msg_%s","model":"claude-fable-5-1","usage":{"input_tokens":100,"output_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n' "$n" "$n" >> "$PROJ/$sid.jsonl"
}
while [ "$n" -lt "${STUB_ENTRIES:-3}" ]; do entry; sleep 0.2; done
: > "$T_DIR/hang.marker"
i=0; lim=$(( ${STUB_STILL_S:-90} * 2 ))
while [ "$i" -lt "$lim" ]; do
  i=$((i+1))
  case "${STUB_TOUCH:-}" in
    tree)   echo "$i" > "$PWD/work-file.txt" ;;
    side)   echo "done file-$i" >> "$STUB_SIDE" ;;
    tokens) entry ;;
  esac
  sleep 0.5
done
printf '{"result":"CLEAN DONE","usage":{"input_tokens":50,"output_tokens":10,"cache_read_input_tokens":0,"cache_creation_input_tokens":0},"session_id":"%s","total_cost_usd":0.01}\n' "$sid"
EOF
cat > "$T/fakebin/timeout" <<'EOF'
#!/bin/bash
[ "${1:-}" = "--kill-after" ] && shift 2
case "${1:-}" in --kill-after=*) shift ;; esac
shift
exec "$@"
EOF
chmod +x "$T/fakebin/claude" "$T/fakebin/timeout"
for v in wget grok; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/net.log"\nexit 7\n' "$v" "$T" > "$T/fakebin/$v"
  chmod +x "$T/fakebin/$v"
done
# curl: a call to the jobs worker (jobs.invalid) is recorded in jobs.log and
# fails like an outage. Any other call is a vendor call (net.log).
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
case "\$*" in *jobs.invalid*) echo "curl \$*" >> "$T/jobs.log" ;; *) echo "curl \$*" >> "$T/net.log" ;; esac
exit 7
EOF
chmod +x "$T/fakebin/curl"; : > "$T/jobs.log"
# The real jobs client: bin/agent-call.sh loads it from \$HARNESS, and with it
# setting_get, the reader of the run_build.verify.* rows (the one sgp_run uses).
scratch_install_closure bin/jobs-client.sh "$T" >/dev/null || bad "A0: cannot install the closure of bin/jobs-client.sh"
# settings <json of key:value> [stale] — the settings cache setting_get reads.
settings() { jq -nc --argjson v "$1" --argjson fa "$([ -n "${2:-}" ] && echo 0 || date -u +%s)" '{fetched_at:$fa,values:$v,seeded:{}}' > "$T/state/settings-cache.json"; }
: > "$T/net.log"; : > "$T/claude-calls.log"
printf '#!/bin/bash\necho subscription\n' > "$T/bin/billing-mode.sh"; chmod +x "$T/bin/billing-mode.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/beat.sh"; chmod +x "$T/bin/beat.sh"
new_wt() { # new_wt <dir> — a git worktree with one commit
  mkdir -p "$1"
  git -C "$1" init -q 2>/dev/null
  printf 'base\n' > "$1/README.md"
  git -C "$1" add README.md && git -C "$1" -c user.email=t@t -c user.name=t commit -qm base
}
# run_call <outfile> <stage> <cwd> [env assignments...] ; echoes the rc.
# The clock (NP_NOW_FILE, the suite's clock seam) stands still until the fake
# claude is still, then jumps 10,000 s every second for as long as the call
# runs: two meter polls in a row that see the same fingerprint are then
# 10,000 s or more apart on the clock, past any window under that. CLK_STEP
# and CLK_JUMPS change the jump and limit the number of jumps. SET_ROWS is
# the settings cache of the call (default: no row); SET_STALE=1 makes it a
# stale cache, so each row read goes to the worker, which is down. No step
# waits a fixed time for another: a jump that comes before the fingerprint is
# stable only moves the start of the idle time, and the next jump ends it.
run_call() {
  local out="$1" stage="$2" cwd="$3" j; shift 3
  # After a call that did not end, no further call is made: the suite reports.
  [ ! -e "$T/wd.fired" ] || { echo 98; return 0; }
  rm -f "$out" "$out".* "$T/child.pid" "$T/hang.marker"
  echo "$(date +%s) $stage $out" > "$T/case"
  date -u +%s > "$T/clock"
  local step="${CLK_STEP:-10000}" jumps="${CLK_JUMPS:-0}" rows="${SET_ROWS:-}"
  [ -n "$rows" ] || rows='{}'
  settings "$rows" "${SET_STALE:-}"
  ( n=0; while [ ! -e "$T/hang.marker" ] && [ "$n" -lt 300 ]; do sleep 0.1; n=$((n+1)); done
    n=0
    while { [ "$jumps" = 0 ] || [ "$n" -lt "$jumps" ]; } && [ -d "$T" ] && kill -0 "$$" 2>/dev/null; do n=$((n+1)); echo $(( $(cat "$T/clock") + step )) > "$T/clock.tmp" && mv -f "$T/clock.tmp" "$T/clock"; sleep 1; done ) &
  j=$!
  ( cd "$cwd" || exit 99
    export PATH="$T/fakebin:$PATH" HARNESS="$T" HOME="$T" T_DIR="$T" NP_NOW_FILE="$T/clock" \
           CONTEXT_BUDGETS="$T/budgets.json" CONTEXT_KILL_POLL_S=1 \
           HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.invalid JOBS_RETRIES=0 \
           COST_TRANSCRIPT_ROWS=1 CALL_GUARD=0 LADDER_TIER2_GROK=0 EXECUTE_NO_WRITE_STOP_MIN=0 EXECUTE_NO_WRITE_STOP_CEILING_PCT=0
    unset AGENT_CALL_TICKET AGENT_CALL_FP COST_KEY HARNESS_TICKET NP_NOW SESSION_IDLE_STOP_S SESSION_IDLE_FLOOR_MARGIN_S SESSION_IDLE_CHECK_POLLS HARNESS_SUITE_PROGRESS_FILE JOB_ID
    env "$@" bash "$DIR/bin/agent-call.sh" "$stage" testproj claude-fable-5-1 120 "$out" "$stage $out" \
      >/dev/null 2>&1 )
  local rc=$?
  : > "$T/case"
  kill "$j" 2>/dev/null; wait "$j" 2>/dev/null
  echo "$rc"
}
child_alive() { local p; p=$(cat "$T/child.pid" 2>/dev/null) || return 1; [ -n "$p" ] && kill -0 "$p" 2>/dev/null; }
col() { cut -d, -f"$2" <<<"$1"; }
calls() { local c; c=$(grep -c "^claude " "$T/claude-calls.log" 2>/dev/null); echo "${c:-0}"; }

# A1: a review session that is still: stopped.
: > "$T/logs/ALERTS.log"; : > "$T/logs/failovers.log"; : > "$T/logs/cost.csv"; : > "$T/logs/claude-cost.log"
new_wt "$T/wt1"; mkdir -p "$T/b1"
RC=$(run_call "$T/b1/review-run.txt" review "$T/wt1" JOB_ID=job-idle-1)
ID=$(cat "$T/b1/review-run.txt.idle" 2>/dev/null)
[[ "$ID" == "rule=idle idle_s="*" window=2400 "*" wrote=0 session="* ]] && ok || bad "A1: a still session gets \$OUT.idle with rule=idle and the default window 2400: '${ID:-<none>}'"
[ "$RC" = 143 ] && ok || bad "A1b: the idle stop is rc 143, got $RC"
child_alive && bad "A1c: the fake claude is still running after the stop" || ok
[[ "$(tail -1 "$T/b1/review-run.txt" 2>/dev/null)" == "SESSION IDLE: review/testproj"* ]] && ok || bad "A1d: \$OUT's last line is the SESSION IDLE: notice: $(tail -1 "$T/b1/review-run.txt" 2>/dev/null)"
ROW=$(grep ',review,claude,' "$T/logs/cost.csv" 2>/dev/null | tail -1)
case "$(col "$ROW" 24)" in *session-idle:idle_s=*:window=2400*) ok ;; *) bad "A1e: the cost row note is '$(col "$ROW" 24)', want session-idle:idle_s=…:window=2400" ;; esac
[ "$(col "$ROW" 18)" = killed ] && ok || bad "A1f: the cost row source is '$(col "$ROW" 18)', want killed"
grep -q 'retrying as' "$T/logs/failovers.log" && bad "A1g: the stopped session was retried on another model" || ok
grep -q 'one retry on the SAME lane' "$T/logs/failovers.log" && bad "A1h: the stop was treated as an external kill and retried" || ok
grep -q 'session idle stop' "$T/logs/failovers.log" && grep -q 'SESSION IDLE:' "$T/logs/failovers.log" && ok || bad "A1i: failovers.log records the policy stop: $(cat "$T/logs/failovers.log")"
[ "$(calls)" = 1 ] && ok || bad "A1j: exactly one claude call (no escalation, no failover), got $(calls)"
[ ! -s "$T/net.log" ] && ok || bad "A1k: no vendor call left the box: $(cat "$T/net.log")"
[ "$(grep -c 'effective idle window' "$T/logs/claude-cost.log")" = 0 ] && ok || bad "A1l: the default is above the floor, so no line says the window was raised: $(cat "$T/logs/claude-cost.log")"
grep -F '/api/jobs/job-idle-1/events' "$T/jobs.log" > "$T/ev.txt"
grep -qF 'SESSION_IDLE_STOP' "$T/ev.txt" && ! grep -qF 'BUDGET_STOP' "$T/jobs.log" && ok \
  || bad "A1n: the job event of an idle stop is SESSION_IDLE_STOP and no BUDGET_STOP goes to the worker: $(cut -c1-400 "$T/ev.txt")"
grep -q 'BUDGET STOP' "$T/logs/ALERTS.log" && bad "A1m: an idle stop wrote a BUDGET STOP alert" || ok
# A2: an execute session that wrote a file and then is still: stopped, wrote=1.
: > "$T/claude-calls.log"
new_wt "$T/wt2"; mkdir -p "$T/b2"; printf 'early work\n' > "$T/wt2/early.txt"
RC=$(run_call "$T/b2/execute-run.txt" execute "$T/wt2" STUB_ENTRIES=4 SESSION_IDLE_STOP_S=1800 SESSION_IDLE_FLOOR_MARGIN_S=900)
ID=$(cat "$T/b2/execute-run.txt.idle" 2>/dev/null)
[ "$RC" = 143 ] && [[ "$ID" == "rule=idle "* ]] && [ ! -e "$T/b2/execute-run.txt.noprogress" ] && ok \
  || bad "A2: an execute session is armed too: rc 143 (the rc the BH-9123 relaunch loop takes) and no no-progress marker: rc=$RC '$ID'"
[[ "$ID" == *" window=2700 "* ]] && [ "$(grep -c 'effective idle window is 2700s' "$T/logs/claude-cost.log")" = 1 ] && ok \
  || bad "A2b: a row value under the floor (1800, margin row 900) runs as 2700 and one log line states it: '$ID' $(cat "$T/logs/claude-cost.log")"
# A3: tokens that grow are activity.
: > "$T/claude-calls.log"
new_wt "$T/wt3"; mkdir -p "$T/b3"
RC=$(run_call "$T/b3/review-run.txt" review "$T/wt3" STUB_TOUCH=tokens STUB_STILL_S=9)
[ "$RC" = 0 ] && [ ! -e "$T/b3/review-run.txt.idle" ] && has "$T/b3/review-run.txt" "CLEAN DONE" && ok || bad "A3: a session whose context tokens grow is not stopped: rc=$RC $(cat "$T/b3/review-run.txt.idle" 2>/dev/null)"
# A4: only the tree changes (a long tool run that writes files).
new_wt "$T/wt4"; mkdir -p "$T/b4"
RC=$(run_call "$T/b4/review-run.txt" review "$T/wt4" STUB_TOUCH=tree STUB_STILL_S=9)
[ "$RC" = 0 ] && [ ! -e "$T/b4/review-run.txt.idle" ] && ok || bad "A4: a session whose worktree changes is not stopped: rc=$RC $(cat "$T/b4/review-run.txt.idle" 2>/dev/null)"
# A5: no new message, no tree change, the suite progress file grows.
new_wt "$T/wt5"; mkdir -p "$T/b5"
RC=$(run_call "$T/b5/review-run.txt" review "$T/wt5" STUB_TOUCH=side STUB_SIDE="$T/b5/harness-suite.txt.progress" STUB_STILL_S=9)
[ "$RC" = 0 ] && [ ! -e "$T/b5/review-run.txt.idle" ] && ok || bad "A5: a session that waits on a suite run whose progress file grows is not stopped: rc=$RC $(cat "$T/b5/review-run.txt.idle" 2>/dev/null)"
new_wt "$T/wt5b"; mkdir -p "$T/b5b" "$T/far"
RC=$(run_call "$T/b5b/review-run.txt" review "$T/wt5b" STUB_TOUCH=side STUB_SIDE="$T/far/suite.progress" HARNESS_SUITE_PROGRESS_FILE="$T/far/suite.progress" STUB_STILL_S=9)
[ "$RC" = 0 ] && [ ! -e "$T/b5b/review-run.txt.idle" ] && ok || bad "A5b: the same for the file HARNESS_SUITE_PROGRESS_FILE names, outside the build dir: rc=$RC"
# A6: a meter read that fails is activity: no stop, one UNMETERED line.
: > "$T/logs/claude-cost.log"
new_wt "$T/wt6"; mkdir -p "$T/b6"
RC=$(run_call "$T/b6/review-run.txt" review "$T/wt6" STUB_NO_TRANSCRIPT=1 STUB_STILL_S=9)
[ "$RC" = 0 ] && [ ! -e "$T/b6/review-run.txt.idle" ] && [ "$(grep -c 'UNMETERED' "$T/logs/claude-cost.log")" = 1 ] && ok \
  || bad "A6: a session the meter cannot read is not stopped, and one UNMETERED line says so: rc=$RC $(cat "$T/logs/claude-cost.log")"
# A7: the row value 0 turns the stop off.
new_wt "$T/wt7"; mkdir -p "$T/b7"
RC=$(run_call "$T/b7/review-run.txt" review "$T/wt7" SESSION_IDLE_STOP_S=0 STUB_STILL_S=9)
[ "$RC" = 0 ] && [ ! -e "$T/b7/review-run.txt.idle" ] && ok || bad "A7: SESSION_IDLE_STOP_S=0 is off: rc=$RC"
# A8: a cwd that is not a git worktree is not armed.
mkdir -p "$T/notgit" "$T/b8"
RC=$(run_call "$T/b8/review-run.txt" review "$T/notgit" STUB_STILL_S=9)
[ "$RC" = 0 ] && [ ! -e "$T/b8/review-run.txt.idle" ] && ok || bad "A8: a session outside a git worktree is not armed: rc=$RC"
# A9..A11: the floor is read from the settings rows through the real
# bin/agent-call.sh (the jobs client's setting_get), with the project override.
# The clock jumps 2,400 s at a time. With no row the default window is 2,400 s
# and the session is stopped. With the project row
# run_build.verify.suite_stall_cpu_only_s.testproj = 7200 the same session, with
# 3 jumps (7,200 s of no activity), is NOT stopped; with more it is stopped at
# the floor of 7,500 s.
PROW='{"run_build.verify.suite_stall_cpu_only_s.testproj":"7200"}'
new_wt "$T/wt9"; mkdir -p "$T/b9"
RC=$(CLK_STEP=2400 run_call "$T/b9/review-run.txt" review "$T/wt9")
ID=$(cat "$T/b9/review-run.txt.idle" 2>/dev/null)
[ "$RC" = 143 ] && [[ "$ID" == *" window=2400 "* ]] && ok || bad "A9: no project row, jumps of 2,400 s: stopped at the default window 2400: rc=$RC '$ID'"
: > "$T/logs/claude-cost.log"
new_wt "$T/wt10"; mkdir -p "$T/b10"
RC=$(CLK_STEP=2400 CLK_JUMPS=3 SET_ROWS="$PROW" run_call "$T/b10/review-run.txt" review "$T/wt10" STUB_STILL_S=14)
[ "$RC" = 0 ] && [ ! -e "$T/b10/review-run.txt.idle" ] && has "$T/b10/review-run.txt" "CLEAN DONE" && ok \
  || bad "A10: with the project row 7200 a session with 7,200 s of no activity is NOT stopped (the window is 7,500 s, not 2,400 s): rc=$RC $(cat "$T/b10/review-run.txt.idle" 2>/dev/null)"
[ "$(grep -c 'effective idle window is 7500s' "$T/logs/claude-cost.log")" = 1 ] && ok || bad "A10b: one log line states the effective window 7500: $(cat "$T/logs/claude-cost.log")"
new_wt "$T/wt11"; mkdir -p "$T/b11"
RC=$(SET_ROWS="$PROW" run_call "$T/b11/review-run.txt" review "$T/wt11")
ID=$(cat "$T/b11/review-run.txt.idle" 2>/dev/null)
[ "$RC" = 143 ] && [[ "$ID" == *" window=7500 "* ]] && ok || bad "A11: with the project row the session is stopped at the floor 7500: rc=$RC '$ID'"
# A12: the settings read fails (stale cache, the worker is down): a doubt is
# no stop. The session runs to its end and one log line says the stop is off.
: > "$T/logs/claude-cost.log"
new_wt "$T/wt12"; mkdir -p "$T/b12"
RC=$(SET_STALE=1 run_call "$T/b12/review-run.txt" review "$T/wt12" STUB_STILL_S=9)
[ "$RC" = 0 ] && [ ! -e "$T/b12/review-run.txt.idle" ] && ok || bad "A12: a settings read that fails turns the idle stop off for the call: rc=$RC $(cat "$T/b12/review-run.txt.idle" 2>/dev/null)"
[ "$(grep -c 'session idle stop is OFF for this call' "$T/logs/claude-cost.log")" = 1 ] && has "$T/logs/claude-cost.log" "the settings read failed" && ok \
  || bad "A12b: one log line says the stop is off and why: $(cat "$T/logs/claude-cost.log")"
kill "$WDP" 2>/dev/null; wait "$WDP" 2>/dev/null
[ ! -e "$T/wd.fired" ] && ok || bad "A99: a call did not end by itself: $(cat "$T/wd.fired")"

# ══ K: the real CC() ════════════════════════════════════════════════════════
python3 - "$DIR/bin/lib/rb/plan.sh" "$T/cc.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
start = src.index("CC() { # CC <stage>")
end = src.index("\n}\n", start) + len("\n}\n")
open(sys.argv[2], "w").write(src[start:end])
PY
[ -s "$T/cc.sh" ] && ok || bad "K0: could not extract CC()"
mkdir -p "$T/h/bin"
# The fake agent-call: call n ends on an idle stop (rc 143, $out.idle) while
# n <= AC_IDLE_CALLS, else rc 0. It writes a new file in the cwd while
# n <= AC_WRITE_CALLS, and a step milestone row on call AC_STEP_ON. Call
# AC_REFUSE_ON is refused before a session starts (rc 74). AC_NO_RM: the call
# does not delete an old marker (a call that never reaches a claude attempt).
cat > "$T/h/bin/agent-call.sh" <<'STUB'
#!/bin/bash
out="$5"; echo "$1" >> "$K_SINK/ac.log"
n=$(grep -c . "$K_SINK/ac.log")
[ -n "${AC_NO_RM:-}" ] || rm -f "$out.idle"
if [ "$n" = "${AC_REFUSE_ON:-x}" ]; then echo "AGENT_CALL_REFUSED call-guard repeat fp" > "$out"; exit 74; fi
[ "$n" -le "${AC_WRITE_CALLS:-0}" ] && echo "work $n" > "$PWD/work-$n.txt"
[ "$n" = "${AC_STEP_ON:-x}" ] && printf '900\treview\tstep\tBH-3 step 1/2\n' >> "$BUILD/milestones.tsv"
if [ "$n" -le "${AC_IDLE_CALLS:-0}" ]; then
  echo "rule=idle idle_s=2200 window=2100 total=5 calls=3 wrote=0 session=s-$n" > "$out.idle"; echo "partial" > "$out"; exit 143
fi
echo "done" > "$out"; exit 0
STUB
chmod +x "$T/h/bin/agent-call.sh"
# cck <name> <stage> [VAR=VAL ...] -> runs CC once in a new worktree; CC's rc in $T/k/<name>/returned
cck() {
  local nm="$1" st="$2" k="$T/k/$1"; shift 2
  mkdir -p "$k/build"; new_wt "$k/wt"; : > "$k/build/pipeline.log"
  printf '0\t%s\tbase\tsteps=0 tree=x\n' "$st" > "$k/build/milestones.tsv"
  [ -z "${K_PRE:-}" ] || echo "rule=idle idle_s=9 window=9 total=1 calls=1 wrote=0 session=old" > "$k/build/$st-run.txt.idle"
  ( cd "$k/wt" && export BUILD="$k/build" HARNESS="$T/h" K_SINK="$k" "$@" && bash -c '
      set -uo pipefail
      PROJECT=tproj; KEY=BH-3; CG_ORIENT=x; ST="$2"
      STAMP() { echo now; }
      BB() { echo "$*" >> "$K_SINK/bb.log"; }
      RESULT() { echo "$*" >> "$K_SINK/result"; }
      CKPT_ON() { return 0; }
      CKPT_RUN() { echo "$1 after-call-$(grep -c . "$K_SINK/ac.log")" >> "$K_SINK/ckpt.log"
        git add -A >/dev/null 2>&1; git -c user.email=t@t -c user.name=t commit -qm "wip: checkpoint $1" >/dev/null 2>&1; return 0; }
      . "$1"
      CC "$ST" model 60 "$BUILD/$ST-run.txt" PROMPT
      echo "returned $?" > "$K_SINK/returned"' _ "$T/cc.sh" "$st" ) >/dev/null 2>&1
}
kn() { local c; c=$(grep -c . "$T/k/$1/ac.log" 2>/dev/null); echo "${c:-0}"; }
kr() { cat "$T/k/$1/returned" 2>/dev/null; }
cck k1 review AC_IDLE_CALLS=1 AC_WRITE_CALLS=1
[ "$(kn k1)" = 2 ] && [ "$(kr k1)" = "returned 0" ] && ok || bad "K1: an idle stop in review calls the same stage again and the build goes on: calls=$(kn k1) $(kr k1)"
[ "$(cat "$T/k/k1/ckpt.log" 2>/dev/null)" = "idle-stop-review after-call-1" ] && [ -z "$(git -C "$T/k/k1/wt" status --porcelain)" ] && ok \
  || bad "K1b: the work so far is checkpointed before the second call: $(cat "$T/k/k1/ckpt.log" 2>/dev/null)"
has "$T/k/k1/build/pipeline.log" "review SESSION IDLE stop (rule=idle idle_s=2200" && has "$T/k/k1/build/pipeline.log" "the same stage is called again (call 2)" && ok \
  || bad "K1c: one pipeline.log line names the idle stop and the second call: $(cat "$T/k/k1/build/pipeline.log")"
[ "$(sort -u "$T/k/k1/ac.log")" = review ] && ok || bad "K1d: both calls are the same stage"
cck k2 review AC_IDLE_CALLS=9
[ "$(kn k2)" = 2 ] && [ "$(kr k2)" = "returned 143" ] && ok || bad "K2: two idle stops in a row with the same tree and no new strong milestone: 2 calls, the rc is returned, no third call: calls=$(kn k2) $(kr k2)"
has "$T/k/k2/build/pipeline.log" "SESSION IDLE again with the same tree and no new strong milestone" && ok || bad "K2b: the log says why no further call is made: $(cat "$T/k/k2/build/pipeline.log")"
[ ! -e "$T/k/k2/result" ] && ok || bad "K2c: CC writes no RESULT for it (the stage's own path decides): $(cat "$T/k/k2/result" 2>/dev/null)"
cck k3 fix AC_IDLE_CALLS=9 AC_WRITE_CALLS=3
[ "$(kn k3)" = 4 ] && [ "$(kr k3)" = "returned 143" ] && ok || bad "K3: a tree that changed between two idle stops is progress (calls 2, 3 and 4 are made), and the first stop with no change ends it: calls=$(kn k3) $(kr k3)"
cck k4 review AC_IDLE_CALLS=9 AC_STEP_ON=2
[ "$(kn k4)" = 3 ] && [ "$(kr k4)" = "returned 143" ] && ok || bad "K4: a new strong milestone between two idle stops is progress (a third call is made): calls=$(kn k4) $(kr k4)"
cck k5 execute AC_IDLE_CALLS=9
[ "$(kn k5)" = 1 ] && [ "$(kr k5)" = "returned 143" ] && [ ! -e "$T/k/k5/ckpt.log" ] && ok || bad "K5: the execute run is not called again here (its BH-9123 relaunch loop takes the rc 143): calls=$(kn k5) $(kr k5)"
cck k6 review
[ "$(kn k6)" = 1 ] && [ "$(kr k6)" = "returned 0" ] && [ ! -e "$T/k/k6/ckpt.log" ] && ok || bad "K6: a call with no idle marker is one call, as before: calls=$(kn k6) $(kr k6)"
K_PRE=1 cck k8 review AC_NO_RM=1
[ "$(kn k8)" = 1 ] && [ "$(kr k8)" = "returned 0" ] && [ ! -e "$T/k/k8/ckpt.log" ] && [ ! -e "$T/k/k8/build/review-run.txt.idle" ] && ok \
  || bad "K8: a marker an earlier call left on the outfile starts no checkpoint and no second call: calls=$(kn k8) $(kr k8)"
cck k9 review AC_IDLE_CALLS=1 AC_NO_RM=1 AC_REFUSE_ON=2
[ "$(kn k9)" = 2 ] && [ "$(kr k9)" = "returned 74" ] && [ "$(grep -c . "$T/k/k9/ckpt.log")" = 1 ] && ok \
  || bad "K9: the second call is refused before a session (rc 74, the call guard's answer): the stage gets 74, the old marker starts no third call: calls=$(kn k9) $(kr k9)"
# The execute relaunch loop names the idle stop in its log line.
grep -q 'execute-run.txt.idle' "$DIR/bin/lib/rb/execute.sh" && ok || bad "K7: bin/lib/rb/execute.sh does not name the idle stop in its relaunch line"

# K10: a caller that drops the output passes /dev/null as the outfile. The
# marker removal must not touch /dev/null.idle (the merge-queue trace gate
# counted 5 such deletes outside a temp root on 2026-12-10).
K10N=$(grep -c 'rm -f "\$out\.idle"' "$DIR/bin/lib/rb/plan.sh"); K10G=$(grep 'rm -f "\$out\.idle"' "$DIR/bin/lib/rb/plan.sh" | grep -c 'case "\$out" in /dev/\*) ;;')
[ "$K10N" -ge 1 ] && [ "$K10N" = "$K10G" ] && ok || bad "K10: every marker removal in bin/lib/rb/plan.sh skips an outfile under /dev ($K10G of $K10N)"
echo "session-idle-stop.bh-11583: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
