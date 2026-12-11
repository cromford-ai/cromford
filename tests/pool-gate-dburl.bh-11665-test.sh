#!/bin/bash
# tests/pool-gate-dburl.bh-11665-test.sh — BH-11665, the ticket's own fixture:
# a ticket whose builder gate answers `could-not-run: DATABASE_URL` twice ends
# in a PR or a park, never a third round.
#
#   D1  row run_build.verify.soft_cnr_to_ci on (the seed): the REAL pv_block on
#       a pool machine takes the PR path after 1 suite run (no CAPPED, no brief).
#   D2  the row at 0 (today's path): try 1 answers CAPPED stage=gate with the
#       REAL ps_gate_handoff; the REAL hub reap (bin/fly-pool.sh, fake fly)
#       requeues it with the gate directive; machine 2 skips EXECUTE through
#       pcf_handover_due (so the work id cannot change), its gate answers the
#       same cause, CAPPED stage=gate again; the reap of try 2 parks
#       (GATE-RETRY PARK, queue row FAILED) and writes no third queue file.
# Seams: HARNESS_SUITE_RUN (writes the TK-696 record), setting_get, fly, ssh, gh.
# 0 network calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-gate-dburl.bh-11665-test.sh  (exit 0 = pass)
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
has() { grep -qF -- "$2" "$1" 2>/dev/null; }
. "$(dirname "$0")/lib/rb-execute-fixture.bh-9778.sh" || exit 1

HC="$T/hc"; mkdir -p "$HC/logs"
scratch_install_closure bin/lane-checkpoint.sh "$HC" >/dev/null || { echo "closure install of bin/lane-checkpoint.sh failed"; exit 1; }
scratch_install_closure bin/lib/prepr-verify.sh "$HC" >/dev/null || { echo "closure install of bin/lib/prepr-verify.sh failed"; exit 1; }
printf '#!/bin/bash\necho "$*" >> "%s/alerts"\n' "$HC" > "$HC/bin/alert-line.sh"; chmod +x "$HC/bin/alert-line.sh"
# mgate <wt> <build> <soft-row> -> rc of the real pv_block on a pool machine whose suite answers the TK-696 record
mgate() {
  local wt="$1" b="$2" row="$3"
  mkdir -p "$b"; [ -e "$b/pipeline.log" ] || : > "$b/pipeline.log"; printf '# Plan\n' > "$b/plan.md"
  ( cd "$wt" || exit 2
    HARNESS="$HC"; BUILD="$b"; WT="$wt"; BRANCH=ticket/bh-7; BASE=main; PROJECT=project-5; KEY=BH-7; BUILDER_EXEC=1
    export POOL_SOFT_CAP_S=7200 PS_UPTIME_S=5400 LANE_GATE_DISABLE=1 GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
    STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
    preplan_record() { return 1; }; preplan_put() { return 1; }
    SOFT_ROW="$row"
    setting_get() { case "$1" in run_build.verify.soft_cnr_to_ci) echo "$SOFT_ROW" ;; *) return 2 ;; esac; }
    HARNESS_SUITE_RUN() {
      printf 'HARNESS_SUITE: full — npm run test\nHARNESS_HEAD: %s\nHARNESS_EXIT: could-not-run: DATABASE_URL (suite rc 1)\n' "$(git rev-parse HEAD)" > "$BUILD/$1"
      echo run >> "$BUILD/suite-runs"; }
    # shellcheck source=/dev/null
    . "$DIR/bin/lib/pool-stage.sh"; . "$DIR/bin/lib/prepr-verify.sh"
    pv_block )
}
newrepo() {
  rbx_repo "$1"
  printf 'bh-7 work\n' > "$1/wt/feature.txt"
  rbx_git -C "$1/wt" add -A && rbx_git -C "$1/wt" commit -qm 'wip: checkpoint lane' && git -C "$1/wt" push -q origin ticket/bh-7 2>/dev/null
}

