#!/bin/bash
# tests/gate-only-retry.bh-11583-test.sh — BH-11583 slice 2a: a pre-PR gate
# that could not run on a pool machine is offered again AT THE GATE, and the
# execute call guard key names the start tree of a resumed branch.
#
# Before: the machine ended BUILD_DEFERRED. The next round bought a new PLAN,
# a new EXECUTE and each review lens for a tree that was complete, and the
# call guard refused the third execute call of one plan also when each round
# started from a new tree.
#
#   P   the gate-retry line: write, parse, malformed lines, the work id.
#   D   pcf_gate_decide: the park table (same work + no more files = no progress).
#   L   the lens pass record and the carry check: every doubt case says "run".
#   M   the machine: ps_gate_handoff and pv_block on and off the pool.
#   F   the hub, driven through the real bin/fly-pool.sh reap: directive,
#       park (queue row FAILED, one alert with cause=, nothing requeued).
#   N   the next machine: the real rb_execute makes 0 execute calls on the
#       handed-over tree and 1 on another tree.
#   B   the execute ledger key: fresh branch as BH-11155, resumed branch with
#       :t<tree12>, an unchanged tree keeps ONE key over 3 rounds.
# Run from anywhere: bash tests/gate-only-retry.bh-11583-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
export HOME="$T/home"; mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
PCF="$DIR/bin/lib/pool-cap-forward.sh"
T1=1111111111111111111111111111111111111111
T2=2222222222222222222222222222222222222222
W1=aaaaaaaaaaaaaaaa
W2=bbbbbbbbbbbbbbbb
has() { grep -qF -- "$2" "$1" 2>/dev/null; }   # has <file> <fixed text>

# ══ P: the gate-retry line ══════════════════════════════════════════════════
# shellcheck source=/dev/null
. "$PCF" 2>/dev/null || bad "P0: bin/lib/pool-cap-forward.sh does not source"
command -v pcf_gate_line >/dev/null 2>&1 || { bad "P0: no pcf_gate_line in bin/lib/pool-cap-forward.sh"; echo "PASS=$PASS FAIL=$FAIL"; exit 1; }
pcf_gate_line "builder gate" "DATABASE_URL (suite rc 124)" "$T1" "$W1" 7 12 review,security > "$T/gl.md"
[ "$(cat "$T/gl.md")" = "- gate-retry: step=builder_gate cause=DATABASE_URL_(suite_rc_124) tree=$T1 work=$W1 files=7/12 lenses=review,security" ] && ok \
  || bad "P1: the line is one token per field: '$(cat "$T/gl.md")'"
[ "$(pcf_gate_parse "$T/gl.md")" = "builder_gate DATABASE_URL_(suite_rc_124) $T1 $W1 7 12 review,security" ] && ok \
  || bad "P2: pcf_gate_line -> pcf_gate_parse round trip: '$(pcf_gate_parse "$T/gl.md")'"
pcf_gate_line "rebase typecheck" 'tsc exit 134; `rm -rf` $(x)' "$T1" nope x y "review,bogus" > "$T/gl2.md"
[ "$(pcf_gate_parse "$T/gl2.md")" = "rebase_typecheck tsc_exit_134_rm_-rf_(x) $T1 unknown 0 unknown none" ] && ok \
  || bad "P3: unsafe text is dropped; a bad work id, count or lens list becomes unknown, 0, none: '$(cat "$T/gl2.md")'"
for l in "- gate-retry: step=g cause=c tree=${T1:1} work=$W1 files=1/2 lenses=none" \
         "- gate-retry: step=g cause=c tree=$T1 files=1/2 lenses=none" \
         "- gate-retry: step=g cause=c tree=$T1 work=$W1 files=1/2 lenses=review,all" \
         "- gate-retry: step=g cause=c tree=$T1 work=$W1 files=x/2 lenses=none" \
         "  - gate-retry: step=g cause=c tree=$T1 work=$W1 files=1/2 lenses=none"; do
  printf '%s\n' "$l" > "$T/gl-bad.md"
  pcf_gate_parse "$T/gl-bad.md" >/dev/null 2>&1 && bad "P4: a malformed line must not parse: '$l'" || ok
done
pcf_gate_parse "$T/no-such-file" >/dev/null 2>&1 && bad "P5: no brief file must not parse" || ok
[ "$(pcf_decide gate 7200 "$T1" none "$T/no-sigs" 1)" = "forward 0 gate-retry" ] && ok \
  || bad "P6: pcf_decide sends stage gate forward: '$(pcf_decide gate 7200 "$T1" none "$T/no-sigs" 1)'"

