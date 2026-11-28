#!/bin/bash
# tests/plan-step-limit.bh-9778-test.sh — BH-9778 item 4: each deterministic
# plan step (design collisions, plan gate, size gate) runs under a time limit
# read from a settings row (lib.plan-steps.<project>.<env>), writes one
# STAGE-TIMING line, and at the limit fails open with a log line that names
# the step and the limit.
#
# PINNED:
#   L1  a step that sleeps 30 s with PSL_COLLISIONS_S=1 ends in under 15 s,
#       returns the --rc value, logs `plan step design-collisions hit its limit
#       (1s, ...`, and a `STAGE-TIMING plan.design-collisions` line exists
#   L2  a fast step writes STAGE-TIMING and returns its own rc
#   L3  the limit comes from the row: a lib.plan-steps.project-5 row wins; no
#       row and no env -> the registry default (900) through lib_env_apply; the
#       code fallback only when the registry cannot be read
#   L4  0 = no limit
#   L5  plan.sh runs the 3 steps through psl_run, and the REAL design-collisions
#       block (extracted from bin/lib/rb/plan.sh) with a plan-collisions.sh that
#       sleeps logs `design collisions: ... not checked` and goes on
#   L6  the kill grace after the TERM is the PSL_KILL_GRACE_S knob (registry
#       default 10): a step that ignores TERM with PSL_KILL_GRACE_S=1 ends in
#       under 8 s
#   L7  the `# >>> size gate` block of plan.sh, run alone (as the size-gate
#       suites run it), has psl_run: no `psl_run: command not found`
# Run from anywhere: bash tests/plan-step-limit.bh-9778-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v timeout >/dev/null || { echo "timeout missing — skipping"; exit 0; }
PSLIB="$DIR/bin/lib/plan-step-limit.sh"
# The step under test: a command that runs <n> seconds (the workload, not a wait).
printf '#!/bin/bash\nsleep "$1"\n' > "$T/slow.sh"; chmod +x "$T/slow.sh"
PH="$T/h"; mkdir -p "$PH/logs" "$PH/state" "$PH/flags" "$PH/catalog"
scratch_install_closure bin/lib/plan-step-limit.sh "$PH" >/dev/null || { echo "closure install of bin/lib/plan-step-limit.sh failed"; exit 1; }
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "L0: lanes-build.sh --write failed on a scratch copy"
REG="$T/reg/catalog/lanes.json"
[ "$(jq -r '.libs[]? | select(.id == "plan-steps") | .file' "$REG")" = bin/lib/plan-step-limit.sh ] && ok \
  || bad "L0b: the registry carries lib plan-steps for bin/lib/plan-step-limit.sh"
kd() { jq -r --arg e "$1" '.libs[]? | select(.id == "plan-steps") | .knobs[] | select(.env == $e) | .default' "$REG"; }
[ "$(kd PSL_COLLISIONS_S)" = 900 ] && [ "$(kd PSL_PLAN_GATE_S)" = 300 ] && [ "$(kd PSL_SIZE_GATE_S)" = 300 ] && ok \
  || bad "L0c: registry defaults 900/300/300: $(kd PSL_COLLISIONS_S)/$(kd PSL_PLAN_GATE_S)/$(kd PSL_SIZE_GATE_S)"
[ "$(kd PSL_KILL_GRACE_S)" = 10 ] && ok || bad "L0d: registry default of PSL_KILL_GRACE_S is 10: '$(kd PSL_KILL_GRACE_S)'"
rows() { # rows <k=v>... -> the settings cache lib_env_apply reads (lib.plan-steps.project-5.<k>)
  local j='{}' kv
  for kv in "$@"; do j=$(jq -c --arg k "lib.plan-steps.project-5.${kv%%=*}" --arg v "${kv#*=}" '. + {($k):$v}' <<<"$j"); done
  scratch_rm "$PH/state/lane-gate"
  jq -n --argjson fa "$(date -u +%s)" --argjson v "$j" '{fetched_at:$fa,values:$v,seeded:{}}' > "$PH/state/settings-cache.json"
}
# step <name> [ENV=val ...] -- cmd... -> runs psl_run in a clean subshell; RC, SECS, LOG
step() {
  local name="$1"; shift
  local -a envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  B="$T/build-$name"; scratch_rm "$B"; mkdir -p "$B"; : > "$B/pipeline.log"
  local t0 t1; t0=$(date +%s)
  env -i PATH="$PATH" HOME="$T" HARNESS="$PH" BUILD="$B" PROJECT=project-5 KEY=BH-7 LANE_REGISTRY="$REG" \
    JOBS_URL="" HARNESS_SECRET="" "${envs[@]}" bash -c '. "$1"; shift; psl_run "$@"' _ "$PSLIB" "$@"
  RC=$?; t1=$(date +%s); SECS=$((t1 - t0)); LOG=$(cat "$B/pipeline.log")
}

