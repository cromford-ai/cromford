#!/bin/bash
# tests/stage-progress.bh-11583-test.sh — BH-11583 slice 1: a pool build's
# round runs while it makes progress. The machine soft cap (BH-9065) is a stall
# window: ps_cap_due is true only when the work clock passed soft_cap_s seconds
# with no real milestone (bin/lib/stage-progress.sh).
#
#   T1  ticket test 1: 6 sessions, each adds one step commit, 30 h of fake
#       time: never due, no RESULT. Ticket test 8: the step rows of the ledger
#       equal the step lines of `git log $BASE..HEAD`. One MILESTONE event each.
#   T2  no milestone: not due 1 s before the window, due at it; the stop names
#       the window in brief.md, pipeline.log and one STALLED event, and the
#       RESULT line keeps its form.
#   T3  ticket test 3 on the machine: looks [milestone, none, milestone, none,
#       none] stop only at the fifth (work-only window 86400 s, so T12's rule
#       is not in this case).
#   T4  work that is not committed is a milestone; a tree seen before is not.
#   T5  completed test files (SUITE-PROGRESS of BH-11582) are a milestone; a
#       record with 0 files is not.
#   T6  a plan and a review verdict are milestones, once.
#   T7  the first look is the baseline: what an earlier round left is no
#       milestone, and another key's step commit is never one.
#   T8  model output is not a milestone.
#   T9  gate seconds stay off the clock.
#   T10 no session is cut: ps_cap_clamp returns the timeout, and ps_cap_due
#       compares no total time.
#   T11 the real CC() of bin/lib/rb/plan.sh: past 7,200 s with a milestone the
#       call is bought with its full timeout; with none the build is CAPPED.
#   T12 a work tree change is weak evidence: trees that change at each look
#       with no strong milestone stop at the work-only window (14400 s), with
#       rule=work-only; one tests milestone in between keeps the round; row 0
#       = a tree change never counts.
#   T13 the hub stamps work_only_s beside soft_cap_s; the runner hands it on.
#   T14 a dependency dir that is a symlink does not blind the work look.
# The clock is PS_UPTIME_S. No vendor is called.
# Run from anywhere: bash tests/stage-progress.bh-11583-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
PSL="$DIR/bin/lib/pool-stage.sh"
[ -r "$DIR/bin/lib/stage-progress.sh" ] && ok || bad "S0: bin/lib/stage-progress.sh is missing"
gitc() { git -c user.email=t@t -c user.name=t "$@"; }

# mk <name> -> sets B (build dir) and W (worktree on ticket/bh-7, base main).
mk() {
  B="$T/$1/build"; W="$T/$1/wt"; mkdir -p "$B"; : > "$B/pipeline.log"
  git init -q "$W"; gitc -C "$W" commit -q --allow-empty -m base; git -C "$W" branch -M main
  git -C "$W" checkout -q -b ticket/bh-7
}
# env_ — the build's variables, in the caller's (sub)shell. LIVE is the
# pipeline's stage-event helper: here it writes one line per event.
env_() {
  HARNESS="$T/no-harness"; BUILD="$B"; WT="$W"; BRANCH=ticket/bh-7; BASE=main; PROJECT=project-5; KEY=BH-7
  export POOL_SOFT_CAP_S=7200 PS_MAIN_PID="$BASHPID" LANE_GATE_DISABLE=1
  STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
  LIVE() { printf '%s|%s|%s\n' "$1" "$2" "$3" >> "$BUILD/live.log"; }
  # shellcheck disable=SC1090
  . "$PSL"
}
# look <uptime> [stage] -> one boundary: adds due|no to OUT. It runs in the
# build's own shell (no command substitution), as CC() calls ps_cap_due.
OUT=""
look() { PS_UPTIME_S="$1"; if ps_cap_due "${2:-execute}"; then OUT="${OUT:+$OUT }due"; else OUT="${OUT:+$OUT }no"; fi; }
rows() { awk -F'\t' -v k="$1" '$3 == k { n++ } END { print n + 0 }' "$B/milestones.tsv" 2>/dev/null; }
step() { echo "$1" >> "$W/f.txt"; git -C "$W" add -A; gitc -C "$W" commit -q -m "BH-7 step $1/6 [pabcdef12]: part $1"; }

