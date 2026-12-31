#!/bin/bash
# tests/scratch-closure-memo.bh-12118-test.sh — BH-12118: scratch_install_closure
# (tests/lib/scratch.sh) scans the closure of one script once per suite process.
#
#   M1  two installs of one script in one process: the second does no scan
#   M2  both destinations hold the same files, modes and printed list; a removed
#       file comes back alone, with no scan
#   M3  another script is scanned and gets its own files
#   M4  a SCRATCH_CLOSURE_REPO list is never read from the memo or stored in it
#   M5  a failed list is not stored; a refused dest is refused for a stored script
#   M6  a stub at the destination is kept on a call that uses the stored list
# The installs run in THIS shell with stdout to a file: a $(...) is a subshell,
# and what it stores is lost with it.
# Run from anywhere: tests/scratch-closure-memo.bh-12118-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
CHECKOUT=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset SCRATCH_CLOSURE_REPO

# The scan runs in a process substitution, so it is counted in a file.
SCANS="$T/scans"; : > "$SCANS"
def=$(declare -f __scratch_closure_scan) || { echo "FAIL: no __scratch_closure_scan in tests/lib/scratch.sh"; exit 1; }
eval "real_scan ${def#__scratch_closure_scan }"
__scratch_closure_scan() { echo "$2" >> "$SCANS"; real_scan "$@"; }
scans() { wc -l < "$SCANS" | tr -d ' '; }
modes() { (cd "$1" && find . -type f -printf '%p %m\n' | LC_ALL=C sort); }

S=bin/lib/gh-token-live.sh

# --- M1 the second install does no scan ------------------------------------------
scratch_install_closure "$S" "$T/d1" > "$T/out1"; rc=$?
[ "$rc" = 0 ] && ok || bad "M1 first install rc=$rc"
n1=$(scans)
[ "$n1" -gt 0 ] && ok || bad "M1 the first install did no scan (vacuous)"
scratch_install_closure "$S" "$T/d2" > "$T/out2"; rc=$?
[ "$rc" = 0 ] && ok || bad "M1 second install rc=$rc"
n2=$(scans)
[ "$n2" = "$n1" ] && ok || bad "M1 the second install scanned again: $n1 scans, then $n2"

# --- M2 the same files -------------------------------------------------------------
[ -f "$T/d1/$S" ] && [ -f "$T/d1/bin/lib/lane-switch.sh" ] && ok || bad "M2 the first destination lacks the closure"
[ "$(modes "$T/d1")" = "$(modes "$T/d2")" ] && ok || bad "M2 the destinations differ"
cmp -s "$T/out1" "$T/out2" && ok || bad "M2 the printed lists differ"
scratch_rm "$T/d2/bin/lib/lane-switch.sh"
before=$(scans)
scratch_install_closure "$S" "$T/d2" > "$T/out3"; rc=$?
[ "$rc" = 0 ] && [ -f "$T/d2/bin/lib/lane-switch.sh" ] && ok || bad "M2 the removed file is not back (rc=$rc)"
[ "$(cat "$T/out3")" = bin/lib/lane-switch.sh ] && ok || bad "M2 printed [$(tr '\n' ' ' < "$T/out3")], want the removed file only"
[ "$(scans)" = "$before" ] && ok || bad "M2 the repair scanned again: $before scans, then $(scans)"

# --- M3 another script -------------------------------------------------------------
before=$(scans)
scratch_install_closure bin/lib/env-path.sh "$T/d3" > "$T/out"; rc=$?
[ "$rc" = 0 ] && [ -f "$T/d3/bin/lib/env-path.sh" ] && ok || bad "M3 env-path.sh is not installed (rc=$rc)"
[ ! -e "$T/d3/$S" ] && ok || bad "M3 the list of the first script was used"
[ "$(scans)" -gt "$before" ] && ok || bad "M3 the other script was not scanned"

