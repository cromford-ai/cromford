#!/bin/bash
# tests/mc-rebase-consume-moved.bh-11462-test.sh — BH-11462 item 3: a FINISHED
# detached rebase job of the row's OLD head is consumed on the next tick even
# when the PR head moved. rebase_consume read only the job file of the head the
# list shows now, so a done rc 3 job of the old head was never read, and the
# row stayed REBASING on a head that was gone.
#
# rebase_consume_moved records `rebasedone <key> <old>` and logs one line. It
# never applies rebase_result to the gone head and never deletes the job file.
# rebase_consume then goes on and reads the new head's job file as before.
#
# The functions are extracted VERBATIM from the shipped bin/lib/mc/rebase.sh,
# the same seam as tests/mc-rebase-consume-test.sh. No gh, no git, no network.
#
#   M1  row REBASING A, job(A) done rc 3, head B, no job(B): one consumed line,
#       the marker, rebase_consume rc 1 (the caller classifies B)
#   M2  job(A) still running: nothing written, no line
#   M3  the marker is already there: no second line
#   M4  row head = B: nothing from the moved arm; the done arm for B applies
#   M5  row head `-`, or no row: nothing
#
# Run from anywhere: tests/mc-rebase-consume-moved.bh-11462-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
# shellcheck source=tests/lib/gh-list-bridge.sh
. "$(dirname "$0")/lib/gh-list-bridge.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v jq    >/dev/null || { echo "SKIP: jq missing"; exit 0; }
command -v flock >/dev/null || { echo "SKIP: flock missing"; exit 0; }

NOW=$(date +%s)
A=1111111111111111111111111111111111111111
B=2222222222222222222222222222222222222222
SLUG=example-org/demo-os; NUM=23; KEY="$SLUG#$NUM"; URL="https://github.com/$SLUG/pull/$NUM"

# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
export HARNESS="$T/h"
fx_mc_harness "$DIR" "$T" || exit 1
[ -f "$DIR/bin/lib/mc/rebase.sh" ] || exit 1   # impact: the functions under test
[ -f "$DIR/bin/lib/merge-conductor-lib.sh" ] || exit 1   # impact: the shim fx_mc_harness copies and this suite sources
# shellcheck source=/dev/null
. "$T/h/bin/lib/merge-conductor-lib.sh" || exit 1
mc_init
ACTIONS=0; MERGES=0

# THE CODE UNDER TEST IS THE SHIPPED CODE.
eval "$(sed -n '/^rebase_result() {/,/^}/p; /^rebase_consume() {/,/^}/p; /^rebase_consume_moved() {/,/^}/p' "$T/h/bin/lib/mc/rebase.sh")"
type rebase_consume_moved >/dev/null 2>&1 && ok "rebase_consume_moved extracts from bin/lib/mc/rebase.sh" \
  || bad "rebase_consume_moved is not in bin/lib/mc/rebase.sh"

row() { mc_row_put "$KEY" "$1" "$((NOW-600))" "$2" "$2" - "fixture" "$URL"; }
job_done() {
  local jf of; jf=$(mc_rb_file "$SLUG" "$NUM" "$1"); of="${jf%.json}.out"
  : > "$of"; mc_rb_write "$jf" done 0 "$((NOW-600))" "$((NOW-300))" "$2" "$1" - "$of"
}
job_running() {
  local jf of; jf=$(mc_rb_file "$SLUG" "$NUM" "$1"); of="${jf%.json}.out"
  : > "$of"; mc_rb_write "$jf" running "$$" "$((NOW-60))" 0 - "$1" - "$of"
}
reset() { : > "$MC_ROWS"; : > "$MC_ATTEMPTS"; : > "$MC_LOG"; rm -f "$MC_RB_DIR"/*.json "$MC_RB_DIR"/*.out; return 0; }
LINE="finished rebase of ${A:0:8} (rc 3, new head -) is for a head that is no longer the PR head (now ${B:0:8}) — consumed; the classifier reads ${B:0:8} this tick"
nl()  { local n; n=$(grep -cF -- "$1" "$MC_LOG" 2>/dev/null) || n=0; printf '%s' "$n"; }
nat() { local n; n=$(grep -cxF -- "$1" "$MC_ATTEMPTS" 2>/dev/null) || n=0; printf '%s' "$n"; }
consume() { rebase_consume "$KEY" "$SLUG" "$NUM" "$URL" "" "$1" "$1" APPROVE CLEAN; }

echo "M1: a done rc 3 job of the old head, head moved"
reset; row REBASING "$A"; job_done "$A" 3
consume "$B"; rc=$?
[ "$rc" = 1 ] && ok "M1 rebase_consume rc 1: nothing for B, the caller classifies B" || bad "M1 rc $rc"
[ "$(nl "$KEY $LINE")" = 1 ] && ok "M1 one consumed line" || bad "M1 log: $(cat "$MC_LOG")"
[ "$(nat "rebasedone $KEY $A")" = 1 ] && ok "M1 the marker for A" || bad "M1 attempts: $(cat "$MC_ATTEMPTS")"
[ -f "$(mc_rb_file "$SLUG" "$NUM" "$A")" ] && ok "M1 the job file stays" || bad "M1 the job file was deleted"
[ "$(mc_row_field "$KEY" 2)" = REBASING ] && [ "$(mc_row_field "$KEY" 4)" = "$A" ] && ok "M1 no rebase_result for the gone head" \
  || bad "M1 the row moved: $(mc_row_get "$KEY")"

echo "M3: the second tick says nothing"
consume "$B"
[ "$(nl "$KEY $LINE")" = 1 ] && ok "M3 still one line" || bad "M3 lines: $(nl "$KEY $LINE")"
[ "$(nat "rebasedone $KEY $A")" = 1 ] && ok "M3 still one marker" || bad "M3 markers $(nat "rebasedone $KEY $A")"

echo "M2: a running job of the old head"
reset; row REBASING "$A"; job_running "$A"
consume "$B"
[ "$(nl "is for a head that is no longer the PR head")" = 0 ] && ok "M2 no line" || bad "M2 log: $(cat "$MC_LOG")"
[ "$(nat "rebasedone $KEY $A")" = 0 ] && ok "M2 no marker" || bad "M2 marker written"

echo "M4: row head = list head"
reset; row REBASING "$B"; job_done "$B" 1
consume "$B"; rc=$?
[ "$(nl "is for a head that is no longer the PR head")" = 0 ] && ok "M4 no moved line" || bad "M4 log: $(cat "$MC_LOG")"
[ "$rc" = 0 ] && ok "M4 the done arm for B applies (rc 0)" || bad "M4 rc $rc"
[ "$(nat "rebasedone $KEY $B")" = 1 ] && ok "M4 the existing marker for B" || bad "M4 attempts: $(cat "$MC_ATTEMPTS")"

echo "M5: row head - or no row"
reset; row WAIT_CI -; job_done "$A" 3
consume "$B"
[ "$(nl "is for a head that is no longer the PR head")" = 0 ] && [ ! -s "$MC_ATTEMPTS" ] && ok "M5 row head - -> nothing" || bad "M5 -: $(cat "$MC_LOG")"
reset; job_done "$A" 3
consume "$B"
[ "$(nl "is for a head that is no longer the PR head")" = 0 ] && [ ! -s "$MC_ATTEMPTS" ] && ok "M5 no row -> nothing" || bad "M5 none: $(cat "$MC_LOG")"

echo "mc-rebase-consume-moved: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
