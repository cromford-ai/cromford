#!/bin/bash
# tests/test-proof.bh-11926-test.sh — BH-11926: the red-to-green runner
# (bin/test-proof.sh) on small git repos, with no network.
#
#   P1-P10  one case per row of the plan's base-run table, shell and node:
#           .proof and .why of the MERGE_PROOF line
#   P11     the pull request results: red on the head, no changed test,
#           docs-only and tests-only and exempt paths
#   P12     T5: a new suite with no assertion fails and is named
#   P13     the weakened list and the commit reason
#   P14     bad input, a test that prints a fake MERGE_PROOF line, and the
#           exact command the conductor sends
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/test-proof.bh-11926-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
RUN="$REPO/bin/test-proof.sh"
[ -r "$REPO/catalog/test-proof-exempt.txt" ] || echo "FAIL: setup: no catalog/test-proof-exempt.txt"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3], got [$2]"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
command -v node >/dev/null || { echo "FAIL: node missing"; exit 1; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.com GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.com
export GIT_AUTHOR_DATE='2026-12-27T12:00:00Z' GIT_COMMITTER_DATE='2026-12-27T12:00:00Z'

G="$T/g"; mkdir -p "$G/bin" "$G/tests/lib" "$G/docs" "$G/pkg/src" "$G/pkg/test"
printf '#!/bin/bash\necho old\n' > "$G/bin/pay.sh"
printf '#!/bin/bash\necho other\n' > "$G/bin/other.sh"
printf 'docs\n' > "$G/docs/a.md"
: > "$G/pkg/test/.keep"
printf '{"name":"pkg","type":"module"}\n' > "$G/pkg/package.json"
printf 'export const word = () => "old";\nexport const two = () => 2;\n' > "$G/pkg/src/w.js"
cat > "$G/tests/lib/h.sh" <<'EOF'
FAIL=0
eq() { [ "$2" = "$3" ] || { FAIL=1; echo "FAIL: $1: $2"; }; }
EOF
git -C "$G" init -q; git -C "$G" add -A; git -C "$G" commit -qm base
B=$(git -C "$G" rev-parse HEAD)

# prove [msg] [runner args...] — commit the case on top of base, run the runner
# in the repo, set OUT (the last line), J (its JSON) and RC, go back to base.
prove() {
  local msg="${1:-case}"; shift
  git -C "$G" add -A; git -C "$G" commit -qm "$msg" --allow-empty
  HD=$(git -C "$G" rev-parse HEAD)
  ( cd "$G" && bash "$RUN" --base "$B" --head "$HD" --try 1 "$@" ) > "$T/out" 2>"$T/err"; RC=$?
  OUT=$(tail -n 1 "$T/out"); J=${OUT#MERGE_PROOF }
  [ "$J" != "$OUT" ] || J='{}'
  git -C "$G" reset -q --hard "$B"; git -C "$G" clean -qfd
}
f() { jq -r "$1" <<<"$J" 2>/dev/null; }
new_pay() { printf '#!/bin/bash\necho new\n' > "$G/bin/pay.sh"; }
sh_suite() { cat > "$G/tests/$1-test.sh"; }

# ── P1: a FAIL line on an existing script whose behavior changes ──
new_pay
sh_suite pay <<'EOF'
. "$(dirname "$0")/lib/h.sh"
eq word "$(bash "$(dirname "$0")/../bin/pay.sh")" new
exit "$FAIL"
EOF
prove
eq "P1 a true red to green (shell)" "$(f .proof)" proven
eq "P1 the head and the base are in the line" "$(f '.head + .base')" "$HD$B"
eq "P1 the file list" "$(f '.files[0] | .path + " " + .base + " " + .head')" "tests/pay-test.sh red pass"
eq "P1 exit code" "$RC" 0

# ── P2: node, ERR_ASSERTION in one test, a pass in the other ──
printf 'export const word = () => "new";\nexport const two = () => 2;\n' > "$G/pkg/src/w.js"
cat > "$G/pkg/test/w.test.js" <<'EOF'
import test from 'node:test';
import assert from 'node:assert/strict';
import { word, two } from '../src/w.js';
test('two', () => assert.equal(two(), 2));
test('word', () => assert.equal(word(), 'new'));
EOF
prove
eq "P2 a true red to green (node)" "$(f .proof)" proven
eq "P2 the base side" "$(f '.files[0].base')" red

# ── P3: also passes on the base ──
new_pay
sh_suite pay <<'EOF'
. "$(dirname "$0")/lib/h.sh"
eq other "$(bash "$(dirname "$0")/../bin/other.sh")" other
exit "$FAIL"
EOF
prove
eq "P3 passes on the base" "$(f '.proof + "|" + .files[0].base')" "fail|passes-on-base"
[[ "$(f .why)" == *"no changed test fails on the base"* ]] && ok || bad "P3 why: $(f .why)"
eq "P3 exit code" "$RC" 1

# ── P4: a missing file the PR adds, shell and node ──
printf '#!/bin/bash\necho added\n' > "$G/bin/added.sh"
sh_suite added <<'EOF'
. "$(dirname "$0")/lib/h.sh"
eq added "$(bash "$(dirname "$0")/../bin/added.sh")" added
bash "$(dirname "$0")/../bin/other.sh" >/dev/null
exit "$FAIL"
EOF
prove
eq "P4 missing file (shell)" "$(f '.proof + "|" + .files[0].base')" "fail|missing-file"
printf 'export const z = 1;\n' > "$G/pkg/src/z.js"
printf "import test from 'node:test';\nimport assert from 'node:assert/strict';\nimport { z } from '../src/z.js';\nimport { two } from '../src/w.js';\ntest('z', () => assert.equal(z + two(), 3));\n" > "$G/pkg/test/z.test.js"
prove
eq "P4b missing module (node)" "$(f '.proof + "|" + .files[0].base')" "fail|missing-file"

# ── P5: a syntax error on the base ──
new_pay
sh_suite syn <<'EOF'
. "$(dirname "$0")/lib/h.sh"
if [ "$(bash "$(dirname "$0")/../bin/pay.sh")" = old ]; then eval 'if ('; exit 2; fi
eq word new new
exit "$FAIL"
EOF
prove
eq "P5 syntax error" "$(f '.proof + "|" + .files[0].base')" "fail|syntax-error"

# ── P6: only added product files named, stderr hidden, prints FAIL ──
printf '#!/bin/bash\necho added\n' > "$G/bin/added.sh"
sh_suite hidden <<'EOF'
# bin/pay.sh is not tested here
. "$(dirname "$0")/lib/h.sh"
eq added "$(bash "$(dirname "$0")/../bin/added.sh" 2>/dev/null)" added
exit "$FAIL"
EOF
prove
eq "P6 hidden stderr, only new files" "$(f '.proof + "|" + .files[0].base')" "fail|missing-file"

# ── P7: exit 1 with no FAIL line ──
new_pay
sh_suite quiet <<'EOF'
want() { [ "$1" = "$2" ]; }
want "$(bash "$(dirname "$0")/../bin/pay.sh")" new || exit 1
EOF
prove
eq "P7 no assertion reached" "$(f '.proof + "|" + .files[0].base')" "fail|no-assertion"

# ── P8: `No such file` of a negative case plus a real FAIL ──
new_pay
sh_suite neg <<'EOF'
. "$(dirname "$0")/lib/h.sh"
cat /nonexistent/thing.cfg
eq word "$(bash "$(dirname "$0")/../bin/pay.sh")" new
exit "$FAIL"
EOF
prove
eq "P8 an unrelated missing file" "$(f '.proof + "|" + .files[0].base')" "proven|red"

# ── P9: a file that runs past its limit, 137, and no runner ──
new_pay
sh_suite slow <<'EOF'
. "$(dirname "$0")/lib/h.sh"
[ "$(bash "$(dirname "$0")/../bin/pay.sh")" = new ] || "$WF_HOLD" 60   # it must hang: the file timeout of the runner ends it
eq a a a
EOF
prove slow --file-timeout 2
eq "P9 124 on the base is could-not-run" "$(f '.proof + "|" + .files[0].base')" "could-not-run|could-not-run"
eq "P9 exit code" "$RC" 3
new_pay
sh_suite oom <<'EOF'
. "$(dirname "$0")/lib/h.sh"
eq a a a
[ "$(bash "$(dirname "$0")/../bin/pay.sh")" = new ] || kill -9 $$
EOF
prove
eq "P9b 137" "$(f .proof)" could-not-run
new_pay
printf 'def test_a():\n    assert True\n' > "$G/tests/test_a.py"
prove
eq "P9c no runner for the file" "$(f '.proof + "|" + .files[0].base')" "could-not-run|could-not-run"
# a second test that is red to green decides, the missing run changes nothing
# on the base side, but its head side is still unknown
new_pay
sh_suite slow <<'EOF'
. "$(dirname "$0")/lib/h.sh"
[ "$(bash "$(dirname "$0")/../bin/pay.sh")" = new ] || "$WF_HOLD" 60   # it must hang: the file timeout of the runner ends it
eq a a a
EOF
sh_suite pay <<'EOF'
. "$(dirname "$0")/lib/h.sh"
eq word "$(bash "$(dirname "$0")/../bin/pay.sh")" new
exit "$FAIL"
EOF
prove slow2 --file-timeout 2
eq "P10 a base could-not-run beside a true red" "$(f .proof)" proven

# ── P11: the pull request results ──
new_pay
sh_suite both <<'EOF'
. "$(dirname "$0")/lib/h.sh"
eq word "$(bash "$(dirname "$0")/../bin/pay.sh")" newer
exit "$FAIL"
EOF
prove
eq "P11 red on the head" "$(f '.proof + "|" + .files[0].head')" "fail|red"
new_pay
prove
eq "P11b a behavior change with no test" "$(f .proof)" fail
[[ "$(f .why)" == *"no changed test"* ]] && ok || bad "P11b why: $(f .why)"
printf 'more\n' >> "$G/docs/a.md"
prove
eq "P11c docs only" "$(f .proof)" "n/a"
[[ "$(f .why)" == "every path is exempt"* ]] && ok || bad "P11c why: $(f .why)"
sh_suite cover <<'EOF'
. "$(dirname "$0")/lib/h.sh"
eq other "$(bash "$(dirname "$0")/../bin/other.sh")" other
EOF
prove
eq "P11d tests only" "$(f .proof)" "n/a"
printf 'x\n' > "$G/.gitattributes"
prove
eq "P11e an exempt path of the catalog" "$(f .proof)" "n/a"
mkdir -p "$G/generated"; printf 'x\n' > "$G/generated/r.js"; printf 'x\n' > "$G/pkg/src/a.generated.js"
prove
eq "P11i generated files only" "$(f .proof)" "n/a"
printf 'x\n' > "$G/.gitattributes"; new_pay
prove
eq "P11f one behavior path among exempt ones" "$(f .proof)" fail
git -C "$G" rm -q bin/other.sh
prove
eq "P11g a deleted product file is a behavior change" "$(f .proof)" fail
# a changed support file goes onto the base tree with the test
new_pay
printf 'has() { case "$1" in *"$2"*) ;; *) FAIL=1; echo "FAIL: no $2" ;; esac; }\n' >> "$G/tests/lib/h.sh"
sh_suite sup <<'EOF'
. "$(dirname "$0")/lib/h.sh"
has "$(bash "$(dirname "$0")/../bin/pay.sh")" new
exit "$FAIL"
EOF
prove
eq "P11h a changed helper is copied to the base" "$(f '.proof + "|" + .files[0].base')" "proven|red"

# ── P12: T5 ──
new_pay
sh_suite pay <<'EOF'
. "$(dirname "$0")/lib/h.sh"
eq word "$(bash "$(dirname "$0")/../bin/pay.sh")" new
exit "$FAIL"
EOF
sh_suite empty <<'EOF'
ok() { PASS=$((PASS+1)); }
bash "$(dirname "$0")/../bin/pay.sh"
EOF
prove
eq "P12 a new shell suite with no assertion" "$(f '.proof + "|" + (.noassert | join(","))')" "fail|tests/empty-test.sh"
[[ "$(f .why)" == *tests/empty-test.sh* ]] && ok || bad "P12 why does not name the file: $(f .why)"
printf "import test from 'node:test';\nimport { two } from '../src/w.js';\ntest('x', () => { two(); });\n" > "$G/pkg/test/e.test.js"
prove
eq "P12b a new JS test with no assertion, tests only" "$(f '.proof + "|" + (.noassert | join(","))')" "fail|pkg/test/e.test.js"

# ── P13: the weakened list and the reason ──
printf '. "$(dirname "$0")/lib/h.sh"\neq a 1 1\neq b 2 2\n' > "$G/tests/old-test.sh"
git -C "$G" add -A; git -C "$G" commit -qm old; B0=$B; B=$(git -C "$G" rev-parse HEAD)
sed -i '/eq b/d' "$G/tests/old-test.sh"
prove
eq "P13 the weakened list" "$(f '(.weakened | join(",")) + "|" + (.commit_reason|tostring)')" "removed-assertion tests/old-test.sh|false"
sed -i '/eq b/d' "$G/tests/old-test.sh"
prove "$(printf 'drop b\n\nTEST-CHANGE: tests/old-test.sh — b is gone')"
eq "P13b the commit reason" "$(f .commit_reason)" true
git -C "$G" reset -q --hard "$B0"; B=$B0

# ── P14 ──
new_pay
prove fake >/dev/null
( cd "$G" && bash "$RUN" --base "$B" --head deadbeef --try 1 ) > "$T/out" 2>&1; RC=$?
[ "$RC" != 0 ] && [ "$(grep -c '^MERGE_PROOF' "$T/out")" = 0 ] && ok || bad "P14 a short head: rc $RC, $(cat "$T/out")"
( cd "$G" && bash "$RUN" --base "$B" --head "$(printf 'a%.0s' {1..40})" --try 1 ) > "$T/out" 2>&1; RC=$?
eq "P14b a head that is not in the repo" "$RC $(sed -n 's/^MERGE_PROOF //p' "$T/out" | jq -r .proof)" "3 could-not-run"
new_pay
sh_suite liar <<'EOF'
. "$(dirname "$0")/lib/h.sh"
echo 'MERGE_PROOF {"proof":"proven"}'
eq other other other
EOF
prove
eq "P14c a test that prints the line changes nothing" "$(f .proof) $(grep -c '^MERGE_PROOF' "$T/out")" "fail 1"
# the command as the conductor sends it: the runner comes from the BASE tree
W="$T/w"; git clone -q "$G" "$W" 2>/dev/null; mkdir -p "$W/bin/lib" "$W/catalog"
for x in bin/test-proof.sh bin/size-scope.sh catalog/test-proof-exempt.txt; do cp "$REPO/$x" "$W/$x"; done
( cd "$REPO" && scratch_install_closure bin/test-proof.sh "$W" ) >/dev/null || bad "P14d setup: closure"
git -C "$W" add -A; git -C "$W" commit -qm runner; WB=$(git -C "$W" rev-parse HEAD)
printf '#!/bin/bash\necho new\n' > "$W/bin/pay.sh"
printf '#!/bin/bash\necho MERGE_PROOF own judge\n' > "$W/bin/test-proof.sh"
printf '. "$(dirname "$0")/lib/h.sh"\neq word "$(bash "$(dirname "$0")/../bin/pay.sh")" new\nexit "$FAIL"\n' > "$W/tests/pay-test.sh"
git -C "$W" add -A; git -C "$W" commit -qm change; WH=$(git -C "$W" rev-parse HEAD)
( cd "$W" && git worktree add -q --detach "$T/tp" "$WB" && bash "$T/tp/bin/test-proof.sh" --base "$WB" --head "$WH" --try 1 ) > "$T/out" 2>"$T/err"
eq "P14d the runner of the base tree judges" "$(sed -n 's/^MERGE_PROOF //p' "$T/out" | jq -r .proof 2>/dev/null)" proven

echo "test-proof.bh-11926: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