# ══ T1: six sessions with a step commit each, 30 hours ══════════════════════
mk t1
r=$( env_; look 100
  for i in 1 2 3 4 5 6; do step "$i"; look $(( i * 18000 )); done
  echo "$OUT" )
[ "$r" = "no no no no no no no" ] && ok || bad "T1: 6 sessions, a step commit each, 108000 s: never due: '$r'"
[ ! -e "$B/RESULT" ] && ok || bad "T1b: no RESULT is written: $(cat "$B/RESULT" 2>/dev/null)"
NLOG=$(git -C "$W" log --format=%s main..HEAD | grep -cE '^BH-7 step [0-9]+/[0-9]+ ')
[ "$NLOG" = 6 ] && [ "$(rows step)" = "$NLOG" ] && ok \
  || bad "T1c: the ledger's step rows ($(rows step)) equal the step lines of git log ($NLOG)"
[ "$(grep -c '|MILESTONE|step ' "$B/live.log" 2>/dev/null)" = 6 ] && ok \
  || bad "T1d: one MILESTONE stage event per step: $(cat "$B/live.log" 2>/dev/null)"
[ "$(rows work)" = 0 ] && ok || bad "T1e: a step commit is one row, not a step row and a work row: work=$(rows work)"
[ "$(awk -F'\t' '$3 == "step" { print $1 }' "$B/milestones.tsv" | tail -1)" = 108000 ] && ok \
  || bad "T1f: the row carries the work clock of the look: $(cat "$B/milestones.tsv")"

# ══ T2: no milestone ════════════════════════════════════════════════════════
mk t2
r=$( env_; WT=""; BRANCH=""
  look 100; look 7199; look 7200
  ps_cap_fire execute; echo "$OUT rc=$?" )
[ "$r" = "no no due rc=0" ] && ok || bad "T2: not due at 7199 s, due at 7200 s, the fire lands: '$r'"
[ "$(cat "$B/RESULT" 2>/dev/null)" = "CAPPED stage=execute after=7200s" ] && ok \
  || bad "T2b: the RESULT line keeps its form: '$(cat "$B/RESULT" 2>/dev/null)'"
grep -qxF -- '- stall: rule=idle: no real milestone for 7200s of work (window 7200s, row lane.fly-pool.<project>.pool_machine_soft_cap_s; work-only window 14400s, row lane.fly-pool.<project>.pool_machine_work_only_s); milestones this round: 0; last: none' "$B/brief.md" 2>/dev/null && ok \
  || bad "T2c: brief.md names the window that passed: $(cat "$B/brief.md" 2>/dev/null)"
grep -q 'STAGE STALL execute rule=idle: no real milestone for 7200s of work (window 7200s, work-only window 14400s)' "$B/pipeline.log" && ok \
  || bad "T2d: pipeline.log has the STAGE STALL line: $(cat "$B/pipeline.log")"
[ "$(grep -c '^execute|STALLED|rule=idle: no real milestone for 7200s' "$B/live.log" 2>/dev/null)" = 1 ] && ok \
  || bad "T2e: one STALLED stage event: $(cat "$B/live.log" 2>/dev/null)"
grep -qx -- '- capped at stage: execute, after 7200s (cap 7200s)' "$B/brief.md" && ok || bad "T2f: the brief line that ps_cap_keep_plan reads is unchanged"

# ══ T3: [milestone, none, milestone, none, none] ════════════════════════════
mk t3
r=$( env_; export POOL_WORK_ONLY_S=86400; look 100
  echo a > "$W/a.txt"; look 4000
  look 8000
  echo b > "$W/b.txt"; look 12000
  look 16000; look 20000
  echo "$OUT" )
[ "$r" = "no no no no no due" ] && ok || bad "T3: due only at the fifth look (8000 s after the last milestone): '$r'"

# ══ T4: work that is not committed; a tree seen before ══════════════════════
mk t4
r=$( env_; look 100 >/dev/null
  echo x > "$W/a.txt"; look 200 >/dev/null; n1=$(stp_count)
  echo y > "$W/a.txt"; look 300 >/dev/null; n2=$(stp_count)
  echo x > "$W/a.txt"; look 400 >/dev/null; n3=$(stp_count)
  look 500 >/dev/null; n4=$(stp_count)
  echo "$n1 $n2 $n3 $n4 $(stp_last_clock) $(git -C "$W" status --porcelain | tr -d '\n')" )
