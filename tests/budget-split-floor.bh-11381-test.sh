#!/bin/bash
# tests/budget-split-floor.bh-11381-test.sh — BH-11381: the execute call cap
# must never be under the split session limit.
#
# THE INCIDENT. A split execute runs up to 8 sessions
# (lib.execute-steps.execute_step_max_sessions), one `execute` call each. The
# row budget.stage.execute.max_calls is 6. So a split of 7 or 8 sessions was
# refused at call 7 with a terminal BUILD_REFUSED BUDGET_STOP, after 6 good
# step commits (37 builds on 2026-12-02).
#
#   F1-F6  the split floor on the execute max_calls cap (row + N)
#   N1-N4  where the floor does not engage
#   V1-V3  the verdict line names sessions done of N and the row
#   M1-M2  max_usd and max_tokens still end a split build
#   R1     the real es_run with a stub CC that asks the real bs_gate: a split
#          of 8 sessions under a row of 6 reaches session 8
#   L1-L6  bin/budget-session-lint.sh on a settings pair
#
# Each case seeds its own build dir under $T. No vendor is called.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/budget-split-floor.bh-11381-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LIB="$DIR/bin/lib/budget-stop.sh"
LINT="$DIR/bin/budget-session-lint.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
unset EXECUTE_STEP_MAX_SESSIONS AGENT_CALL_LANE HARNESS_SECRET JOBS_URL
export HOME="$T/home"; mkdir -p "$HOME"

HDR="ts,host,project,stage,runner,model,rc,duration_s,input_toks,output_toks,cache_read,cache_write,cost_usd,billing_mode,auth_fp,auth_account,session_id,row_source,result_usd,ticket,job_id,pr,run_id,note,lane_id,guard_fp"
# row <stage> <cost_usd> [in,out,cr,cw] — one cost.csv row in the writer's column order
row() { printf '2026-12-04T00:00:00Z,box,testproj,%s,claude,fixture-model,0,1,%s,%s,subscription,fp,acct,sid,envelope,,,,,,fly-pool,\n' "$1" "${3:-10,2,0,0}" "$2"; }
settings() { mkdir -p "$T/state"; jq -nc --argjson v "$1" --argjson fa "$(date -u +%s)" '{fetched_at:$fa,values:$v,seeded:{}}' > "$T/state/settings-cache.json"; }
mkdir -p "$T/bin" "$T/logs" "$T/flags" "$T/builds"

# bdir <name> <exec-rows> [header...] — a fresh build dir $T/builds/<name> with
# <exec-rows> execute cost rows and one execute-steps-all.txt line per header
# argument ("1..8", or "junk" for a line es_run never writes). No header
# argument = a whole (unsplit) build. Prints the dir.
bdir() {
  local d="$T/builds/$1" n="$2" i h; shift 2
  scratch_rm "$d" >/dev/null 2>&1; mkdir -p "$d"
  { echo "$HDR"; for i in $(seq 1 "$n"); do row execute 0.10; done; } > "$d/cost.csv"
  for h in "$@"; do
    if [ "$h" = junk ]; then printf '=== execute steps attempt: garbled ===\n' >> "$d/execute-steps-all.txt"
    else printf '=== execute steps attempt: sessions %s..%s of plan pdeadbeef ===\n' "${h%..*}" "${h#*..}" >> "$d/execute-steps-all.txt"; fi
    printf 'output of a step\n=== end of execute step 1 of %s (rc=0) ===\n' "${h#*..}" >> "$d/execute-steps-all.txt"
  done
  printf '%s' "$d"
}
# steprows <dir> <N> <done> — execute-steps.txt rows s=1..done, rc 0, committed.
steprows() { local s; for s in $(seq 1 "$3"); do printf '%s\t%s\t%s\t%s\t0\tcommitted\tabcdef012345\t60\n' "$s" "$2" "$s" "$s" >> "$1/execute-steps.txt"; done; }
# check <stage> <dir> — "rc|BS_LINE" of the real bs_check.
check() { HARNESS="$T" bash -c '. "$1"; bs_check testproj "$2" "$3"; echo "$?|$BS_LINE"' _ "$LIB" "$1" "$2" 2>/dev/null; }
rcof() { printf '%s' "${1%%|*}"; }
lineof() { printf '%s' "${1#*|}"; }