# ══ D1: the row on -> the PR path after 1 run ═══════════════════════════════
newrepo "$T/d1"
mgate "$T/d1/wt" "$T/d1/build" 1; RC=$?
[ "$RC" = 0 ] && [ ! -e "$T/d1/build/RESULT" ] && [ ! -e "$T/d1/build/brief.md" ] && [ "$(grep -c . "$T/d1/build/suite-runs")" = 1 ] && ok \
  || bad "D1: could-not-run DATABASE_URL on a pool machine -> rc 0 (PR path), 1 run, no RESULT, no brief (rc=$RC runs=$(grep -c . "$T/d1/build/suite-runs" 2>/dev/null) RESULT='$(cat "$T/d1/build/RESULT" 2>/dev/null)')"

# ══ D2: the row off -> 2 gate tries, then a park ════════════════════════════
newrepo "$T/d2"; D="$T/d2"
mgate "$D/wt" "$D/m1" 0; RC=$?
[ "$RC" = 3 ] && [[ "$(cat "$D/m1/RESULT" 2>/dev/null)" =~ ^CAPPED\ stage=gate ]] && ok \
  || bad "D2a: try 1 answers CAPPED stage=gate (rc=$RC RESULT='$(cat "$D/m1/RESULT" 2>/dev/null)' log=$(cat "$D/m1/pipeline.log"))"
mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "D2-0: lanes-build.sh --write failed on a scratch copy"
REG="$T/reg/catalog/lanes.json"
unset HARNESS P PDIR
. "$(dirname "$0")/lib/pool-stage-fixture.bh-9065.sh" || exit 1
MID=1234567890abcd
: > "$H/logs/ALERTS.log"
hubreap() { reset_case; machine "$MID" BH-7 compute "$(cat "$1/RESULT")" 0 0 1; cp "$1/brief.md" "$T/brief/$MID"; run_pool POOL_SPAWN=0; }
hubreap "$D/m1"
jq -r '.cap_brief' "$QD/BH-7.json" > "$T/next-brief.md" 2>/dev/null
D2T=$(git -C "$D/wt" rev-parse 'HEAD^{tree}')
[ "$(head -1 "$T/next-brief.md")" = "cap-forward: gate tree=$D2T lenses=none" ] && ok \
  || bad "D2b: the reap of try 1 requeues with the gate directive: $(head -2 "$T/next-brief.md") / $(log)"
# Machine 2: the pushed branch; the real rb_execute skips EXECUTE (0 calls).
git clone -q -b ticket/bh-7 "$D/remote.git" "$D/next" 2>/dev/null && git -C "$D/next" fetch -q origin main:main 2>/dev/null
W1=$( cd "$D/next" && . "$DIR/bin/lib/pool-cap-forward.sh" && pcf_work_id main )
rbx_run "$D/next" "$D/m2" "$T/next-brief.md"
[ ! -e "$D/m2/cc-calls" ] && [ -e "$D/m2/rbx-returned" ] && ok || bad "D2c: machine 2 makes 0 execute calls: $(cat "$D/m2/cc-calls" 2>/dev/null) $(cat "$D/m2/pipeline.log")"
[ "$( cd "$D/next" && . "$DIR/bin/lib/pool-cap-forward.sh" && pcf_work_id main )" = "$W1" ] && ok || bad "D2d: the work id did not change on machine 2"
rm -f "$D/m2/RESULT"
mgate "$D/next" "$D/m2" 0; RC=$?
[ "$RC" = 3 ] && [[ "$(cat "$D/m2/RESULT" 2>/dev/null)" =~ ^CAPPED\ stage=gate ]] && ok \
  || bad "D2e: try 2 answers CAPPED stage=gate again (rc=$RC RESULT='$(cat "$D/m2/RESULT" 2>/dev/null)')"
hubreap "$D/m2"
grep -q $'^done\tproject-5\tBH-7\tfailed\tgate-retry park: ' "$H/qrow.log" && [ "$(grep -c 'GATE-RETRY PARK' "$H/logs/ALERTS.log")" = 1 ] && ok \
  || bad "D2f: the reap of try 2 parks: queue row FAILED and 1 GATE-RETRY PARK alert: $(cat "$H/qrow.log") / $(cat "$H/logs/ALERTS.log") / $(log)"
[ ! -e "$QD/BH-7.json" ] && ! grep -q $'^put\t' "$H/qrow.log" && ok || bad "D2g: no third round: no queue file and no requeue: $(ls "$QD") / $(cat "$H/qrow.log")"

echo "pool-gate-dburl.bh-11665: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