[ "$r" = "1 2 2 2 300 ?? a.txt" ] && ok \
  || bad "T4: new work trees count (1, 2), a tree seen before does not (2), the real index is untouched: '$r'"
[ ! -e "$B/milestones.index" ] && ok || bad "T4b: the private index is removed after each look"

# ══ T5: completed test files ════════════════════════════════════════════════
mk t5
r=$( env_; look 100 >/dev/null
  echo "now [project-5/BH-7] SUITE-PROGRESS prepr files=0/unknown secs=30 outcome=done" >> "$B/pipeline.log"; look 200 >/dev/null; n1=$(stp_count)
  echo "now [project-5/BH-7] SUITE-PROGRESS prepr files=14/40 secs=900 outcome=stalled — HARNESS_STALL: x" >> "$B/pipeline.log"; look 300 >/dev/null; n2=$(stp_count)
  look 400 >/dev/null; echo "$n1 $n2 $(stp_count) $(awk -F'\t' '$3 == "tests" { print $4 }' "$B/milestones.tsv")" )
[ "$r" = "0 1 1 prepr files=14/40" ] && ok || bad "T5: a record with completed files is one milestone, a record with 0 files is none: '$r'"

# ══ T6: a plan and a review verdict ═════════════════════════════════════════
mk t6
r=$( env_; look 100 >/dev/null
  echo '# Plan' > "$B/plan.md"; look 200 >/dev/null; n1=$(stp_count)
  echo '# Plan v2' > "$B/plan.md"; look 300 >/dev/null; n2=$(stp_count)
  echo 'APPROVE' > "$B/review.md"; look 400 >/dev/null; n3=$(stp_count)
  echo 'APPROVE again' > "$B/review.md"; look 500 >/dev/null; n4=$(stp_count)
  echo fix > "$W/a.txt"; look 600 >/dev/null; n5=$(stp_count)
  echo 'APPROVE the fix' > "$B/review.md"; look 700 >/dev/null; n6=$(stp_count)
  echo "$n1 $n2 $n3 $n4 $n5 $n6 $(rows plan) $(rows review)" )
[ "$r" = "1 1 2 2 3 4 1 2" ] && ok \
  || bad "T6: plan once; a verdict once per work tree (a new text for the same tree is none): '$r'"

# ══ T7: the first look is the baseline ══════════════════════════════════════
mk t7
r=$( env_; step 1; step 2; gitc -C "$W" commit -q --allow-empty -m "BH-70 step 3/6 [pabcdef12]: other key"
  echo '# Plan' > "$B/plan.md"; echo left > "$W/left.txt"
  look 100; OUT="$OUT $(stp_count)"
  gitc -C "$W" commit -q --allow-empty -m "BH-70 step 4/6 [pabcdef12]: other key"
  look 7200; echo "$OUT $(stp_count) $(rows step)" )
[ "$r" = "no 0 due 0 0" ] && ok || bad "T7: what was there at the first look is no milestone, so the round is due at the window: '$r'"
[ "$(awk -F'\t' '$3 == "base" { print $4 }' "$B/milestones.tsv" | cut -d' ' -f1)" = "steps=2" ] && ok \
  || bad "T7b: the base row counts the 2 step commits of this key only: $(cat "$B/milestones.tsv")"

# ══ T8: model output is not a milestone ═════════════════════════════════════
mk t8
r=$( env_; look 100
  echo "tool result 1" >> "$B/execute-run.txt"; look 3600
  echo "tool result 2" >> "$B/execute-run.txt"; echo "now [project-5/BH-7] EXECUTE session 2" >> "$B/pipeline.log"
  look 7200; echo "$OUT $(stp_count)" )
[ "$r" = "no no due 0" ] && ok || bad "T8: session output and log lines move no window: '$r'"

# ══ T12: work tree changes alone are weak evidence ══════════════════════════
# tick <uptime> — a new work tree, then one look.
tick() { echo "$1" > "$W/loop.txt"; look "$1"; }
mk t12a
r=$( env_; WT="$W"; look 100
  tick 3600; tick 7200; tick 10800; tick 14399; tick 14400
  WT=""; BRANCH=""; ps_cap_fire execute; echo "$OUT rc=$? $PS_STALL_RULE" )
[ "$r" = "no no no no no due rc=0 work-only" ] && ok \
  || bad "T12a THE POINT: a new tree at each look and no strong milestone: not due at 14399 s, due at 14400 s (rule work-only): '$r'"
