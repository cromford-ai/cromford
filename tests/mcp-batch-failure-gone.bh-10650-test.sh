#!/bin/bash
# tests/mcp-batch-failure-gone.bh-10650-test.sh — BH-10650: batch_failure
# answers {gone:true} for a closed Mergify draft GitHub no longer serves, only
# when the token can still read the repo. Every other 404 stays an error.
# Thin wrapper over mcp/test/batch-failure-gone.bh-10650.test.mjs (rows D1-D9),
# which loads the REAL registry and calls the tool through the real GitHub
# seam against a loopback stub; a fetch recorder blocks every off-stub call.
# It fails when node reports 0 passing tests or any skipped one.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mcp-batch-failure-gone.bh-10650-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v node >/dev/null 2>&1 || { echo "mcp-batch-failure-gone.bh-10650-test: SKIPPED — node is not installed on this box"; exit 0; }

# The sources this suite exercises, named by path so bin/test-impact.sh maps a
# change to any of them onto this suite.
for SRC in "$DIR/mcp/tools/batch-failure.mjs" \
           "$DIR/mcp/lib/github.mjs" \
           "$DIR/mcp/test/batch-failure-gone.bh-10650.test.mjs" \
           "$DIR/mcp/test/fixtures/batch-failure.bh-7714.json"; do
  [ -r "$SRC" ] || { echo "FAIL: mcp-batch-failure-gone.bh-10650-test: missing $SRC"; exit 1; }
done

LOG="$T/node.log"
cd "$DIR" || exit 1
# Run the file directly, not under --test: --test reports the file itself as a
# passing test, so an emptied file would read "1 passed".
node --test-reporter=spec mcp/test/batch-failure-gone.bh-10650.test.mjs >"$LOG" 2>&1
RC=$?
PASSED=$(sed -n 's/^[^ ]* pass \([0-9][0-9]*\)$/\1/p' "$LOG" | tail -1)
SKIPPED=$(sed -n 's/^[^ ]* skipped \([0-9][0-9]*\)$/\1/p' "$LOG" | tail -1)
if [ "$RC" -ne 0 ]; then cat "$LOG"; echo "FAIL: mcp-batch-failure-gone.bh-10650-test: node rc=$RC"; exit 1; fi
if [ -z "$PASSED" ] || [ -z "$SKIPPED" ]; then cat "$LOG"; echo "FAIL: mcp-batch-failure-gone.bh-10650-test: no test summary"; exit 1; fi
[ "$PASSED" -gt 0 ] || { cat "$LOG"; echo "FAIL: mcp-batch-failure-gone.bh-10650-test: 0 tests passed — the suite did not run"; exit 1; }
[ "$SKIPPED" = 0 ] || { cat "$LOG"; echo "FAIL: mcp-batch-failure-gone.bh-10650-test: $SKIPPED test(s) SKIPPED"; exit 1; }
echo "mcp-batch-failure-gone.bh-10650-test: $PASSED passed, 0 skipped"