# ══ D: the park table ═══════════════════════════════════════════════════════
row() { printf '%s\t%s\t7200\t%s\tnone\t100\t0%s\n' 1 "$1" "$2" "${3:+$'\t'$3}${4:+$'\t'$4}"; }   # row <stage> <tree> [files] [work]
dec() { pcf_gate_decide "$1" "$2" "$T/d.sigs" "${3:-2}"; }
: > "$T/d.sigs"
[ "$(dec "$W1" 0)" = "forward 1" ] && ok || bad "D1: the first gate try goes forward: '$(dec "$W1" 0)'"
row gate "$T1" 0 "$W1" > "$T/d.sigs"
[ "$(dec "$W1" 0)" = "park 2" ] && ok || bad "D2: the same work and no more files a second time parks: '$(dec "$W1" 0)'"
row gate "$T1" 7 "$W1" > "$T/d.sigs"
[ "$(dec "$W1" 7)" = "park 2" ] && ok || bad "D3: the same count of completed files is no new progress: '$(dec "$W1" 7)'"
[ "$(dec "$W1" 5)" = "park 2" ] && ok || bad "D3b: fewer completed files is no new progress: '$(dec "$W1" 5)'"
[ "$(dec "$W1" 9)" = "forward 1" ] && ok || bad "D4: more completed test files is progress: '$(dec "$W1" 9)'"
[ "$(dec "$W2" 0)" = "forward 1" ] && ok || bad "D5: new work is progress: '$(dec "$W2" 0)'"
{ row gate "$T1" 0 "$W1"; row execute "$T1"; } > "$T/d.sigs"
[ "$(dec "$W1" 0)" = "forward 1" ] && ok || bad "D6: a round of another stage between two gate tries starts the count again: '$(dec "$W1" 0)'"
{ row gate "$T1" 0 "$W1"; row gate "$T2" 0 "$W1"; } > "$T/d.sigs"
[ "$(dec "$W1" 0 3)" = "park 3" ] && ok || bad "D7: a base that moved (new tree, same work) is not progress; max 3 parks at try 3: '$(dec "$W1" 0 3)'"
row gate "$T1" 0 "$W1" > "$T/d.sigs"
[ "$(dec "$W1" 0 3)" = "forward 2" ] && ok || bad "D8: max 3 lets try 2 go forward: '$(dec "$W1" 0 3)'"
row gate "$T1" > "$T/d.sigs"
[ "$(dec "$T1" 0)" = "park 2" ] && ok || bad "D9: a row with no work id is compared on its tree: '$(dec "$T1" 0)'"
[ "$(dec "$W1" 0 junk)" = "forward 1" ] && ok || bad "D10: a max that is not a number is the fallback 2 (work differs from the tree id here): '$(dec "$W1" 0 junk)'"

# ══ L: the lens pass record and the carry check ═════════════════════════════
. "$(dirname "$0")/lib/rb-execute-fixture.bh-9778.sh" || exit 1
rbx_repo "$T/l1"; LW="$T/l1/wt"
printf 'work\n' > "$LW/feature.txt"; rbx_git -C "$LW" add -A && rbx_git -C "$LW" commit -qm 'BH-7 work'
LT=$(git -C "$LW" rev-parse 'HEAD^{tree}')
LB="$T/l1/build"; mkdir -p "$LB"
lp() { ( cd "$LW" && BUILD="$LB" && . "$PCF" && pcf_lens_passed ); }
lc() { ( cd "$LW" && BUILD="$LB" RB_CAP_BRIEF_FILE="$1" && . "$PCF" && pcf_lens_carried "$2" ); }
[ "$(lp)" = none ] && ok || bad "L1: no record file -> none: '$(lp)'"
( cd "$LW" && BUILD="$LB" && . "$PCF" && pcf_lens_record review && pcf_lens_record refute && pcf_lens_record bogus )
[ "$(cat "$LB/lens-pass.tsv" 2>/dev/null)" = "review"$'\t'"$LT"$'\n'"refute"$'\t'"$LT" ] && ok \
  || bad "L2: pcf_lens_record writes <lens> TAB <tree of HEAD>, and no row for an unknown lens: '$(cat "$LB/lens-pass.tsv" 2>/dev/null)'"
[ "$(lp)" = "review,refute" ] && ok || bad "L3: the passed lenses of HEAD's tree: '$(lp)'"
printf 'x\n' > "$LW/dirty.txt"
[ "$(lp)" = none ] && ok || bad "L4 (doubt): a dirty worktree -> none: '$(lp)'"
rm -f "$LW/dirty.txt"
printf 'more\n' >> "$LW/feature.txt"; rbx_git -C "$LW" commit -qam 'BH-7 more work'
[ "$(lp)" = none ] && ok || bad "L5 (doubt): the record is for another tree than HEAD -> none: '$(lp)'"
printf '\0\0garbage\n' > "$LB/lens-pass.tsv"
[ "$(lp)" = none ] && ok || bad "L6 (doubt): a record that cannot be read as rows -> none: '$(lp)'"
LT2=$(git -C "$LW" rev-parse 'HEAD^{tree}')
printf 'cap-forward: gate tree=%s lenses=review,security\n# brief\n' "$LT2" > "$T/lc-ok.md"
lc "$T/lc-ok.md" review; RC=$?; [ "$RC" = 0 ] && ok || bad "L7: directive names the lens, same tree, clean worktree -> rc 0 (rc=$RC)"
lc "$T/lc-ok.md" refute; RC=$?; [ "$RC" = 1 ] && ok || bad "L8 (doubt): a lens the directive does not name -> rc 1 (rc=$RC)"
printf 'cap-forward: gate tree=%s lenses=review\n' "$LT" > "$T/lc-other.md"
lc "$T/lc-other.md" review; RC=$?; [ "$RC" = 1 ] && ok || bad "L9 (doubt): the directive's tree differs from HEAD's -> rc 1 (rc=$RC)"
printf 'cap-forward: gate tree=%s lenses=none\n' "$LT2" > "$T/lc-none.md"
lc "$T/lc-none.md" review; RC=$?; [ "$RC" = 1 ] && ok || bad "L10 (doubt): lenses=none -> rc 1 (rc=$RC)"
printf 'cap-forward: gate tree=%s\n' "$LT2" > "$T/lc-old.md"
lc "$T/lc-old.md" review; RC=$?; [ "$RC" = 1 ] && ok || bad "L11 (doubt): a directive with no lens list -> rc 1 (rc=$RC)"
printf '# brief\ncap-forward: gate tree=%s lenses=review\n' "$LT2" > "$T/lc-line2.md"
lc "$T/lc-line2.md" review; RC=$?; [ "$RC" = 1 ] && ok || bad "L12 (doubt): the directive not on line 1 (a line a model could write lower in the brief) -> rc 1 (rc=$RC)"
lc "$T/no-such-brief.md" review; RC=$?; [ "$RC" = 1 ] && ok || bad "L13 (doubt): no brief file -> rc 1 (rc=$RC)"
lc "" review; RC=$?; [ "$RC" = 1 ] && ok || bad "L14 (doubt): no hub directive at all -> rc 1 (rc=$RC)"
printf 'x\n' > "$LW/dirty.txt"
lc "$T/lc-ok.md" review; RC=$?; [ "$RC" = 1 ] && ok || bad "L15 (doubt): a dirty worktree -> rc 1 (rc=$RC)"
rm -f "$LW/dirty.txt"
# The work id: the same over a base that moved, another one for new work.
WA=$( cd "$LW" && pcf_work_id main )
[[ "$WA" =~ ^[0-9a-f]{16}$ ]] && ok || bad "L16: pcf_work_id prints 16 hex for a branch with a diff: '$WA'"
git -C "$LW" checkout -q main && printf 'main moved\n' > "$LW/other.txt" && rbx_git -C "$LW" add -A && rbx_git -C "$LW" commit -qm 'main moves' \
  && git -C "$LW" checkout -q ticket/bh-7 && rbx_git -C "$LW" rebase -q main >/dev/null 2>&1