grep -q '^- stall: rule=work-only: work tree changes only, no strong milestone for 14400s of work (window 7200s, .*work-only window 14400s, row lane.fly-pool.<project>.pool_machine_work_only_s); milestones this round: 5; last: work ' "$B/brief.md" 2>/dev/null && ok \
  || bad "T12b: brief.md names rule=work-only: $(grep '^- stall' "$B/brief.md" 2>/dev/null)"
grep -q 'STAGE STALL execute rule=work-only: ' "$B/pipeline.log" && [ "$(grep -c '^execute|STALLED|rule=work-only: ' "$B/live.log" 2>/dev/null)" = 1 ] && ok \
  || bad "T12c: the STAGE STALL line and the STALLED event name rule=work-only: $(grep STALL "$B/pipeline.log" "$B/live.log" 2>/dev/null)"
mk t12d
r=$( env_; look 100
  tick 3600; tick 7200
  echo "now [project-5/BH-7] SUITE-PROGRESS prepr files=3/40 secs=600 outcome=done" >> "$B/pipeline.log"; tick 10800
  tick 14400; tick 18000; tick 21600; tick 25199; tick 25200
  echo "$OUT" )
[ "$r" = "no no no no no no no no due" ] && ok \
  || bad "T12d: one tests milestone at 10800 s keeps the round to 25199 s; due at 25200 s (10800 + 14400): '$r'"
mk t12e
r=$( env_; export POOL_WORK_ONLY_S=0; look 100
  tick 3600; tick 7199; tick 7200; echo "$OUT $PS_STALL_RULE $(stp_count)" )
[ "$r" = "no no no due work-only 3" ] && ok \
  || bad "T12e: row 0: 3 new trees count for nothing, due at the 7200 s window: '$r'"
mk t12f
r=$( env_; export POOL_WORK_ONLY_S=0; look 100
  tick 3600; step 1; look 7000; tick 10000; look 14199; look 14200; echo "$OUT" )
[ "$r" = "no no no no no due" ] && ok \
  || bad "T12f: row 0: a step commit at 7000 s still moves the window (due at 14200 s): '$r'"
r=$(env -i PATH="$PATH" POOL_WORK_ONLY_S=abc bash -c '. "$1"; stp_work_only_s' _ "$DIR/bin/lib/stage-progress.sh")
[ "$r" = 14400 ] && ok || bad "T12g: a value that is not a number is the fallback 14400: '$r'"

# ══ T13: the hub stamp and the runner ═══════════════════════════════════════
STAMPFN=$(sed -n '/^pool_job_stamp() {/,/^}/p' "$DIR/bin/fly-pool.sh")
printf '{"key":"BH-7"}\n' > "$T/j13.json"
r=$( eval "$STAMPFN"; export TMPDIR="$T"; unset POOL_MACHINE_SOFT_CAP_S POOL_MACHINE_WORK_ONLY_S; p=$(pool_job_stamp "$T/j13.json" execute); jq -c '[.soft_cap_s,.work_only_s]' "$p" )
[ "$r" = '[7200,14400]' ] && ok || bad "T13a: the stamp adds work_only_s 14400 beside soft_cap_s: $r"
r=$( eval "$STAMPFN"; export TMPDIR="$T"; p=$(POOL_MACHINE_WORK_ONLY_S=0 pool_job_stamp "$T/j13.json" execute); jq -c '[.soft_cap_s,.work_only_s]' "$p" )
[ "$r" = '[7200,0]' ] && ok || bad "T13b: row 0 is stamped as 0, not dropped: $r"
r=$( eval "$STAMPFN"; export TMPDIR="$T"; p=$(POOL_MACHINE_SOFT_CAP_S=0 pool_job_stamp "$T/j13.json" execute); jq -c '[.soft_cap_s,.work_only_s]' "$p" )
[ "$r" = '[null,null]' ] && ok || bad "T13c: cap off drops both fields: $r"
RUNNER=$(cat "$DIR/fly/builder-runner.sh")
grep -qF "work_only=\$(jq -r '.work_only_s // \"\"' \"\$JOB\"" <<< "$RUNNER" && grep -qF 'POOL_WORK_ONLY_S="$work_only"' <<< "$RUNNER" && ok \
  || bad "T13d: fly/builder-runner.sh reads work_only_s and hands POOL_WORK_ONLY_S to run-build.sh"
