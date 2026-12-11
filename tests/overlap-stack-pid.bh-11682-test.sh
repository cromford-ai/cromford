#!/usr/bin/env bash
# BH-11682 — the BH-9723 suite builds PR numbers from its id seed N
# (8${N}<digits>). The stack wake class drops a PR key over 9 digits
# (bin/lib/wake-class-stack.sh, wc_stack_row). On a GitHub runner a PID has
# up to 7 digits, so N=$$ gave 10-digit keys, the class made 0 GitHub calls,
# and C11, C15, C16 and mutant M8 went red on the nightly.
#
# This guard reads the REAL N= line of the BH-9723 suite, evaluates it at the
# largest Linux PID, and feeds the longest key shape of that suite to the
# REAL wc_stack_row. It writes nothing and makes 0 network calls.
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
SUITE="$DIR/tests/overlap-stack.bh-9723-test.sh"
CLASS="$DIR/bin/lib/wake-class-stack.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
summary() { echo "overlap-stack-pid (BH-11682): $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit $?; }

[ -r "$SUITE" ] || { bad "missing $SUITE"; summary; }
[ -r "$CLASS" ] || { bad "missing $CLASS"; summary; }
# shellcheck source=bin/lib/wake-class-stack.sh
. "$CLASS" || { bad "cannot source $CLASS"; summary; }
declare -F wc_stack_row >/dev/null || { bad "wc_stack_row not defined by $CLASS"; summary; }

# The one N= line of the suite, with its right-hand side.
nlines=$(grep -c '^N=' "$SUITE")
[ "$nlines" = 1 ] || { bad "suite must have exactly 1 N= line, has $nlines"; summary; }
NEXPR=$(sed -n 's/^N=//p' "$SUITE")

# seed_at <expr> <pid> — the value of the N= expression with $$ = <pid>.
# Only $$, digits, spaces and arithmetic go to eval.
seed_at() {
  local e="${1//\$\$/$2}"
  [[ $e =~ ^[0-9\$\(\)\ %+*/-]*$ ]] || { echo "BADEXPR"; return 1; }
  eval "printf '%s' $e"
}

# accepts <key> — rc 0 when wc_stack_row stores o/r#<key>.
accepts() {
  WC_STACK_PRS=""; WC_STACK_SWEEP=0
  IS_HUB=1 wc_stack_row p pr "$1" pull_request.closed o/r 1
  [ "$WC_STACK_PRS" = "o/r#$1" ]
}

# (a) the suite's seed fits the cap at the largest PIDs, longest key shape.
for pid in 4194303 1000000 32768 1; do
  n=$(seed_at "$NEXPR" "$pid")
  key="8${n}161"
  if accepts "$key"; then ok; else bad "seed at PID $pid gives key $key (${#key} digits) that wc_stack_row drops; N= line is '$NEXPR'"; fi
  key="9${n}202"
  if accepts "$key"; then ok; else bad "seed at PID $pid gives key $key that wc_stack_row drops"; fi
done

# (b) near miss: the old seed N=$$ at the largest PID is dropped. This proves
# the guard can see the defect it pins.
old=$(seed_at '$$' 4194303)
if accepts "8${old}161"; then bad "old seed N=\$\$ at PID 4194303 (key 8${old}161) was accepted; the guard cannot see the defect"; else ok; fi
[ -z "$WC_STACK_PRS" ] && ok || bad "old-seed key left WC_STACK_PRS='$WC_STACK_PRS'"

# (c) the cap edges, read from the real class.
accepts 123456789 && ok || bad "9-digit key 123456789 dropped"
accepts 1234567890 && bad "10-digit key 1234567890 accepted" || ok
accepts 0123 && bad "leading-0 key 0123 accepted" || ok

summary
