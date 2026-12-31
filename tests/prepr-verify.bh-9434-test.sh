#!/bin/bash
# tests/prepr-verify.bh-9434-test.sh — BH-9434: a build opens no PR on a head
# it knows is unverified.
#
# THE DEFECT. bin/lib/rb/pr.sh ran no suite on the tree the pre-PR update made
# (the only later run, result.sh's `head` phase, is after the PR is open), and a
# rebase typecheck that CRASHED (tsc 134) reset to the old base, wrote a
# REBASE_VERIFY_INCONCLUSIVE note and opened the PR anyway.
#
# THE FIX UNDER TEST (bin/lib/prepr-verify.sh, called from pr.sh):
#   K1-K7   the knob readers and the seed rows
#   C1-C12  pv_suite_class, one case per HARNESS_EXIT row of the plan's table
#   CS1     pv_clean_state
#   H1      HARNESS_SUITE_RUN's npm arm writes HARNESS_HEAD
#   R1-R6   a green record on this exact head is reused
#   V1-V12  the `# >>> pre-pr verify (BH-9434)` gate
#   I1-I5   the INCONCLUSIVE rebase typecheck retry
#   B1      no stop calls gh
#
# DRIVEN, NOT GREPPED (D2). The blocks are extracted by their markers from the
# flattened pipeline (tests/lib/rb-all.sh): `# >>> harness suite run` (the real
# HARNESS_SUITE_RUN), `# >>> prepr verify lib (BH-9434)`, `# >>> pre-pr rebase`
# and `# >>> pre-pr verify (BH-9434)`. They are sourced in one shell, in that
# order, against real git with a local bare origin per case. A sentinel after
# them stands for the push and the PR open. Faked: npx (tsc), npm (the suite),
# CC (the fix model), setting_get, alert-line.sh, escalate_block, PUSH_BRANCH,
# sleep, and gh (logs every call and fails). 0 network, 0 vendor calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/prepr-verify.bh-9434-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh") || { echo "FAIL: rb_all could not flatten the pipeline"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
unset TEST_SELECT_EFFECTIVE PR_SELF_CHECK PSC_STACK_STOP

# ext <marker> <out> — the lines between `# >>> <marker>` and `# <<< <marker>`.
ext() { awk -v b="# >>> $1" -v e="# <<< $1" 'index($0,b)==1{f=1;next} index($0,e)==1{exit} f' "$RB_ALL" > "$2"; }
ext "harness suite run" "$T/suite-run.sh"
ext "prepr verify lib (BH-9434)" "$T/lib.sh"
ext "pre-pr rebase" "$T/rebase.sh"
ext "pre-pr verify (BH-9434)" "$T/verify.sh"
[ -s "$T/suite-run.sh" ] && [ -s "$T/rebase.sh" ] && ok || { bad "could not extract the suite-run or pre-PR rebase block"; exit 1; }
[ -s "$T/lib.sh" ] && ok || bad "no '# >>> prepr verify lib (BH-9434)' block in the pipeline"
[ -s "$T/verify.sh" ] && ok || bad "no '# >>> pre-pr verify (BH-9434)' block in the pipeline"
LIB="$DIR/bin/lib/prepr-verify.sh"
[ -r "$LIB" ] && ok || bad "bin/lib/prepr-verify.sh is missing"

REAL_GIT=$(command -v git)
mkdir -p "$T/fakebin"
# Fake tsc: one mode per call from $NPX_SEQ; the last line is sticky.
cat > "$T/fakebin/npx" <<'EOF'
#!/bin/bash
n=$(cat "$NPX_COUNT" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$NPX_COUNT"
mode=$(sed -n "${n}p" "$NPX_SEQ" 2>/dev/null); [ -n "$mode" ] || mode=$(tail -1 "$NPX_SEQ" 2>/dev/null)
case "$mode" in
  green) exit 0 ;;
  red)   echo "src/a.ts(1,1): error TS2322: Type 'string' is not assignable to type 'number'."; exit 1 ;;
  crash) echo "FATAL ERROR: Reached heap limit Allocation failed" >&2; exit 134 ;;
  *)     echo "fake npx: no mode armed" >&2; exit 99 ;;
