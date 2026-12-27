#!/bin/bash
# tests/public-ci-green-names.bh-11904-test.sh — a red node step in the public
# CI names its failing test, and the BH-8920 invite test passes in the public
# tree (BH-11904).
#
# tests/public-ci-green.bh-4083-test.sh printed only the last 25 lines of a red
# step. In a 6,009-test run those lines are the summary, so the nightly said
# `# fail 1` and no test name. The failing test was I1 in
# worker/jobs/test/hosted-board-members.bh-8920.test.js.
#
#   N1  a top-level and an indented `not ok` far above the tail are both
#       printed with their error text; the caps say what they left out
#   N2  near misses print nothing
#   N3  real `node --test` output: the failing test's name is printed
#   N4  the real suite, on a fake publisher whose node step is red: the name is
#       in its output and the suite is red by exactly one more failure than
#       the same tree with a green step
#   R1  I1 passes on the rewritten files with the PATCHES rows
#   R2  red proof: without this file's rows I1 fails on the link assertion
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 tests/public-ci-green-names.bh-11904-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
NAME=public-ci-green-names.bh-11904-test
PASS=0; FAIL=0; SKIP=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v node >/dev/null || { echo "FAIL: node is not on PATH"; exit 1; }

LIB="$DIR/tests/lib/node-tap-failures.sh"
if [ -f "$LIB" ]; then . "$LIB" || exit 1
else bad "0 tests/lib/node-tap-failures.sh does not exist"; node_tap_failures() { return 127; }; fi

# passing <first> <last>: passing tests in the shape node 22 writes them
passing() {
  local i
  for ((i = $1; i <= $2; i++)); do
    printf '# Subtest: pass %d\nok %d - pass %d\n  ---\n  duration_ms: 1.5\n  type: %s\n  ...\n' "$i" "$i" "$i" "'test'"
  done
}
has()  { grep -qF -- "$2" <<<"$1"; }

# ── N1 ──────────────────────────────────────────────────────────────────────
{ echo 'TAP version 13'
  printf 'not ok 1 - top red\n  ---\n  duration_ms: 2\n  error: |-\n    top error text\n  code: %s\n  ...\n' "'ERR_ASSERTION'"
  printf '# Subtest: parent\n    # Subtest: child red\n    not ok 1 - child red\n      ---\n      error: %s\n      ...\n    1..1\n' "'child error text'"
  passing 3 60
} > "$T/n1.tap"
out=$(node_tap_failures "$T/n1.tap"); rc=$?
if [ "$rc" = 0 ] && has "$out" 'not ok 1 - top red' && has "$out" 'top error text' \
   && has "$out" 'not ok 1 - child red' && has "$out" 'child error text' \
   && ! has "$out" 'pass 3' && ! has "$out" 'left out'; then ok
else bad "N1 both failures with their detail, and nothing else (rc=$rc): $out"; fi
if grep -q 'not ok' <<<"$(tail -25 "$T/n1.tap")"; then bad "N1 the fixture's failures must be above the tail"; else ok; fi

# the caps: 23 failures -> 20 printed, 3 left out; a 60-line block -> 40 lines
for i in $(seq 1 23); do printf 'not ok %d - many %d\n  ---\n  error: x\n  ...\n' "$i" "$i"; done > "$T/n1b.tap"
out=$(node_tap_failures "$T/n1b.tap")
if [ "$(grep -c '^not ok' <<<"$out")" = 20 ] && has "$out" '3 more failing test(s) left out'; then ok
else bad "N1 23 failures: 20 printed and 3 named as left out: $out"; fi
{ printf 'not ok 1 - long\n  ---\n'; for i in $(seq 1 60); do echo "  line $i"; done; echo '  ...'; } > "$T/n1c.tap"
out=$(node_tap_failures "$T/n1c.tap")
if has "$out" '  line 39' && ! has "$out" '  line 40' && has "$out" '22 more line(s) left out'; then ok
else bad "N1 a 62-line block: 40 lines printed and 22 named as left out: $out"; fi