# L1
rows
step l1 PSL_COLLISIONS_S=1 -- design-collisions --rc 3 -- "$T/slow.sh" 30
[ "$RC" = 3 ] && [ "$SECS" -lt 15 ] && ok || bad "L1: the step is ended at its limit and returns --rc 3: rc=$RC ${SECS}s"
grep -q 'plan step design-collisions hit its limit (1s, row lib.plan-steps.project-5.psl_collisions_s) — failed open, the plan stage goes on' <<<"$LOG" && ok \
  || bad "L1b: the log names the step and the limit: $LOG"
grep -qE 'STAGE-TIMING plan\.design-collisions start=[0-9]+ end=[0-9]+ secs=[0-9]+$' <<<"$LOG" && ok || bad "L1c: one STAGE-TIMING line: $LOG"
step l1d PSL_PLAN_GATE_S=1 -- plan-gate -- "$T/slow.sh" 30
[ "$RC" = 124 ] && [ "$SECS" -lt 15 ] && ok || bad "L1d: with no --rc the limit returns 124: rc=$RC ${SECS}s"
# L1e: the step's children die too (GNU timeout signals the process group).
step l1e PSL_COLLISIONS_S=1 -- design-collisions -- bash -c "'$T/slow.sh' 30 & echo \$! > '$T/child.pid'; wait"
CP=$(cat "$T/child.pid" 2>/dev/null)
# The kill after the TERM (timeout -k 10) bounds how long the child may take to go.
[ -n "$CP" ] && wait_for 12 bash -c "! kill -0 $CP 2>/dev/null"
[ -n "$CP" ] && ! kill -0 "$CP" 2>/dev/null && ok || bad "L1e: a child of the step must not outlive the limit (pid $CP)"

# L2
step l2 -- size-gate -- bash -c 'echo out; exit 2'
[ "$RC" = 2 ] && grep -q 'STAGE-TIMING plan.size-gate ' <<<"$LOG" && ! grep -q 'hit its limit' <<<"$LOG" && ok \
  || bad "L2: a fast step returns its own rc and writes STAGE-TIMING: rc=$RC $LOG"

# L3: the row, the registry default, the code fallback.
lim() { env -i PATH="$PATH" HOME="$T" HARNESS="$PH" PROJECT=project-5 LANE_REGISTRY="$1" JOBS_URL="" HARNESS_SECRET="" "${@:3}" \
          bash -c '. "$1"; psl_limit "$2"' _ "$PSLIB" "$2"; }
rows psl_collisions_s=2
[ "$(lim "$REG" design-collisions)" = 2 ] && ok || bad "L3a: a lib.plan-steps.project-5.psl_collisions_s=2 row sets the limit: '$(lim "$REG" design-collisions)'"
rows psl_collisions_s=2
step l3 -- design-collisions -- "$T/slow.sh" 30
[ "$SECS" -lt 15 ] && grep -q 'hit its limit (2s' <<<"$LOG" && ok || bad "L3b: psl_run uses the row: ${SECS}s $LOG"
rows
[ "$(lim "$REG" design-collisions)" = 900 ] && [ "$(lim "$REG" plan-gate)" = 300 ] && ok \
  || bad "L3c: no row, no env -> the registry default through lib_env_apply: '$(lim "$REG" design-collisions)' '$(lim "$REG" plan-gate)'"
rm -f "$PH/state/settings-cache.json"
[ "$(lim "$T/no-registry.json" design-collisions)" = 900 ] && [ "$(lim "$T/no-registry.json" size-gate)" = 300 ] && ok \
  || bad "L3d: no registry -> the code fallback: '$(lim "$T/no-registry.json" design-collisions)'"
# The fallback is the code's, not the registry's: a registry with another default wins over it.
jq '(.libs[] | select(.id == "plan-steps") | .knobs[] | select(.env == "PSL_COLLISIONS_S") | .default) |= 777' "$REG" > "$T/reg777.json"
rows
[ "$(lim "$T/reg777.json" design-collisions)" = 777 ] && ok || bad "L3e: the registry default, not the code constant, is what applies: '$(lim "$T/reg777.json" design-collisions)'"
[ "$(lim "$REG" design-collisions PSL_COLLISIONS_S=5)" = 5 ] && ok || bad "L3f: an env value with no row stays"
[ "$(lim "$REG" bogus-step)" = "" ] && ok || bad "L3g: an unknown step has no limit"