[ -r "$LIB" ] && ok || { bad "0 missing $LIB"; echo "budget-split-floor: $PASS passed, $FAIL failed"; exit 1; }

# =============================================================================
# F. the floor
# =============================================================================
settings '{"budget.stage.execute.max_calls":"6"}'
# F1 — the incident: split 1..8, 6 execute calls already, row 6 -> call 7 allowed.
D=$(bdir f1 6 1..8)
R=$(check execute "$D")
[ "$(rcof "$R")" = 0 ] && ok || bad "F1 split 1..8, 6 calls, row 6: bs_check must allow call 7, got rc=$(rcof "$R") line='$(lineof "$R")'"
[ -e "$D/BUDGET_STOP" ] && bad "F1 BUDGET_STOP written at call 7 of a split of 8" || ok

# F2 — the prod pair: cap 6 + 8 = 14. 13 calls allowed, 14 refused.
D=$(bdir f2a 13 1..8)
R=$(check execute "$D")
[ "$(rcof "$R")" = 0 ] && ok || bad "F2 13 calls under cap 14 must allow, got '$R'"
D=$(bdir f2b 14 1..8)
R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && ok || bad "F2 14 calls at cap 14 must refuse, got '$R'"
grep -q ' max_calls=14 ' <<<"$(lineof "$R") " && ok || bad "F2 line must carry max_calls=14: '$(lineof "$R")'"
grep -q ' max_calls_row=6\( \|$\)' <<<"$(lineof "$R")" && ok || bad "F2 line must carry max_calls_row=6: '$(lineof "$R")'"
grep -q '^budget_stop execute max_calls calls=14 ' <<<"$(lineof "$R")" && ok || bad "F2 line prefix changed: '$(lineof "$R")'"

# F3 — a split of 3 sessions: cap 6 + 3 = 9.
D=$(bdir f3a 8 1..3); R=$(check execute "$D")
[ "$(rcof "$R")" = 0 ] && ok || bad "F3 split of 3, 8 calls: want allow (cap 9), got '$R'"
D=$(bdir f3b 9 1..3); R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && grep -q ' max_calls=9 ' <<<"$(lineof "$R")" && ok || bad "F3 split of 3, 9 calls: want refuse at max_calls=9, got '$R'"

# F4 — two attempts in one dir: the newest header wins (5..8 -> N = 8).
D=$(bdir f4a 13 1..3 5..8); R=$(check execute "$D")
[ "$(rcof "$R")" = 0 ] && ok || bad "F4 headers 1..3 then 5..8, 13 calls: want allow (cap 14), got '$R'"
D=$(bdir f4b 14 1..3 5..8); R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && grep -q ' max_calls=14 ' <<<"$(lineof "$R")" && ok || bad "F4 14 calls: want refuse at max_calls=14, got '$R'"

# F5 — a header es_run never writes: N falls to the knob fallback 8, and the
# corrupt read never becomes a terminal stop of its own.
D=$(bdir f5a 13 junk); R=$(check execute "$D")
[ "$(rcof "$R")" = 0 ] && ok || bad "F5 corrupt header, 13 calls: want allow (fallback N 8, cap 14), got '$R'"
[ -e "$D/BUDGET_STOP" ] && bad "F5 a corrupt header wrote BUDGET_STOP: $(head -1 "$D/BUDGET_STOP")" || ok
D=$(bdir f5b 14 junk); R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && grep -q ' max_calls=14 ' <<<"$(lineof "$R")" && ok || bad "F5 corrupt header, 14 calls: want refuse at 14, got '$R'"
# The knob env is the fallback when it is set (the row's own env name).
D=$(bdir f5c 10 junk)
R=$(EXECUTE_STEP_MAX_SESSIONS=4 check execute "$D")
[ "$(rcof "$R")" = 1 ] && grep -q ' max_calls=10 ' <<<"$(lineof "$R")" && ok || bad "F5 corrupt header, EXECUTE_STEP_MAX_SESSIONS=4: want cap 10, got '$R'"