# ── N2 ──────────────────────────────────────────────────────────────────────
cat > "$T/n2.tap" <<'TAP'
TAP version 13
# Subtest: not ok text
ok 7 - x
  ---
  duration_ms: 1
  note: |-
    not ok 3 - quoted in a passing test's YAML
  ...
ok 8 - says not ok 4 - inside its name
# not ok 5 - a comment
not ok 9 - a todo test does not fail the run # TODO later
  ---
  error: 'todo detail'
  ...
not okay 6 - not a result line
# fail 0
TAP
out=$(node_tap_failures "$T/n2.tap"); rc=$?
if [ "$rc" = 0 ] && [ -z "$out" ]; then ok; else bad "N2 the near misses must print nothing (rc=$rc): $out"; fi
out=$(node_tap_failures "$T/absent.tap" 2>&1); rc=$?
if [ "$rc" = 0 ] && [ -z "$out" ]; then ok; else bad "N2 an absent file prints nothing and returns 0 (rc=$rc): $out"; fi

# ── N3 ──────────────────────────────────────────────────────────────────────
mkdir -p "$T/n3"
cat > "$T/n3/a.test.js" <<'JS'
const test = require('node:test'); const assert = require('node:assert');
test('the one that breaks', () => assert.equal('got-public', 'want-private'));
for (let i = 0; i < 40; i++) test(`fine ${i}`, () => {});
JS
(cd "$T/n3" && env -u NODE_TEST_CONTEXT node --test a.test.js) > "$T/n3.tap" 2>&1; rc=$?
out=$(node_tap_failures "$T/n3.tap")
if [ "$rc" = 1 ] && has "$out" ' - the one that breaks' && has "$out" 'want-private' && ! has "$out" 'fine 3'; then ok
else bad "N3 real node output (node rc=$rc) must name the failing test: $out"; fi

# ── N4 the real suite, with a fake publisher ────────────────────────────────
if [ ! -f "$DIR/bin/share/sanitize.py" ]; then
  SKIP=$((SKIP+1)); echo "SKIP N4 R1 R2: bin/share/ is not in this tree (the public mirror)"
  echo "$NAME: $PASS pass, $FAIL fail, $SKIP skip"; [ "$FAIL" = 0 ]; exit
