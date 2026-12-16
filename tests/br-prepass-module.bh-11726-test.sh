#!/bin/bash
# tests/br-prepass-module.bh-11726-test.sh — BH-11726: THE DETERMINISTIC
# PRE-PASS (br_finished, br_cost_rank, br_record_index, br_prepass) moved out of
# the driver into bin/lib/br/prepass.sh, and U2 of the BH-8626 suite reads ONE
# driver size limit: the `lines` row of tests/br/driver-ceiling.tsv.
# hub-load: reads the driver text for its size and definitions, never runs it
#
#   P1  prepass.sh, sourced alone in a clean bash, defines exactly the 4 names
#       and prints nothing; `prepass` is a word of the driver's BR_MODULES= line
#       and a line of bin/lib/br/MODULES.
#   P2  the driver has no column-0 definition of the 4 names; the module has at
#       least 300 lines.
#   P3  `lines` row - driver line count >= 150; `br_fns` row = the driver's count
#       of column-0 `br_*() {` definitions.
#   P4  the REAL U2 block of tests/br-driver-unjoin.bh-8626-test.sh, lifted and
#       run over scratch drivers and ceiling files: 8228/8378 pass, 8378/8378
#       pass, 8379/8378 fail, no `lines` row fails, 8556/8631 passes (no second
#       literal limit is left).
#   P5  tests/br/expected-map.tsv has `prepass<TAB><name><TAB>mod` per name.
#   P6  the module calls no agent-call, reads no HARNESS, calls no gh.
#
# Run from anywhere: tests/br-prepass-module.bh-11726-test.sh   (exit 0 = all pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

DRV="$REPO/bin/blocked-resolver.sh"
MOD="$REPO/bin/lib/br/prepass.sh"
MAP="$REPO/tests/br/expected-map.tsv"
CEIL="$REPO/tests/br/driver-ceiling.tsv"
UNJOIN="$REPO/tests/br-driver-unjoin.bh-8626-test.sh"
FNS="br_cost_rank br_finished br_prepass br_record_index"

# ── P1. what the module defines, and the module lists ───────────────────────
if [ -f "$MOD" ]; then
  OUT=$(bash --noprofile --norc -c 'b=$(declare -F | awk "{print \$3}"); . "$0" || exit 3
    comm -13 <(printf "%s\n" "$b" | sort) <(declare -F | awk "{print \$3}" | sort) > "$1"' "$MOD" "$T/p1.defs" 2>&1)
  RC=$?
  GOT=$(tr '\n' ' ' < "$T/p1.defs" 2>/dev/null | sed 's/ $//')
  [ "$RC" = 0 ] && ok || bad "P1: sourcing prepass.sh alone exited $RC"
  [ -z "$OUT" ] && ok || bad "P1: sourcing prepass.sh printed: $OUT"
  [ "$GOT" = "$FNS" ] && ok || bad "P1: prepass.sh defines '$GOT', want '$FNS'"
else
  bad "P1: $MOD is missing"
fi
grep -qE '^BR_MODULES=.*[" ]prepass[" ]' "$DRV" && ok || bad "P1: prepass is not a word of the driver's BR_MODULES= line"
grep -qx prepass "$REPO/bin/lib/br/MODULES" && ok || bad "P1: prepass is not a line of bin/lib/br/MODULES"

# ── P2. no driver definition; the module size ───────────────────────────────
for f in $FNS; do
  grep -qE "^$f\(\) \{" "$DRV" && bad "P2: the driver still defines $f" || ok
done
ML=$( [ -f "$MOD" ] && wc -l < "$MOD" || echo 0)
[ "$ML" -ge 300 ] && ok || bad "P2: prepass.sh is $ML lines, want >= 300"

# ── P3. the ceiling rows against the driver ─────────────────────────────────
N=$(wc -l < "$DRV")
NF=$(grep -c '^br_[a-z0-9_]*() {' "$DRV")
MAXL=$(awk -F'\t' '$1=="lines"{print $2}' "$CEIL")
MAXF=$(awk -F'\t' '$1=="br_fns"{print $2}' "$CEIL")
[ -n "$MAXL" ] && [ $(( MAXL - N )) -ge 150 ] && ok || bad "P3: driver $N lines, lines row '${MAXL:-none}': want >= 150 headroom"
[ "$MAXF" = "$NF" ] && ok || bad "P3: br_fns row '${MAXF:-none}', the driver defines $NF"

# ── P4. the real U2 block over the decision table ───────────────────────────
# Lift the U2 section (between the U2 and U3 banners) out of the BH-8626 suite.
awk '/^# ── U2\./{on=1; next} /^# ── U3\./{on=0} on' "$UNJOIN" > "$T/u2.sh"
grep -q 'CEIL' "$T/u2.sh" && ok || bad "P4: could not lift the U2 block from $UNJOIN"
# u2 <driver-lines> <lines-row or empty> — prints the FAIL count of the U2 block.
u2() {
  local d="$T/p4-drv" c="$T/p4-ceil"
  awk -v n="$1" 'BEGIN{for(i=0;i<n;i++) print "x"}' > "$d"
  { printf 'br_fns\t0\n'; [ -n "$2" ] && printf 'lines\t%s\n' "$2"; } > "$c"
  BR="$d" CEIL="$c" bash -c 'FAIL=0; ok() { :; }; bad() { FAIL=$((FAIL+1)); }
    . "$0"; echo "$FAIL"' "$T/u2.sh" 2>/dev/null
}
case_u2() { local got; got=$(u2 "$1" "$2"); [ "$got" = "$3" ] && ok || bad "P4: U2 with driver $1, lines row '${2:-none}': $got failures, want $3"; }
case_u2 8228 8378 0
case_u2 8378 8378 0
case_u2 8379 8378 1
case_u2 8228 ""   1
case_u2 8556 8631 0

# ── P5. the map rows ────────────────────────────────────────────────────────
for f in $FNS; do
  grep -qxF "prepass	$f	mod" "$MAP" && ok || bad "P5: no 'prepass<TAB>$f<TAB>mod' row in $MAP"
done

# ── P6. the reason this concern was picked ──────────────────────────────────
if [ -f "$MOD" ]; then
  HIT=$(grep -vE '^[[:space:]]*#' "$MOD" | grep -nE 'agent-call|HARNESS|gh_rest|(^|[^A-Za-z0-9_])gh ' || true)
  [ -z "$HIT" ] && ok || bad "P6: prepass.sh calls a model, reads HARNESS or calls gh: $HIT"
fi

echo "br-prepass-module.bh-11726: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
