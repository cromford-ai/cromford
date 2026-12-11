#!/bin/bash
# tests/prepr-soft-cnr.bh-11665-test.sh — BH-11665 ask 1: a SOFT env miss of the
# builder gate (`HARNESS_EXIT: could-not-run: DATABASE_URL (suite rc 1)`, the
# sp_build_post shape of bin/lib/suite-preflight.sh) opens the PR and lets the
# repo CI run the suite. Before: pv_block retried it on a clean state (which
# cannot set an env var) and answered `CAPPED stage=gate` on every pool
# machine (TK-696: 4 rounds with the same cause).
#
#   S1  pv_soft_cnr over the decision table (3 soft, 9 not soft)
#   S2  pv_block (the production call site) on the TK-696 record -> rc 0, no RESULT
#   S3  the same -> 1 suite run, no clean-state retry, no brief.md, no CAPPED
#   S4  PREPR_SECTION heading names the items; pipeline.log has the BH-11665 line;
#       the section never says green
#   S5  row run_build.verify.soft_cnr_to_ci = 0 -> today's path: 2 runs, rc 3
#   S6  an ENOSPC could-not-run record -> 2 runs, rc 3 (unchanged)
#   S7  the seed fragment carries the row with value 1 (INSERT OR IGNORE)
# HARNESS_SUITE_RUN, setting_get and alert-line.sh are the seams. 0 network calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/prepr-soft-cnr.bh-11665-test.sh  (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
export HOME="$T/home"; mkdir -p "$HOME"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
has() { grep -qF -- "$2" "$1" 2>/dev/null; }

# ══ S1: the decision table ══════════════════════════════════════════════════
# shellcheck source=/dev/null
. "$DIR/bin/lib/prepr-verify.sh" 2>/dev/null || bad "S0: bin/lib/prepr-verify.sh does not source"
command -v pv_soft_cnr >/dev/null 2>&1 || { bad "S0: no pv_soft_cnr in bin/lib/prepr-verify.sh"; echo "prepr-soft-cnr.bh-11665: PASS=$PASS FAIL=$FAIL"; exit 1; }
soft() { printf '%b' "$2" > "$T/rec.txt"; PV_SOFT_ITEMS=""; pv_soft_cnr "$T/rec.txt"; local rc=$?
  if [ "$1" = yes ]; then [ "$rc" = 0 ] && ok || bad "S1: soft must be rc 0: '$2' (rc=$rc)"
  else [ "$rc" = 1 ] && ok || bad "S1: not soft must be rc 1: '$2' (rc=$rc)"; fi; }
soft yes 'HARNESS_SUITE: full\nHARNESS_EXIT: could-not-run: DATABASE_URL (suite rc 1)\n'
[ "$PV_SOFT_ITEMS" = DATABASE_URL ] && ok || bad "S1b: PV_SOFT_ITEMS names the item: '$PV_SOFT_ITEMS'"
soft yes 'HARNESS_EXIT: could-not-run: DATABASE_URL, STRIPE_KEY (suite rc 1)\n'
[ "$PV_SOFT_ITEMS" = "DATABASE_URL, STRIPE_KEY" ] && ok || bad "S1c: PV_SOFT_ITEMS names both items: '$PV_SOFT_ITEMS'"
soft yes 'HARNESS_EXIT: 0\nHARNESS_EXIT: could-not-run: DATABASE_URL (suite rc 2)\n'
soft no  'HARNESS_EXIT: could-not-run: node_modules\n'
soft no  'HARNESS_EXIT: could-not-run: node_modules, DATABASE_URL (suite rc 1)\n'
soft no  'HARNESS_EXIT: could-not-run\n'
soft no  'HARNESS_EXIT: could-not-run: DATABASE_URL\n'
soft no  'HARNESS_EXIT: 124\n'
soft no  'HARNESS_EXIT: 1\n'
soft no  'HARNESS_EXIT: could-not-run: DATABASE_URL (suite rc 1)\nHARNESS_DISK: ENOSPC\nHARNESS_EXIT: could-not-run\n'
soft no  '  HARNESS_EXIT: could-not-run: DATABASE_URL (suite rc 1)\n'
soft no  'HARNESS_EXIT: could-not-run: database_url (suite rc 1)\n'
pv_soft_cnr "$T/no-such-record.txt"; RC=$?; [ "$RC" = 1 ] && ok || bad "S1d: no record file -> rc 1 (rc=$RC)"

