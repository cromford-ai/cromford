#!/bin/bash
# tests/test-tamper-rename.bh-11952-test.sh: a rename does not hide a test from
# bin/test-tamper-scan.sh (BH-11952, F520).
#
# git reports a renamed file by its NEW name only. A test that moved to a path
# that is not a test was therefore in no list of the scan. A plain move inside
# the test set must stay clean.
#
# Each case runs the real scan on a real throwaway git repo.
# Run from anywhere: tests/test-tamper-rename.bh-11952-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SCAN="$DIR/bin/test-tamper-scan.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

BD=""
# newrepo <name>: 1 suite with 2 cases and a skip marker, BASE recorded
newrepo() {
  R="$T/$1"; mkdir -p "$R/tests" "$R/src"; cd "$R" || exit 1
  git init -q .; git symbolic-ref HEAD refs/heads/main
  git config user.email t@t; git config user.name t
  BD=""
  cat > tests/thing.test.js <<'EOF'
import { add } from "../src/thing"
describe('thing', () => {
  it('adds', () => { expect(add(1,2)).toBe(3) })
  it('adds zero', () => { expect(add(0,2)).toBe(2) })
  it.skip('adds text', () => { expect(add('a','b')).toBe('ab') })
})
EOF
  echo "export const add = (a, b) => a + b" > src/thing.js
  commit init; BASE=$(git rev-parse HEAD)
}
commit() { git add -A; git commit -qm "$1"; }
scan() { OUT=$(BUILD_DIR="$BD" "$SCAN" "$BASE" "$R" 2>&1); RC=$?; }
rc_is() { [ "$RC" = "$1" ] && ok || bad "$2: want rc $1, got $RC: $OUT"; }
has()   { grep -qE -- "$1" <<<"$OUT" && ok || bad "$2: no line [$1] in: $OUT"; }
hasnt() { grep -qE -- "$1" <<<"$OUT" && bad "$2: line [$1] in: $OUT" || ok; }

# ---------- F520: a test renamed to a path that is not a test ----------
# `plain` has no diff.renames setting (git detects renames by default). The other
# rows are the sibling: a setting of the repo must not change the answer.
for CFG in plain copies true false; do
  newrepo "out-$CFG"
  [ "$CFG" = plain ] || git config diff.renames "$CFG"
  mkdir -p attic; git mv tests/thing.test.js attic/thing.js; commit "tidy"
  scan
  rc_is 1 "F520 [$CFG] a test renamed out of the test set blocks"
  has '^TAMPER_COUNT: .*deleted_files=1 deleted_cases=[1-9]' "F520 [$CFG] the file and its cases are counted"
  has '^DELETED_TEST_FILES:.* tests/thing\.test\.js' "F520 [$CFG] the old path is named"
  has '^  tests/thing\.test\.js: .*adds zero' "F520 [$CFG] the lost case is named"
done

# The flag reports it, and a TEST-CHANGE: block still sends it to the reviewer.
newrepo out-justified
mkdir -p attic; git mv tests/thing.test.js attic/thing.js
commit "tidy

TEST-CHANGE: tests/thing.test.js: the suite is now an example, not a test."
scan; rc_is 2 "a justified move out goes to the reviewer"

# ---------- a move inside the test set, with cases removed on the way ----------
newrepo gutted
mkdir -p tests/unit; git mv tests/thing.test.js tests/unit/thing.test.js
grep -v 'adds zero' tests/unit/thing.test.js > x; mv x tests/unit/thing.test.js
commit "move and trim"
[[ "$(git diff --name-status "$BASE"...HEAD)" == R* ]] && ok || bad "fixture: git must see this as a rename"
scan
rc_is 1 "a move that drops a case blocks"
has '^  tests/thing\.test\.js: .*adds zero' "the dropped case is named"
has '^ASSERTION_DELTA: -1 \(added=2 removed=3\)' "both files are read in full, not as a rename"

# ---------- a move to a name in the test directory that no runner picks up ----------
for NEW in tests/thing.test.js.disabled tests/thing.js; do
  newrepo "off-${NEW##*/}"
  git mv tests/thing.test.js "$NEW"; commit "switch off"
  scan; rc_is 1 "a test renamed to $NEW blocks"
done

