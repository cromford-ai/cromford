#!/bin/bash
# tests/pool-no-second-plan.bh-11603-test.sh — BH-11603 item 4, no second PLAN.
# A build key whose newest round on the hub was CAPPED after the plan stage,
# with a published plan and 1 or more `<KEY> step s/N` commits on its branch,
# is offered as kind `execute` (stage:"execute"), never as kind `plan`.
#
# PINNED:
#   B1-B4  the machine fact: ps_cap_fire and ps_gate_handoff
#          (bin/lib/pool-stage.sh) write `- step commits on the branch: <n>`
#          from the branch (2 of BH-1, the BH-10 commit not counted; 0 with no
#          step commit; `unknown` with no stage-progress lib).
#   B5-B6  writer -> reader round trip: the real brief + RESULT in a hub build
#          dir -> ppo_plan_kept (bin/lib/pool-plan-once.sh) rc 0.
#   D1-D12 the ppo_plan_kept decision table (plan.md "Failure modes").
#   K1-K6  pool_vm_job_kind (bin/lib/pool-vm-size.sh) with the fact, the knob
#          POOL_NO_SECOND_PLAN, and the real pool_job_stamp of bin/fly-pool.sh.
# Run from anywhere: bash tests/pool-no-second-plan.bh-11603-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
export HOME="$T/home"; mkdir -p "$HOME"
PSL="$DIR/bin/lib/pool-stage.sh"
PPO="$DIR/bin/lib/pool-plan-once.sh"
VMS="$DIR/bin/lib/pool-vm-size.sh"
. "$(dirname "$0")/lib/rb-execute-fixture.bh-9778.sh" || exit 1
HC="$T/hc"; mkdir -p "$HC/logs"
scratch_install_closure bin/lane-checkpoint.sh "$HC" >/dev/null || { echo "closure install of bin/lane-checkpoint.sh failed"; exit 1; }
scratch_install_closure bin/lib/pool-cap-forward.sh "$HC" >/dev/null || { echo "closure install of bin/lib/pool-cap-forward.sh failed"; exit 1; }
STEPLINE='^- step commits on the branch: '

# ══ B: the machine writes the step count ════════════════════════════════════
# mrepo <dir> <subject>... -> a pushed ticket/bh-7 branch, one commit per subject
mrepo() {
  local d="$1" s i=0; shift
  rbx_repo "$d"
  for s in "$@"; do
    i=$((i+1)); printf 'work %s\n' "$i" > "$d/wt/f$i.txt"
    rbx_git -C "$d/wt" add -A && rbx_git -C "$d/wt" commit -qm "$s"
  done
  git -C "$d/wt" push -q origin ticket/bh-7 2>/dev/null
  mkdir -p "$d/build"; : > "$d/build/pipeline.log"; printf '# Plan\nFILES: f1.txt\n' > "$d/build/plan.md"
}
# menv <dir> <libdir> <commands...> — one machine shell with the pipeline's names.
menv() {
  local d="$1" lib="$2"; shift 2
  ( cd "$d/wt" || exit 2
    HARNESS="$HC"; BUILD="$d/build"; WT="$d/wt"; BRANCH=ticket/bh-7; BASE=main; PROJECT=project-5; KEY=BH-1
    export POOL_SOFT_CAP_S=7200 PS_UPTIME_S=7300 LANE_GATE_DISABLE=1 CLAUDE_PROJECTS_DIR="$T/no-projects"
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
    preplan_record() { return 0; }; preplan_put() { return 0; }
    setting_get() { return 2; }
    # shellcheck source=/dev/null
    . "$lib/pool-stage.sh"
    eval "$*" )
}
steps() { sed -n "s/$STEPLINE//p" "$1/build/brief.md" 2>/dev/null; }

mrepo "$T/b1" "BH-1 step 1/3 [p1234abcd]" "BH-10 step 1/1 [pdeadbeef]" "BH-1 step 2/3 [p1234abcd]"
menv "$T/b1" "$DIR/bin/lib" 'ps_cap_fire execute' >/dev/null 2>&1
[ "$(steps "$T/b1")" = 2 ] && ok || bad "B1: two BH-1 step commits (the BH-10 one not counted) -> 2: '$(steps "$T/b1")' $(cat "$T/b1/build/brief.md" 2>/dev/null)"
grep -A1 -x -- '- plan published for the next machine: yes' "$T/b1/build/brief.md" | grep -q "${STEPLINE}2\$" && ok \
  || bad "B1b: the line comes right after the published line: $(cat "$T/b1/build/brief.md" 2>/dev/null)"
