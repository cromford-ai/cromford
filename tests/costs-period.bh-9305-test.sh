#!/bin/bash
# tests/costs-period.bh-9305-test.sh — the COSTS period report (BH-9305,
# BH-9120.1): GET /api/costs/period over the hot and archived cost stores, the
# page-size settings row, the console COSTS period section, the costs report
# seam and the printable /reports/period page.
#
# WHY A SHELL SUITE AS WELL. The behaviour is proved by three node suites
# (named below). This file names every new source by path, so the impact lane
# and the orphan ratchet can see them, runs the mined checks over the whole
# route file, and runs the node suites.
# Run from anywhere: tests/costs-period.bh-9305-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

ROUTE="$DIR/worker/jobs/src/routes/costs-period.js"
W_FRAG="$DIR/worker/jobs/test/route-table.d/bh-9305-costs-period.txt"
INV="$DIR/worker/jobs/test/archive-readers.d/bh-9305.json"
W_SUITE="$DIR/worker/jobs/test/costs-period.bh-9305.test.js"
SEED=$(ls "$DIR"/worker/jobs/schema.d/*-bh-9305-costs-period.sql 2>/dev/null | head -1)
UI_LIB="$DIR/console-ui/src/lib/costs-period.js"
UI_SECTION="$DIR/console-ui/src/screens/CostsPeriod.js"
UI_SEAM="$DIR/console-ui/src/screens/period-report.d/costs.js"
UI_REPORT="$DIR/console-ui/src/screens/PeriodReport.js"
UI_CSS="$DIR/console-ui/src/period-report.css"
UI_SUITE1="$DIR/console-ui/tests/costs-period.bh-9305.test.js"
UI_SUITE2="$DIR/console-ui/tests/period-report.bh-9305.test.js"

for f in "$ROUTE" "$W_FRAG" "$INV" "$W_SUITE" "$SEED" "$UI_LIB" "$UI_SECTION" \
  "$UI_SEAM" "$UI_REPORT" "$UI_CSS" "$UI_SUITE1" "$UI_SUITE2"; do
  [ -n "$f" ] && [ -f "$f" ] && ok || bad "missing ${f:-the bh-9305 costs-period seed fragment}"
done

# The route fragment names the route; the seed holds the page-size row.
grep -q '^GET /api/costs/period$' "$W_FRAG" && ok || bad "the route fragment names GET /api/costs/period"
grep -qF "'mc.costs.period_page_rows','100'" "${SEED:-/dev/null}" && ok || bad "seed row mc.costs.period_page_rows=100"
# The console wires the section, the report route and the print stylesheet.
grep -q 'CostsPeriodSection' "$DIR/console-ui/src/screens/Costs.js" && ok || bad "Costs.js renders CostsPeriodSection"
grep -q "'/reports/period'" "$DIR/console-ui/src/app.js" && ok || bad "app.js routes /reports/period"
grep -q "period-report.css" "$DIR/console-ui/src/main.js" && ok || bad "main.js imports period-report.css"
grep -q '@media print' "$UI_CSS" && ok || bad "period-report.css holds @media print"

# The route passes the mined checks as a whole file (every line fed as an
# added line), not only on the lines a diff touches.
DIFF="$T/costs-period-whole.diff"
{ printf -- '--- /dev/null\n+++ b/worker/jobs/src/routes/costs-period.js\n@@ -0,0 +1,%d @@\n' "$(wc -l <"$ROUTE")"
  sed 's/^/+/' "$ROUTE"; } >"$DIFF"
CHK=$("$DIR/bin/checks-run.sh" "$DIFF" 2>&1); CRC=$?
if [ "$CRC" -eq 0 ]; then ok; else bad "checks-run on the whole costs-period.js rc=$CRC"; head -10 <<<"$CHK"; fi

command -v node >/dev/null 2>&1 || { echo "costs-period: SKIPPED the node part: node is not installed on this box"; echo "costs-period.bh-9305: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit; }

# The worker imports three composed catalogs that are never committed.
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
"$DIR/bin/context-budgets-build.sh" --compose --repo "$DIR" >/dev/null || { echo "FAIL: cannot compose catalog/context-budgets.json"; exit 1; }

# The inventory fragment is one JSON object with a readers array.
N=$(node -e "const d = JSON.parse(require('fs').readFileSync(process.argv[1], 'utf8')); console.log(Array.isArray(d.readers) ? d.readers.length : -1)" "$INV" 2>&1)
[ "${N:-0}" -gt 0 ] 2>/dev/null && ok || bad "archive-readers fragment bh-9305.json has no readers array: $N"

# The worker node suite, for real.
LOG="$T/worker-suite.log"
(cd "$DIR/worker/jobs" && node --test test/costs-period.bh-9305.test.js) >"$LOG" 2>&1
RC=$?
if [ "$RC" -eq 0 ]; then ok; else bad "worker node suite rc=$RC"; grep -E '^not ok|error' "$LOG" | head -20; fi

# The console-ui node suites need preact.
if [ -d "$DIR/console-ui/node_modules/preact" ]; then
  LOG="$T/console-suite.log"
  (cd "$DIR/console-ui" && node --test tests/costs-period.bh-9305.test.js tests/period-report.bh-9305.test.js) >"$LOG" 2>&1
  RC=$?
  if [ "$RC" -eq 0 ]; then ok; else bad "console-ui node suites rc=$RC"; grep -E '^not ok|error' "$LOG" | head -20; fi
else
  echo "costs-period: skipped the console-ui node suites: console-ui dependencies are not installed"
fi

echo "costs-period.bh-9305: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
