#!/bin/bash
# tests/fly-pool-cut-head.bh-7545-test.sh — BH-7454 slice 4 (BH-7545): the
# coarse head fragment config/fly-pool.d/0100-head.sh is cut into 19 fine
# fragments, 0100-header.sh to 1900-spawn-decision.sh. The cut is a pure byte
# move: bin/fly-pool.sh does not change.
#
# WHAT THIS PINS. Every case reads the REAL tree and writes only under $T.
#   H1 the REAL bin/fly-pool-build.sh --check on the real tree: rc 0, silent
#   H2 0100-head.sh does not exist; the 19 named fragments exist, are not
#      empty, pass bash -n and end in a newline; every other [01]NNN-*.sh is a
#      ticket fragment (NNNN-bh-<n>-...), so a later 1950-bh-<n>-x.sh stays green
#   H3 each function anchor is defined at top level in exactly one fragment,
#      the named one
#   H4 line 1 of each of the 19 fragments is its cut anchor
#   H5 the line counts of every [0-9]NNN fragment sum to the lines of
#      bin/fly-pool.sh
#
# Run from anywhere: tests/fly-pool-cut-head.bh-7545-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
GEN="$REPO/bin/fly-pool-build.sh"
FRAG="$REPO/config/fly-pool.d"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }

# The cut table: <fragment>|<kind>|<line-1 anchor>. Kinds: X = line 1 equals
# the anchor; P = line 1 starts with the anchor.
CUT=(
"0100-header|X|#!/bin/bash"
"0200-log-and-queue-order|P|STAMP()"
"0300-lane-failure-and-spawn-hold|P|# --- A LANE FAILURE IS NOT THE TICKET'S (2026-09-23 pool loop)"
"0400-rows-only-queue|X|# >>> rows-only queue (BH-1026.3)"
"0500-machines-rows|X|# >>> machines rows (BH-1035)"
"0600-gh-default-auth|X|# >>> gh default auth"
"0700-builders-app-profile|X|# >>> builders App profile (BH-1578)"
"0800-pr-verify-rest|X|# >>> pr verify rest (BH-709)"
"0900-terminal-and-pr-reads|X|# >>> pool terminal / spawn cap / hold gate (BH-1075)"
"1000-hold-check|P|# pool_hold_check"
"1100-pr-bulk-read|P|# THE PR GATE READS THE OPEN-PR LIST ONCE PER TICK, NOT ONCE PER ROW (hotfix,"
"1200-hold-cache|P|# THE HOLD VERDICT ACROSS TICKS (BH-6549)."
"1300-spawn-cap|P|# BH-7190"
"1400-terminal-check|P|# pool_terminal_rearm_row"
"1500-hold-markers|P|# ── A HELD SKIP IS NOT A SILENT ONE (BH-1461)"
"1600-terminal-skip-noted|X|# >>> terminal skip noted (BH-5006)"
"1700-after-release|X|# >>> after release (BH-5967)"
"1800-sibling-stack|P|# pool_spawn_decision <job-file> <key> <ticket-id> -> rc 0 spawn, 1 skip."
"1900-spawn-decision|P|pool_spawn_decision()"
)
# <function>|<fragment that defines it>
FN=(
"STAMP|0200-log-and-queue-order"
"pool_lane_failure|0300-lane-failure-and-spawn-hold"
"pool_hold_check|1000-hold-check"
"pool_pr_bulk_read|1100-pr-bulk-read"
"pool_hold_cache_knobs|1200-hold-cache"
"pool_spawn_cap_project_row|1300-spawn-cap"
"pool_terminal_check|1400-terminal-check"
"pool_hold_marker_path|1500-hold-markers"
"pool_terminal_noted|1600-terminal-skip-noted"
"pool_after_gate|1700-after-release"
"pool_sibling_stack|1800-sibling-stack"
"pool_spawn_decision|1900-spawn-decision"
)

# H1
OUT=$("$GEN" --check 2>&1); RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok "H1 bin/fly-pool-build.sh --check on the real tree: rc 0, silent" \
  || bad "H1 --check rc=$RC out: $OUT"

# H2
[ ! -e "$FRAG/0100-head.sh" ] && ok "H2 config/fly-pool.d/0100-head.sh does not exist" \
  || bad "H2 config/fly-pool.d/0100-head.sh still exists (the coarse head must be git rm'd)"
h2=0; declare -A named=()
for row in "${CUT[@]}"; do
  n=${row%%|*}; f="$FRAG/$n.sh"; named[$n.sh]=1
  if [ ! -f "$f" ]; then h2=1; bad "H2 $n.sh is missing"; continue; fi
  [ -s "$f" ] || { h2=1; bad "H2 $n.sh is empty"; }
  bash -n "$f" 2>/dev/null || { h2=1; bad "H2 $n.sh fails bash -n"; }
  [ "$(tail -c1 "$f" | od -An -c | tr -d ' ')" = '\n' ] || { h2=1; bad "H2 $n.sh does not end in a newline"; }
done
[ "$h2" = 0 ] && ok "H2 the ${#CUT[@]} named head fragments exist; each is not empty, passes bash -n, ends in a newline"
h2x=0
for f in "$FRAG"/[01][0-9][0-9][0-9]-*.sh; do
  [ -e "$f" ] || continue
  b=$(basename "$f")
  [ -n "${named[$b]:-}" ] && continue
  [[ "$b" =~ ^[01][0-9]{3}-bh-[0-9]+- ]] || { h2x=1; bad "H2 $b is a head fragment that is neither in the cut table nor a NNNN-bh-<n>- ticket fragment"; }
done
[ "$h2x" = 0 ] && ok "H2 every other [01]NNN fragment is a NNNN-bh-<n>- ticket fragment"

# H3
for row in "${FN[@]}"; do
  fn=${row%%|*}; want="$FRAG/${row#*|}.sh"
  got=$(cd "$FRAG" && grep -l "^$fn()" [0-9][0-9][0-9][0-9]-*.sh 2>/dev/null)
  [ "$got" = "$(basename "$want")" ] && ok "H3 ^$fn() is defined only in $(basename "$want")" \
    || bad "H3 ^$fn() is defined in '$(echo $got)', want only $(basename "$want")"
done

# H4
h4=0
for row in "${CUT[@]}"; do
  n=${row%%|*}; rest=${row#*|}; kind=${rest%%|*}; a=${rest#*|}
  [ -f "$FRAG/$n.sh" ] || { h4=1; bad "H4 $n.sh is missing"; continue; }
  IFS= read -r l1 < "$FRAG/$n.sh"
  case "$kind" in
    X) [ "$l1" = "$a" ] ;;
    P) [[ "$l1" == "$a"* ]] ;;
  esac || { h4=1; bad "H4 $n.sh line 1 is '$l1', want ($kind) '$a'"; }
done
[ "$h4" = 0 ] && ok "H4 line 1 of each of the ${#CUT[@]} head fragments is its cut anchor"

# H5
sum=0
for f in "$FRAG"/[0-9][0-9][0-9][0-9]-*.sh; do
  [ -e "$f" ] || continue
  sum=$((sum + $(wc -l < "$f")))
done
want=$(wc -l < "$REPO/bin/fly-pool.sh")
[ "$sum" = "$want" ] && ok "H5 the fragments sum to $sum lines = bin/fly-pool.sh" \
  || bad "H5 the fragments sum to $sum lines, bin/fly-pool.sh has $want"

echo "fly-pool-cut-head: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
