#!/bin/bash
# tests/dora-period.bh-11340-test.sh — the DORA period report (BH-11340, the
# DORA part of #9306): worker/jobs/src/lib/dora-period.js behind
# GET /api/metrics/dora?from=&to=, and the console screen that reads it.
#
# WHY A SHELL SUITE AS WELL. The behaviour is proved by node --test in
# worker/jobs/test/dora-period.bh-11340.test.js (the real router over node:sqlite)
# and console-ui/tests/dora-period.bh-11340.test.js (the real App). This file is
# the part the impact lane and the orphan ratchet can SEE: it names the new lib
# by path, holds the wiring a reviewer would otherwise check by eye, and runs
# both node suites when their dependencies are present.
#
#   1. routes/dora.js sends a range request to lib/dora-period.js, and the
#      console files exist and read the period helpers.
#   2. lib/dora-period.js reads the cap from mc.period.csv_row_cap (no literal
#      LIMIT on a range read), and api.js is not where the screen reads from.
#   3. the two node suites, run for real when their dependencies are there.
# Run from anywhere: tests/dora-period.bh-11340-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

W_LIB="$DIR/worker/jobs/src/lib/dora-period.js"
W_ROUTE="$DIR/worker/jobs/src/routes/dora.js"
SCREEN="$DIR/console-ui/src/screens/DORA.js"
UI_LIB="$DIR/console-ui/src/lib/dora.js"
SEAM="$DIR/console-ui/src/screens/period-report.d/dora.js"

for f in "$W_LIB" "$W_ROUTE" "$SCREEN" "$UI_LIB" "$SEAM"; do
  [ -f "$f" ] && ok || bad "missing $f"
done

# --- 1: the wiring -----------------------------------------------------------
grep -q 'from "../lib/dora-period.js"' "$W_ROUTE" && ok || bad "routes/dora.js must import lib/dora-period.js"
grep -q 'return doraRange({ env, url, t })' "$W_ROUTE" && ok || bad "routes/dora.js must send a range request to doraRange"
grep -q "api.periodGet(DORA_PATH" "$SCREEN" && ok || bad "DORA.js must read through api.periodGet"
grep -q "from '../lib/log-period.js'" "$SCREEN" && ok || bad "DORA.js must use lib/log-period.js"
grep -q "from '../ui/PeriodPicker.js'" "$SCREEN" && ok || bad "DORA.js must use the shared PeriodPicker"
grep -q "title: 'DORA'" "$SEAM" && ok || bad "period-report.d/dora.js must fill the seam"

# --- 2: the cap is the knob --------------------------------------------------
# Four range reads (merges, outcomes, deploys, launches), each with an exclusive
# upper bound and LIMIT ?3. Three reads run on past `to` with LIMIT ?2: the
# artifacts, and the look-ahead for a restore and for a deploy. The two
# current-state reads keep the route's own statements (and limits) verbatim.
N_UPPER=$(grep -cE '(created_at|updated_at|first_spawn_at)<\?2' "$W_LIB")
N_BOUND=$(grep -cE 'LIMIT \?3`' "$W_LIB")
N_OPEN=$(grep -cE 'LIMIT \?2`' "$W_LIB")
[ "$N_UPPER" = 4 ] && ok || bad "lib/dora-period.js must have 4 range reads with an upper bound (got $N_UPPER)"
[ "$N_BOUND" = 4 ] && ok || bad "each range read must bind its LIMIT as ?3 (got $N_BOUND)"
[ "$N_OPEN" = 3 ] && ok || bad "each read past the range end must bind its LIMIT as ?2 (got $N_OPEN)"
grep -q 'knobs.csv_row_cap' "$W_LIB" && ok || bad "lib/dora-period.js must read mc.period.csv_row_cap"

command -v node >/dev/null 2>&1 || { echo "dora-period: node SKIPPED — node is not installed on this box"; echo "dora-period: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit; }

# --- 3: the node suites ------------------------------------------------------
if [ -f "$DIR/catalog/lanes.json" ] && [ -f "$DIR/catalog/context-budgets.json" ]; then
  if WOUT=$(cd "$DIR/worker/jobs" && node --test test/dora-period.bh-11340.test.js 2>&1); then ok
  else bad "worker/jobs/test/dora-period.bh-11340.test.js failed:"; printf '%s\n' "$WOUT" | grep -E '^not ok|Error' | head -20
  fi
else
  echo "dora-period: worker suite SKIPPED — catalog renders are not composed (worker/jobs npm test composes them)"
fi
if [ -d "$DIR/console-ui/node_modules/preact" ]; then
  if COUT=$(cd "$DIR/console-ui" && node --test tests/dora-period.bh-11340.test.js 2>&1); then ok
  else bad "console-ui/tests/dora-period.bh-11340.test.js failed:"; printf '%s\n' "$COUT" | grep -E '^not ok|Error' | head -20
  fi
else
  echo "dora-period: console suite SKIPPED — console-ui dependencies are not installed (the console-ui CI job runs it)"
fi

echo "dora-period: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