[ "$(git -C "$LW" rev-parse 'HEAD^{tree}')" != "$LT2" ] && [ "$( cd "$LW" && pcf_work_id main )" = "$WA" ] && ok \
  || bad "L17: after the base moved the tree is new and the work id is the same: '$( cd "$LW" && pcf_work_id main )' vs '$WA'"
printf 'new work\n' >> "$LW/feature.txt"; rbx_git -C "$LW" commit -qam 'BH-7 new work'
[ "$( cd "$LW" && pcf_work_id main )" != "$WA" ] && ok || bad "L18: new work gives another work id"
[ "$( cd "$LW" && git checkout -q main && pcf_work_id main )" = unknown ] && ok || bad "L19: no diff against the base -> unknown"
git -C "$LW" checkout -q ticket/bh-7

# ══ M: the machine ══════════════════════════════════════════════════════════
HC="$T/hc"; mkdir -p "$HC/logs"
scratch_install_closure bin/lane-checkpoint.sh "$HC" >/dev/null || { echo "closure install of bin/lane-checkpoint.sh failed"; exit 1; }
scratch_install_closure bin/lib/prepr-verify.sh "$HC" >/dev/null || { echo "closure install of bin/lib/prepr-verify.sh failed"; exit 1; }
[ -f "$HC/bin/lib/pool-stage.sh" ] && [ -f "$HC/bin/lib/pool-cap-forward.sh" ] && ok \
  || bad "M0: the closure of bin/lib/prepr-verify.sh must carry bin/lib/pool-stage.sh and bin/lib/pool-cap-forward.sh"
printf '#!/bin/bash\necho "$*" >> "%s/alerts"\n' "$HC" > "$HC/bin/alert-line.sh"; chmod +x "$HC/bin/alert-line.sh"
mrepo() { # mrepo <dir> [commit subject] -> a pushed branch with one commit of work
  rbx_repo "$1"
  printf 'bh-7 work\n' > "$1/wt/feature.txt"
  rbx_git -C "$1/wt" add -A && rbx_git -C "$1/wt" commit -qm "${2:-BH-7 step 1/1}" && git -C "$1/wt" push -q origin ticket/bh-7 2>/dev/null
  mkdir -p "$1/build"; : > "$1/build/pipeline.log"; printf '# Plan\n' > "$1/build/plan.md"
}
# menv <dir> <commands...> — one machine shell in <dir>/wt with the pipeline's names.
menv() {
  local d="$1"; shift
  ( cd "$d/wt" || exit 2
    HARNESS="$HC"; BUILD="$d/build"; WT="$d/wt"; BRANCH=ticket/bh-7; BASE=main; PROJECT=project-5; KEY=BH-7
    export POOL_SOFT_CAP_S=7200 PS_UPTIME_S=5400 LANE_GATE_DISABLE=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
    preplan_record() { return 1; }; preplan_put() { return 1; }
    setting_get() { return 2; }
    # shellcheck source=/dev/null
    . "$DIR/bin/lib/pool-stage.sh"; . "$DIR/bin/lib/prepr-verify.sh"
    eval "$*" )
}
mrepo "$T/m1"; M="$T/m1"
printf 'uncommitted\n' > "$M/wt/late.txt"
printf 'review\t%s\n' "junk" > "$M/build/lens-pass.tsv"
printf 'HARNESS_SUITE: full — npm run test\nHARNESS_STALL: no progress for 600s (window 600s, row run_build.verify.suite_stall_s) — 7 completed, 5 not run — last progress line: done a.test.ts\nHARNESS_EXIT: could-not-run\n' > "$M/build/suite.txt"
menv "$M" 'BUILDER_EXEC=1 ps_gate_handoff "builder gate" 2 "HARNESS_STALL: no progress for 600s" "$BUILD/suite.txt"'; RC=$?
MT=$(git -C "$M/wt" rev-parse 'HEAD^{tree}')
[ "$RC" = 0 ] && [[ "$(cat "$M/build/RESULT" 2>/dev/null)" =~ ^CAPPED\ stage=gate\ after=5400s$ ]] && ok \
  || bad "M1: on a pool machine the hand-off answers CAPPED stage=gate (rc=$RC RESULT='$(cat "$M/build/RESULT" 2>/dev/null)' log=$(cat "$M/build/pipeline.log"))"
[ "$(git -C "$M/remote.git" rev-parse ticket/bh-7 2>/dev/null)" = "$(git -C "$M/wt" rev-parse HEAD)" ] && [ -z "$(git -C "$M/wt" status --porcelain)" ] \
  && git -C "$M/remote.git" cat-file -e "ticket/bh-7:late.txt" 2>/dev/null && ok \
  || bad "M2: the branch is pushed with the uncommitted file (no work is lost)"