esac
EOF
# Fake suite: `npm run <script>` pops one mode per call from $NPM_SEQ.
cat > "$T/fakebin/npm" <<'EOF'
#!/bin/bash
[ "${1:-}" = run ] || exit 0
n=$(cat "$NPM_COUNT" 2>/dev/null || echo 0); n=$((n+1)); echo "$n" > "$NPM_COUNT"
git rev-parse 'HEAD^{tree}' >> "$NPM_HEADS" 2>/dev/null
mode=$(sed -n "${n}p" "$NPM_SEQ" 2>/dev/null); [ -n "$mode" ] || mode=$(tail -1 "$NPM_SEQ" 2>/dev/null)
case "$mode" in
  green)  echo "Tests 3 passed"; exit 0 ;;
  red)    echo "FAIL src/a.test.ts > adds"; exit 1 ;;
  enospc) echo "Error: ENOSPC: no space left on device, write"; exit 1 ;;
  oom)    echo "FATAL ERROR: JavaScript heap out of memory" >&2; exit 137 ;;
  *)      echo "fake npm: no mode armed" >&2; exit 99 ;;
esac
EOF
# Fake gh: every call is logged and fails. No stop may reach it.
cat > "$T/fakebin/gh" <<'EOF'
#!/bin/bash
echo "$*" >> "${GH_LOG:-/dev/null}"; exit 1
EOF
chmod +x "$T/fakebin/npx" "$T/fakebin/npm" "$T/fakebin/gh"

g() { "$REAL_GIT" -C "$@" >/dev/null 2>&1; }

# fixture <name> <shape> [suite] — prints the case dir. Shapes as in the
# BH-9406 suite: conflict, moved, still, unrelated. suite: npm (default:
# package.json with a test script), impact (bin/test-impact-gate.sh exits 2),
# none (no suite at all).
fixture() {
  local d="$T/c-$1" shape="$2" suite="${3:-npm}"
  mkdir -p "$d"
  "$REAL_GIT" init -q "$d/seed" || return 1
  g "$d/seed" config user.email t@example.invalid; g "$d/seed" config user.name t
  echo base > "$d/seed/a.txt"; echo '{}' > "$d/seed/tsconfig.json"
  case "$suite" in
    npm)    echo '{"scripts":{"test":"vitest run"}}' > "$d/seed/package.json" ;;
    impact) mkdir -p "$d/seed/bin"; printf '#!/bin/bash\necho "impact-gate: no suite selected"\nexit 2\n' > "$d/seed/bin/test-impact-gate.sh"
            chmod +x "$d/seed/bin/test-impact-gate.sh" ;;
  esac
  g "$d/seed" add .; g "$d/seed" commit -qm A; g "$d/seed" branch -M main
  "$REAL_GIT" clone -q --bare "$d/seed" "$d/origin.git" || return 1
  "$REAL_GIT" clone -q "$d/origin.git" "$d/wt" || return 1
  g "$d/wt" config user.email t@example.invalid; g "$d/wt" config user.name t
  if [ "$shape" = unrelated ]; then
    g "$d/wt" checkout -q --orphan ticket/bh-1; echo other > "$d/wt/a.txt"
    g "$d/wt" add .; g "$d/wt" commit -qm orphan
  else
    g "$d/wt" checkout -q -b ticket/bh-1
    echo branch > "$d/wt/a.txt"; g "$d/wt" commit -qam "BH-1 branch work"
  fi
  case "$shape" in
    conflict) echo main > "$d/seed/a.txt"; g "$d/seed" commit -qam "main moves a.txt" ;;
    moved)    echo b > "$d/seed/b.txt"; g "$d/seed" add b.txt; g "$d/seed" commit -qm "main adds b.txt" ;;
  esac
  case "$shape" in conflict|moved) g "$d/seed" push -q "$d/origin.git" main || return 1 ;; esac
  "$REAL_GIT" -C "$d/wt" rev-parse HEAD > "$d/prebase"
  "$REAL_GIT" -C "$d/origin.git" rev-parse main > "$d/main"
  mkdir -p "$d/h/bin" "$d/b"
  scratch_install_closure bin/lib/prepr-verify.sh "$d/h" >/dev/null 2>&1
  # TEST-CHANGE (BH-11957): the gate and the rules pack run from $HARNESS/bin, never from the checkout, so the stub is installed there too.
  [ ! -e "$d/seed/bin/test-impact-gate.sh" ] || cp "$d/seed/bin/test-impact-gate.sh" "$d/h/bin/"
  printf '#!/bin/bash\necho "$*" >> "%s/alerts"\n' "$d" > "$d/h/bin/alert-line.sh"; chmod +x "$d/h/bin/alert-line.sh"
  printf '%s\n' "rebase_verify.fetch_sleep_s=0" > "$d/settings"
  echo green > "$d/npx.seq"; echo green > "$d/npm.seq"
  echo "$d"
}
knobs() { printf '%s\n' "rebase_verify.fetch_sleep_s=0" "${@:2}" > "$1/settings"; }

