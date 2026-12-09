#!/bin/bash
# tests/execute-steps.bh-8883-test.sh — BH-8883: a big plan runs its execute
# stage as per-step sessions, with one step commit each.
#
# THE INCIDENT (project-6-os TK-3225). One execute session got an 8-step,
# 48.5 KB plan, read 54.2M context tokens and changed no file.
#
# HOW. Cases A1-A3, A9 and A9s call bin/lib/execute-steps.sh directly. Cases
# A4-A8 and A12-A14 run the REAL `# >>> execute prompt` block of
# bin/lib/rb/execute.sh with a stub `CC` (the stage call helper) in a scratch
# git repo; A6 and A12 then run the REAL `# >>> execute result` block. A9b runs
# the REAL rb_execute with the pipeline helpers stubbed. F1 runs the REAL CC()
# cut from bin/lib/rb/plan.sh against a stub bin/agent-call.sh. ES_NOW pins
# the clock. Every assertion reads an artifact: the calls log, the git log, the
# build dir.
#   0   the lib exists and sources.
#   A1  es_steps: what counts as a step, and the labels.
#   A2  es_decide and es_want_split: the split/whole table.
#   A3  es_groups: steps dealt into sessions.
#   A4  48 KB 8-step plan: 8 sessions, one step commit each (Acceptance 3).
#   A5  under the knobs, and knobs 0: one session, the prompt unchanged.
#   A6  step 1 stopped by the no-progress stop: the result block ends the build.
#   A7  step 3 stopped rc 124 with work: a partial line, rc 124 to the loop.
#   A8  the time budget is shared across steps.
#   A9  resume point and resume pending, on commits made by es_commit_step.
#   A9s a finished split squashed by the real CKPT_SQUASH_WIP reads as finished.
#   A9e a last step that changes nothing still writes its N/N line.
#   A9b the real rb_execute: a half-done split resumes, a finished one skips.
#   A9k a finished split re-entered under another session count skips.
#   A9r a split finished by the BH-9123 whole relaunch: its N/N line, and a
#       later entry of rb_execute skips (lead review #11127 BLOCK money).
#   A9c the same through a checkpoint-brief start of a later build.
#   A10 the knob file and the lanes registry.
#   A11 vendor budget: 0 curl/wget/gh calls (Acceptance 4).
#   A12 a step refused by the call guard: the refusal reaches the result block.
#   A13 a checkpoint-brief start and a replan-on-branch run whole.
#   A14 a step's stale sidecars are removed before its call.
#   F1  the step call fingerprint in the real CC().
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/execute-steps.bh-8883-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
command -v python3 >/dev/null 2>&1 || { echo "FAIL: python3 is required"; exit 1; }

export HOME="$T/home"; mkdir -p "$HOME"
git config --global user.email t@example.invalid >/dev/null 2>&1
git config --global user.name  t                 >/dev/null 2>&1
# The knobs come from this suite, never from the box or the settings worker.
export LANE_GATE_DISABLE=1
unset EXECUTE_STEP_SPLIT_STEPS EXECUTE_STEP_SPLIT_KB EXECUTE_STEP_MAX_SESSIONS ES_NOW EXECUTE_TIMEOUT_SECS BUILD_CALL_FP

LIB="$DIR/bin/lib/execute-steps.sh"
RB="$DIR/bin/lib/rb/execute.sh"
PLANSH="$DIR/bin/lib/rb/plan.sh"
HAVE_LIB=0
# shellcheck disable=SC1090
[ -r "$LIB" ] && . "$LIB" && HAVE_LIB=1
[ "$HAVE_LIB" = 1 ] && ok || bad "0 missing bin/lib/execute-steps.sh"

mkdir -p "$T/fakebin"
for v in curl wget gh; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/net.log"\nexit 7\n' "$v" "$T" > "$T/fakebin/$v"
  chmod +x "$T/fakebin/$v"
done
: > "$T/net.log"
export PATH="$T/fakebin:$PATH"

# The scratch harness the driven blocks load their libs from.
H="$T/h"; mkdir -p "$H"
if [ "$HAVE_LIB" = 1 ]; then
  ( cd "$DIR" && scratch_install_closure bin/lib/execute-steps.sh "$H" ) >/dev/null || bad "could not install the closure of bin/lib/execute-steps.sh"
fi
( cd "$DIR" && scratch_install_closure bin/lib/stage-prompt.sh "$H" ) >/dev/null || bad "could not install the closure of bin/lib/stage-prompt.sh"

# mkplan <file> <steps> <bytes> — a plan with <steps> traced tasks under
# `## Tasks`, the shape the planner writes, padded to exactly <bytes>.
mkplan() {
  local f="$1" n="$2" bytes="$3" k cur pad
  {
    printf '# TK-3225 plan\n\n## Scope\n\nA fixture plan.\n\n## Tasks\n\n'
    for k in $(seq 1 "$n"); do
      printf '### T%s. Build part %s of the feature\nVALIDATE: `bash tests/part-%s.sh` rc 0\nSATISFIES: part %s\n\n' "$k" "$k" "$k" "$k"
    done
    printf '## Acceptance tests\n\n- A1 VALIDATE: `bash tests/all.sh`\n\n## Notes\n\n'
  } > "$f"
  cur=$(wc -c < "$f")
  pad=$((bytes - cur))
  while [ "$pad" -gt 0 ]; do
    if [ "$pad" -gt 101 ]; then printf '%0100d\n' 0 >> "$f"; pad=$((pad - 101))
    else head -c $((pad - 1)) /dev/zero | tr '\0' x >> "$f"; printf '\n' >> "$f"; pad=0; fi
  done
}

# =============================================================================
# A1. es_steps
# =============================================================================
nsteps() { es_steps "$1" 2>/dev/null | grep -c . ; }
if [ "$HAVE_LIB" = 1 ]; then
  F="$T/a1-plan.md"; mkplan "$F" 8 49664
  R=$(es_steps "$F")
  [ "$(grep -c . <<<"$R")" = 8 ] && ok || bad "A1 the fixture plan must count 8 steps, got $(grep -c . <<<"$R")"
  [ "$(head -1 <<<"$R" | cut -f2)" = "T1. Build part 1 of the feature" ] && ok || bad "A1 row 1 label is '$(head -1 <<<"$R" | cut -f2)'"
  [ "$(head -1 <<<"$R" | cut -f3)" = 'VALIDATE: `bash tests/part-1.sh` rc 0' ] && ok || bad "A1 row 1 VALIDATE field is '$(head -1 <<<"$R" | cut -f3)'"
  F="$T/a1-num.md"
  printf '## Steps\n\n1. Add the table.\n   VALIDATE: `x`\n2. Add the route.\n   VALIDATE: `y`\n' > "$F"
  [ "$(nsteps "$F")" = 2 ] && ok || bad "A1 numbered list: want 2, got $(nsteps "$F")"
  [ "$(es_steps "$F" | sed -n 2p | cut -f2)" = "Add the route." ] && ok || bad "A1 numbered label is '$(es_steps "$F" | sed -n 2p | cut -f2)'"
  F="$T/a1-bold.md"
  printf '## Tasks\n\nT1. One.\n**VALIDATE:** `z`\n' > "$F"
  [ "$(nsteps "$F")" = 1 ] && ok || bad "A1 bold VALIDATE: want 1, got $(nsteps "$F")"
  # Each near-miss adds 0 to the one real step.
  while IFS='|' read -r name body; do
    F="$T/a1-neg.md"
    printf '## Tasks\n\nT1. Real.\nVALIDATE: `real`\n\n%b\n' "$body" > "$F"
    [ "$(nsteps "$F")" = 1 ] && ok || bad "A1 near-miss '$name' was counted: $(nsteps "$F") steps"
  done <<'EOF'