# F6 — only the _default row (12) with a split of 8: cap 20.
settings '{"budget.stage._default.max_calls":"12"}'
D=$(bdir f6a 19 1..8); R=$(check execute "$D")
[ "$(rcof "$R")" = 0 ] && ok || bad "F6 _default 12, split 8, 19 calls: want allow (cap 20), got '$R'"
D=$(bdir f6b 20 1..8); R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && grep -q ' max_calls=20 ' <<<"$(lineof "$R")" && grep -q 'max_calls_row=12' <<<"$(lineof "$R")" \
  && ok || bad "F6 _default 12, split 8, 20 calls: want refuse at max_calls=20 max_calls_row=12, got '$R'"

# =============================================================================
# N. where the floor does not engage
# =============================================================================
settings '{"budget.stage.execute.max_calls":"6","budget.stage.fix.max_calls":"6"}'
# N1 — stage fix with a split file present: cap 6.
D=$(bdir n1 0 1..8)
{ echo "$HDR"; for i in 1 2 3 4 5 6; do row fix 0.10; done; } > "$D/cost.csv"
R=$(check fix "$D")
[ "$(rcof "$R")" = 1 ] && grep -q ' max_calls=6 ' <<<"$(lineof "$R")" && ok || bad "N1 stage fix with a split file, 6 calls: want refuse at max_calls=6, got '$R'"
grep -q 'max_calls_row\|sessions_done' <<<"$(lineof "$R")" && bad "N1 a fix line must carry no split field: '$(lineof "$R")'" || ok
# N2 — a whole execute build (no execute-steps-all.txt): cap 6.
D=$(bdir n2 6); R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && grep -q ' max_calls=6 ' <<<"$(lineof "$R")" && ok || bad "N2 whole build, 6 calls: want refuse at max_calls=6, got '$R'"
# N3 — row off: unarmed, stays unarmed.
settings '{"budget.stage.execute.max_calls":"off"}'
D=$(bdir n3 50 1..8); R=$(check execute "$D")
[ "$(rcof "$R")" = 0 ] && ok || bad "N3 row off, 50 calls: want allow, got '$R'"
# N4 — row 0: refuse everything, the floor never turns it into an allow.
settings '{"budget.stage.execute.max_calls":"0"}'
D=$(bdir n4 0 1..8); R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && grep -q ' max_calls=0 ' <<<"$(lineof "$R")" && ok || bad "N4 row 0, 0 calls: want refuse at max_calls=0, got '$R'"
# N5 — a stage whose name only starts with execute: exact match only.
settings '{"budget.stage._default.max_calls":"6"}'
D=$(bdir n5 0 1..8)
{ echo "$HDR"; for i in 1 2 3 4 5 6; do row executeX 0.10; done; } > "$D/cost.csv"
R=$(check executeX "$D")
[ "$(rcof "$R")" = 1 ] && grep -q ' max_calls=6 ' <<<"$(lineof "$R")" && ok || bad "N5 stage executeX: want refuse at 6, got '$R'"

