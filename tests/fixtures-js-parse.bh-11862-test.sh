#!/bin/bash
# tests/fixtures-js-parse.bh-11862-test.sh — every .js file under tests/fixtures
# parses (BH-11862).
#
# The public mirror publishes tests/fixtures/, and bin/publish-share.sh refuses
# to push a published .js file that does not parse (bin/share/js_syntax_check.py).
# PR #11842 added two code fragments saved as .js, and main went red in the
# 187 s public-copy test after merge. This guard fails at PR time in seconds.
# A code fragment that is not valid JS goes in a .js.txt file.
#
# Sources under test: "$DIR/bin/share/js_syntax_check.py" "$DIR/tests/fixtures"
#
# Run from anywhere: tests/fixtures-js-parse.bh-11862-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

if [ ! -f "$DIR/bin/share/js_syntax_check.py" ]; then
  echo "SKIP: bin/share/ is not in this tree (the public mirror)"
  echo "fixtures-js-parse.bh-11862: 0 passed, 0 failed"
  exit 0
fi
if ! command -v node >/dev/null 2>&1; then
  echo "SKIP: node not on PATH"
  echo "fixtures-js-parse.bh-11862: 0 passed, 0 failed"
  exit 0
fi
GATE="$DIR/bin/share/js_syntax_check.py"

# 1. Every .js/.mjs/.cjs fixture parses.
out=$(python3 -I "$GATE" "$DIR/tests/fixtures" 2>&1); rc=$?
if [ "$rc" -eq 0 ]; then ok; else bad "the syntax gate refuses a file under tests/fixtures (rc $rc). Save a code fragment as .js.txt:"; printf '%s\n' "$out"; fi

# 2. The gate still refuses a fragment saved as .js, so case 1 is not vacuous.
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
cp "$DIR/tests/fixtures/bh-11812/log-period.before.js.txt" "$T/x.js" 2>/dev/null \
  || printf 'a: 1,\nb: 2\n}\n' > "$T/x.js"
python3 -I "$GATE" "$T" >/dev/null 2>&1; rc=$?
if [ "$rc" -eq 1 ]; then ok; else bad "the syntax gate accepted a code fragment saved as x.js (rc $rc, want 1)"; fi

echo "fixtures-js-parse.bh-11862: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