[ "$(jq -r .env "$DIR/catalog/lanes.d/fly-pool.knobs.d/POOL_MACHINE_WORK_ONLY_S.json")" = POOL_MACHINE_WORK_ONLY_S ] \
  && [ "$(jq -r .default "$DIR/catalog/lanes.d/fly-pool.knobs.d/POOL_MACHINE_WORK_ONLY_S.json")" = 14400 ] && ok \
  || bad "T13e: the knob file names POOL_MACHINE_WORK_ONLY_S with default 14400"
[ "$(printf %s 'lane.fly-pool.project-6-os.pool_machine_work_only_s' | wc -c | tr -d ' ')" -le 64 ] && ok || bad "T13f: the row key is over 64 characters"

# ══ T14: a dependency dir that is a symlink ═════════════════════════════════
mk t14
mkdir -p "$T/t14/deps"; ln -s "$T/t14/deps" "$W/node_modules"
r=$( env_; look 100; echo x > "$W/a.txt"; look 200; echo "$(stp_count) $(rows work)" )
[ "$r" = "1 1" ] && ok || bad "T14: with node_modules a symlink a new work tree is still a milestone: '$r'"

# ══ T9: gate seconds stay off the clock ═════════════════════════════════════
mk t9
r=$( env_; printf 'prepush\t1800\nselection\t1800\n' > "$B/cap-gate-seconds.tsv"
  look 100; look 10799; look 10800; echo "$OUT" )
[ "$r" = "no no due" ] && ok || bad "T9: 3600 gate s: due at 10800 s of uptime, not at 10799: '$r'"

# ══ T10: no session is cut ══════════════════════════════════════════════════
r=$(env -i PATH="$PATH" POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7000 bash -c '. "$1"; ps_cap_clamp 3600' _ "$PSL")
[ "$r" = 3600 ] && ok || bad "T10: 200 s before the window a session keeps its full 3600 s: '$r'"
DUEFN=$(sed -n '/^ps_cap_due() {/,/^}/p' "$PSL")
grep -q 'PS_IDLE_S" -ge "\$c"' <<< "$DUEFN" && ! grep -q '"\$u" -ge' <<< "$DUEFN" && ok \
  || bad "T10b: ps_cap_due compares the seconds since the last milestone, never the total time: $DUEFN"

# ══ T11: the real CC() ══════════════════════════════════════════════════════
CCFN=$(sed -n '/^CC() {/,/^}/p' "$DIR/bin/lib/rb/plan.sh")
[ -n "$CCFN" ] && ok || bad "T11: CC() not found in bin/lib/rb/plan.sh"
mkdir -p "$T/h11/bin"
printf '#!/bin/bash\necho "$1 $4" >> "%s/agent-calls"\nexit 0\n' "$T" > "$T/h11/bin/agent-call.sh"; chmod +x "$T/h11/bin/agent-call.sh"
# cc_case <name> <work: yes|no> -> rc|RESULT|agent calls, at 9000 s of uptime
cc_case() {
  mk "$1"; : > "$T/agent-calls"
  ( env_; HARNESS="$T/h11"; WT=""; BRANCH=""; FIX_MODEL=m; CG_ORIENT=""; VMAP_ORIENT=""; PREPR_SECTION=""; BB() { :; }
    WT="$W"; look 100 >/dev/null
    [ "$2" = yes ] && { echo fix > "$W/a.txt"; look 8000 >/dev/null; }
    WT="$W"; cd "$W" || exit 9
    eval "$CCFN"
    PS_UPTIME_S=9000
    [ "$2" = yes ] || { WT=""; BRANCH=""; }
    CC fix m 900 "$BUILD/fix-run.txt" "fix it" )
  echo "$?|$(cat "$B/RESULT" 2>/dev/null)|$(paste -sd, "$T/agent-calls")"
}
r=$(cc_case t11a yes)
[ "$r" = "0||fix 900" ] && ok || bad "T11a: 9000 s up, a milestone 1000 s ago: the call is bought with its full 900 s: '$r'"
r=$(cc_case t11b no)
[ "$r" = "3|CAPPED stage=fix after=9000s|" ] && ok || bad "T11b: 9000 s up and no milestone: CAPPED before the call: '$r'"

echo "stage-progress.bh-11583: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