has "$M/build/brief.md" "- cap-signature: stage=gate cap=7200 tree=$MT progress=none" && ok || bad "M3: brief.md carries the cap signature of stage gate: $(cat "$M/build/brief.md" 2>/dev/null)"
GL=$(grep '^- gate-retry: ' "$M/build/brief.md" 2>/dev/null)
[[ "$GL" =~ ^-\ gate-retry:\ step=builder_gate\ cause=HARNESS_STALL:_no_progress_for_600s\ tree=$MT\ work=[0-9a-f]{16}\ files=7/12\ lenses=none$ ]] && ok \
  || bad "M4: the gate-retry line names step, cause, tree, work, files 7/12 from the HARNESS_STALL line, and no lens (the record is for another tree): '$GL'"
[ "$(pcf_gate_parse "$M/build/brief.md" | cut -d' ' -f3)" = "$MT" ] && [ "$(pcf_parse "$M/build/brief.md")" = "gate 7200 $MT none" ] && ok \
  || bad "M5: both lines of the real brief parse on the hub side"
has "$M/build/pipeline.log" "GATE RETRY: builder gate could not run 2 time(s)" && ok || bad "M6: one GATE RETRY line in pipeline.log: $(cat "$M/build/pipeline.log")"
# A lens the machine recorded for exactly this tree is named.
mrepo "$T/m2"; M2="$T/m2"
printf 'review\t%s\nsecurity\t%s\n' "$(git -C "$M2/wt" rev-parse 'HEAD^{tree}')" "$T1" > "$M2/build/lens-pass.tsv"
menv "$M2" 'BUILDER_EXEC=1 ps_gate_handoff "builder gate" 2 "DATABASE_URL (suite rc 124)" ""'
GL=$(grep '^- gate-retry: ' "$M2/build/brief.md" 2>/dev/null)
[[ "$GL" =~ cause=DATABASE_URL_\(suite_rc_124\)\ .*\ files=0/unknown\ lenses=review$ ]] && ok \
  || bad "M7: a host cause with no stall line: files=0/unknown; only the lens recorded for this tree is named: '$GL'"
# Off the pool: no hand-off.
mrepo "$T/m3"; M3="$T/m3"
menv "$M3" 'unset BUILDER_EXEC; ps_gate_handoff "builder gate" 2 cause ""'; RC=$?
[ "$RC" = 1 ] && [ ! -e "$M3/build/RESULT" ] && [ ! -e "$M3/build/brief.md" ] && ok || bad "M8: off the pool ps_gate_handoff is rc 1 and writes nothing (rc=$RC)"
# The tree cannot reach origin: no hand-off, never a CAPPED that names lost work.
mrepo "$T/m4"; M4="$T/m4"
git -C "$M4/wt" remote set-url origin "$T/m4/no-such-remote.git"; printf 'x\n' > "$M4/wt/late.txt"
menv "$M4" 'BUILDER_EXEC=1 ps_gate_handoff "builder gate" 2 cause ""'; RC=$?
[ "$RC" = 1 ] && [ ! -e "$M4/build/RESULT" ] && has "$M4/build/pipeline.log" "no hand-off" && ok || bad "M9: a push that did not land -> rc 1, no RESULT (rc=$RC $(cat "$M4/build/pipeline.log"))"

# pv_block, the production call site. HARNESS_SUITE_RUN is the seam.
pvb() { # pvb <dir> <pool 0|1> [extra-commands] -> rc of pv_block
  : > "$HC/alerts"
  menv "$1" "$([ "$2" = 1 ] && echo 'export BUILDER_EXEC=1' || echo 'unset BUILDER_EXEC'); ${3:-:}
    "'HARNESS_SUITE_RUN() { printf "HARNESS_SUITE: full — npm run test\nHARNESS_HEAD: %s\nHARNESS_PG: could-not-start DATABASE_URL (suite rc 124)\nHARNESS_EXIT: could-not-run\n" "$(git rev-parse HEAD)" > "$BUILD/$1"; echo run >> "$BUILD/suite-runs"; }
    pv_block'
}
mrepo "$T/v1"; V="$T/v1"
pvb "$V" 1; RC=$?
[ "$RC" = 3 ] && [[ "$(cat "$V/build/RESULT" 2>/dev/null)" =~ ^CAPPED\ stage=gate\ after= ]] && ok \
  || bad "V1: pool machine, gate could-not-run twice -> rc 3 and RESULT CAPPED stage=gate (rc=$RC RESULT='$(cat "$V/build/RESULT" 2>/dev/null)' log=$(cat "$V/build/pipeline.log"))"
! has "$V/build/RESULT" BUILD_DEFERRED && ! has "$V/build/RESULT" REVIEW_BLOCKED && ok || bad "V1b: no BUILD_DEFERRED and no REVIEW_BLOCKED in the RESULT"
[ "$(grep -c . "$V/build/suite-runs")" = 2 ] && ok || bad "V1c: the suite ran 2 times (1 retry, row run_build.verify.cnr_retries) before the hand-off: $(grep -c . "$V/build/suite-runs")"
GL=$(grep '^- gate-retry: ' "$V/build/brief.md" 2>/dev/null)
[[ "$GL" =~ step=builder_gate\ cause=HARNESS_PG:_could-not-start_DATABASE_URL_\(suite_rc_124\)\ tree= ]] && ok || bad "V1d: the line names the host cause: '$GL'"
[ "$(grep -c . "$HC/alerts")" = 1 ] && has "$HC/alerts" "BOX FAULT on" && has "$HC/alerts" "gate-only retry, no PR" && ok \
  || bad "V1e: exactly 1 BOX FAULT alert that says gate-only retry: $(cat "$HC/alerts")"