fence|```\nVALIDATE: `in a fence`\n```
tilde fence|~~~\nVALIDATE: `in a fence`\n~~~
acceptance|## Acceptance tests\n\n- A1 VALIDATE: `t`\nVALIDATE: `t2`
verify|## Verify (run, not edited)\n\n- VALIDATE: `w`
failure modes|## Failure modes\n\n### Sub\nVALIDATE: `f`
mid-sentence|D6: every VALIDATE: command runs unpiped
paren|VALIDATE (unpiped): x
EOF
  # A section skip ends at the next heading of the same level.
  F="$T/a1-after.md"
  printf '## Failure modes\n\nVALIDATE: `f`\n\n## Tasks\n\nT1. Real.\nVALIDATE: `r`\n' > "$F"
  [ "$(nsteps "$F")" = 1 ] && ok || bad "A1 a step after a skipped section was not counted: $(nsteps "$F")"
fi

# =============================================================================
# A2. es_decide <bytes> <steps> <steps_knob> <kb_knob>, and es_want_split
# =============================================================================
if [ "$HAVE_LIB" = 1 ]; then
  while IFS='|' read -r args want; do
    # shellcheck disable=SC2086
    got=$(es_decide $args 2>/dev/null)
    [ "$got" = "$want" ] && ok || bad "A2 es_decide $args: want '$want', got '$got'"
  done <<'EOF'
2048 9 8 40|split rule=steps
49664 8 8 40|split rule=kb
40961 2 8 40|split rule=kb
40960 8 8 40|whole rule=under
61440 1 8 40|whole rule=one-step
61440 0 8 40|whole rule=one-step
49664 20 0 0|whole rule=off
abc 9 8 40|split rule=steps
abc 8 8 40|whole rule=under
EOF
  # es_want_split on plan files: the counting and the decision together.
  wsplit() { ( BUILD="$T/a2b" KEY=TK-3225 PROJECT=project-6-os; mkdir -p "$BUILD"; es_want_split "$1" ); }
  F="$T/a2-big.md"; mkplan "$F" 8 49664
  wsplit "$F" && ok || bad "A2 es_want_split: an 8-step 48 KB plan must split"
  F="$T/a2-edge.md"; mkplan "$F" 8 40960
  wsplit "$F" && bad "A2 es_want_split: an 8-step plan of exactly 40 KB must run whole" || ok
  # 3 real tasks plus 12 check lines in a fence and under the contract sections.
  F="$T/a2-near.md"
  {
    printf '## Tasks\n\n'
    for k in 1 2 3; do printf '### T%s. Part %s\nVALIDATE: `t%s`\n\n' "$k" "$k" "$k"; done
    printf '```\n'; for k in 1 2 3 4 5 6; do printf 'VALIDATE: `fenced %s`\n' "$k"; done; printf '```\n\n'
    printf '## Acceptance tests\n\n'; for k in 1 2 3 4 5 6; do printf -- '- VALIDATE: `acc %s`\n' "$k"; done
  } > "$F"
  [ "$(nsteps "$F")" = 3 ] && ok || bad "A2 near-miss plan: want 3 steps, got $(nsteps "$F")"
  wsplit "$F" && bad "A2 es_want_split: 3 real steps in a small plan must run whole" || ok
  F="$T/a2-off.md"; mkplan "$F" 20 49664
  ( EXECUTE_STEP_SPLIT_STEPS=0 EXECUTE_STEP_SPLIT_KB=0 wsplit "$F" ) && bad "A2 knobs 0/0 must run a 20-step plan whole" || ok
  wsplit "$T/no-such-plan.md" && bad "A2 a missing plan must run whole" || ok
fi

# =============================================================================
# A3. es_groups <steps> <max> -> "<s>\t<first>\t<last>" per session
# =============================================================================
if [ "$HAVE_LIB" = 1 ]; then
  g() { es_groups "$1" "$2" 2>/dev/null | awk -F'\t' '{printf "%s-%s ", $2, $3}'; }
  [ "$(g 8 8)" = "1-1 2-2 3-3 4-4 5-5 6-6 7-7 8-8 " ] && ok || bad "A3 8/8: '$(g 8 8)'"
  [ "$(g 20 8)" = "1-3 4-6 7-9 10-12 13-14 15-16 17-18 19-20 " ] && ok || bad "A3 20/8: '$(g 20 8)'"
  [ "$(g 3 8)" = "1-1 2-2 3-3 " ] && ok || bad "A3 3/8: '$(g 3 8)'"
  [ "$(g 9 1)" = "1-5 6-9 " ] && ok || bad "A3 a max of 1 must read as 2: '$(g 9 1)'"
fi

# =============================================================================
# The driven fixture: the real execute blocks, a stub CC, a scratch repo.
# =============================================================================
awk 'index($0,"# >>> execute prompt")==1{f=1;next} index($0,"# <<< execute prompt")==1{exit} f' "$RB" > "$T/exec-prompt.sh"
awk 'index($0,"# >>> execute result")==1{f=1;next} index($0,"# <<< execute result")==1{exit} f' "$RB" > "$T/exec-result.sh"
[ -s "$T/exec-prompt.sh" ] && [ -s "$T/exec-result.sh" ] && ok || bad "could not extract the execute prompt/result blocks"

# new_repo <dir> — branch ticket/TK-3225 off main, one base commit.
new_repo() {
  scratch_rm "$1" || return 1; mkdir -p "$1"
  ( cd "$1" && git init -q -b main && printf 'base\n' > README.md && git add -A && git commit -qm base \
    && git checkout -q -b ticket/TK-3225 ) >/dev/null 2>&1
}
# prep <bytes> <steps> — a fresh build dir $T/build with a plan.
prep() { scratch_rm "$T/build" || return 1; mkdir -p "$T/build"; mkplan "$T/build/plan.md" "$2" "$1"; }
# The stub CC. STUB_ACTS is one word per call:
#   dirty     write a file, leave it uncommitted
#   commit    write a file and commit it
#   none      change nothing
#   np143     the no-progress stop: write $OUT.noprogress, rc 143
#   dirty124  write a file, rc 124 (the stage timeout)
#   refuse74  the call guard refused: the marker on line 1 of $OUT, rc 74
# It logs "<n>\t<outfile>\t<timeout>", keeps prompt n in $T/prompt-<n>.txt,
# writes $OUT.json, and logs a stale sidecar it finds at call time.
CC() {
  local n act
  n=$(( $(wc -l < "$T/calls.log") + 1 ))
  printf '%s\t%s\t%s\n' "$n" "${4##*/}" "$3" >> "$T/calls.log"
  printf '%s' "$5" > "$T/prompt-$n.txt"
  for f in "$4".noprogress "$4".ctxkill "$4".json; do [ -e "$f" ] && echo "stale $n ${f##*/}" >> "$T/stale.log"; done
  printf 'output of call %s\n' "$n" > "$4"
  printf '{"call":%s}\n' "$n" > "$4.json"
  [ -n "${STUB_TICK:-}" ] && ES_NOW=$((ES_NOW + STUB_TICK))
  act=$(cut -d' ' -f"$n" <<<"${STUB_ACTS:-dirty}")
  case "$act" in
    dirty)    printf 'work %s\n' "$n" > "work-$n.txt" ;;
    commit)   printf 'work %s\n' "$n" > "work-$n.txt"; git add -A && git commit -qm "feat: part $n" ;;
    np143)    printf 'rule=time elapsed_s=1260 total=1200000 ceiling=53600000 min=20 pct=50 session=s%s\n' "$n" > "$4.noprogress"; return 143 ;;
    dirty124) printf 'work %s\n' "$n" > "work-$n.txt"; return 124 ;;
    refuse74) printf 'AGENT_CALL_REFUSED call-guard repeat execute paid=3/3 fp=fixture-fp\n' > "$4"; return 74 ;;
  esac
  return 0
}
SP_TEXT='Execute the plan at the build dir for ticket TK-3225.'
es_unset() { local f; for f in $(declare -F | awk '$3 ~ /^_?es_/ {print $3}'); do unset -f "$f"; done; }
# drive — runs the real prompt block in $T/repo on $T/build. The block must load
# the lib itself from $HARNESS, as it does on a build box. EX_RC goes to
# $T/build/EX_RC. DRIVE_ECB=1 makes the BH-9123 checkpoint-brief start fire.
drive() {
  : > "$T/calls.log"; : > "$T/stale.log"; rm -f "$T"/prompt-*.txt
  ( cd "$T/repo" || exit 99
    PROJECT=project-6-os; KEY=TK-3225; BASE=main; BRANCH=ticket/TK-3225; BUILD="$T/build"
    HARNESS="$H"; EXECUTE_MODEL=fixture-model
    STAMP() { echo TS; }
    RESULT() { echo "$*" > "$BUILD/RESULT"; }
    sp_render() { printf -v "$2" '%s' "$SP_TEXT"; }
    if [ "${DRIVE_ECB:-0}" = 1 ]; then ecb_start_prompt() { ECB_START_CHECKPOINT=ck-fixture; return 0; }; fi
    es_unset
    # shellcheck disable=SC1090
    . "$T/exec-prompt.sh"
    echo "$?" > "$BUILD/EX_RC" )
}
calls() { wc -l < "$T/calls.log" | tr -d ' '; }
exrc() { cat "$T/build/EX_RC" 2>/dev/null; }
subjects() { git -C "$T/repo" log --format=%s main..HEAD 2>/dev/null; }
# plan_hash <sessions> — the plan hash of $T/build's split, as es_run computes it.
plan_hash() { command -v es_plan_hash >/dev/null 2>&1 && es_plan_hash "$T/build/execute-steps.plan.tsv" "$1" 2>/dev/null; }
# run_result — the real `# >>> execute result` block on $T/build in $T/repo,
# with $? set to the prompt block's rc. Prints the block's exit code.
run_result() {
  ( cd "$T/repo" || exit 99
    PROJECT=project-6-os; KEY=TK-3225; BASE=main; BRANCH=ticket/TK-3225; BUILD="$T/build"
    HARNESS="$T/no-harness"
    STAMP() { echo TS; }
    RESULT() { echo "$*" > "$BUILD/RESULT"; }
    STAGE_LANE_DEFER() { :; }; ee_on_empty() { :; }
    CKPT_STOP() { :; }; CKPT_WIP_COUNT() { echo 0; }
    CKPT_NONWIP_COUNT() { git log --format=%s "$BASE..HEAD" | grep -vc '^wip: checkpoint '; }
    CKPT_SQUASH_WIP() { echo squashed > "$BUILD/squashed"; }; CKPT_SQUASH_REFUSED() { :; }
    ( exit "$(cat "$BUILD/EX_RC")" )
    # shellcheck disable=SC1090
    . "$T/exec-result.sh" ) >/dev/null 2>&1
  echo $?
}

