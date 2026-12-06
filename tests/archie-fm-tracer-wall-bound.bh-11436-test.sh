#!/bin/bash
# tests/archie-fm-tracer-wall-bound.bh-11436-test.sh — BH-11436: the archie-fm
# tracer suite carries no elapsed wall-clock bound.
#
#   THE PROPERTY UNDER TEST: tests/archie-fm-tracer.bh-4583-test.sh AT5 and AT9
#   asserted that a whole lane tick ends in under 20 s. A loaded gate runner
#   stretched a no-op tick past that bound, and the pre-queue gate quarantined
#   the suite on main 84d3b13d. The suite now asserts the order of events (the
#   lock is still held; the hung suite has not woken). This guard keeps the
#   elapsed-time form out of the suite.
#
# determinism: ok-file race-wall-bound the W3 fixture is lint input as data; this suite reads no clock
# Run from anywhere: tests/archie-fm-tracer-wall-bound.bh-11436-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LINT="$DIR/bin/test-determinism-lint.sh"
SUITE="$DIR/tests/archie-fm-tracer.bh-4583-test.sh"
mkdir -p "$T/h/flags"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# W1: the shipped lint reports no race-wall-bound on the suite.
out=$(HARNESS="$T/h" bash "$LINT" "$SUITE" 2>&1)
if grep -q race-wall-bound <<<"$out"; then bad "W1 the lint reports race-wall-bound on the tracer suite: $out"; else ok; fi

# W2: no SECONDS elapsed form and no `date +%s` elapsed subtraction (the lint
# does not see the date form, so this case pins it).
src=$(cat "$SUITE")
if grep -qE 'SECONDS[[:space:]]*-' <<<"$src"; then bad "W2 the tracer suite subtracts from SECONDS"; else ok; fi
if grep -qE 'date \+%s\)[[:space:]]*-' <<<"$src"; then bad "W2 the tracer suite subtracts from a date +%s capture"; else ok; fi

# W3: the guard can fail. The lint does report a copy of the suite with one
# elapsed capture appended.
cp "$SUITE" "$T/archie-fm-tracer-copy-test.sh"
printf 'TOOK=$((SECONDS - T0))\n' >> "$T/archie-fm-tracer-copy-test.sh"
out=$(HARNESS="$T/h" bash "$LINT" "$T/archie-fm-tracer-copy-test.sh" 2>&1)
if grep -q race-wall-bound <<<"$out"; then ok; else bad "W3 the lint missed an appended elapsed capture: $out"; fi

echo "archie-fm-tracer-wall-bound: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