# L4
rows
step l4 PSL_SIZE_GATE_S=0 -- size-gate -- "$T/slow.sh" 2
[ "$RC" = 0 ] && [ "$SECS" -ge 2 ] && grep -q 'STAGE-TIMING plan.size-gate ' <<<"$LOG" && ok || bad "L4: 0 = no limit: rc=$RC ${SECS}s $LOG"

# L5: plan.sh, the call sites and the real design-collisions block.
PLAN_SH="$DIR/bin/lib/rb/plan.sh"
[ "$(grep -cE 'psl_run (plan-gate|design-collisions|size-gate) ' "$PLAN_SH")" = 3 ] && ok \
  || bad "L5a: plan.sh runs the 3 steps through psl_run: $(grep -n 'psl_run' "$PLAN_SH")"
BLK=$(awk '/^PC_VERDICT=could-not-run;/{f=1} f{print} f && /design collisions: listed=/{exit}' "$PLAN_SH")
[ -n "$BLK" ] && grep -q 'plan-collisions.sh' <<<"$BLK" && ok || bad "L5b: could not extract the design-collisions block from plan.sh"
mkdir -p "$PH/bin"
printf '#!/bin/bash\nsleep 30\necho never\n' > "$PH/bin/plan-collisions.sh"; chmod +x "$PH/bin/plan-collisions.sh"
B="$T/build-l5"; mkdir -p "$B"; : > "$B/pipeline.log"; printf '# Plan\n' > "$B/plan.md"; printf 'abc123\n' > "$B/collision-base"
rows psl_collisions_s=1
t0=$(date +%s)
( cd "$T" || exit 2
  HARNESS="$PH"; BUILD="$B"; PROJECT=project-5; KEY=BH-7; BASE=main; BRANCH=ticket/bh-7; ALERTS="$PH/logs/ALERTS.log"
  export LANE_REGISTRY="$REG" JOBS_URL="" HARNESS_SECRET="" HOME="$T"
  STAMP() { echo now; }; CC() { echo "CC $1" >> "$BUILD/cc-calls"; }
  pc_note() { :; }; pc_conf() { PC_CONF_WARN=""; PC_ENFORCE=1; }; pc_listed_hits() { :; }; pc_resolved() { return 0; }
  STAGE_START() { date +%s; }
  STAGE_END() { echo "$(STAMP) [$PROJECT/$KEY] STAGE-TIMING $1 start=$2 end=$(date +%s) secs=$(( $(date +%s) - $2 ))" >> "$BUILD/pipeline.log"; }
  . "$PSLIB"
  eval "$BLK
fi"
  echo "went-on PC_VERDICT=$PC_VERDICT" >> "$BUILD/pipeline.log" )
SECS=$(( $(date +%s) - t0 )); LOG=$(cat "$B/pipeline.log")
[ "$SECS" -lt 15 ] && grep -q 'design collisions: .* not checked' <<<"$LOG" && grep -q 'plan step design-collisions hit its limit (1s' <<<"$LOG" \
  && grep -q 'STAGE-TIMING plan.design-collisions ' <<<"$LOG" && grep -q 'went-on PC_VERDICT=could-not-run' <<<"$LOG" && ok \
  || bad "L5c: the real block, a sleeping plan-collisions.sh: ended at the limit, 'not checked', the stage goes on: ${SECS}s $LOG"

# L6: the kill grace is a knob. The step ignores TERM, so only the KILL ends it.
rows
printf '#!/bin/bash\ntrap "" TERM\nsleep "$1"\n' > "$T/deaf.sh"; chmod +x "$T/deaf.sh"
step l6 PSL_PLAN_GATE_S=1 PSL_KILL_GRACE_S=1 -- plan-gate -- "$T/deaf.sh" 30
[ "$SECS" -lt 8 ] && { [ "$RC" = 124 ]; } && ok || bad "L6: PSL_KILL_GRACE_S=1 kills a step that ignores TERM soon after the limit: rc=$RC ${SECS}s"

# L7: the size-gate block alone defines psl_run (tests/size-gate-test.sh and
# its siblings extract this block and run it without the rest of plan.sh).
SGB=$(awk '/^# >>> size gate$/{f=1} f{print} /^# <<< size gate$/{exit}' "$PLAN_SH")
L7OUT=$(env -i PATH="$PATH" HOME="$T" HARNESS="$T/no-harness" bash -c "$(awk '/^# >>> size gate$/{f=1} f && /^SG_MEASURE\(\) \{/{exit} f{print}' <<<"$SGB" | grep -E '^(command -v psl_run|# >>> size gate)')
type psl_run >/dev/null 2>&1 && psl_run size-gate -- echo ran" 2>&1)
[ "$L7OUT" = ran ] && ok || bad "L7: the size-gate block must define psl_run before SG_MEASURE: '$L7OUT'"

echo "plan-step-limit (BH-9778): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