# =============================================================================
# A4. Acceptance 3: a 48 KB, 8-step plan, 8 sessions, one step commit each.
# =============================================================================
new_repo "$T/repo"; prep 49664 8
STUB_ACTS="dirty dirty dirty dirty dirty dirty commit dirty" ES_NOW=1000000 drive
[ "$(wc -c < "$T/build/plan.md")" = 49664 ] && ok || bad "A4 fixture plan is not 49664 bytes"
[ "$(calls)" = 8 ] && ok || bad "A4 want 8 CC calls, got $(calls)"
[ "$(cut -f2 "$T/calls.log" | tr '\n' ' ')" = "execute-step-1-run.txt execute-step-2-run.txt execute-step-3-run.txt execute-step-4-run.txt execute-step-5-run.txt execute-step-6-run.txt execute-step-7-run.txt execute-step-8-run.txt " ] \
  && ok || bad "A4 outfiles: $(cut -f2 "$T/calls.log" | tr '\n' ' ')"
[ "$(exrc)" = 0 ] && ok || bad "A4 EX_RC want 0, got '$(exrc)'"
for k in 1 2 3 4 5 6 7 8; do
  P="$T/prompt-$k.txt"
  grep -qF "EXECUTE STEP $k OF 8" "$P" 2>/dev/null && ok || bad "A4 prompt $k has no 'EXECUTE STEP $k OF 8'"
  grep -qF "bash tests/part-$k.sh" "$P" 2>/dev/null && ok || bad "A4 prompt $k does not name task $k's VALIDATE line"
  grep -qF "$SP_TEXT" "$P" 2>/dev/null && ok || bad "A4 prompt $k lost the execute prompt"
  if [ "$k" = 8 ]; then
    grep -qF 'LAST step' "$P" 2>/dev/null && ok || bad "A4 prompt 8 is not marked the LAST step"
  else
    grep -qF 'LAST step' <<<"$(cat "$P" 2>/dev/null)" && bad "A4 prompt $k says LAST step" || ok
  fi
done
HASH=$(plan_hash 8)
[[ "$HASH" =~ ^[0-9a-f]{8}$ ]] && ok || bad "A4 no 8-hex plan hash for the split: '$HASH'"
S=$(subjects)
for k in 1 2 3 4 5 6 7 8; do
  [ "$(grep -c "^TK-3225 step $k/8 \[p$HASH\]: " <<<"$S")" = 1 ] && ok || bad "A4 want exactly one 'TK-3225 step $k/8 [p$HASH]:' commit, got $(grep -c "^TK-3225 step $k/8 \[p$HASH\]: " <<<"$S")"
done
[ "$(grep '^TK-3225 step ' <<<"$S" | sed 's/^TK-3225 step \([0-9]*\)\/8.*/\1/' | tac | tr '\n' ' ')" = "1 2 3 4 5 6 7 8 " ] \
  && ok || bad "A4 step commits are not in order: $(grep '^TK-3225 step ' <<<"$S" | tac | tr '\n' '|')"
[ "$(grep -c "^TK-3225 step 1/8 \[p$HASH\]: T1. Build part 1 of the feature$" <<<"$S")" = 1 ] && ok || bad "A4 step 1's subject does not carry its label: $(tail -1 <<<"$S")"
[ -z "$(git -C "$T/repo" status --porcelain)" ] && ok || bad "A4 the tree is dirty after the last step"
ST="$T/build/execute-steps.txt"
[ "$(grep -c . "$ST" 2>/dev/null)" = 8 ] && ok || bad "A4 execute-steps.txt want 8 rows, got $(grep -c . "$ST" 2>/dev/null)"
[ "$(cut -f6 "$ST" 2>/dev/null | tr '\n' ' ')" = "committed committed committed committed committed committed marker committed " ] \
  && ok || bad "A4 outcomes: $(cut -f6 "$ST" 2>/dev/null | tr '\n' ' ')"
cmp -s "$T/build/execute-run.txt" "$T/build/execute-step-8-run.txt" && ok || bad "A4 execute-run.txt is not a copy of step 8's outfile: $(head -1 "$T/build/execute-run.txt" 2>/dev/null)"
cmp -s "$T/build/execute-run.txt.json" "$T/build/execute-step-8-run.txt.json" && ok || bad "A4 execute-run.txt.json is not a copy of step 8's sidecar"
ALL="$T/build/execute-steps-all.txt"
[ "$(grep -c '^output of call' "$ALL" 2>/dev/null)" = 8 ] && ok || bad "A4 execute-steps-all.txt does not hold the 8 outputs"
[ "$(grep -c '^=== end of execute step [0-9] of 8 (rc=0) ===$' "$ALL" 2>/dev/null)" = 8 ] && ok || bad "A4 execute-steps-all.txt does not hold 8 trailer lines"
[ "$(grep -c '^=== execute steps attempt: sessions 1\.\.8 of plan p[0-9a-f]\{8\} ===$' "$ALL" 2>/dev/null)" = 1 ] && ok || bad "A4 execute-steps-all.txt does not open with one attempt header"
grep -qF 'EXECUTE_STEPS: split (rule=kb, 8 steps, 49 KB) -> 8 sessions, starting at session 1' "$T/build/pipeline.log" 2>/dev/null \
  && ok || bad "A4 pipeline.log has no split line: $(grep EXECUTE_STEPS "$T/build/pipeline.log" 2>/dev/null | head -1)"
for k in 1 8; do
  SHA=$(git -C "$T/repo" log --format='%h %s' --abbrev=12 main..HEAD | awk -v k="$k" '$3==k"/8" {print $1}')
  grep -qF "EXECUTE_STEPS: step $k of 8 committed $SHA" "$T/build/pipeline.log" 2>/dev/null \
    && ok || bad "A4 pipeline.log has no 'step $k of 8 committed $SHA' line"
done

