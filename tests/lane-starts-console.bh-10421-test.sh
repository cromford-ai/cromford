#!/bin/bash
# tests/lane-starts-console.bh-10421-test.sh — the console LANE STARTS TODAY
# section on /p/<project> (BH-10421 T4).
#
# WHY A SHELL SUITE AS WELL. The screen's behaviour is proved by node --test in
# console-ui/tests/lane-starts-panel.bh-10421.test.js (reached through the
# console-ui job). This file names the two new sources by path, so the impact
# lane and the orphan ratchet can see them, and holds the screen to the rules a
# reviewer would otherwise check by eye (the cost-breaker-console.bh-2331 pattern).
#
#   1. the two sources exist; the lib reads the coord GET passthrough.
#   2. LaneStartsPanel.js uses the shared SortableTable in its own wide
#      (overflow-x) wrapper, links every lane cell to /lane-runs/lane/<lane>,
#      is mounted on Project.js right after GateCountsPanel, and never calls a
#      native dialog.
#   3. the node suite, run for real when the console-ui dependencies are installed.
# Run from anywhere: tests/lane-starts-console.bh-10421-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

LIB="$DIR/console-ui/src/lib/lane-starts.js"
SCREEN="$DIR/console-ui/src/screens/LaneStartsPanel.js"
PROJECT="$DIR/console-ui/src/screens/Project.js"
NODE_TEST="$DIR/console-ui/tests/lane-starts-panel.bh-10421.test.js"

# --- 1: the sources ---------------------------------------------------------
for f in "$LIB" "$SCREEN" "$PROJECT" "$NODE_TEST"; do
  [ -f "$f" ] && ok || bad "missing $f"
done
grep -q '/api/coord/lane-starts/report' "$LIB" && ok || bad "lane-starts.js must read /api/coord/lane-starts/report"
grep -q 'AuthError' "$LIB" && ok || bad "lane-starts.js must throw AuthError on a 403"

# --- 2: the screen's shape --------------------------------------------------
grep -q "from '../ui/SortableTable.js'" "$SCREEN" && ok || bad "LaneStartsPanel.js must use the shared SortableTable"
grep -qE '<\$\{SortableTable\}[^>]*' "$SCREEN" && grep -qE '^[[:space:]]+defaultSort=.* wide/>' "$SCREEN" \
  && ok || bad "LaneStartsPanel.js must put the table in its own overflow-x wrapper (the SortableTable wide prop)"
grep -q '/lane-runs/lane/' "$SCREEN" && grep -q '<\${Link} to=\${laneHref(r.lane)}' "$SCREEN" \
  && ok || bad "LaneStartsPanel.js must link every lane cell to /lane-runs/lane/<lane> (no dead rows)"
grep -q "^import LaneStartsPanel from './LaneStartsPanel.js';" "$PROJECT" && ok || bad "Project.js must import LaneStartsPanel"
if grep -qF '<${LaneStartsPanel} project=${project}/>' <<<"$(grep -A1 -F '<${GateCountsPanel} project=${project}/>' "$PROJECT")"; then
  ok
else
  bad "Project.js must mount LaneStartsPanel right after GateCountsPanel"
fi
CODE=$(grep -hvE '^[[:space:]]*//' "$SCREEN" "$LIB")
if [[ "$CODE" =~ (^|[^.A-Za-z_])(window\.)?(confirm|alert|prompt)[[:space:]]*\( ]]; then
  bad "a native dialog in the LANE STARTS screen"
else
  ok
fi

# --- 3: the node suite, driven -----------------------------------------------
if ! command -v node >/dev/null 2>&1; then
  echo "lane-starts-console: node suite SKIPPED — node is not installed on this box"
elif [ ! -d "$DIR/console-ui/node_modules/preact-render-to-string" ]; then
  echo "lane-starts-console: node suite SKIPPED — console-ui dependencies are not installed (the console-ui CI job runs it)"
else
  if NOUT=$(cd "$DIR/console-ui" && node --test tests/lane-starts-panel.bh-10421.test.js 2>&1); then ok
  else bad "console-ui/tests/lane-starts-panel.bh-10421.test.js failed:"; printf '%s\n' "$NOUT" | grep -E '^not ok|Error' | head -20
  fi
fi

echo "lane-starts-console: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