# Review note 3 of #11604: the alert has one id per project and host, so two
# gate-only tries on one host are one alert to the alert state machine.
ID1=$(sed -nE 's/^--id (box-fault-gate-project-5-[A-Za-z0-9._-]+) --project project-5 .*/\1/p' "$HC/alerts" | head -1)
mrepo "$T/v1b"; pvb "$T/v1b" 1
ID2=$(sed -nE 's/^--id (box-fault-gate-project-5-[A-Za-z0-9._-]+) --project project-5 .*/\1/p' "$HC/alerts" | head -1)
[ -n "$ID1" ] && [ "$ID1" = "$ID2" ] && ok || bad "V1f: the BOX FAULT alert of 2 tries on one host carries 1 id box-fault-gate-<project>-<host>: '$ID1' / '$ID2' ($(cat "$HC/alerts"))"
mrepo "$T/v2"; V2="$T/v2"
pvb "$V2" 0; RC=$?
[ "$RC" = 3 ] && [[ "$(cat "$V2/build/RESULT" 2>/dev/null)" =~ ^BUILD_DEFERRED\ prepr-verify\ could-not-run:\ builder\ gate\ on ]] && [ ! -e "$V2/build/brief.md" ] && ok \
  || bad "V2: off the pool the build ends BUILD_DEFERRED as before (rc=$RC RESULT='$(cat "$V2/build/RESULT" 2>/dev/null)')"
mrepo "$T/v3"; V3="$T/v3"
pvb "$V3" 1 'REBASE_NOTE="REBASE_VERIFY_INCONCLUSIVE: the typecheck did not finish"; TC_INCONCLUSIVE="tsc exit 134"; PV_TC_RUNS=2'; RC=$?
GL=$(grep '^- gate-retry: ' "$V3/build/brief.md" 2>/dev/null)
[ "$RC" = 3 ] && [[ "$(cat "$V3/build/RESULT" 2>/dev/null)" =~ ^CAPPED\ stage=gate ]] && [[ "$GL" =~ step=rebase_typecheck\ cause=tsc_exit_134\  ]] && [ ! -e "$V3/build/suite-runs" ] && ok \
  || bad "V3: a rebase typecheck that did not finish also hands off at the gate (rc=$RC '$GL')"
mrepo "$T/v4"; V4="$T/v4"
git -C "$V4/wt" remote set-url origin "$T/v4/no-such-remote.git"; rbx_git -C "$V4/wt" commit -q --allow-empty -m 'BH-7 local only'
pvb "$V4" 1; RC=$?
[ "$RC" = 3 ] && [[ "$(cat "$V4/build/RESULT" 2>/dev/null)" =~ ^BUILD_DEFERRED\ prepr-verify ]] && ok \
  || bad "V4: a pool machine that cannot push falls back to BUILD_DEFERRED, never a pass (rc=$RC RESULT='$(cat "$V4/build/RESULT" 2>/dev/null)')"

# ══ F: the hub reap, driven ═════════════════════════════════════════════════
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "F0: lanes-build.sh --write failed on a scratch copy"
REG="$T/reg/catalog/lanes.json"
unset HARNESS P PDIR
. "$(dirname "$0")/lib/pool-stage-fixture.bh-9065.sh" || exit 1
MID=1234567890abcd
CSD="$H/state/pool-cap-sigs/project-5"
# reap_gate <key> <tree> <work> <done> <total> <lenses> [keep-sigs] [VAR=val...] -> one `CAPPED stage=gate` reap
reap_gate() {
  local k="$1" tr="$2" w="$3" d="$4" tot="$5" l="$6" keep=""
  shift 6
  if [ "${1:-}" = keep-sigs ]; then shift; [ -f "$CSD/$k.cap-sigs" ] && keep=$(cat "$CSD/$k.cap-sigs"); fi
  reset_case; [ -e "$CSD" ] && scratch_rm "$CSD"
  [ -n "$keep" ] && mkdir -p "$CSD" && printf '%s\n' "$keep" > "$CSD/$k.cap-sigs"
  [ -n "${GATE_ROWS:-}" ] && rows $GATE_ROWS
  machine "$MID" "$k" compute "CAPPED stage=gate after=5400s" 4 1 2
  { printf '# Gate-retry brief — %s\n\n- stopped at stage: gate\n' "$k"
    pcf_sig_line gate 7200 "$tr" none
    [ "$w" = no-line ] || pcf_gate_line "builder gate" "DATABASE_URL (suite rc 124)" "$tr" "$w" "$d" "$tot" "$l"
  } > "$T/brief/$MID"
  run_pool POOL_SPAWN=0 "$@"
}
parks() { local n; n=$(grep -c "GATE-RETRY PARK" "$H/logs/ALERTS.log" 2>/dev/null); echo "${n:-0}"; }
: > "$H/logs/ALERTS.log"
reap_gate BH-2 "$T1" "$W1" 0 unknown review,security
Q="$QD/BH-2.json"
[ "$(jq -r '.cap_brief' "$Q" 2>/dev/null | head -1)" = "cap-forward: gate tree=$T1 lenses=review,security" ] && [ "$(jq -r '.stage' "$Q")" = execute ] && ok \
  || bad "F1: the first gate try is offered again with the directive first (stage execute adopts the plan: no PLAN call): $(cat "$Q" 2>/dev/null) / $(log)"