# ══ S2-S6: pv_block, driven ════════════════════════════════════════════════
HC="$T/hc"; mkdir -p "$HC/bin" "$HC/logs"
printf '#!/bin/bash\necho "$*" >> "%s/alerts"\n' "$HC" > "$HC/bin/alert-line.sh"; chmod +x "$HC/bin/alert-line.sh"
mrepo() { # mrepo <dir> -> a repo on a branch with one commit, a clean tree, a build dir
  mkdir -p "$1/wt" "$1/build"; git init -q "$1/wt"
  printf 'x\n' > "$1/wt/a.txt"; git -C "$1/wt" add -A
  git -c user.email=t@t -c user.name=t -C "$1/wt" commit -qm base
  : > "$1/build/pipeline.log"
}
# pvb <dir> <record-kind> <soft-row> [pool 0|1] -> rc of pv_block; PREPR_SECTION in <dir>/build/section.md
pvb() {
  local d="$1" kind="$2" row="$3" pool="${4:-1}"
  : > "$HC/alerts"
  ( cd "$d/wt" || exit 2
    HARNESS="$HC"; BUILD="$d/build"; WT="$d/wt"; BRANCH=ticket/bh-7; BASE=main; PROJECT=project-5; KEY=BH-7
    [ "$pool" = 1 ] && export BUILDER_EXEC=1 || unset BUILDER_EXEC
    STAMP() { echo now; }; RESULT() { echo "$*" > "$BUILD/RESULT"; }
    setting_get() { case "$1" in run_build.verify.soft_cnr_to_ci) [ "$SOFT_ROW" = none ] && return 2; echo "$SOFT_ROW" ;; *) return 2 ;; esac; }
    SOFT_ROW="$row"; REC_KIND="$kind"
    # The capped hand-off is stubbed: a call to it is a fact the test reads.
    ps_gate_handoff() { echo "$*" >> "$BUILD/handoff-calls"; printf '# Gate-retry brief\n' > "$BUILD/brief.md"; RESULT "CAPPED stage=gate after=1s"; return 0; }
    HARNESS_SUITE_RUN() {
      { echo "HARNESS_SUITE: full — npm run test"; echo "HARNESS_HEAD: $(git rev-parse HEAD)"
        case "$REC_KIND" in
          dburl)  echo "HARNESS_PREFLIGHT: soft miss DATABASE_URL"; echo "HARNESS_EXIT: could-not-run: DATABASE_URL (suite rc 1)" ;;
          enospc) echo "HARNESS_DISK: ENOSPC no space left"; echo "HARNESS_EXIT: could-not-run" ;;
        esac; } > "$BUILD/$1"
      echo run >> "$BUILD/suite-runs"; }
    # shellcheck source=/dev/null
    . "$DIR/bin/lib/prepr-verify.sh"
    PREPR_SECTION=""
    pv_block; rc=$?
    printf '%s' "$PREPR_SECTION" > "$BUILD/section.md"
    exit "$rc" )
}
runs() { grep -c . "$1/build/suite-runs" 2>/dev/null || echo 0; }

mrepo "$T/s2"; S="$T/s2"
pvb "$S" dburl none 1; RC=$?
[ "$RC" = 0 ] && [ ! -e "$S/build/RESULT" ] && ok \
  || bad "S2: the TK-696 record on a pool machine -> rc 0 (the PR path), no RESULT (rc=$RC RESULT='$(cat "$S/build/RESULT" 2>/dev/null)' log=$(cat "$S/build/pipeline.log"))"