fi
W="$T/n4"; mkdir -p "$W/bin" "$W/tests/lib" "$W/stub"
cp "$DIR/tests/public-ci-green.bh-4083-test.sh" "$W/tests/"
cp "$DIR/tests/lib/scratch.sh" "$W/tests/lib/"
[ -f "$LIB" ] && cp "$LIB" "$W/tests/lib/"
printf '#!/bin/bash\nexit 0\n' > "$W/stub/gitleaks"; chmod +x "$W/stub/gitleaks"
cat > "$W/bin/publish-share.sh" <<'SH'
#!/bin/bash
while [ $# -gt 0 ]; do [ "$1" = --out ] && out=$2; shift; done
mkdir -p "$out/.github/workflows"
cp "$FAKE_TAP" "$out/step.tap"
cat > "$out/.github/workflows/ci.yml" <<YML
on: {push: {}, pull_request: {}}
jobs:
  ci:
    runs-on: ubuntu-latest
    steps:
      - {name: one, run: "true"}
      - {name: two, run: "true"}
      - {name: three, run: "true"}
      - {name: Node suites, run: "cat step.tap; exit $FAKE_RC"}
YML
echo 'guard clean'; echo 'would push x to cromford-ai/cromford main'
SH
n4() { # n4 <step rc> <out>
  env HARNESS_TEST_SANDBOX=1 PATH="$W/stub:$PATH" FAKE_TAP="$T/n3.tap" FAKE_RC="$1" \
    bash "$W/tests/public-ci-green.bh-4083-test.sh" > "$2" 2>&1
}
fails() { sed -n 's/^public-ci-green\.bh-4083-test: [0-9]* pass, \([0-9]*\) fail.*/\1/p' "$1"; }
n4 0 "$T/n4.green"; n4 1 "$T/n4.red"; rc=$?
g=$(fails "$T/n4.green"); r=$(fails "$T/n4.red")
if [ "$rc" = 1 ] && [ -n "$g" ] && [ "${r:-0}" = "$((g + 1))" ]; then ok
else bad "N4 a red step must add one failure and exit 1 (rc=$rc green=$g red=$r): $(tail -30 "$T/n4.red")"; fi
if grep -q "FAIL: 4 ci.yml step 'Node suites' exited 1" "$T/n4.red" \
   && grep -q '^not ok [0-9]* - the one that breaks' "$T/n4.red" && grep -q '^# fail 1$' "$T/n4.red"; then ok
else bad "N4 the red step must print the failing test's name and keep the tail: $(cat "$T/n4.red")"; fi

# ── R1 + R2 the invite test on the public files ─────────────────────────────
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
REL=worker/jobs/test/hosted-board-members.bh-8920.test.js
TREE="$T/tree"; mkdir -p "$TREE"
(cd "$DIR" && tar --exclude=node_modules -cf - worker/jobs catalog bin config agent-core) | tar -xf - -C "$TREE"
for nm in "$DIR/worker/jobs/node_modules" "${CI_NODE_BAKED_ROOT:-/opt/ci/node}/worker-jobs/node_modules"; do
  [ -d "$nm" ] && { ln -s "$nm" "$TREE/worker/jobs/node_modules"; break; }
done
# Rewrite every worker/jobs file that names the console host, the
# sanitize.main() way. $1 = all | no-rows (leave out the rows of REL).
publicize() {
  python3 -I - "$DIR" "$TREE" "$REL" "$1" <<'PY'
import os, sys
root, tree, rel, mode = sys.argv[1:5]
sys.path.insert(0, root + "/bin/share")
import sanitize
seen = 0
for d, _, names in os.walk(root + "/worker/jobs"):
    if "node_modules" in d:
        continue
    for name in names:
        if not name.endswith((".js", ".sql")):
            continue
        p = os.path.relpath(os.path.join(d, name), root)
        text = open(os.path.join(root, p), encoding="utf-8").read()
        if "mission-control-9bu" not in text:
            continue
        seen += 1
        text = sanitize.rewrite_js(text, sanitize.rewrite, p) if p.endswith(".js") else sanitize.rewrite(text)
        for path, old, new in sanitize.PATCHES:
            if path != p or (mode == "no-rows" and p == rel):
                continue
            if old not in text:
                sys.exit("patch anchor not found in %s: %r" % (p, old))
            text = text.replace(old, new, 1)
        open(os.path.join(tree, p), "w", encoding="utf-8").write(text)
        if mode == "all" and p == rel and "mission-control-9bu" in text:
            sys.exit("%s still names the private console host" % p)
if not seen:
    sys.exit("no worker/jobs file names the console host: this case checks nothing")
PY
}
run_i1() { (cd "$TREE/worker/jobs" && env -u NODE_TEST_CONTEXT node --test --test-name-pattern='^I1 ' "${REL#worker/jobs/}") > "$1" 2>&1; }

if ! publicize all > "$T/r1.py" 2>&1; then bad "R1 rewrite + PATCHES: $(cat "$T/r1.py")"
else
  run_i1 "$T/r1.tap"; rc=$?
  if [ "$rc" = 0 ] && grep -q '^ok [0-9]* - I1 ' "$T/r1.tap"; then ok
  else bad "R1 I1 must pass on the public files (rc=$rc): $(node_tap_failures "$T/r1.tap")
$(tail -12 "$T/r1.tap")"; fi
fi
if ! publicize no-rows > "$T/r2.py" 2>&1; then bad "R2 rewrite without the rows: $(cat "$T/r2.py")"
else
  run_i1 "$T/r2.tap"
  if grep -q '^not ok [0-9]* - I1 ' "$T/r2.tap" && grep -q 'did not match the regular expression' "$T/r2.tap"; then ok
  else bad "R2 without the rows I1 must fail on the link: $(tail -30 "$T/r2.tap")"; fi
fi

echo "$NAME: $PASS pass, $FAIL fail, $SKIP skip"
[ "$FAIL" = 0 ]