# =============================================================================
# A5. Below the knobs (and with both knobs 0): one session, prompt unchanged.
# =============================================================================
new_repo "$T/repo"; prep 40960 8
STUB_ACTS=dirty drive
[ "$(calls)" = 1 ] && ok || bad "A5 40 KB plan: want 1 call, got $(calls)"
[ "$(cut -f2 "$T/calls.log")" = execute-run.txt ] && ok || bad "A5 40 KB plan outfile: $(cut -f2 "$T/calls.log")"
[ "$(cat "$T/prompt-1.txt" 2>/dev/null)" = "$SP_TEXT" ] && ok || bad "A5 40 KB plan prompt changed: $(head -c 80 "$T/prompt-1.txt" 2>/dev/null)"
[ "$(cut -f3 "$T/calls.log")" = 7200 ] && ok || bad "A5 40 KB plan timeout: $(cut -f3 "$T/calls.log")"
ls "$T/build"/execute-step-* >/dev/null 2>&1 && bad "A5 40 KB plan wrote execute-step files" || ok
[ -z "$(subjects)" ] && ok || bad "A5 40 KB plan wrote commits: $(subjects)"
grep -qF 'EXECUTE_STEPS: whole (rule=under, 8 steps, 40 KB)' "$T/build/pipeline.log" 2>/dev/null && ok || bad "A5 no 'whole (rule=under, 8 steps, 40 KB)' line"
new_repo "$T/repo"; prep 49664 20
STUB_ACTS=dirty EXECUTE_STEP_SPLIT_STEPS=0 EXECUTE_STEP_SPLIT_KB=0 drive
[ "$(calls)" = 1 ] && ok || bad "A5 knobs 0: want 1 call, got $(calls)"
[ "$(cut -f2 "$T/calls.log")" = execute-run.txt ] && ok || bad "A5 knobs 0 outfile: $(cut -f2 "$T/calls.log")"
[ "$(cat "$T/prompt-1.txt" 2>/dev/null)" = "$SP_TEXT" ] && ok || bad "A5 knobs 0 prompt changed"
ls "$T/build"/execute-step-* >/dev/null 2>&1 && bad "A5 knobs 0 wrote execute-step files" || ok
[ -z "$(subjects)" ] && ok || bad "A5 knobs 0 wrote commits: $(subjects)"

# =============================================================================
# A6. Step 1 is stopped by the no-progress stop and wrote nothing.
# =============================================================================
new_repo "$T/repo"; prep 49664 8
STUB_ACTS=np143 ES_NOW=1000000 drive
[ "$(calls)" = 1 ] && ok || bad "A6 want 1 call, got $(calls)"
[ "$(exrc)" = 143 ] && ok || bad "A6 EX_RC want 143, got '$(exrc)'"
[ -f "$T/build/execute-run.txt.noprogress" ] && ok || bad "A6 the step's .noprogress was not copied to execute-run.txt.noprogress"
grep -qF 'EXECUTE_STEPS: stopped at step 1 of 8 (rc=143)' "$T/build/pipeline.log" 2>/dev/null && ok || bad "A6 no stopped-at-step-1 line"
RC6=$(run_result)
[ "$RC6" = 5 ] && ok || bad "A6 the result block must exit 5, got $RC6"
case "$(head -1 "$T/build/RESULT" 2>/dev/null)" in "EXECUTE_EMPTY EXECUTE_NO_PROGRESS:"*) ok ;; *) bad "A6 RESULT is '$(head -1 "$T/build/RESULT" 2>/dev/null)'" ;; esac

# =============================================================================
# A7. Steps 1-2 finish, step 3 ends rc 124 with work: a partial line, rc 124.
# =============================================================================
new_repo "$T/repo"; prep 49664 8
STUB_ACTS="dirty dirty dirty124" ES_NOW=1000000 drive
HASH=$(plan_hash 8)
[ "$(calls)" = 3 ] && ok || bad "A7 want 3 calls, got $(calls)"
[ "$(exrc)" = 124 ] && ok || bad "A7 EX_RC want 124, got '$(exrc)'"
S=$(subjects)
[ "$(grep -c "^TK-3225 step [12]/8 \[p$HASH\]: " <<<"$S")" = 2 ] && ok || bad "A7 want 2 done step lines, got: $(tr '\n' '|' <<<"$S")"
[ "$(grep -c "^TK-3225 step 3/8 \[p$HASH\] partial: " <<<"$S")" = 1 ] && ok || bad "A7 want 1 partial line for step 3, got: $(tr '\n' '|' <<<"$S")"
[ "$(grep -c "^TK-3225 step 3/8 \[p$HASH\]: " <<<"$S")" = 0 ] && ok || bad "A7 step 3 has a done line"
cmp -s "$T/build/execute-run.txt" "$T/build/execute-step-3-run.txt" && ok || bad "A7 execute-run.txt is not step 3's outfile"
[ ! -e "$T/build/execute-run.txt.noprogress" ] && ok || bad "A7 a no-progress marker appeared"
[ "$(sed -n 3p "$T/build/execute-steps.txt" 2>/dev/null | cut -f5,6)" = "124	partial" ] && ok || bad "A7 row 3 is '$(sed -n 3p "$T/build/execute-steps.txt" 2>/dev/null)'"
grep -qF 'EXECUTE_STEPS: stopped at step 3 of 8 (rc=124)' "$T/build/pipeline.log" 2>/dev/null && ok || bad "A7 no 'stopped at step 3 of 8 (rc=124)' line"
if [ "$HAVE_LIB" = 1 ]; then
  ( cd "$T/repo" && KEY=TK-3225 BASE=main BUILD="$T/build" es_resume_pending ) && ok || bad "A7 a split stopped at step 3 must read as pending"
fi

# =============================================================================
# A8. The steps share no time budget: each step gets the full timeout.
# TEST-CHANGE (BH-11583): the premise "the steps share one stage timeout, and a
# split that spends it ends 124 before the next session" changes to "each
# session gets the full timeout and the split has no limit on total time". The
# drive is the same: 40 s per call against a 100 s timeout, 8 sessions.
# =============================================================================
new_repo "$T/repo"; prep 49664 8
STUB_ACTS="dirty dirty dirty dirty" STUB_TICK=40 ES_NOW=1000000 EXECUTE_TIMEOUT_SECS=100 drive
[ "$(calls)" = 8 ] && ok || bad "A8 want 8 calls (320 s of work against a 100 s timeout), got $(calls)"
[ "$(cut -f3 "$T/calls.log" | tr '\n' ' ')" = "100 100 100 100 100 100 100 100 " ] && ok || bad "A8 timeouts: $(cut -f3 "$T/calls.log" | tr '\n' ' ')"
[ "$(exrc)" = 0 ] && ok || bad "A8 EX_RC want 0, got '$(exrc)'"
[ "$(cat "$T/build/execute-run.txt" 2>/dev/null)" = "output of call 8" ] && ok || bad "A8 execute-run.txt is '$(head -c 200 "$T/build/execute-run.txt" 2>/dev/null)'"
grep -qF 'time budget spent' "$T/build/pipeline.log" 2>/dev/null && bad "A8 a budget line in pipeline.log: the split has no time budget" || ok