[ "$(parks)" = 0 ] && grep -q $'^put\tproject-5\tBH-2\t' "$H/qrow.log" && ok || bad "F1b: try 1 is requeued with no park alert: $(cat "$H/qrow.log") / $(cat "$H/logs/ALERTS.log")"
[ "$(awk -F'\t' '$2 == "gate" && $8 == 0 && $9 == "'"$W1"'"' "$CSD/BH-2.cap-sigs" | grep -c .)" = 1 ] && ok \
  || bad "F1c: the round's row carries the completed files and the work id: $(cat "$CSD/BH-2.cap-sigs" 2>/dev/null)"
has "$H/logs/fly-pool.log" "GATE RETRY BH-2: try 1 of 2" && ok || bad "F1d: one GATE RETRY say line: $(log)"
# Try 2: the same work, a host cause, no more files -> park.
reap_gate BH-2 "$T1" "$W1" 0 unknown review,security keep-sigs
[ ! -e "$QD/BH-2.json" ] && ! grep -q $'^put\t' "$H/qrow.log" && ok || bad "F2: the park requeues nothing (no queue file, no put): $(ls "$QD") / $(cat "$H/qrow.log")"
grep -q $'^done\tproject-5\tBH-2\tfailed\tgate-retry park: ' "$H/qrow.log" && ok || bad "F2b: the queue row is closed FAILED with the gate-retry park reason: $(cat "$H/qrow.log")"
PR=$(grep $'\tgate-retry park: ' "$H/qrow.log" | head -1)
case "$PR" in *"deferred "*times*|*"died "*times*|*"died twice"*|*"spawn cap"*) bad "F2c: the reason must not match a pattern br_from_queue rebuilds: '$PR'" ;; *) ok ;; esac
case "$PR" in *REVIEW_BLOCKED*|*BUILD_DEFERRED*|*APPROVE*|*PASS*) bad "F2d: the park is not a review finding, not a deferral word and not a pass: '$PR'" ;; *) ok ;; esac
[ "$(parks)" = 1 ] && ok || bad "F2e: exactly one GATE-RETRY PARK alert: $(cat "$H/logs/ALERTS.log")"
AL=$(grep "GATE-RETRY PARK" "$H/logs/ALERTS.log")
[[ "$AL" == *"BH-2"* ]] && [[ "$AL" == *"cause=DATABASE_URL_(suite_rc_124)"* ]] && [[ "$AL" == *"step=builder_gate"* ]] && [[ "$AL" == *"not a pass"* ]] && [[ "$AL" != *REVIEW_BLOCKED* ]] && ok \
  || bad "F2f: the alert names the ticket, the step and cause=<c>, and says it is not a pass: '$AL'"
[ -z "$(ls "$PD" | grep -E '\.(terminal|held|hold)$')" ] && ok || bad "F2g: the park writes no hold or terminal file: $(ls "$PD")"
# The discovery reader of failed rows must skip that reason (the real case block).
DSC=$(awk '/^      case "\$rsn" in$/ { f = 1 } f { print } f && /^      esac$/ { exit }' "$DIR/bin/lib/br/discovery.sh")
[ -n "$DSC" ] && OUT=$( rsn="${PR##*$'\t'failed$'\t'}"; p=project-5; k=BH-2; br_rkey() { echo "$1"; }; for _ in 1; do eval "$DSC"; echo not-skipped; done ) && [ -z "$OUT" ] && ok \
  || bad "F2h: br_from_queue's own case block skips the park reason (no rebuild, no third paid try): '$OUT'"
# More completed files, or new work: progress, offered again.
: > "$H/logs/ALERTS.log"
reap_gate BH-3 "$T1" "$W1" 4 12 none; reap_gate BH-3 "$T1" "$W1" 9 12 none keep-sigs
[ -s "$QD/BH-3.json" ] && [ "$(parks)" = 0 ] && ok || bad "F3: more completed test files on try 2 is progress: offered again, no park: $(log)"
reap_gate BH-3 "$T1" "$W1" 9 12 none keep-sigs
[ ! -e "$QD/BH-3.json" ] && [ "$(parks)" = 1 ] && ok || bad "F3b: the try after it with no more files parks: $(log)"
: > "$H/logs/ALERTS.log"
reap_gate BH-4 "$T1" "$W1" 0 unknown none; reap_gate BH-4 "$T2" "$W2" 0 unknown none keep-sigs
[ "$(jq -r '.cap_brief' "$QD/BH-4.json" 2>/dev/null | head -1)" = "cap-forward: gate tree=$T2 lenses=none" ] && [ "$(parks)" = 0 ] && ok \
  || bad "F4: new work on try 2 is progress: offered again with the new tree: $(log)"
: > "$H/logs/ALERTS.log"
reap_gate BH-5 "$T1" "$W1" 0 unknown none; reap_gate BH-5 "$T2" "$W1" 0 unknown none keep-sigs
[ ! -e "$QD/BH-5.json" ] && [ "$(parks)" = 1 ] && ok || bad "F5: a base that moved (new tree, same work) with a host cause parks at try 2: $(log)"
: > "$H/logs/ALERTS.log"
GATE_ROWS="pool_gate_retry_max=3"
reap_gate BH-6 "$T1" "$W1" 0 unknown none; reap_gate BH-6 "$T1" "$W1" 0 unknown none keep-sigs
A2=$(parks); Q2=$([ -s "$QD/BH-6.json" ] && echo queued)
reap_gate BH-6 "$T1" "$W1" 0 unknown none keep-sigs
[ "$A2" = 0 ] && [ "$Q2" = queued ] && [ ! -e "$QD/BH-6.json" ] && [ "$(parks)" = 1 ] && ok \
  || bad "F6: row lane.fly-pool.project-5.pool_gate_retry_max=3 offers try 2 and parks try 3: a2=$A2 q2=$Q2 parks=$(parks) $(log)"