# --- M4 a synthetic repo -----------------------------------------------------------
# The lane has the path of a script that is already stored from the checkout.
mkdir -p "$T/r4/bin/lib"
printf '#!/bin/bash\necho lane\n' > "$T/r4/$S"
SCRATCH_CLOSURE_REPO="$T/r4" scratch_install_closure "$S" "$T/d4a" > "$T/out"; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$T/out")" = "$S" ] && ok || bad "M4 rc=$rc, printed [$(tr '\n' ' ' < "$T/out")], want the lane only"
printf '#!/bin/bash\n. "$(dirname "$0")/new.sh"\n' > "$T/r4/$S"
echo 'echo new' > "$T/r4/bin/lib/new.sh"
SCRATCH_CLOSURE_REPO="$T/r4" scratch_install_closure "$S" "$T/d4b" > "$T/out"; rc=$?
[ "$rc" = 0 ] && [ -f "$T/d4b/bin/lib/new.sh" ] && ok || bad "M4 the lib that the lane grew is not installed (rc=$rc)"
# A script seen first in the synthetic repo, then in the checkout.
L=bin/lib/lane-starts.sh
printf '#!/bin/bash\n. "$(dirname "$0")/new.sh"\n' > "$T/r4/$L"
SCRATCH_CLOSURE_REPO="$T/r4" scratch_install_closure "$L" "$T/d4c" > "$T/out"; rc=$?
[ "$rc" = 0 ] && [ -f "$T/d4c/bin/lib/new.sh" ] && ok || bad "M4 the second lane rc=$rc"
scratch_install_closure "$L" "$T/d4d" > "$T/out"; rc=$?
[ "$rc" = 0 ] && cmp -s "$CHECKOUT/$L" "$T/d4d/$L" && [ ! -e "$T/d4d/bin/lib/new.sh" ] && ok \
  || bad "M4 an install from the checkout used the synthetic list (rc=$rc)"

# --- M5 failures --------------------------------------------------------------------
printf '#!/bin/bash\n. "$(dirname "$0")/lib/gone.sh"\n' > "$T/r4/bin/broken.sh"
for i in 1 2; do
  SCRATCH_CLOSURE_REPO="$T/r4" scratch_install_closure bin/broken.sh "$T/d5" > "$T/out" 2> "$T/err"; rc=$?
  [ "$rc" = 1 ] && [ ! -e "$T/d5" ] && ok || bad "M5 missing lib, call $i: rc=$rc, want 1 and nothing copied"
  scratch_install_closure bin/no-such-script.sh "$T/d5" > "$T/out" 2> "$T/err"; rc=$?
  [ "$rc" = 2 ] && [ ! -e "$T/d5" ] && ok || bad "M5 no script, call $i: rc=$rc, want 2 and nothing copied"
done
scratch_install_closure "" "$T/d5" > "$T/out" 2> "$T/err"; rc=$?
[ "$rc" = 2 ] && grep -q 'want a repo-relative script' "$T/err" && ok || bad "M5 empty script: rc=$rc [$(cat "$T/err")]"
scratch_install_closure "$S" "$CHECKOUT/no-such-dest" > "$T/out" 2> "$T/err"; rc=$?
[ "$rc" = 2 ] && [ ! -e "$CHECKOUT/no-such-dest" ] && ok || bad "M5 dest outside SCRATCH: rc=$rc, want 2"

# --- M6 a stub is kept ----------------------------------------------------------------
mkdir -p "$T/d6/bin/lib"; echo 'echo STUB' > "$T/d6/bin/lib/lane-switch.sh"
scratch_install_closure "$S" "$T/d6" > "$T/out"; rc=$?
[ "$rc" = 0 ] && [ -f "$T/d6/$S" ] && ok || bad "M6 install rc=$rc"
[ "$(cat "$T/d6/bin/lib/lane-switch.sh")" = 'echo STUB' ] && ok || bad "M6 the stub was overwritten"
grep -qxF bin/lib/lane-switch.sh "$T/out" && bad "M6 the kept stub is printed as copied" || ok

echo "scratch-closure-memo.bh-12118: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
