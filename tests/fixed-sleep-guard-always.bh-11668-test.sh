#!/bin/bash
# tests/fixed-sleep-guard-always.bh-11668-test.sh — BH-11668: THE FIXED-SLEEP
# GUARD RUNS ON EVERY DIFF.
#
# tests/fixed-sleep-guard.bh-10689-test.sh C1 scans every tests/*.sh through
# `cd "$REPO" && scan tests/*.sh`. The always-run detector in bin/test-impact.sh
# does not see that form as a whole-tree read, so #11609 added `sleep 5` to one
# suite, the guard was not selected, and main went red on C1. The fix is a row
# in catalog/test-impact-always.txt. Every case drives the real CLI on a scratch
# root that holds the REAL guard and the REAL catalog (a real-tree select takes
# minutes):
#
#   S1  the real catalog has a non-comment row for the guard, and a reason
#   S2  always-why lists the guard and cites the catalog
#   S3  select --changed with one tests/*.sh path holds the guard as `always`
#   S3b control: with an empty catalog the same select does not hold the
#       guard, and `always` does not list it (the detector alone misses it)
#   S4  select --changed with one docs/ path holds the guard as `always`
#       (not as the `full` answer to an empty selection)
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1

TI="$DIR/bin/test-impact.sh"
CAT="$DIR/catalog/test-impact-always.txt"
G=tests/fixed-sleep-guard.bh-10689-test.sh
PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }

# newroot <name> <catalog file>: the real guard, a fixture suite, a catalog.
newroot() {
  R="$T/$1"
  mkdir -p "$R/tests" "$R/catalog" "$R/docs/notes"
  cp "$DIR/$G" "$R/$G"
  printf '#!/bin/bash\necho x\n' > "$R/tests/x-test.sh"
  cp "$2" "$R/catalog/test-impact-always.txt"
  printf 'tests/x-test.sh\n' > "$R/changed-tests"
  printf 'docs/notes/x.md\n' > "$R/changed-docs"
}
holds_guard() { grep -qxF "$G" "$1"; }
# guard_always <select --why output>: the guard is there BECAUSE it is always.
# A path no map row covers makes an empty selection the corpus (`full`), which
# also lists the guard, so the reason column is the proof.
guard_always() { grep -qxF "$(printf '%s\talways\t*' "$G")" "$1"; }

echo "S1: the real catalog row and its reason"
if grep -Ev '^[[:space:]]*(#|$)' "$CAT" | awk -v g="$G" '$1 == g { f = 1 } END { exit !f }'; then
  ok "S1 catalog has a non-comment row for $G"
else
  bad "S1 catalog has no non-comment row for $G"
fi
if grep -qE '^[[:space:]]*#.*fixed-sleep-guard' "$CAT"; then
  ok "S1 catalog has a reason comment that names fixed-sleep-guard"
else
  bad "S1 catalog has no reason comment that names fixed-sleep-guard"
fi

echo "S2: always-why cites the catalog"
newroot real "$CAT"
"$TI" --root "$R" always-why > "$R.why" 2> "$R.err"; rc=$?
if [ "$rc" = 0 ] && grep -qxF "$(printf '%s\tcatalog/test-impact-always.txt' "$G")" "$R.why"; then
  ok "S2 always-why lists $G from catalog/test-impact-always.txt"
else
  bad "S2 always-why rc=$rc: $(tr '\n' ' ' < "$R.why") err=$(cat "$R.err")"
fi

echo "S3: a diff of one tests/*.sh file selects the guard"
"$TI" --root "$R" select --changed "$R/changed-tests" --map-only --why > "$R.s3" 2> "$R.err"; rc=$?
if [ "$rc" = 0 ] && guard_always "$R.s3"; then
  ok "S3 select of tests/x-test.sh holds $G as always"
else
  bad "S3 select rc=$rc: $(tr '\n' ' ' < "$R.s3") err=$(cat "$R.err")"
fi

echo "S4: a docs-only diff selects the guard too"
"$TI" --root "$R" select --changed "$R/changed-docs" --map-only --why > "$R.s4" 2> "$R.err"; rc=$?
if [ "$rc" = 0 ] && guard_always "$R.s4"; then
  ok "S4 select of docs/notes/x.md holds $G as always, not as the full fallback"
else
  bad "S4 select rc=$rc: $(tr '\n' ' ' < "$R.s4") err=$(cat "$R.err")"
fi

echo "S3b: control, the detector alone does not select the guard"
: > "$T/empty-catalog"
newroot empty "$T/empty-catalog"
"$TI" --root "$R" select --changed "$R/changed-tests" --map-only > "$R.s3b" 2> "$R.err"; rc=$?
if [ "$rc" = 0 ] && grep -qxF tests/x-test.sh "$R.s3b" && ! holds_guard "$R.s3b"; then
  ok "S3b with an empty catalog the select holds tests/x-test.sh and not $G"
else
  bad "S3b select rc=$rc: $(tr '\n' ' ' < "$R.s3b") err=$(cat "$R.err")"
fi
"$TI" --root "$R" always > "$R.always" 2> "$R.err"; rc=$?
if [ "$rc" = 0 ] && ! holds_guard "$R.always"; then
  ok "S3b with an empty catalog always does not list $G"
else
  bad "S3b always rc=$rc: $(tr '\n' ' ' < "$R.always") err=$(cat "$R.err")"
fi

echo "fixed-sleep-guard-always: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