unset GATE_ROWS
: > "$H/logs/ALERTS.log"
reap_gate BH-7 "$T1" no-line 0 unknown none
[ "$(jq -r '.cap_brief' "$QD/BH-7.json" 2>/dev/null | head -1)" = "cap-forward: gate tree=$T1 lenses=none" ] && ok \
  || bad "F7 (doubt): a gate round with no gate-retry line carries no lens: $(cat "$QD/BH-7.json" 2>/dev/null)"
reap_gate BH-7 "$T1" no-line 0 unknown none keep-sigs
[ ! -e "$QD/BH-7.json" ] && [ "$(parks)" = 1 ] && ok || bad "F7b: with no line the tries are compared on the tree and still park at 2: $(log)"
# A gate-retry line for another tree than the signature: doubt, no lens.
: > "$H/logs/ALERTS.log"
reset_case; [ -e "$CSD" ] && scratch_rm "$CSD"
machine "$MID" BH-8 compute "CAPPED stage=gate after=5400s" 4 1 2
{ pcf_sig_line gate 7200 "$T1" none; pcf_gate_line "builder gate" cause "$T2" "$W1" 5 9 review; } > "$T/brief/$MID"
run_pool POOL_SPAWN=0
[ "$(jq -r '.cap_brief' "$QD/BH-8.json" 2>/dev/null | head -1)" = "cap-forward: gate tree=$T1 lenses=none" ] && ok \
  || bad "F8 (doubt): a line for another tree than the signature carries no lens: $(cat "$QD/BH-8.json" 2>/dev/null)"
# An execute cap between two gate tries is its own round; execute rounds keep their rule.
: > "$H/logs/ALERTS.log"
reap_gate BH-9 "$T1" "$W1" 0 unknown none
KEEP=$(cat "$CSD/BH-9.cap-sigs"); reset_case; scratch_rm "$CSD"; mkdir -p "$CSD"; printf '%s\n' "$KEEP" > "$CSD/BH-9.cap-sigs"
machine "$MID" BH-9 compute "CAPPED stage=execute after=7300s" 4 1 2
printf '# Soft-cap brief — BH-9\n%s\n' "$(pcf_sig_line execute 7200 "$T2" new)" > "$T/brief/$MID"
run_pool POOL_SPAWN=0
[ "$(jq -r '.cap_brief' "$QD/BH-9.json" 2>/dev/null | head -1)" = "# Soft-cap brief — BH-9" ] && [ "$(parks)" = 0 ] && ok \
  || bad "F9: an execute cap with new work after a gate try is offered as before (no directive, no park): $(cat "$QD/BH-9.json" 2>/dev/null)"

# ══ N: machine brief -> reap -> queue file -> next machine ══════════════════
# The branch holds only a wip checkpoint commit, so nothing but the hand-over
# can skip EXECUTE (a branch with a step commit skips it by the older rule).
mrepo "$T/n1" 'wip: checkpoint lane'; N="$T/n1"
menv "$N" 'BUILDER_EXEC=1 ps_gate_handoff "builder gate" 2 "DATABASE_URL (suite rc 124)" ""'
reset_case; [ -e "$CSD" ] && scratch_rm "$CSD"
machine "$MID" BH-7 compute "$(cat "$N/build/RESULT" 2>/dev/null)"
cp "$N/build/brief.md" "$T/brief/$MID" 2>/dev/null
run_pool POOL_SPAWN=0
jq -r '.cap_brief' "$QD/BH-7.json" > "$T/n1-next-brief.md" 2>/dev/null
NT=$(git -C "$N/wt" rev-parse 'HEAD^{tree}')
[ "$(head -1 "$T/n1-next-brief.md")" = "cap-forward: gate tree=$NT lenses=none" ] && [ "$(jq -r '.stage' "$QD/BH-7.json")" = execute ] && ok \
  || bad "N1: the real machine brief, through the real reap, gives the directive: $(head -2 "$T/n1-next-brief.md") / $(log)"
git clone -q -b ticket/bh-7 "$N/remote.git" "$N/next" 2>/dev/null && git -C "$N/next" fetch -q origin main:main 2>/dev/null
rbx_run "$N/next" "$T/n1-rbx" "$T/n1-next-brief.md"
[ ! -e "$T/n1-rbx/cc-calls" ] && [ -e "$T/n1-rbx/rbx-returned" ] && has "$T/n1-rbx/pipeline.log" "EXECUTE skipped: gate hand-over" && ok \
  || bad "N2: the next machine, on the adopted head, makes 0 execute calls: calls=$(cat "$T/n1-rbx/cc-calls" 2>/dev/null) $(cat "$T/n1-rbx/pipeline.log")"
printf 'changed\n' >> "$N/next/feature.txt"; rbx_git -C "$N/next" commit -qam 'wip: checkpoint other'
rbx_run "$N/next" "$T/n1-rbx2" "$T/n1-next-brief.md"
[ "$(cat "$T/n1-rbx2/cc-calls" 2>/dev/null)" = execute ] && ok || bad "N3 (doubt): a head with another tree than the directive runs EXECUTE (1 call): calls=$(cat "$T/n1-rbx2/cc-calls" 2>/dev/null)"

# ══ B: the execute call guard key ═══════════════════════════════════════════
keyof() { sed -n 's/.*EXECUTE ledger key \([^ ]*\) .*/\1/p' "$1/pipeline.log" | tail -1; }
gkeyof() { sed -n 's/.*EXECUTE call guard key \([^ ]*\) .*/\1/p' "$1/pipeline.log" | tail -1; }
PH=$(printf '# Plan\n' | sha256sum | cut -c1-16)
rbx_repo "$T/b1"; BW="$T/b1/wt"
rbx_run "$BW" "$T/b1-a" ""
[ "$(keyof "$T/b1-a")" = "BH-7:x$PH" ] && [ -z "$(gkeyof "$T/b1-a")" ] && ok \
  || bad "B1: a fresh branch keeps the BH-11155 key <KEY>:x<plan hash16> and has no guard key: '$(keyof "$T/b1-a")' '$(gkeyof "$T/b1-a")'"
