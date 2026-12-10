#!/bin/bash
# tests/suite-loads-worker.bh-11459-test.sh — BH-11459 (C0): the worker half of
# the recorded load map. It names the new worker sources by path (so
# bin/test-impact.sh selects this suite when one changes) and runs the node
# suite that pins them, through worker.fetch on node:sqlite.
#   E1  the route, the core.d fragment, the knob seed and the node suite exist
#   N1  worker/jobs/test/suite-loads.bh-11459.test.js passes
#   N2  the routes stay in the open suite-results family: route-table.test.js passes
# No network. Run: HARNESS_TEST_SANDBOX=1 bash tests/suite-loads-worker.bh-11459-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v node >/dev/null 2>&1 || { echo "FAIL: node is not on PATH"; exit 1; }

FILES=(
  "$DIR/worker/jobs/src/routes/suite-loads.js"
  "$DIR/worker/jobs/src/routes/suite-results.js"
  "$DIR/worker/jobs/src/lib/core.d/bh-11459-suite-loads.js"
  "$DIR/worker/jobs/schema.d/202612101425-bh-11459-suite-loads.sql"
  "$DIR/worker/jobs/test/route-table.d/005-suite-results.txt"
  "$DIR/worker/jobs/test/suite-loads.bh-11459.test.js"
)
for f in "${FILES[@]}"; do
  if [ -f "$f" ]; then ok; else bad "E1 missing: ${f#"$DIR"/}"; fi
done

# The worker imports git-ignored renders; compose them when absent.
[ -f "$DIR/catalog/lanes.json" ] || "$DIR/bin/lanes-build.sh" --write >/dev/null 2>&1
[ -f "$DIR/catalog/llm-sites.json" ] || "$DIR/bin/llm-sites-build.sh" --compose >/dev/null 2>&1
[ -f "$DIR/catalog/context-budgets.json" ] || "$DIR/bin/context-budgets-build.sh" --compose >/dev/null 2>&1

for n in N1:suite-loads.bh-11459 N2:route-table; do
  id=${n%%:*}; t=${n#*:}
  out=$(cd "$DIR/worker/jobs" && node --test "test/$t.test.js" 2>&1); rc=$?
  if [ "$rc" -eq 0 ]; then ok; else bad "$id test/$t.test.js rc=$rc"; printf '%s\n' "$out" | grep -E '^not ok|^# (pass|fail)|Error|expected|actual' | head -30; fi
done

echo "suite-loads-worker: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