mrepo "$T/b2" "BH-1 wip work" "wip: checkpoint x"
menv "$T/b2" "$DIR/bin/lib" 'ps_cap_fire execute' >/dev/null 2>&1
[ "$(steps "$T/b2")" = 0 ] && ok || bad "B2: no step commit -> 0: '$(steps "$T/b2")'"
# No stage-progress lib: a lib dir and a HARNESS with no bin/lib/stage-progress.sh.
NL="$T/nolib"; mkdir -p "$NL/logs"
for L in bin/lane-checkpoint.sh bin/lib/pool-stage.sh bin/lib/pool-cap-forward.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$NL" ) >/dev/null || { echo "closure install of $L failed"; exit 1; }
done
rm -f "$NL/bin/lib/stage-progress.sh"
[ -f "$NL/bin/lib/pool-stage.sh" ] && [ ! -e "$NL/bin/lib/stage-progress.sh" ] && ok || bad "B3 setup: pool-stage.sh with no stage-progress.sh"
mrepo "$T/b3" "BH-1 step 1/1 [p1234abcd]"
menv "$T/b3" "$NL/bin/lib" 'HARNESS="'"$NL"'"; ps_cap_fire execute' >/dev/null 2>&1
[ "$(steps "$T/b3")" = unknown ] && ok || bad "B3: no stage-progress lib -> unknown: '$(steps "$T/b3")' $(cat "$T/b3/build/brief.md" 2>/dev/null)"
mrepo "$T/b4" "BH-1 step 1/2 [p1234abcd]"
menv "$T/b4" "$DIR/bin/lib" 'BUILDER_EXEC=1 ps_gate_handoff "builder gate" 2 "DATABASE_URL (suite rc 124)" ""' >/dev/null 2>&1
[ "$(head -1 "$T/b4/build/RESULT" 2>/dev/null | cut -d' ' -f1-2)" = "CAPPED stage=gate" ] && [ "$(steps "$T/b4")" = 1 ] && ok \
  || bad "B4: the gate brief carries the same line: '$(steps "$T/b4")' $(cat "$T/b4/build/brief.md" 2>/dev/null)"

# ══ D: ppo_plan_kept on scratch hub dirs ════════════════════════════════════
HB="$T/hub"; mkdir -p "$HB/builds"
# hd <key> <stamp12> <RESULT line|-> [brief text] -> a hub build dir
hd() {
  local d="$HB/builds/pool-project-5-$1-$2"; mkdir -p "$d"
  [ "$3" = - ] || printf '%s\n' "$3" > "$d/RESULT"
  [ -z "${4:-}" ] || printf '%b' "$4" > "$d/brief.md"
}
brief() { # brief <published> <steps|none>
  printf '# Soft-cap brief — X\n\n- capped at stage: execute, after 9000s (cap 7200s)\n- branch: ticket/x at 0123456789ab (0 wip checkpoint commit(s), pushed)\n- plan published for the next machine: %s\n' "$1"
  [ "$2" = none ] || printf -- '- step commits on the branch: %s\n' "$2"
  printf -- '- build dir on this machine: pool-x\n'
}
kept() { ( . "$PPO"; ppo_plan_kept "$HB" project-5 "$1" ) >/dev/null 2>&1; }
dcase() { # dcase <name> <want 0|1> <key> <message>
  kept "$3"; local rc=$?
  [ "$rc" = "$2" ] && ok || bad "$1: $4 (rc=$rc want $2)"
}
hd BH-201 202612090100 "CAPPED stage=execute after=9000s" "$(brief yes 3)"
dcase D1 0 BH-201 "CAPPED at execute, published, 3 steps -> kept"
hd BH-202 202612090100 "CAPPED stage=gate after=100s" "$(brief yes 1)"
dcase D2 0 BH-202 "CAPPED at the gate, published, 1 step -> kept"
hd BH-203 202612090100 "PR_CREATED https://github.com/example-org/project-5/pull/9"
hd BH-203 202612090200 "CAPPED stage=fix after=9000s" "$(brief yes 1)"
dcase D3 0 BH-203 "the newest dir decides (CAPPED fix over an older PR_CREATED)"
hd BH-204 202612090100 "CAPPED stage=plan after=9000s" "$(brief no 0)"
dcase D4 1 BH-204 "a plan-stage cap plans again"
hd BH-214 202612090100 "CAPPED stage=plan after=9000s" "$(brief yes 2)"
dcase D4b 1 BH-214 "a plan-stage cap plans again even with a published line and steps"
hd BH-205 202612090100 "CAPPED stage=execute after=9000s" "$(brief yes 0)"
dcase D5 1 BH-205 "no step commit plans again"
hd BH-206 202612090100 "CAPPED stage=execute after=9000s" "$(brief no 2)"
dcase D6 1 BH-206 "a plan not published plans again"
hd BH-207 202612090100 "CAPPED stage=execute after=9000s" "$(brief yes none)"
dcase D7 1 BH-207 "a brief with no step line (an older machine) plans again"
hd BH-208 202612090100 "CAPPED stage=execute after=9000s" "$(brief yes unknown)"
dcase D8 1 BH-208 "steps unknown plans again"
hd BH-209 202612090100 "CAPPED stage=execute after=9000s" "$(brief yes 3)"
hd BH-209 202612090200 "PR_CREATED https://github.com/example-org/project-5/pull/9"
dcase D9 1 BH-209 "a newer PR_CREATED dir decides: plan"
hd BH-210 202612090100 "CAPPED stage=execute after=9000s" "$(brief yes 3)"
hd BH-210 202612090200 "BUILD_DEFERRED After: TK-5 in flight"
dcase D10 1 BH-210 "a newer BUILD_DEFERRED dir decides: plan"
hd BH-211 202612090100 "CAPPED stage=execute after=9000s" "$(brief yes 3)"
hd BH-211 202612090200 -
dcase D11 0 BH-211 "a newest dir with no RESULT (in flight) is skipped"
hd BH-11603 202612090100 "CAPPED stage=execute after=9000s" "$(brief yes 3)"
dcase D12 1 BH-1 "BH-1 never reads a dir of BH-11603"
mkdir -p "$HB/builds/pool-project-5-BH-212-2026120901-x"; printf 'CAPPED stage=execute after=1s\n' > "$HB/builds/pool-project-5-BH-212-2026120901-x/RESULT"
brief yes 3 > "$HB/builds/pool-project-5-BH-212-2026120901-x/brief.md"
dcase D12b 1 BH-212 "a dir name that is not <key>-<12 digits> is not read"
OUT=$( . "$PPO"; ppo_plan_kept "$HB" project-5 BH-201 )
[[ "$OUT" =~ ^plan\ kept:\ .*pool-project-5-BH-201-202612090100\ steps=3$ ]] && ok || bad "D1b: the reason line names the dir and the steps: '$OUT'"
OUT=$( . "$PPO"; ppo_plan_kept "$HB" project-5 BH-205 ); RC=$?
[ "$RC" = 1 ] && [ "$(grep -c . <<<"$OUT")" = 1 ] && ok || bad "D5b: a refusal prints one reason line: '$OUT'"
( . "$PPO"; ppo_plan_kept "" project-5 BH-201 ) >/dev/null 2>&1 && bad "D13: an empty harness root is refused (rc 1), no path from an empty root" || ok