# run_case <dir> [VAR=value ...] — the four blocks in <dir>/wt; prints the rc.
run_case() {
  local d="$1"; shift
  : >> "$d/b/pipeline.log"
  ( cd "$d/wt" || exit 99
    export HARNESS="$d/h" PROJECT=p KEY=BH-1 BUILD="$d/b" BRANCH=ticket/bh-1 TEST_SELECT=0 \
           NPX_SEQ="$d/npx.seq" NPX_COUNT="$d/npx.count" NPM_SEQ="$d/npm.seq" NPM_COUNT="$d/npm.count" \
           NPM_HEADS="$d/npm.heads" GH_LOG="$d/gh.log" CASE_DIR="$d" TSC_HEAP_MB=512 PATH="$T/fakebin:$PATH"
    for kv in "$@"; do export "${kv?}"; done
    bash -c 'set -uo pipefail
      STAMP() { echo TS; }; STAGE_START() { echo 0; }; STAGE_END() { :; }
      RESULT() { printf "%s\n" "$1" > "$BUILD/RESULT"; }
      sleep() { :; }
      PUSH_BRANCH() { echo "$1" >> "$CASE_DIR/pushes"; }
      escalate_block() { echo "$1" >> "$CASE_DIR/escalations"; }
      setting_get() {
        grep -qx OUTAGE "$CASE_DIR/settings" && return 1
        local v; v=$(grep -m1 "^$1=" "$CASE_DIR/settings") || return 2
        printf "%s" "${v#*=}"
      }
      CC() { echo "$1|$3|$4" >> "$CASE_DIR/cc.calls"; [ -f "$CASE_DIR/cc.sh" ] && bash "$CASE_DIR/cc.sh" >> "$CASE_DIR/cc.out" 2>&1; return 0; }
      BASE=main; STACK_ON=""; PREPR_SECTION=""; FIX_MODEL=""
      . "$1"; . "$2"; . "$3"; . "$4"
      echo PR-OPEN-REACHED > "$CASE_DIR/sentinel"
      printf "%s" "$REBASE_NOTE" > "$CASE_DIR/note"
      printf "%s" "$PREPR_SECTION" > "$CASE_DIR/prepr"' _ "$T/suite-run.sh" "$T/lib.sh" "$T/rebase.sh" "$T/verify.sh" )
  echo $?
}
cnt() { [ -f "$1" ] && grep -c . "$1" || echo 0; }
num() { cat "$1" 2>/dev/null || echo 0; }
res() { head -1 "$1/b/RESULT" 2>/dev/null; }
head_of() { "$REAL_GIT" -C "$1/wt" rev-parse HEAD; }
CC_FIX='echo fix > fix.ts && git add fix.ts && git commit -qm "fix the suite"'
CC_REBASE_RESOLVE='git rebase origin/main >/dev/null 2>&1 || { echo resolved > a.txt; git add a.txt; GIT_EDITOR=true git rebase --continue; }'

# ── pure: the lib in a subshell with a file-backed setting_get ──────────────
# lib_eval <settings-lines> <expr> — prints what <expr> prints.
lib_eval() {
  printf '%s\n' "$1" > "$T/k.settings"
  ( PROJECT=p KEY=BH-1 BUILD="$T"
    setting_get() { grep -qx OUTAGE "$T/k.settings" && return 1; local v; v=$(grep -m1 "^$1=" "$T/k.settings") || return 2; printf '%s' "${v#*=}"; }
    STAMP() { echo TS; }
    . "$LIB" 2>/dev/null || { echo NO-LIB; exit 0; }
    eval "$2" )
}
on_off() { lib_eval "$1" "pv_knob_on stop_on_red && echo on || echo off"; }

# K1-K5 pv_knob_on
[ "$(on_off '')" = on ] && ok || bad "K1: no row must read on (got $(on_off ''))"
[ "$(on_off 'run_build.verify.stop_on_red=banana')" = on ] && ok || bad "K2: an unknown value must read on"
[ "$(on_off 'OUTAGE')" = on ] && ok || bad "K3: an unreadable store must read on (fail closed)"
[ "$(on_off 'run_build.verify.stop_on_red=0')" = off ] && [ "$(on_off 'run_build.verify.stop_on_red=off')" = off ] \
  && [ "$(on_off 'run_build.verify.stop_on_red=FALSE')" = off ] && ok || bad "K4: 0, off and FALSE must read off"
[ "$(on_off $'run_build.verify.stop_on_red=0\nrun_build.verify.stop_on_red.p=1')" = on ] \
  && [ "$(on_off $'run_build.verify.stop_on_red=1\nrun_build.verify.stop_on_red.p=no')" = off ] \
  && ok || bad "K5: the .<project> row must win over the global row"
# K6 pv_int
[ "$(lib_eval 'run_build.verify.fix_rounds=9' 'pv_int fix_rounds 0 3 1')" = 1 ] \
  && [ "$(lib_eval 'run_build.verify.fix_rounds=abc' 'pv_int fix_rounds 0 3 1')" = 1 ] \
  && [ "$(lib_eval 'run_build.verify.fix_rounds=2' 'pv_int fix_rounds 0 3 1')" = 2 ] \
  && [ "$(lib_eval 'OUTAGE' 'pv_int fix_timeout_s 60 7200 1800')" = 1800 ] \
  && [ "$(lib_eval 'run_build.verify.fix_timeout_s=30' 'pv_int fix_timeout_s 60 7200 1800')" = 1800 ] \
  && ok || bad "K6: pv_int must return the fallback out of range, on a non-number and on an outage"
# K7 every seed row equals the lib's fallback (stops: 1 = on).
SEED=$(ls "$DIR"/worker/jobs/schema.d/*-bh-9434-run-build-verify-knobs.sql 2>/dev/null | head -1)
if [ -n "$SEED" ]; then
  k7=0
  for kv in stop_on_red=1 stop_on_could_not_run=1 stop_on_self_check_refusal=1; do
    grep -q "('run_build.verify.${kv%=*}','${kv#*=}'" "$SEED" || { k7=1; echo "  K7: seed row ${kv%=*} is not ${kv#*=}"; }
  done
  for name in fix_rounds fix_timeout_s cnr_retries; do
    fb=$(grep -o "pv_int $name [0-9]* [0-9]* [0-9]*" "$LIB" | awk '{print $5}' | sort -u)
    [ -n "$fb" ] && [ "$(grep -c . <<<"$fb")" = 1 ] && grep -q "('run_build.verify.$name','$fb'" "$SEED" \
      || { k7=1; echo "  K7: $name seed row != lib fallback '$fb'"; }
  done
  [ "$k7" = 0 ] && ok || bad "K7: the seed rows must equal the lib fallbacks"
else
  bad "K7: no worker/jobs/schema.d/*-bh-9434-run-build-verify-knobs.sql seed"
fi

# C1-C12 pv_suite_class (the plan's decision table)
cls() { printf '%b' "$1" > "$T/rec.txt"; lib_eval '' "pv_suite_class '$T/rec.txt'"; }
NPMH='HARNESS_SUITE: full (TEST_SELECT=0) — npm run test\n'
IMPH='HARNESS_SUITE: impact gate — bin/test-impact-gate.sh --base main\n'
c=0
for row in "C1|${NPMH}HARNESS_EXIT: 0\n|green" "C2|${NPMH}x\nHARNESS_EXIT: 1\n|red" "C3|${NPMH}HARNESS_EXIT: 2\n|red" \
           "C4|${IMPH}HARNESS_EXIT: 2\n|none" "C5|${NPMH}HARNESS_EXIT: could-not-run: node_modules\n|cnr" \
           "C6|${NPMH}HARNESS_EXIT: 124\n|cnr" "C7|${NPMH}HARNESS_EXIT: 137\n|cnr" "C8|${NPMH}HARNESS_EXIT: 127\n|cnr" \
           "C9|${NPMH}HARNESS_EXIT: 123\n|red" "C10|HARNESS_EXIT: no-test-script\n|none" "C11|${NPMH}Tests running...\n|cnr" \
           "C12|${NPMH}HARNESS_DISK: low (100MB)\nHARNESS_EXIT: 0\n|green" "C5b|${IMPH}HARNESS_EXIT: could-not-run\n|cnr"; do
  id=${row%%|*}; rest=${row#*|}; want=${rest##*|}; body=${rest%|*}
  got=$(cls "$body"); [ "$got" = "$want" ] || { c=1; bad "$id: pv_suite_class must be $want (got '$got')"; }
done
[ "$c" = 0 ] && ok
# pv_cause names the fault
printf '%b' "${NPMH}HARNESS_DISK: ENOSPC (rc=1): Error: ENOSPC: no space left on device\nHARNESS_EXIT: could-not-run\n" > "$T/rec.txt"
case "$(lib_eval '' "pv_cause '$T/rec.txt'")" in *ENOSPC*) ok ;; *) bad "C13: pv_cause must name ENOSPC" ;; esac
printf '%b' "${NPMH}HARNESS_EXIT: 137\n" > "$T/rec.txt"
[ "$(lib_eval '' "pv_cause '$T/rec.txt'")" = "exit 137" ] && ok || bad "C14: pv_cause must say 'exit 137'"

# CS1 pv_clean_state: an in-progress merge is aborted, an untracked file goes, an ignored one stays.
D=$(fixture cs1 conflict)
( cd "$D/wt" && git fetch -q origin && echo ign.txt > .gitignore && git add .gitignore && git commit -qm ign && echo keep > ign.txt && echo junk > untracked.txt \
  && git merge --no-edit origin/main >/dev/null 2>&1; true )
[ -e "$D/wt/.git/MERGE_HEAD" ] && ok || bad "CS1: fixture must be mid-merge"
( cd "$D/wt" && PROJECT=p KEY=BH-1 BUILD="$D/b" && STAMP() { echo TS; } && . "$LIB" 2>/dev/null && pv_clean_state )
[ ! -e "$D/wt/.git/MERGE_HEAD" ] && [ ! -e "$D/wt/untracked.txt" ] && [ -e "$D/wt/ign.txt" ] && [ -z "$("$REAL_GIT" -C "$D/wt" status --porcelain)" ] \
  && ok || bad "CS1: pv_clean_state must abort the merge, remove untracked, keep ignored"
grep -q 'prepr-verify: clean state, free disk [0-9?]*MB -> [0-9?]*MB' "$D/b/pipeline.log" 2>/dev/null && ok || bad "CS1: the clean-state line with free disk must be logged"

# H1 the npm arm writes HARNESS_HEAD
D=$(fixture h1 still)
( cd "$D/wt" && export HARNESS="$D/h" PROJECT=p KEY=BH-1 BUILD="$D/b" TEST_SELECT=0 NPM_SEQ="$D/npm.seq" NPM_COUNT="$D/npm.count" NPM_HEADS="$D/npm.heads" PATH="$T/fakebin:$PATH" \
  && bash -c 'STAMP() { echo TS; }; BASE=main; . "$1"; HARNESS_SUITE_RUN h-clean.txt prepr; echo x > dirt.txt; HARNESS_SUITE_RUN h-dirty.txt prepr' _ "$T/suite-run.sh" )
[ "$(sed -n 's/^HARNESS_HEAD: //p' "$D/b/h-clean.txt")" = "$(head_of "$D")" ] && ok || bad "H1: a clean tree must record HARNESS_HEAD: <HEAD> (got '$(grep HARNESS_HEAD "$D/b/h-clean.txt")')"
[ "$(sed -n 's/^HARNESS_HEAD: //p' "$D/b/h-dirty.txt")" = dirty ] && ok || bad "H1: a dirty tree must record HARNESS_HEAD: dirty"

# ── R: reuse ────────────────────────────────────────────────────────────────
rec() { printf 'HARNESS_SUITE: full (TEST_SELECT=0) — npm run test\n%sTests\nHARNESS_EXIT: %s\n' "$3" "$4" > "$1/b/$2"; }
# R1 green on this head: reused, 0 suite runs.
D=$(fixture r1 still); rec "$D" harness-suite.txt "HARNESS_HEAD: $(head_of "$D")"$'\n' 0
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && [ "$(num "$D/npm.count")" = 0 ] && grep -q 'prepr-verify: reused harness-suite.txt' "$D/b/pipeline.log" \
  && ok || bad "R1: a green record on this head must be reused (rc=$RC, runs=$(num "$D/npm.count"))"
# R2 same head, could-not-run: run.
D=$(fixture r2 still); rec "$D" harness-suite.txt "HARNESS_HEAD: $(head_of "$D")"$'\n' could-not-run
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ "$(num "$D/npm.count")" = 1 ] && ok || bad "R2: a could-not-run record must not be reused (runs=$(num "$D/npm.count"))"
# R3 other head: run.
D=$(fixture r3 still); rec "$D" harness-suite.txt "HARNESS_HEAD: $(cat "$D/main")"$'\n' 0
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ "$(num "$D/npm.count")" = 1 ] && ok || bad "R3: a record of another head must not be reused (runs=$(num "$D/npm.count"))"
# R4 record says dirty: run.
D=$(fixture r4 still); rec "$D" harness-suite.txt "HARNESS_HEAD: dirty"$'\n' 0
RC=$(run_case "$D")
[ "$(num "$D/npm.count")" = 1 ] && ok || bad "R4: a dirty record must not be reused"
# R5 old record, no HARNESS_HEAD: run.
D=$(fixture r5 still); rec "$D" harness-suite.txt "" 0
RC=$(run_case "$D")
[ "$(num "$D/npm.count")" = 1 ] && ok || bad "R5: a record with no HARNESS_HEAD must not be reused"
# R6 the newest record was killed (no HARNESS_EXIT): the older green one is read.
D=$(fixture r6 still); rec "$D" harness-suite.txt "HARNESS_HEAD: $(head_of "$D")"$'\n' 0
touch -d '2026-01-01 00:00:00' "$D/b/harness-suite.txt"
printf 'HARNESS_SUITE: x — npm run test\nHARNESS_HEAD: %s\nhalf\n' "$(head_of "$D")" > "$D/b/harness-suite-fix.txt"
RC=$(run_case "$D")
[ "$(num "$D/npm.count")" = 0 ] && ok || bad "R6: a killed newest record must be skipped for the older green one (runs=$(num "$D/npm.count"))"

# ── V: the gate ─────────────────────────────────────────────────────────────
# V1 green: the PR path, a note naming the record and the tree.
D=$(fixture v1 still)
RC=$(run_case "$D")
TREE=$("$REAL_GIT" -C "$D/wt" rev-parse --short=12 'HEAD^{tree}')
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && ok || bad "V1: a green suite must reach the PR open (rc=$RC, RESULT=$(res "$D"))"
grep -q '^## Pre-PR verify$' "$D/prepr" && grep -q "harness-suite-prepr.txt" "$D/prepr" && grep -q "$TREE" "$D/prepr" \
  && ok || bad "V1: the note must name harness-suite-prepr.txt and tree $TREE (got '$(cat "$D/prepr")')"
[ "$(num "$D/npm.count")" = 1 ] && ok || bad "V1: one suite run (got $(num "$D/npm.count"))"
# V2 could-not-run twice (ENOSPC): defer, no PR, one BOX FAULT alert.
D=$(fixture v2 still); echo enospc > "$D/npm.seq"
RC=$(run_case "$D")
[ "$RC" = 3 ] && ok || bad "V2: could-not-run twice must exit 3 (got $RC)"
[ ! -f "$D/sentinel" ] && ok || bad "V2: could-not-run twice must NOT reach the PR open"
case "$(res "$D")" in "BUILD_DEFERRED prepr-verify could-not-run: builder gate on "*ENOSPC*"after 2 run(s)"*) ok ;;
  *) bad "V2: RESULT must be 'BUILD_DEFERRED prepr-verify could-not-run: builder gate … ENOSPC … after 2 run(s)' (got '$(res "$D")')" ;; esac
[ "$(cnt "$D/alerts")" = 1 ] && grep -q 'BOX FAULT on .*builder gate could-not-run 2 time(s)' "$D/alerts" && ok || bad "V2: exactly 1 BOX FAULT alert (got '$(cat "$D/alerts" 2>/dev/null)')"
[ "$(num "$D/npm.count")" = 2 ] && ok || bad "V2: 2 suite runs (got $(num "$D/npm.count"))"
[ "$(cnt "$D/cc.calls")" = 0 ] && [ "$(cnt "$D/pushes")" = 0 ] && [ "$(cnt "$D/escalations")" = 0 ] && ok || bad "V2: 0 CC, 0 pushes, 0 escalations"
grep -q 'prepr-verify: clean state' "$D/b/pipeline.log" && ok || bad "V2: the retry must run on a clean state"
# V3 red, the fix round commits, green: the PR path.
D=$(fixture v3 still); printf '%s\n' red green > "$D/npm.seq"; printf '%s\n' "$CC_FIX" > "$D/cc.sh"
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && ok || bad "V3: a fixed red must reach the PR open (rc=$RC, RESULT=$(res "$D"))"
[ "$(cnt "$D/cc.calls")" = 1 ] && grep -q '^fix|1800|' "$D/cc.calls" && ok || bad "V3: 1 fix round, stage fix, 1800 s (got '$(cat "$D/cc.calls" 2>/dev/null)')"
grep -q '## Pre-PR verify fix round' "$D/prepr" && [ -f "$D/wt/fix.ts" ] && ok || bad "V3: the fix commit and the fix-round note must be there"
# V4 red, stays red after the fix round: blocked, HEAD back at the pre-fix head.
D=$(fixture v4 still); echo red > "$D/npm.seq"; printf '%s\n' "$CC_FIX" > "$D/cc.sh"
RC=$(run_case "$D")
[ "$RC" = 6 ] && [ ! -f "$D/sentinel" ] && ok || bad "V4: a red that stays red must exit 6 with no PR (rc=$RC)"
case "$(res "$D")" in "REVIEW_BLOCKED prepr-verify: the builder gate is red on $(cut -c1-12 "$D/prebase") (origin/main "*") after 1 fix round(s)"*) ok ;;
  *) bad "V4: RESULT wrong (got '$(res "$D")')" ;; esac
[ "$(head_of "$D")" = "$(cat "$D/prebase")" ] && ok || bad "V4: HEAD must be reset to the pre-fix head"
[ "$(cnt "$D/alerts")" = 1 ] && [ "$(cat "$D/escalations" 2>/dev/null)" = prepr-verify ] && ok || bad "V4: 1 alert and 1 escalate_block prepr-verify"
grep -q 'FAIL src/a.test.ts' "$D/b/prepr-verify-block.txt" 2>/dev/null && ok || bad "V4: prepr-verify-block.txt must carry the suite output"
# V5 main moved, the update is clean and green: the PR opens on a head that contains main.
# The suite runs on a snapshot (BH-11957): its commit id is its own, its tree is the head's.
D=$(fixture v5 moved)
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && "$REAL_GIT" -C "$D/wt" merge-base --is-ancestor "$(cat "$D/main")" HEAD && ok || bad "V5: the PR must open on a head that contains origin/main (rc=$RC)"
[ "$(tail -1 "$D/npm.heads" 2>/dev/null)" = "$("$REAL_GIT" -C "$D/wt" rev-parse 'HEAD^{tree}')" ] && [ "$(sed -n 's/^HARNESS_HEAD: //p' "$D/b/harness-suite-prepr.txt")" = "$(head_of "$D")" ] \
  && ok || bad "V5: the suite must run on the updated head"
# V6 could-not-run (OOM) then green: the PR path, 0 alerts.
D=$(fixture v6 still); printf '%s\n' oom green > "$D/npm.seq"
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && [ "$(cnt "$D/alerts")" = 0 ] && [ "$(num "$D/npm.count")" = 2 ] && ok || bad "V6: an OOM then green must open the PR, 0 alerts (rc=$RC)"
# V7 the rebase typecheck is red and stays red after the fix pass: no PR (BH-9406).
D=$(fixture v7 moved); echo red > "$D/npx.seq"; : > "$D/cc.sh"
RC=$(run_case "$D")
[ "$RC" = 6 ] && [ ! -f "$D/sentinel" ] && case "$(res "$D")" in "REVIEW_BLOCKED rebase-verify: typecheck-red"*) true ;; *) false ;; esac \
  && ok || bad "V7: a red rebase typecheck must stop with REVIEW_BLOCKED rebase-verify (rc=$RC, RESULT=$(res "$D"))"
# V8 stop_on_red=0: today's behaviour.
D=$(fixture v8 still); echo red > "$D/npm.seq"; knobs "$D" run_build.verify.stop_on_red=0; printf '%s\n' "$CC_FIX" > "$D/cc.sh"
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && [ "$(cnt "$D/cc.calls")" = 0 ] && grep -q 'Pre-PR verify: red (stop off)' "$D/prepr" && ok || bad "V8: stop_on_red=0 must open the PR with a note, 0 CC (rc=$RC)"
# V9 stop_on_could_not_run=0: one run, no alert, the PR opens.
D=$(fixture v9 still); echo enospc > "$D/npm.seq"; knobs "$D" run_build.verify.stop_on_could_not_run=0
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && [ "$(num "$D/npm.count")" = 1 ] && [ "$(cnt "$D/alerts")" = 0 ] && ok || bad "V9: stop_on_could_not_run=0 must open the PR after 1 run, 0 alerts (rc=$RC runs=$(num "$D/npm.count"))"
# V10 both stops 0: no suite run at all.
D=$(fixture v10 still); echo red > "$D/npm.seq"; knobs "$D" run_build.verify.stop_on_red=0 run_build.verify.stop_on_could_not_run=0
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && [ "$(num "$D/npm.count")" = 0 ] && ok || bad "V10: both stops 0 must run nothing (runs=$(num "$D/npm.count"))"
# V11 no test script: the PR path.
D=$(fixture v11 still none)
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && ok || bad "V11: no-test-script must open the PR (rc=$RC, RESULT=$(res "$D"))"
# V12 the impact gate selects nothing (exit 2): the PR path.
D=$(fixture v12 still impact)
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && grep -q '^HARNESS_EXIT: 2$' "$D/b/harness-suite-prepr.txt" 2>/dev/null && ok || bad "V12: impact exit 2 must open the PR (rc=$RC, RESULT=$(res "$D"))"

# ── I: the INCONCLUSIVE rebase typecheck ────────────────────────────────────
# I1 tsc 134 twice after main moved: retried once, then deferred, no PR.
D=$(fixture i1 moved); echo crash > "$D/npx.seq"
RC=$(run_case "$D")
[ "$RC" = 3 ] && [ ! -f "$D/sentinel" ] && ok || bad "I1: a tsc that crashes twice must defer with no PR (rc=$RC)"
[ "$(num "$D/npx.count")" = 2 ] && ok || bad "I1: 2 tsc runs (got $(num "$D/npx.count"))"
case "$(res "$D")" in "BUILD_DEFERRED prepr-verify could-not-run: rebase typecheck on "*"tsc exit 134"*"after 2 run(s)"*) ok ;;
  *) bad "I1: RESULT wrong (got '$(res "$D")')" ;; esac
[ "$(cnt "$D/alerts")" = 1 ] && grep -q 'BOX FAULT' "$D/alerts" && [ "$(num "$D/npm.count")" = 0 ] && ok || bad "I1: 1 BOX FAULT alert, 0 suite runs"
# I2 the same through the fix-round path: conflict resolved, tsc crashes twice.
D=$(fixture i2 conflict); echo crash > "$D/npx.seq"; printf '%s\n' "$CC_REBASE_RESOLVE" > "$D/cc.sh"
RC=$(run_case "$D")
[ "$RC" = 3 ] && [ ! -f "$D/sentinel" ] && [ "$(num "$D/npx.count")" = 2 ] && ok || bad "I2: the fix-round path must retry and defer (rc=$RC npx=$(num "$D/npx.count"))"
# I3 stop_on_could_not_run=0: one tsc call, the old note, the PR opens.
D=$(fixture i3 moved); echo crash > "$D/npx.seq"; knobs "$D" run_build.verify.stop_on_could_not_run=0
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && [ "$(num "$D/npx.count")" = 1 ] && grep -q REBASE_VERIFY_INCONCLUSIVE "$D/note" && ok || bad "I3: the knob off must keep today's single tsc and note (rc=$RC npx=$(num "$D/npx.count"))"
# I4 crash then green: the rebase is kept.
D=$(fixture i4 moved); printf '%s\n' crash green > "$D/npx.seq"
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && [ -z "$(cat "$D/note")" ] && "$REAL_GIT" -C "$D/wt" merge-base --is-ancestor "$(cat "$D/main")" HEAD \
  && ok || bad "I4: a green retry must keep the rebase (rc=$RC note='$(cat "$D/note" 2>/dev/null)')"
# I5 (near miss) the merge-base is unresolvable: no stop.
D=$(fixture i5 unrelated)
RC=$(run_case "$D")
[ "$RC" = 0 ] && [ -f "$D/sentinel" ] && grep -q 'unresolvable' "$D/note" && ok || bad "I5: an unresolvable merge-base must not stop (rc=$RC)"

# ── B1: no stop called gh ───────────────────────────────────────────────────
b1=0; for c in v2 v4 i1; do [ -s "$T/c-$c/gh.log" ] && b1=1; done
[ "$b1" = 0 ] && ok || bad "B1: a stop called gh"

echo "prepr-verify.bh-9434: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