# =============================================================================
# A9. Resume point and pending, on real commits made by es_commit_step.
# =============================================================================
if [ "$HAVE_LIB" = 1 ]; then
  # A 3-step, 48 KB plan: a split of 3 sessions. HASH is its plan hash.
  new_repo "$T/repo"; prep 49664 3
  HASH=$( cd "$T/repo" && BUILD="$T/build" KEY=TK-3225 BASE=main; es_prepare "$BUILD/plan.md" >/dev/null 2>&1; printf '%s' "${_ES_HASH:-}" )
  [[ "$HASH" =~ ^[0-9a-f]{8}$ ]] && ok || bad "A9 es_prepare gave no 8-hex plan hash: '$HASH'"
  [ "$HASH" = "$(es_plan_hash "$T/build/execute-steps.plan.tsv" 3)" ] && ok || bad "A9 es_plan_hash disagrees with es_prepare"
  [ "$HASH" != "$(es_plan_hash "$T/build/execute-steps.plan.tsv" 4)" ] && ok || bad "A9 the plan hash does not bind the session count"
  # cs <k> <rc> [N] [hash] [dirty: 1|0] — es_commit_step as es_run calls it. Prints the outcome.
  cs() {
    [ "${5:-1}" = 1 ] && printf 'w%s-%s\n' "$1" "$2" > "$T/repo/f$1-$2.txt"
    ( cd "$T/repo" && KEY=TK-3225 BASE=main es_commit_step "$1" "${3:-3}" "T$1. part" "$2" "${4:-$HASH}" )
  }
  rp()   { ( cd "$T/repo" && KEY=TK-3225 BASE=main es_resume_point "$HASH" 3 ); }
  pend() { ( cd "$T/repo" && KEY=TK-3225 BASE=main BUILD="$T/build" es_resume_pending ); }
  raw()  { git -C "$T/repo" commit -q --allow-empty -m "$1"; }
  # The outcomes.
  [ "$(cs 1 0)" = committed ] && ok || bad "A9 rc 0 with work must be 'committed'"
  [ "$(cs 2 0 3 "$HASH" 0)" = marker ] && ok || bad "A9 rc 0 with no work must be 'marker'"
  [ "$(git -C "$T/repo" log -1 --format=%s)" = "TK-3225 step 2/3 [p$HASH]: T2. part" ] && ok || bad "A9 the empty marker commit is '$(git -C "$T/repo" log -1 --format=%s)'"
  [ "$(rp)" = 2 ] && ok || bad "A9 resume point after 2 of 3: '$(rp)'"
  pend && ok || bad "A9 2 of 3 must be pending"
  N0=$(git -C "$T/repo" rev-list --count main..HEAD)
  [ "$(cs 3 124 3 "$HASH" 0)" = nochange ] && ok || bad "A9 rc 124 with no work must be 'nochange'"
  [ "$(git -C "$T/repo" rev-list --count main..HEAD)" = "$N0" ] && ok || bad "A9 rc 124 with no work made a commit"
  [ "$(cs 3 124)" = partial ] && ok || bad "A9 rc 124 with work must be 'partial'"
  [ "$(rp)" = 2 ] && ok || bad "A9 a partial 3/3 line must not count: '$(rp)'"
  pend && ok || bad "A9 a partial 3/3 line must leave it pending"
  # The negative list: none of these is a done line for step 3 of this plan.
  for s in "TK-32250 step 3/3 [p$HASH]: x" "TK-3225 step 3/3 [pdeadbeef]: x" "TK-3225 step 3/4 [p$HASH]: x" \
           "note: TK-3225 step 3/3 [p$HASH]: x" "Revert \"TK-3225 step 3/3 [p$HASH]: x\"" "TK-3225 step 3/3: x"; do
    raw "$s"
    [ "$(rp)" = 2 ] && ok || bad "A9 the line '$s' moved the resume point: '$(rp)'"
    pend && ok || bad "A9 the line '$s' made a 2-of-3 split read as finished"
  done
  # The highest k wins, wherever the line is and in any order.
  [ "$(cs 3 0)" = committed ] && ok || bad "A9 step 3 rc 0 must be 'committed'"
  [ "$(rp)" = 3 ] && ok || bad "A9 resume point after 3 of 3: '$(rp)'"
  pend && bad "A9 3 of 3 must not be pending" || ok
  raw "TK-3225 step 1/3 [p$HASH]: an older line on top"
  [ "$(rp)" = 3 ] && ok || bad "A9 a newer 1/3 line must not lower the highest k: '$(rp)'"
  # Step lines of another plan hash only: resume point 0, and NOT pending, so
  # the ordinary checkpoint skip holds (lead review #11127 BLOCK money, case 2:
  # a finished split whose plan hash changed must not pay for every session again).
  new_repo "$T/repo"
  for k in 1 2 3; do raw "TK-3225 step $k/3 [pdeadbeef]: T$k"; done
  [ "$(rp)" = 0 ] && ok || bad "A9 other-hash lines only: resume point '$(rp)', want 0"
  pend && bad "A9 other-hash lines only must not be pending (the plan hash changed after the split)" || ok
  # A partial line of THIS hash, and no done line: pending at k=0.
  new_repo "$T/repo"
  raw "TK-3225 step 1/3 [p$HASH] partial: T1"
  pend && ok || bad "A9 a partial 1/3 line of this hash must be pending"
  # es_prepare is memoised per stage: a second call makes no settings read.
  : > "$T/knobs.log"
  ( cd "$T/repo" && KEY=TK-3225 BASE=main BUILD="$T/build"
    es_knobs() { echo k >> "$T/knobs.log"; _ES_STEPS=8; _ES_KB=40; _ES_MAX=8; }
    es_prepare "$BUILD/plan.md"; es_prepare "$BUILD/plan.md"; es_resume_pending; es_prepare "$BUILD/plan.md"
    [ "$_ES_HASH" = "$HASH" ] ) && ok || bad "A9 a memoised es_prepare lost the plan hash"
  [ "$(grep -c . "$T/knobs.log")" = 1 ] && ok || bad "A9 es_prepare read the knobs $(grep -c . "$T/knobs.log") times in one stage, want 1"
  ( cd "$T/repo" && KEY=TK-3225 BASE=main BUILD="$T/build"
    es_knobs() { echo k >> "$T/knobs.log"; _ES_STEPS=8; _ES_KB=40; _ES_MAX=8; }
    es_prepare "$BUILD/plan.md"; EXECUTE_STEP_MAX_SESSIONS=2 es_prepare "$BUILD/plan.md"; true )
  [ "$(grep -c . "$T/knobs.log")" = 3 ] && ok || bad "A9 a changed knob env must miss the es_prepare memo"
  # A key with a regex character.
  new_repo "$T/repo"
  raw "MKx3225 step 3/3 [p$HASH]: x"
  [ "$( cd "$T/repo" && KEY=MK.3225 BASE=main es_resume_point "$HASH" 3 )" = 0 ] && ok || bad "A9 KEY MK.3225 matched MKx3225"
  # No step line at all: not pending (the ordinary checkpoint skip rule).
  new_repo "$T/repo"; raw "feat: x"
  pend && bad "A9 a branch with no step line must not be pending" || ok
  # A whole plan: never pending, whatever the branch carries.
  new_repo "$T/repo"; raw "TK-3225 step 1/3 [p$HASH]: T1"
  mkplan "$T/a9-small.md" 3 2048
  ( cd "$T/repo" && KEY=TK-3225 BASE=main BUILD="$T/a9w" && mkdir -p "$BUILD" && cp "$T/a9-small.md" "$BUILD/plan.md" && es_resume_pending ) \
    && bad "A9 a whole plan must never be pending" || ok
fi

# =============================================================================
# A9s. BLOCK 2a: a finished split, squashed by the REAL CKPT_SQUASH_WIP.
# =============================================================================
python3 - "$PLANSH" "$T/squash.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
start = src.index("CKPT_SQUASH_WIP() {")
end = src.index("\n}\n", start) + len("\n}\n")
open(sys.argv[2], "w").write(src[start:end])
PY
[ -s "$T/squash.sh" ] && ok || bad "A9s could not extract CKPT_SQUASH_WIP"
squash() {
  ( cd "$T/repo" || exit 99
    PROJECT=project-6-os; KEY=TK-3225; BASE=main; BUILD="$T/build"; SQUASH_OK=1
    STAMP() { echo TS; }
    CKPT_WIP_COUNT() { git log --format=%s "$BASE..HEAD" | grep -c '^wip: checkpoint '; }
    # shellcheck disable=SC1090
    . "$T/squash.sh"; CKPT_SQUASH_WIP ) >/dev/null 2>&1
}
if [ "$HAVE_LIB" = 1 ]; then
  for last in 3 2; do
    new_repo "$T/repo"
    for k in $(seq 1 "$last"); do
      cs "$k" 0 >/dev/null
      [ "$k" = 1 ] && { printf 'wip\n' > "$T/repo/wip.txt"; git -C "$T/repo" add -A; git -C "$T/repo" commit -qm 'wip: checkpoint execute TS'; }
    done
    squash
    [ "$(git -C "$T/repo" rev-list --count main..HEAD)" = 1 ] && ok || bad "A9s ($last of 3) the squash did not collapse the branch: $(git -C "$T/repo" rev-list --count main..HEAD) commits"
    [ "$(git -C "$T/repo" log -1 --format=%s)" = "TK-3225 step 1/3 [p$HASH]: T1. part" ] && ok || bad "A9s ($last of 3) the squashed subject is '$(git -C "$T/repo" log -1 --format=%s)'"
    [ "$(rp)" = "$last" ] && ok || bad "A9s ($last of 3) resume point after the squash: '$(rp)'"
    if [ "$last" = 3 ]; then
      pend && bad "A9s a squashed finished split must not be pending" || ok
    else
      pend && ok || bad "A9s a squashed 2-of-3 split must be pending"
    fi
  done