# ══ B5-B6: the real brief round-trips to the hub reader ═════════════════════
rt() { # rt <name> <machine dir> <key-in-hub>
  local d="$HB/builds/pool-project-5-$3-202612090300"; mkdir -p "$d"
  cp "$2/build/brief.md" "$2/build/RESULT" "$d/" 2>/dev/null
  kept "$3" && ok || bad "$1: the real brief + RESULT -> ppo_plan_kept rc 0: $(cat "$d/RESULT" 2>/dev/null) $(cat "$d/brief.md" 2>/dev/null)"
}
rt B5 "$T/b1" BH-301
rt B6 "$T/b4" BH-302

# ══ K: pool_vm_job_kind with the fact ═══════════════════════════════════════
printf '{"key":"BH-201"}\n' > "$T/j.json"
jk() { # jk <key> [HARNESS] [extra env...] -> the kind, under VM_CLASS=plan=model
  local k="$1" h="${2:-}"; shift; [ "$#" -gt 0 ] && shift
  env -i PATH="$PATH" VM_CLASS="plan=model" ${h:+HARNESS="$h"} P=project-5 "$@" bash -c '. "$1"; pool_vm_job_kind "$2" "$3"' _ "$VMS" "$k" "$T/j.json"
}
[ "$(jk BH-999 "$HB")" = plan ] && ok || bad "K1: a key with no hub dir is a plan job: $(jk BH-999 "$HB")"
[ "$(jk BH-201 "$HB")" = execute ] && ok || bad "K2: THE POINT: a kept plan is an execute job: $(jk BH-201 "$HB")"
[ "$(jk BH-201 "$HB" POOL_NO_SECOND_PLAN=0)" = plan ] && ok || bad "K3: POOL_NO_SECOND_PLAN=0 restores today's plan job"
[ "$(jk BH-205 "$HB")" = plan ] && ok || bad "K3b: no step commit stays a plan job"
[ "$(jk BH-201 "")" = plan ] && ok || bad "K6: no HARNESS -> today's answer (plan)"
[ "$(env -i PATH="$PATH" VM_CLASS="build=compute" HARNESS="$HB" P=project-5 bash -c '. "$1"; pool_vm_job_kind "$2" "$3"' _ "$VMS" BH-201 "$T/j.json")" = build ] && ok \
  || bad "K6b: with build=compute nothing changes (a whole build)"
# K4/K5: the real stamp of bin/fly-pool.sh on the kind.
STAMPFN=$(sed -n '/^pool_job_stamp() {/,/^}/p; /^pool_job_stamp_path() {/,/^}/p' "$DIR/bin/fly-pool.sh")
[ "$(grep -c '^pool_job_stamp\(_path\)\?() {' <<<"$STAMPFN")" = 2 ] && ok || bad "K0: pool_job_stamp/_path not in bin/fly-pool.sh"
eval "$STAMPFN"
export TMPDIR="$T/tmp"; mkdir -p "$TMPDIR"
cp "$T/j.json" "$T/q.json"
KIND=$(jk BH-201 "$HB"); PUSH=$(pool_job_stamp_path "$T/q.json" "$KIND")
[ "$(jq -r .stage "$PUSH" 2>/dev/null)" = execute ] && ok || bad "K4: the pushed copy has stage:execute: $(cat "$PUSH")"
cmp -s "$T/j.json" "$T/q.json" && ok || bad "K5: the queue file is unchanged: $(cat "$T/q.json")"
unset TMPDIR

echo "pool-no-second-plan: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