printf 'round 1\n' > "$BW/feature.txt"; rbx_git -C "$BW" add -A && rbx_git -C "$BW" commit -qm 'wip: checkpoint cap'
BT=$(git -C "$BW" rev-parse --short=12 'HEAD^{tree}')
: > "$T/b-keys"
for i in 1 2 3; do rbx_run "$BW" "$T/b1-r$i" ""; gkeyof "$T/b1-r$i" >> "$T/b-keys"; done
[ "$(head -1 "$T/b-keys")" = "BH-7:x$PH:t$BT" ] && ok || bad "B2: a resumed branch counts on the plan key plus the start tree: '$(head -1 "$T/b-keys")' want BH-7:x$PH:t$BT"
[ "$(keyof "$T/b1-r1")" = "BH-7:x$PH" ] && ok || bad "B2b: the ledger row and its checkpoint stay on the BH-11155 key: '$(keyof "$T/b1-r1")'"
[ "$(sort -u "$T/b-keys" | grep -c .)" = 1 ] && [ "$(grep -c . "$T/b-keys")" = 3 ] && ok \
  || bad "B3: 3 rounds that start from the same plan and the same tree use ONE guard key: $(cat "$T/b-keys")"
printf 'round 2\n' >> "$BW/feature.txt"; rbx_git -C "$BW" commit -qam 'wip: checkpoint cap'
rbx_run "$BW" "$T/b1-n" ""
K2=$(gkeyof "$T/b1-n")
[ "$K2" = "BH-7:x$PH:t$(git -C "$BW" rev-parse --short=12 'HEAD^{tree}')" ] && [ "$K2" != "$(head -1 "$T/b-keys")" ] && ok \
  || bad "B4: the same plan from a new tree is a new guard key: '$K2'"
has "$DIR/config/rb-plan.d/0300-defer-top.txt" 'execute:execute-run.txt) _fp="${EXEC_CALL_FP:-$BUILD_CALL_FP}"; _gfp="${EXEC_GUARD_FP:-}" ;;' \
  && has "$DIR/config/rb-plan.d/0300-defer-top.txt" 'AGENT_CALL_FP="$_fp" AGENT_CALL_GUARD_FP="$_gfp" ' && ok \
  || bad "B5: CC() must hand EXEC_GUARD_FP to the call as AGENT_CALL_GUARD_FP for the execute run (config/rb-plan.d/0300-defer-top.txt)"
# The guard itself, with the worker's claim as the seam: it counts per key
# and refuses at the ceiling. 3 paid calls on one unchanged tree, then refusal.
CGH="$T/cgh"; mkdir -p "$CGH/logs" "$CGH/flags" "$CGH/state"; : > "$T/cg.claims"
cg() { # cg <AGENT_CALL_FP> <AGENT_CALL_GUARD_FP> -> "<rc> <state> <CG_FP> <count key the claim got>"
  ( HARNESS="$CGH"; H="$CGH"; export JOBS_URL=https://jobs.invalid CALL_GUARD_STAGES=execute; unset CALL_GUARD AGENT_CALL_GUARD_FORCE AGENT_CALL_GUARD_STAGE
    # shellcheck source=/dev/null
    . "$DIR/bin/lib/call-guard.sh"
    lane_switch() { return 1; }; _cg_once() { :; }; _cg_log() { :; }; _cg_gh401_arm() { :; }
    call_guard_claim() { local n; n=$(grep -cxF -- "$3" "$T/cg.claims"); printf '%s\n' "$3" > "$T/cg.last"
      if [ "$n" -ge "$5" ]; then printf '{"allowed":false,"count":%s}\n' "$n"; else printf '%s\n' "$3" >> "$T/cg.claims"; printf '{"allowed":true,"count":%s}\n' "$((n+1))"; fi; }
    AGENT_CALL_FP="$1"; AGENT_CALL_GUARD_FP="$2"
    call_guard_precall execute project-5 claude abcdef; rc=$?
    echo "$rc $CG_STATE $CG_FP $(cat "$T/cg.last" 2>/dev/null)" )
}
G1="BH-7:x$PH:t$BT"
R=""; for i in 1 2 3; do R="$R$(cg "BH-7:x$PH" "$G1" | cut -d' ' -f1,2);"; done
[ "$R" = "0 allowed;0 allowed;0 allowed;" ] && ok || bad "B6: 3 execute calls on one plan and one start tree are allowed: $R"
[ "$(cg "BH-7:x$PH" "$G1")" = "1 refused BH-7:x$PH $G1" ] && ok \
  || bad "B7: the 4th call on the UNCHANGED tree is refused (the guard still stops at 3); CG_FP stays the ledger key: '$(cg "BH-7:x$PH" "$G1")'"
[ "$(cg "BH-7:x$PH" "$K2")" = "0 allowed BH-7:x$PH $K2" ] && ok \
  || bad "B8: the same plan from a new start tree is new work for the guard: '$(cg "BH-7:x$PH" "$K2")'"
: > "$T/cg.claims"
R=""; for i in 1 2 3 4; do R="$R$(cg "BH-7:x$PH" "" | cut -d' ' -f1,4);"; done
[ "$R" = "0 BH-7:x$PH;0 BH-7:x$PH;0 BH-7:x$PH;1 BH-7:x$PH;" ] && ok || bad "B9: with no guard key (a fresh branch) the count is on AGENT_CALL_FP as before: $R"

echo "gate-only-retry.bh-11583: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