fi

# =============================================================================
# A9e. BLOCK 2b: the last step changes nothing and ends rc 0.
# =============================================================================
new_repo "$T/repo"; prep 49664 3
STUB_ACTS="dirty dirty none" ES_NOW=1000000 drive
HASH=$(plan_hash 3)
[ "$(calls)" = 3 ] && ok || bad "A9e want 3 calls, got $(calls)"
[ "$(git -C "$T/repo" log -1 --format=%s)" = "TK-3225 step 3/3 [p$HASH]: T3. Build part 3 of the feature" ] && ok || bad "A9e the last commit is '$(git -C "$T/repo" log -1 --format=%s)'"
[ -z "$(git -C "$T/repo" diff HEAD~1 HEAD --name-only 2>/dev/null)" ] && ok || bad "A9e the 3/3 marker commit is not empty"
if [ "$HAVE_LIB" = 1 ]; then
  ( cd "$T/repo" && KEY=TK-3225 BASE=main BUILD="$T/build" es_resume_pending ) && bad "A9e a split whose last step changed nothing must not be pending" || ok
fi

# =============================================================================
# A9b. The real rb_execute: resume a half-done split; skip a finished branch.
# =============================================================================
run_rb() { # run_rb — rb_execute from bin/lib/rb/execute.sh in $T/repo on $T/build
  : > "$T/calls.log"; : > "$T/stale.log"; rm -f "$T"/prompt-*.txt
  ( cd "$T/repo" || exit 99
    PROJECT=project-6-os; KEY=TK-3225; BASE=main; BRANCH=ticket/TK-3225; BUILD="$T/build"
    EXECUTE_MODEL=fixture-model; CKPT_START_POINT=""; CKPT_RESUME_NOTE=""; KIND_EXEC_NOTE=""; REROUTE_EXEC_NOTE=""
    HARNESS="$H"; SP_STAGES_DIR="$DIR/prompts/stages"; CONTEXT_BUDGETS="$DIR/catalog/context-budgets.json"
    export HARNESS SP_STAGES_DIR CONTEXT_BUDGETS
    STAMP() { echo TS; }
    RESULT() { echo "$*" > "$BUILD/RESULT"; }
    YIELD_CHECK() { :; }; HOLD_STAGE_CHECK() { :; }; BB() { :; }; ee_on_empty() { :; }
    STAGE_LANE_DEFER() { :; }; CKPT_START() { :; }; CKPT_STOP() { :; }
    CKPT_WIP_COUNT()    { git log --format=%s "$BASE..HEAD" 2>/dev/null | grep -c  '^wip: checkpoint ' ; }
    CKPT_NONWIP_COUNT() { git log --format=%s "$BASE..HEAD" 2>/dev/null | grep -vc '^wip: checkpoint ' ; }
    CKPT_SQUASH_WIP() { echo squashed > "$BUILD/squashed"; }; CKPT_SQUASH_REFUSED() { :; }
    es_unset
    # shellcheck disable=SC1090
    . "$RB"
    rb_execute ) >"$T/rb.out" 2>&1
}
if [ "$HAVE_LIB" = 1 ]; then
  # Half done: steps 1-2 of a 3-session split. Only session 3 runs.
  new_repo "$T/repo"; prep 49664 3
  HASH=$( cd "$T/repo" && BUILD="$T/build"; es_prepare "$BUILD/plan.md" >/dev/null 2>&1; printf '%s' "${_ES_HASH:-}" )
  cs 1 0 >/dev/null; cs 2 0 >/dev/null
  STUB_ACTS=dirty ES_NOW=1000000 run_rb
  grep -q 'EXECUTE checkpoint hit' "$T/build/pipeline.log" 2>/dev/null && bad "A9b a half-done split hit the checkpoint skip" || ok
  [ "$(calls)" = 1 ] && ok || bad "A9b want 1 call (session 3), got $(calls): $(tail -5 "$T/rb.out")"
  [ "$(head -1 "$T/calls.log" | cut -f2)" = execute-step-3-run.txt ] && ok || bad "A9b first outfile: $(head -1 "$T/calls.log" | cut -f2)"
  grep -qF 'Steps 1..2 of this split are already committed' "$T/prompt-1.txt" 2>/dev/null && ok || bad "A9b the resumed prompt does not say steps 1..2 are committed"
  [ "$(grep -c "^TK-3225 step [123]/3 \[p$HASH\]: " <<<"$(subjects)")" = 3 ] && ok || bad "A9b want 3 step lines after the resume: $(subjects | tr '\n' '|')"
  [ -e "$T/build/squashed" ] && ok || bad "A9b the finished split did not reach the squash: $(cat "$T/build/RESULT" 2>/dev/null)"
  # Finished: steps 1-3 of the same plan. The checkpoint skip, no call.
  STUB_ACTS=dirty ES_NOW=1000000 run_rb
  grep -q 'EXECUTE checkpoint hit' "$T/build/pipeline.log" 2>/dev/null && ok || bad "A9b a finished split must hit the checkpoint skip"
  [ "$(calls)" = 0 ] && ok || bad "A9b a finished split made $(calls) calls"
fi
if [ "$HAVE_LIB" = 1 ]; then
  # A finished split re-entered with another EXECUTE_STEP_MAX_SESSIONS (the
  # plan hash binds the session count): the checkpoint skip, no call.
  new_repo "$T/repo"; prep 49664 3
  HASH=$( cd "$T/repo" && BUILD="$T/build"; es_prepare "$BUILD/plan.md" >/dev/null 2>&1; printf '%s' "${_ES_HASH:-}" )
  cs 1 0 >/dev/null; cs 2 0 >/dev/null; cs 3 0 >/dev/null
  EXECUTE_STEP_MAX_SESSIONS=2 STUB_ACTS=dirty ES_NOW=1000000 run_rb
  grep -q 'EXECUTE checkpoint hit' "$T/build/pipeline.log" 2>/dev/null && ok || bad "A9k a finished split under a new session count must hit the checkpoint skip"
  [ "$(calls)" = 0 ] && ok || bad "A9k a finished split under a new session count made $(calls) calls"
fi