# =============================================================================
# V. the verdict line
# =============================================================================
settings '{"budget.stage.execute.max_calls":"6"}'
# The alert path is the real bin/alert-line.sh, so V1 can count alert lines.
cp "$DIR/bin/alert-line.sh" "$T/bin/alert-line.sh" 2>/dev/null && chmod +x "$T/bin/alert-line.sh"
: > "$T/logs/ALERTS.log"
# V1 — a split stopped at 14 calls after 6 committed steps.
D=$(bdir v1 14 1..8); steprows "$D" 8 6
R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && ok || bad "V1 want refuse, got '$R'"
L1=$(head -1 "$D/BUDGET_STOP" 2>/dev/null)
grep -q ' sessions_done=6/8$' <<<"$L1" && ok || bad "V1 BUDGET_STOP line 1 must end sessions_done=6/8: '$L1'"
grep -q ' max_calls_row=6 ' <<<"$L1" && ok || bad "V1 BUDGET_STOP line 1 must carry max_calls_row=6: '$L1'"
[ "$(awk '{print $2}' <<<"$L1")" = execute ] && ok || bad "V1 field 2 (bs_trip's stage read) is not the stage: '$L1'"
# A second check on the stopped dir: one marker, one alert.
check execute "$D" >/dev/null
[ "$(grep -c 'budget-stop' "$T/logs/ALERTS.log" 2>/dev/null)" = 1 ] && ok || bad "V1 want exactly 1 budget-stop alert line, got $(grep -c 'budget-stop' "$T/logs/ALERTS.log" 2>/dev/null)"
# A failed row (es_run writes it with rc 0 when the step commit fails) and a
# partial row do not count as done; a row of another N does not either.
D=$(bdir v1b 14 1..8); steprows "$D" 8 3
printf '4\t8\t4\t4\t0\tfailed\tabcdef012345\t60\n' >> "$D/execute-steps.txt"
printf '4\t8\t4\t4\t143\tpartial\tabcdef012345\t60\n' >> "$D/execute-steps.txt"
printf '9\t9\t9\t9\t0\tcommitted\tabcdef012345\t60\n' >> "$D/execute-steps.txt"
R=$(check execute "$D")
grep -q ' sessions_done=3/8$' <<<"$(lineof "$R")" && ok || bad "V1b want sessions_done=3/8: '$(lineof "$R")'"
# All 8 done: no sessions_done field.
D=$(bdir v1c 14 1..8); steprows "$D" 8 8
R=$(check execute "$D")
grep -q 'sessions_done' <<<"$(lineof "$R")" && bad "V1c all 8 done: no sessions_done field wanted: '$(lineof "$R")'" || ok
# A resume attempt 5..8 with no row yet: done = 4.
D=$(bdir v1d 14 5..8)
R=$(check execute "$D")
grep -q ' sessions_done=4/8$' <<<"$(lineof "$R")" && ok || bad "V1d resume 5..8 with no row: want sessions_done=4/8: '$(lineof "$R")'"
# V2 — a whole build's line has no split field.
D=$(bdir v2 6); R=$(check execute "$D")
grep -q 'sessions_done\|max_calls_row' <<<"$(lineof "$R")" && bad "V2 a whole build's line carries a split field: '$(lineof "$R")'" || ok
# V3 — the bs_gate path (agent-call) writes the same fields.
D=$(bdir v3 14 1..8); steprows "$D" 8 6
R=$(HARNESS="$T" bash -c '. "$1"; bs_gate testproj execute "$2"; echo "$?|$BS_LINE"' _ "$LIB" "$D/execute-step-7-run.txt" 2>/dev/null)
[ "$(rcof "$R")" = 1 ] && ok || bad "V3 bs_gate at 14 calls: want rc 1, got '$R'"
grep -q ' max_calls=14 .* max_calls_row=6 sessions_done=6/8$' <<<"$(lineof "$R")" && ok || bad "V3 bs_gate line: '$(lineof "$R")'"
grep -q 'sessions_done=6/8' "$D/BUDGET_STOP" 2>/dev/null && ok || bad "V3 BUDGET_STOP from bs_gate lacks sessions_done=6/8"
D=$(bdir v3b 13 1..8)
R=$(HARNESS="$T" bash -c '. "$1"; bs_gate testproj execute "$2"; echo "$?|$BS_LINE"' _ "$LIB" "$D/execute-step-7-run.txt" 2>/dev/null)
[ "$(rcof "$R")" = 0 ] && ok || bad "V3 bs_gate at 13 calls: want rc 0, got '$R'"