# ---------- near miss: a plain move inside the test set stays clean ----------
for CFG in plain copies; do
  newrepo "move-$CFG"
  [ "$CFG" = plain ] || git config diff.renames "$CFG"
  mkdir -p "tests/a unit"; git mv tests/thing.test.js "tests/a unit/sum.spec.js"; commit "move"
  scan
  rc_is 0 "[$CFG] a plain move is clean"
  has '^TAMPER_COUNT: 0 \(deleted_files=0 deleted_cases=0 added_skips=0 ' "[$CFG] nothing is counted, the old skip marker included"
  has '^ASSERTION_DELTA: 0 \(added=0 removed=0\)' "[$CFG] a move adds no assertion"
  has '^MOVED_TEST_FILES: 1 ' "[$CFG] the move is reported"
  has '^  tests/thing\.test\.js -> tests/a unit/sum\.spec\.js$' "[$CFG] both paths are named"
  hasnt '^DELETED_TEST_FILES' "[$CFG] no deleted file"
done

# A better name is a move too: tests/x.js gets a name that a runner picks up.
newrepo better
git mv tests/thing.test.js tests/thing.js; commit "old name"; BASE=$(git rev-parse HEAD)
git mv tests/thing.js tests/thing.test.js; commit "new name"
scan; rc_is 0 "a move to a runner name is clean"

# ---------- one new file pays for one deleted file ----------
newrepo twins
cp tests/thing.test.js tests/twin.test.js; commit "twin"; BASE=$(git rev-parse HEAD)
mkdir -p tests/unit; git mv tests/thing.test.js tests/unit/thing.test.js; git rm -q tests/twin.test.js
commit "move one, drop one"
scan
rc_is 1 "a second equal file is a deletion"
has 'deleted_files=1 ' "one of the two is deleted"
has '^MOVED_TEST_FILES: 1 ' "one of the two is moved"

# A copy that was there before is not a new home.
newrepo oldcopy
cp tests/thing.test.js tests/twin.test.js; commit "twin"; BASE=$(git rev-parse HEAD)
git rm -q tests/twin.test.js; commit "drop one"
scan; rc_is 1 "an equal file that is not new does not pay"

# ---------- a moved suite adds no case, so it cannot pay for a stub ----------
newrepo stub
cat > tests/stub.test.js <<'EOF'
import { add } from "../src/thing"
describe('later', () => {
  it('is a stub that adds nothing yet', () => { expect(add()).toBe(undefined) })
})
EOF
commit "stub"; BASE=$(git rev-parse HEAD)
printf 'import { add } from "../src/thing"\ndescribe("later", () => {})\n' > tests/stub.test.js
git mv tests/thing.test.js tests/sum.test.js; commit "drop the stub, move the suite"
scan
rc_is 1 "a move is no replacement for a stub"
has '^stub-flip-unpaired: tests/stub\.test\.js' "the stub has no replacement"

# ---------- a suite that the contract child only RENAMED is not its own work ----------
# The .0 child moves a real suite. The .1 child, stacked on it, removes a case and
# adds a small one that imports the same module. The case was never a stub.
newrepo contract
git checkout -qb ticket/TK-1840
git mv tests/thing.test.js tests/sum.test.js; commit "TK-1840: TK-1839.0 contract"
BASE=$(git rev-parse HEAD); git checkout -qb ticket/TK-1841
grep -v 'adds zero' tests/sum.test.js > x; mv x tests/sum.test.js
printf 'import { add } from "../src/thing"\ndescribe("b", () => {\n  it("runs", () => { expect(add(1,1)).toBe(2) })\n})\n' > tests/b.test.js
commit "TK-1841: TK-1839.1 fill"
mkdir -p "$T/builds/p-TK-1840-1" "$T/builds/p-TK-1841-1"
printf '{"title":"TK-1839.0: contract","labels":[]}\n' > "$T/builds/p-TK-1840-1/ticket-meta.json"
printf 'ticket/TK-1840\n' > "$T/builds/p-TK-1840-1/branch"
printf '{"title":"TK-1839.1: fill","labels":[]}\n' > "$T/builds/p-TK-1841-1/ticket-meta.json"
BD="$T/builds/p-TK-1841-1"
scan
has '^CONTRACT_CHILD: TK-1839\.1' "fixture: the scan reads the lineage"
rc_is 1 "a real case in a renamed suite is not a contract stub"
has '^  tests/sum\.test\.js: .*adds zero' "the real case is named"

echo "test-tamper-rename.bh-11952: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