# =============================================================================
# A9r. Lead review #11127 BLOCK money, case 1: a split stops at step 3 of 3
# with rc 124, the REAL BH-9123 relaunch loop (the result block) runs one
# whole session that finishes the plan, and a later entry of the real
# rb_execute must skip, not pay for session 3 again.
# =============================================================================
run_relaunch() { # the real prompt AND result blocks in one shell, ecb_* stubbed
  : > "$T/calls.log"; : > "$T/stale.log"; rm -f "$T"/prompt-*.txt
  ( cd "$T/repo" || exit 99
    PROJECT=project-6-os; KEY=TK-3225; BASE=main; BRANCH=ticket/TK-3225; BUILD="$T/build"
    HARNESS="$H"; EXECUTE_MODEL=fixture-model
    STAMP() { echo TS; }
    RESULT() { echo "$*" > "$BUILD/RESULT"; }
    sp_render() { printf -v "$2" '%s' "$SP_TEXT"; }
    STAGE_LANE_DEFER() { :; }; ee_on_empty() { :; }
    CKPT_START() { :; }; CKPT_STOP() { :; }; CKPT_WIP_COUNT() { echo 0; }
    CKPT_NONWIP_COUNT() { git log --format=%s "$BASE..HEAD" | grep -vc '^wip: checkpoint '; }
    CKPT_SQUASH_WIP() { echo squashed > "$BUILD/squashed"; }; CKPT_SQUASH_REFUSED() { :; }
    ecb_write() { return 0; }; ecb_checkpoint_text() { echo ck-fixture; }; ecb_record() { :; }
    ecb_render_resume() { printf -v "$1" '%s' 'Continue from checkpoint-brief.md.'; }
    ecb_resume_sid() { return 1; }; ecb_park() { :; }
    if [ "${DRIVE_ECB:-0}" = 1 ]; then ecb_start_prompt() { ECB_START_CHECKPOINT=ck-fixture; return 0; }; fi
    es_unset
    # shellcheck disable=SC1090
    . "$T/exec-prompt.sh"
    # shellcheck disable=SC1090
    . "$T/exec-result.sh" ) >"$T/relaunch.out" 2>&1
}
if [ "$HAVE_LIB" = 1 ]; then
  new_repo "$T/repo"; prep 49664 3
  STUB_ACTS="dirty dirty dirty124 commit" ES_NOW=1000000 run_relaunch
  HASH=$(plan_hash 3)
  [ "$(calls)" = 4 ] && ok || bad "A9r want 3 step calls and 1 relaunch, got $(calls): $(tr '\n' '|' < "$T/calls.log")"
  [ "$(sed -n 4p "$T/calls.log" | cut -f2)" = execute-run.txt ] && ok || bad "A9r call 4 is not the whole relaunch: $(sed -n 4p "$T/calls.log")"
  [ "$(git -C "$T/repo" log -1 --format=%s)" = "TK-3225 step 3/3 [p$HASH]: finished by the whole relaunch (BH-9123)" ] \
    && ok || bad "A9r the relaunch wrote no 3/3 line: '$(git -C "$T/repo" log -1 --format=%s)'"
  grep -qF 'EXECUTE_STEPS: the whole relaunch finished the split after step 2 of 3' "$T/build/pipeline.log" 2>/dev/null \
    && ok || bad "A9r no relaunch-finished line in pipeline.log"
  [ -e "$T/build/squashed" ] && ok || bad "A9r the finished relaunch did not reach the squash: $(cat "$T/build/RESULT" 2>/dev/null)"
  ( cd "$T/repo" && KEY=TK-3225 BASE=main BUILD="$T/build" es_resume_pending ) && bad "A9r a split finished by the relaunch must not be pending" || ok
  # The re-entry (the box died during gates): the skip, no paid call.
  STUB_ACTS=dirty ES_NOW=1000000 run_rb
  grep -q 'EXECUTE checkpoint hit' "$T/build/pipeline.log" 2>/dev/null && ok || bad "A9r the re-entry after the relaunch must hit the checkpoint skip"
  [ "$(calls)" = 0 ] && ok || bad "A9r the re-entry after the relaunch made $(calls) calls"
  # A relaunch that does NOT end rc 0 writes no done line: still pending.
  new_repo "$T/repo"; prep 49664 3
  STUB_ACTS="dirty dirty dirty124 dirty124 dirty124" ES_NOW=1000000 AGENT_LEDGER_MAX_ATTEMPTS=2 run_relaunch
  [ "$(grep -c '^TK-3225 step 3/3 \[p[0-9a-f]*\]: ' <<<"$(subjects)")" = 0 ] && ok || bad "A9r a relaunch that ended rc 124 wrote a done line: $(subjects | tr '\n' '|')"
  ( cd "$T/repo" && KEY=TK-3225 BASE=main BUILD="$T/build" es_resume_pending ) && ok || bad "A9r a relaunch that ended rc 124 must leave the split pending"
fi

# =============================================================================
# A9c. Lead review #11127 BLOCK money (c75b581c): the cross-build path. A later
# build finds steps 1..2 of 3 and a ledger checkpoint, so it starts whole from
# the checkpoint brief (DRIVE_ECB=1), and that session ends rc 0. Its 3/3 line
# must be written, so a re-entry of the real rb_execute skips with 0 calls.
# =============================================================================
if [ "$HAVE_LIB" = 1 ]; then
  new_repo "$T/repo"; prep 49664 3
  HASH=$( cd "$T/repo" && BUILD="$T/build"; es_prepare "$BUILD/plan.md" >/dev/null 2>&1; printf '%s' "${_ES_HASH:-}" )
  cs 1 0 >/dev/null; cs 2 0 >/dev/null
  DRIVE_ECB=1 STUB_ACTS=commit ES_NOW=1000000 run_relaunch
  [ "$(calls)" = 1 ] && [ "$(cut -f2 "$T/calls.log")" = execute-run.txt ] && ok || bad "A9c the checkpoint-brief start must run 1 whole call: $(tr '\n' '|' < "$T/calls.log")"
  [ "$(git -C "$T/repo" log -1 --format=%s)" = "TK-3225 step 3/3 [p$HASH]: finished by the whole session (BH-9123)" ] \
    && ok || bad "A9c the whole session wrote no 3/3 line: '$(git -C "$T/repo" log -1 --format=%s)'"
  ( cd "$T/repo" && KEY=TK-3225 BASE=main BUILD="$T/build" es_resume_pending ) && bad "A9c a split finished by a checkpoint-brief start must not be pending" || ok
  STUB_ACTS=dirty ES_NOW=1000000 run_rb
  grep -q 'EXECUTE checkpoint hit' "$T/build/pipeline.log" 2>/dev/null && ok || bad "A9c the re-entry after a checkpoint-brief finish must hit the checkpoint skip"
  [ "$(calls)" = 0 ] && ok || bad "A9c the re-entry after a checkpoint-brief finish made $(calls) calls"
  # The same start ending rc 124 writes no done line: still pending.
  new_repo "$T/repo"; prep 49664 3
  cs 1 0 >/dev/null; cs 2 0 >/dev/null
  DRIVE_ECB=1 STUB_ACTS="dirty124 dirty124" ES_NOW=1000000 AGENT_LEDGER_MAX_ATTEMPTS=2 run_relaunch
  [ "$(grep -c '^TK-3225 step 3/3 \[p[0-9a-f]*\]: ' <<<"$(subjects)")" = 0 ] && ok || bad "A9c a whole start that ended rc 124 wrote a done line: $(subjects | tr '\n' '|')"
fi

# An ordinary non-step commit on a branch, with a big plan: the skip, no call.
new_repo "$T/repo"; prep 49664 3
( cd "$T/repo" && printf 'x\n' > x.txt && git add -A && git commit -qm 'feat: x' )
STUB_ACTS=dirty run_rb
grep -q 'EXECUTE checkpoint hit' "$T/build/pipeline.log" 2>/dev/null && ok || bad "A9b an ordinary commit must still hit the checkpoint skip"
[ "$(calls)" = 0 ] && ok || bad "A9b the checkpoint skip must make no call, got $(calls)"

# =============================================================================
# A10. The knob file and the lanes registry.
# =============================================================================
KF="$DIR/catalog/lanes.d/_lib.execute-steps.json"
kn() { jq -r --arg e "$1" '.libs[0].knobs[] | select(.env==$e) | "\(.default) \(.zero_means // "-") \(.read_in)"' "$KF" 2>/dev/null; }
[ "$(kn EXECUTE_STEP_SPLIT_STEPS)" = "8 off bin/lib/execute-steps.sh" ] && ok || bad "A10 EXECUTE_STEP_SPLIT_STEPS: '$(kn EXECUTE_STEP_SPLIT_STEPS)'"
[ "$(kn EXECUTE_STEP_SPLIT_KB)" = "40 off bin/lib/execute-steps.sh" ] && ok || bad "A10 EXECUTE_STEP_SPLIT_KB: '$(kn EXECUTE_STEP_SPLIT_KB)'"
[ "$(kn EXECUTE_STEP_MAX_SESSIONS | cut -d' ' -f1,3)" = "8 bin/lib/execute-steps.sh" ] && ok || bad "A10 EXECUTE_STEP_MAX_SESSIONS: '$(kn EXECUTE_STEP_MAX_SESSIONS)'"
[ "$(jq -r '.libs[0].id' "$KF" 2>/dev/null)" = execute-steps ] && ok || bad "A10 the lib id must be execute-steps"
( cd "$DIR" && bin/lanes-build.sh --to "$T/lanes.json" ) >/dev/null 2>&1
[ "$(jq -r '[.libs[]? | select(.id=="execute-steps") | .knobs[].env] | sort | join(" ")' "$T/lanes.json" 2>/dev/null)" = "EXECUTE_STEP_MAX_SESSIONS EXECUTE_STEP_SPLIT_KB EXECUTE_STEP_SPLIT_STEPS" ] \
  && ok || bad "A10 the composed lanes registry does not carry the execute-steps lib and its 3 knobs"