# =============================================================================
# M. the money caps still end a split build
# =============================================================================
# M1 — max_usd at its cap at session 2 of 8.
settings '{"budget.stage.execute.max_calls":"6","budget.stage.execute.max_usd":"1.00"}'
D=$(bdir m1 0 1..8); steprows "$D" 8 1
{ echo "$HDR"; row execute 0.50; row execute 0.50; } > "$D/cost.csv"
R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && grep -q '^budget_stop execute max_usd ' <<<"$(lineof "$R")" && ok || bad "M1 max_usd at cap at session 2: want refuse max_usd, got '$R'"
grep -q ' usd=1.00 max_usd=1.00 ' <<<"$(lineof "$R")" && ok || bad "M1 line: '$(lineof "$R")'"
grep -q ' sessions_done=1/8$' <<<"$(lineof "$R")" && ok || bad "M1 line must carry sessions_done=1/8: '$(lineof "$R")'"
# M2 — max_tokens at its cap at session 3.
settings '{"budget.stage.execute.max_calls":"6","budget.stage.execute.max_tokens":"100"}'
D=$(bdir m2 0 1..8)
{ echo "$HDR"; row execute 0.10 30,10,0,0; row execute 0.10 30,10,0,0; row execute 0.10 10,10,0,0; } > "$D/cost.csv"
R=$(check execute "$D")
[ "$(rcof "$R")" = 1 ] && grep -q '^budget_stop execute max_tokens ' <<<"$(lineof "$R")" && ok || bad "M2 max_tokens at cap at session 3: want refuse max_tokens, got '$R'"

# =============================================================================
# R1. the real es_run, a stub CC that asks the real bs_gate
# =============================================================================
settings '{"budget.stage.execute.max_calls":"6"}'
R1B="$T/builds/r1"; mkdir -p "$R1B" "$T/r1repo"
( cd "$T/r1repo" && git init -q -b main && printf 'base\n' > README.md \
  && git -c user.name=t -c user.email=t@example.invalid add -A \
  && git -c user.name=t -c user.email=t@example.invalid commit -qm base && git checkout -q -b ticket/bh-1 ) >/dev/null 2>&1
{
  printf '# BH-1 plan\n\n## Tasks\n\n'
  for k in 1 2 3 4 5 6 7 8; do printf '### T%s. Part %s\nVALIDATE: `bash tests/part-%s.sh` rc 0\n\n' "$k" "$k" "$k"; done
  printf '## Acceptance tests\n\n- none\n'
} > "$R1B/plan.md"
{ echo "$HDR"; } > "$R1B/cost.csv"
( cd "$T/r1repo" || exit 99
  export HARNESS="$T" BUILD="$R1B" KEY=BH-1 PROJECT=testproj BASE=main BRANCH=ticket/bh-1
  export LANE_GATE_DISABLE=1 EXECUTE_STEP_SPLIT_STEPS=7 EXECUTE_STEP_MAX_SESSIONS=8
  export HARNESS_GIT_NAME=t HARNESS_GIT_EMAIL=t@example.invalid
  # shellcheck disable=SC1090
  . "$DIR/bin/lib/execute-steps.sh" || exit 98
  # shellcheck disable=SC1090
  . "$LIB" || exit 97
  # CC <stage> <model> <timeout> <out> <prompt> — the agent-call order: the
  # gate first, then the call, then its cost row.
  CC() {
    if ! bs_gate "$PROJECT" "$1" "$4"; then
      printf 'BUILD_REFUSED BUDGET_STOP %s\n' "$BS_LINE" > "$4"; return 75
    fi
    printf 'work\n' > "work-${4##*/}"
    row "$1" 0.10 >> "$BUILD/cost.csv"
    printf 'done\n' > "$4"
    return 0
  }
  es_run "$BUILD/plan.md" fixture-model 3600 "Execute the plan."
  echo "$?" > "$BUILD/ES_RC" )
[ "$(cat "$R1B/ES_RC" 2>/dev/null)" = 0 ] && ok || bad "R1 es_run rc want 0, got '$(cat "$R1B/ES_RC" 2>/dev/null)'"
[ "$(grep -c . "$R1B/execute-steps.txt" 2>/dev/null)" = 8 ] && ok || bad "R1 want 8 rows in execute-steps.txt, got $(grep -c . "$R1B/execute-steps.txt" 2>/dev/null)"
[ "$(awk -F'\t' '$5 == 0 && $6 == "committed"' "$R1B/execute-steps.txt" 2>/dev/null | wc -l | tr -d ' ')" = 8 ] && ok || bad "R1 want 8 committed rc 0 rows: $(cat "$R1B/execute-steps.txt" 2>/dev/null)"
[ -e "$R1B/BUDGET_STOP" ] && bad "R1 BUDGET_STOP written: $(head -1 "$R1B/BUDGET_STOP")" || ok
[ "$(git -C "$T/r1repo" log --format=%s main..HEAD 2>/dev/null | grep -c '^BH-1 step [0-9]*/8 ')" = 8 ] && ok || bad "R1 want 8 step commits: $(git -C "$T/r1repo" log --format=%s main..HEAD 2>/dev/null | tr '\n' '|')"