[ "$(runs "$S")" = 1 ] && ok || bad "S3: exactly 1 suite run, no clean-state retry: $(runs "$S")"
[ ! -e "$S/build/handoff-calls" ] && [ ! -e "$S/build/brief.md" ] && ! has "$S/build/pipeline.log" "retry 1/" && ok \
  || bad "S3b: no gate hand-off, no brief.md, no retry line: $(cat "$S/build/pipeline.log")"
[ ! -s "$HC/alerts" ] && ok || bad "S3c: no BOX FAULT alert on the PR path: $(cat "$HC/alerts")"
has "$S/build/section.md" "## Pre-PR verify: could-not-run on the build box (CI decides)" && has "$S/build/section.md" DATABASE_URL && ok \
  || bad "S4: PREPR_SECTION has the could-not-run heading and names DATABASE_URL: '$(cat "$S/build/section.md")'"
grep -qi green "$S/build/section.md" && bad "S4b: the section must never say green: '$(cat "$S/build/section.md")'" || ok
has "$S/build/pipeline.log" "prepr-verify: suite could-not-run on this box (DATABASE_URL)" && has "$S/build/pipeline.log" "the PR opens and repo CI runs the suite (BH-11665)" && ok \
  || bad "S4c: one BH-11665 pipeline line: $(cat "$S/build/pipeline.log")"
# Off the pool the rule is the same (the box lacks what CI has).
mrepo "$T/s2b"; pvb "$T/s2b" dburl 1 0; RC=$?
[ "$RC" = 0 ] && [ "$(runs "$T/s2b")" = 1 ] && [ ! -e "$T/s2b/build/RESULT" ] && ok \
  || bad "S2b: off the pool, row = 1 -> rc 0 after 1 run (rc=$RC runs=$(runs "$T/s2b"))"

# S5: the row at 0 restores today's path.
mrepo "$T/s5"; S5="$T/s5"
pvb "$S5" dburl 0 1; RC=$?
[ "$RC" = 3 ] && [ "$(runs "$S5")" = 2 ] && [ -s "$S5/build/handoff-calls" ] && [[ "$(cat "$S5/build/RESULT" 2>/dev/null)" =~ ^CAPPED\ stage=gate ]] && ok \
  || bad "S5: row run_build.verify.soft_cnr_to_ci=0 -> 2 runs, the gate hand-off, rc 3 (rc=$RC runs=$(runs "$S5") RESULT='$(cat "$S5/build/RESULT" 2>/dev/null)')"
mrepo "$T/s5b"; pvb "$T/s5b" dburl off 0; RC=$?
[ "$RC" = 3 ] && [ "$(runs "$T/s5b")" = 2 ] && [[ "$(cat "$T/s5b/build/RESULT" 2>/dev/null)" =~ ^BUILD_DEFERRED\ prepr-verify ]] && ok \
  || bad "S5b: row = off, off the pool -> BUILD_DEFERRED after 2 runs (rc=$RC RESULT='$(cat "$T/s5b/build/RESULT" 2>/dev/null)')"

# S6: a hard could-not-run is not soft, with the row on.
mrepo "$T/s6"; S6="$T/s6"
pvb "$S6" enospc 1 1; RC=$?
[ "$RC" = 3 ] && [ "$(runs "$S6")" = 2 ] && [ -s "$S6/build/handoff-calls" ] && ok \
  || bad "S6: an ENOSPC record -> 2 runs, the gate hand-off, rc 3 (rc=$RC runs=$(runs "$S6"))"

# ══ S7: the seed row ═══════════════════════════════════════════════════════
SEED=$(ls "$DIR"/worker/jobs/schema.d/*-bh-11665-soft-cnr-to-ci.sql 2>/dev/null | head -1)
[ -n "$SEED" ] && grep -q "INSERT OR IGNORE INTO settings" "$SEED" && grep -q "'run_build.verify.soft_cnr_to_ci'" "$SEED" && ok \
  || bad "S7: a schema.d fragment seeds run_build.verify.soft_cnr_to_ci with INSERT OR IGNORE: '$SEED'"
[ -n "$SEED" ] && ! grep -qi "create table" "$SEED" && ok || bad "S7b: the seed fragment adds no table"

echo "prepr-soft-cnr.bh-11665: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