# A knob value from the env reaches the decision (the settings row path is lib_env_apply's).
if [ "$HAVE_LIB" = 1 ]; then
  ( EXECUTE_STEP_SPLIT_STEPS=2 EXECUTE_STEP_SPLIT_KB=0 EXECUTE_STEP_MAX_SESSIONS=1; es_knobs; [ "$_ES_STEPS $_ES_KB $_ES_MAX" = "2 0 1" ] ) \
    && ok || bad "A10 es_knobs did not read the env values"
  ( es_knobs; [ "$_ES_STEPS $_ES_KB $_ES_MAX" = "8 40 8" ] ) && ok || bad "A10 es_knobs fallbacks are not 8/40/8"
fi

# =============================================================================
# A12. Step 2 is refused by the call guard: the refusal reaches the result block.
# =============================================================================
new_repo "$T/repo"; prep 49664 8
STUB_ACTS="dirty refuse74" ES_NOW=1000000 drive
HASH=$(plan_hash 8)
[ "$(calls)" = 2 ] && ok || bad "A12 want 2 calls, got $(calls)"
[ "$(exrc)" = 74 ] && ok || bad "A12 EX_RC want 74, got '$(exrc)'"
case "$(head -1 "$T/build/execute-run.txt" 2>/dev/null)" in
  "AGENT_CALL_REFUSED call-guard repeat execute paid=3/3"*) ok ;;
  *) bad "A12 execute-run.txt line 1 is '$(head -1 "$T/build/execute-run.txt" 2>/dev/null)'" ;;
esac
S=$(subjects)
[ "$(grep -c "^TK-3225 step 1/8 \[p$HASH\]: " <<<"$S")" = 1 ] && ok || bad "A12 step 1 has no done line"
[ "$(grep -c '^TK-3225 step 2/8' <<<"$S")" = 0 ] && ok || bad "A12 the refused step 2 has a line"
RC12=$(run_result)
[ "$RC12" = 3 ] && ok || bad "A12 the result block must exit 3, got $RC12"
case "$(head -1 "$T/build/RESULT" 2>/dev/null)" in "BUILD_DEFERRED execute refused by the call-guard: "*) ok ;; *) bad "A12 RESULT is '$(head -1 "$T/build/RESULT" 2>/dev/null)'" ;; esac
[ ! -e "$T/build/squashed" ] && ok || bad "A12 a refused split reached the squash"

# =============================================================================
# A13. A checkpoint-brief start, and a replan on branch, run whole.
# =============================================================================
new_repo "$T/repo"; prep 49664 8
DRIVE_ECB=1 STUB_ACTS=dirty drive
[ "$(calls)" = 1 ] && [ "$(cut -f2 "$T/calls.log")" = execute-run.txt ] && ok || bad "A13 a checkpoint-brief start must run whole: $(tr '\n' '|' < "$T/calls.log")"
new_repo "$T/repo"; prep 49664 8
printf 'plan\nabc123 TK-3225 old work\n' > "$T/build/replan-on-branch"
STUB_ACTS=dirty drive
[ "$(calls)" = 1 ] && [ "$(cut -f2 "$T/calls.log")" = execute-run.txt ] && ok || bad "A13 a replan on branch must run whole: $(tr '\n' '|' < "$T/calls.log")"

# =============================================================================
# A14. The stale sidecars of an earlier attempt are removed before the call.
# =============================================================================
new_repo "$T/repo"; prep 49664 8
for suf in noprogress ctxkill json; do echo stale > "$T/build/execute-step-1-run.txt.$suf"; done
echo stale > "$T/build/execute-run.txt.noprogress"
STUB_ACTS="dirty dirty dirty dirty dirty dirty dirty dirty" ES_NOW=1000000 drive
[ "$(calls)" = 8 ] && ok || bad "A14 want 8 calls, got $(calls)"
[ ! -s "$T/stale.log" ] && ok || bad "A14 a step call saw stale sidecars: $(tr '\n' '|' < "$T/stale.log")"
[ ! -e "$T/build/execute-run.txt.noprogress" ] && ok || bad "A14 a stale execute-run.txt.noprogress survived the split"
[ "$(exrc)" = 0 ] && ok || bad "A14 EX_RC want 0, got '$(exrc)'"

# =============================================================================
# F1. BLOCK 1: the step call fingerprint in the REAL CC().
# =============================================================================
python3 - "$PLANSH" "$T/cc.sh" <<'PY'
import sys
src = open(sys.argv[1]).read()
start = src.index("CC() { # CC <stage>")
end = src.index("\n}\n", start) + len("\n}\n")
open(sys.argv[2], "w").write(src[start:end])
PY
[ -s "$T/cc.sh" ] && ok || bad "F1 could not extract CC()"
FH="$T/f1h"; mkdir -p "$FH/bin"
cat > "$FH/bin/agent-call.sh" <<'EOF'
#!/bin/bash
printf '%s\t%s\t%s\n' "$1" "${5##*/}" "${AGENT_CALL_FP:-}" >> "$F1_LOG"
echo ok > "$5"
EOF
chmod +x "$FH/bin/agent-call.sh"
: > "$T/f1.log"
f1() { # f1 <build> <stage> <outfile> <build-fp>
  mkdir -p "$1"
  ( HARNESS="$FH"; PROJECT=project-6-os; KEY=TK-3225; BUILD="$1"; BUILD_CALL_FP="$4"; CG_ORIENT=""; VMAP_ORIENT=""
    export F1_LOG="$T/f1.log"
    cd "$T/repo" || exit 99
    STAMP() { echo TS; }; RESULT() { :; }; BB() { :; }
    # shellcheck disable=SC1090
    . "$T/cc.sh"
    CC "$2" fixture-model 60 "$1/$3" "prompt for $3" ) >/dev/null 2>&1
  tail -1 "$T/f1.log" | cut -f3
}
FPA=$(f1 "$T/f1/b1" execute execute-step-3-run.txt bfp-fixture-1)
FPB=$(f1 "$T/f1/b2" execute execute-step-3-run.txt bfp-fixture-1)
FP4=$(f1 "$T/f1/b1" execute execute-step-4-run.txt bfp-fixture-1)
FPW=$(f1 "$T/f1/b1" execute execute-run.txt bfp-fixture-1)
FPR=$(f1 "$T/f1/b1" review review-run.txt bfp-fixture-1)
[ "$FPA" = "bfp-fixture-1:execute-step-3-run.txt" ] && ok || bad "F1 step 3 fp is '$FPA'"
[ -n "$FPA" ] && [ "$FPA" = "$FPB" ] && ok || bad "F1 two builds with one build fp gave step 3 the fps '$FPA' and '$FPB'"
[ -n "$FP4" ] && [ "$FP4" != "$FPA" ] && ok || bad "F1 step 4 fp '$FP4' must differ from step 3 fp '$FPA'"
[ "$FPW" = bfp-fixture-1 ] && ok || bad "F1 the whole execute call fp is '$FPW', want the bare build fp"
[ -z "$FPR" ] && [ "$(grep -c '^review' "$T/f1.log")" = 1 ] && ok || bad "F1 a review call got fp '$FPR'"
FPN=$(f1 "$T/f1/b3" execute execute-step-3-run.txt "")
[ -z "$FPN" ] && ok || bad "F1 no build fp must pass no fp, got '$FPN'"

# =============================================================================
# A11. Vendor budget: no curl, wget or gh call.
# =============================================================================
[ ! -s "$T/net.log" ] && ok || bad "A11 a network/vendor stub was called: $(cat "$T/net.log")"

echo "execute-steps.bh-8883-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