# =============================================================================
# L. bin/budget-session-lint.sh
# =============================================================================
REG="$T/reg.json"
jq -n '{libs:[{id:"execute-steps",knobs:[{env:"EXECUTE_STEP_MAX_SESSIONS",default:8}]}]}' > "$REG"
lint() { mkdir -p "$T/lint"; jq -nc --argjson v "$1" '{fetched_at:0,values:$v,seeded:{}}' > "$T/lint/s.json"
  "$LINT" --settings "$T/lint/s.json" --registry "$REG" > "$T/lint/out" 2>&1; echo $? > "$T/lint/rc"; }
lrc() { cat "$T/lint/rc"; }
lout() { cat "$T/lint/out"; }
if [ -x "$LINT" ]; then
  ok
  # L1 — the prod pair: row 6, sessions 8 (registry default).
  lint '{"budget.stage.execute.max_calls":"6"}'
  [ "$(lrc)" = 1 ] && ok || bad "L1 row 6 vs sessions 8: want exit 1, got $(lrc): $(lout)"
  [ "$(grep -c . "$T/lint/out")" = 1 ] && ok || bad "L1 want exactly 1 line, got: $(lout)"
  grep -q 'budget.stage.execute.max_calls=6' "$T/lint/out" && grep -q 'lib.execute-steps.execute_step_max_sessions=8' "$T/lint/out" \
    && ok || bad "L1 the line must name both keys: $(lout)"
  # The settings row of the session limit wins over the registry default.
  lint '{"budget.stage.execute.max_calls":"6","lib.execute-steps.execute_step_max_sessions":"5"}'
  [ "$(lrc)" = 0 ] && ok || bad "L1b row 6 vs sessions row 5: want exit 0, got $(lrc): $(lout)"
  # L2 — row 12: pass, silent.
  lint '{"budget.stage.execute.max_calls":"12"}'
  [ "$(lrc)" = 0 ] && [ ! -s "$T/lint/out" ] && ok || bad "L2 row 12: want exit 0 and no output, got $(lrc): $(lout)"
  # L3 — only _default 4: the line names the _default key.
  lint '{"budget.stage._default.max_calls":"4"}'
  [ "$(lrc)" = 1 ] && grep -q 'budget.stage._default.max_calls=4' "$T/lint/out" && ok || bad "L3 _default 4: want exit 1 naming the _default key, got $(lrc): $(lout)"
  # L4 — row off: pass (off unarms the axis, no fallback).
  lint '{"budget.stage.execute.max_calls":"off","budget.stage._default.max_calls":"4"}'
  [ "$(lrc)" = 0 ] && ok || bad "L4 row off: want exit 0, got $(lrc): $(lout)"
  # L5 — no settings file: exit 0, one line.
  "$LINT" --settings "$T/lint/none.json" --registry "$REG" > "$T/lint/out" 2>&1; echo $? > "$T/lint/rc"
  [ "$(lrc)" = 0 ] && [ "$(grep -c . "$T/lint/out")" = 1 ] && grep -q 'no settings cache' "$T/lint/out" && ok || bad "L5 no settings file: want exit 0 and one 'no settings cache' line, got $(lrc): $(lout)"
  # L6 — junk value: exit 2.
  lint '{"budget.stage.execute.max_calls":"abc"}'
  [ "$(lrc)" = 2 ] && [ "$(grep -c . "$T/lint/out")" = 1 ] && ok || bad "L6 junk value: want exit 2 and one line, got $(lrc): $(lout)"
else
  bad "L missing or not executable: $LINT"
fi

echo "budget-split-floor: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
