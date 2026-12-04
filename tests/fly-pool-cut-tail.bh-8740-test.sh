#!/bin/bash
# tests/fly-pool-cut-tail.bh-8740-test.sh — BH-8740 (BH-7454 slice C1 plus the
# fine tail cut): config/fly-pool.d/ holds the fine head fragments (BH-7545)
# and the fine tail fragments, and their render is bin/fly-pool.sh byte for byte.
#
# BH-10491: the fragment set is read from the folder
# (config/fly-pool.d/[0-9][0-9][0-9][0-9]-*.sh under LC_ALL=C, the order rule of
# bin/fly-pool-build.sh). There is no hand list and no pinned count, so a PR
# that adds a fragment with a valid line 1 does not edit this file.
#
# Every case reads the tree this file sits in ($0/..) and writes only under $T.
#   K1 bin/fly-pool-build.sh --check: rc 0, no output
#   K2 2000-tail.sh does not exist
#   K3 ^QROW(), ^next_job_or_destroy() and ^spawn_one() are each defined in one
#      fragment only, the one named for it
#   K4 3900-spawn-loop.sh holds the last line of bin/fly-pool.sh and starts at
#      the SECOND "# >>> machines rows (BH-1035)"; exactly one real [01]NNN
#      head fragment holds the first
#   K5 each "# >>> <section>" anchor is line 1 of its fragment; each function
#      fragment starts at the "#" block above its definition (or at the
#      definition when a blank line is above it)
#   G1 the folder set equals fpb_fragments of bin/fly-pool-build.sh: one list,
#      one order
#   G2 no two fragments share a 4-digit number prefix
#   G3 each fragment is not empty, passes bash -n, ends in a newline, and its
#      line 1 is not empty and is a comment (^#) or a function definition
#      (^name() {)
#   G4 each fragment sits at its own offset in bin/fly-pool.sh (1 + the sum of
#      the earlier fragment lengths), and cat of the fragments is the render
#   G5 the fragment line counts sum to the line count of bin/fly-pool.sh
#
# Run from anywhere: tests/fly-pool-cut-tail.bh-8740-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
GEN="$REPO/bin/fly-pool-build.sh"
FRAG="$REPO/config/fly-pool.d"
SRC="$REPO/bin/fly-pool.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }

export LC_ALL=C
# shellcheck source=bin/fly-pool-build.sh
. "$GEN" || exit 1
# The fragment set, from the folder, in render order.
mapfile -t FRAGS < <(cd "$REPO" && printf '%s\n' config/fly-pool.d/[0-9][0-9][0-9][0-9]-*.sh)
[ -e "$REPO/${FRAGS[0]}" ] || FRAGS=()

# K1
OUT=$("$GEN" --check 2>&1); RC=$?
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok "K1 bin/fly-pool-build.sh --check on the real tree: rc 0, silent" \
  || bad "K1 --check rc=$RC out: $OUT"

# K2
[ ! -e "$REPO/config/fly-pool.d/2000-tail.sh" ] && ok "K2 config/fly-pool.d/2000-tail.sh does not exist" \
  || bad "K2 the coarse config/fly-pool.d/2000-tail.sh exists"

# K3 — <regex> <the one fragment that may define it>
k3() {
  local hits
  hits=$(cd "$REPO" && grep -l -- "$1" config/fly-pool.d/*.sh)
  [ "$hits" = "$2" ] && ok "K3 '$1' is defined only in $2" || bad "K3 '$1' is in: $(echo "$hits" | tr '\n' ' ')"
}
k3 '^QROW()' config/fly-pool.d/2000-qrow-and-machine-io.sh
k3 '^next_job_or_destroy()' config/fly-pool.d/3300-next-job-or-destroy.sh
k3 '^spawn_one()' config/fly-pool.d/3800-spawn-one.sh

# K4
MR='# >>> machines rows (BH-1035)'
[ "$(tail -n1 "$SRC")" = "$(tail -n1 "$REPO/config/fly-pool.d/3900-spawn-loop.sh")" ] \
  && ok "K4 3900-spawn-loop.sh holds the last line of bin/fly-pool.sh" || bad "K4 last lines differ"
[ "$(head -n1 "$REPO/config/fly-pool.d/3900-spawn-loop.sh")" = "$MR" ] \
  && [ "$(grep -cxF -- "$MR" "$SRC")" = 2 ] && K4H=$(cd "$FRAG" && grep -lxF -- "$MR" [01][0-9][0-9][0-9]-*.sh 2>/dev/null) \
  && [ -n "$K4H" ] && [ "$(wc -l <<<"$K4H")" = 1 ] \
  && ok "K4 3900-spawn-loop.sh starts at the second '$MR'; $K4H, the one head fragment that holds it, holds the first" \
  || bad "K4 '$MR' split is wrong (3900 line 1: $(head -n1 "$REPO/config/fly-pool.d/3900-spawn-loop.sh"))"

# K5 — <fragment> <exact line 1>
k5() {
  local l1
  l1=$(head -n1 "$REPO/$1")
  [ "$l1" = "$2" ] && ok "K5 $1 starts at '$2'" || bad "K5 $1 line 1 is '$l1', want '$2'"
}
k5 config/fly-pool.d/2000-qrow-and-machine-io.sh '# <<< pool terminal / spawn cap / hold gate'
k5 config/fly-pool.d/2100-mput-error-note.sh '# >>> mput error note (BH-7174)'
k5 config/fly-pool.d/2200-machine-destroy.sh '# >>> machine destroy (BH-660)'
k5 config/fly-pool.d/2400-fly-cost-row.sh '# >>> fly cost row (BH-3989)'
k5 config/fly-pool.d/2600-reroute-relay.sh '# >>> reroute relay (BH-584)'
k5 config/fly-pool.d/2800-bake-evidence-relay.sh '# >>> bake-evidence relay (BH-6259)'
k5 config/fly-pool.d/3000-pool-full-push.sh '# >>> pool full push (BH-1041)'
k5 config/fly-pool.d/3100-pool-relay-retry.sh '# >>> pool relay retry (BH-1041)'
k5 config/fly-pool.d/3200-pool-custody-sweep.sh '# >>> pool custody sweep (BH-5006)'
k5 config/fly-pool.d/3400-pool-listing-and-reap.sh '# >>> pool listing (BH-660)'
k5 config/fly-pool.d/3500-dead-machine-sweep.sh '# >>> dead-machine sweep (BH-660)'
k5 config/fly-pool.d/3360-bh-9778-cap-forward.sh '# >>> pool cap forward (BH-9778)'
k5 config/fly-pool.d/3550-fleet-alloc-clamp.sh '# >>> fleet slot clamp (BH-7877)'
k5 config/fly-pool.d/3600-bundle-reason.sh '# >>> bundle reason (BH-4859)'
k5 config/fly-pool.d/3700-warmup-note.sh '# >>> warmup note (BH-7215)'
# The four anchors with a long tail on the marker line, and the two function
# definitions (a trailing comment follows the brace): match the prefix.
k5p() {
  local l1
  l1=$(head -n1 "$REPO/$1")
  case "$l1" in "$2"*) ok "K5 $1 starts at '$2…'" ;; *) bad "K5 $1 line 1 is '$l1', want '$2…'" ;; esac
}
k5p config/fly-pool.d/2300-pool-cost-rows.sh '# >>> pool cost rows'
k5p config/fly-pool.d/2500-preplan-relay.sh '# >>> preplan relay'
k5p config/fly-pool.d/2700-build-note-relay.sh '# >>> build-note relay'
k5p config/fly-pool.d/2900-app-token-rotation.sh '# >>> App-token rotation'
k5p config/fly-pool.d/3300-next-job-or-destroy.sh 'next_job_or_destroy() {'
k5p config/fly-pool.d/3800-spawn-one.sh 'spawn_one() {'

# G1
if [ "${#FRAGS[@]}" = 0 ]; then
  bad "G1 config/fly-pool.d/ holds no NNNN-*.sh fragment"
else
  gen=$(fpb_fragments "$REPO" 2>&1 | sed "s|^$REPO/||")
  got=$(printf '%s\n' "${FRAGS[@]}")
  [ "$gen" = "$got" ] && ok "G1 the folder set is fpb_fragments, in the same order (${#FRAGS[@]} fragments)" \
    || bad "G1 folder set and fpb_fragments differ: $(diff <(echo "$gen") <(echo "$got") | tr '\n' ' ')"
fi

# G2
g2=0
declare -A PFX=()
for rel in "${FRAGS[@]}"; do
  name=${rel##*/}; n=${name:0:4}
  if [ -n "${PFX[$n]:-}" ]; then
    g2=1; bad "G2 duplicate number prefix $n: ${PFX[$n]} $rel (renumber one; render order between them is by name only)"
  else
    PFX[$n]=$rel
  fi
done
[ "$g2" = 0 ] && ok "G2 no two fragments share a 4-digit number prefix"

# G3
g3=0
for rel in "${FRAGS[@]}"; do
  f="$REPO/$rel"
  if [ ! -s "$f" ]; then g3=1; bad "G3 $rel is empty"; continue; fi
  bash -n "$f" 2>/dev/null || { g3=1; bad "G3 $rel fails bash -n"; }
  [ "$(tail -c1 "$f" | od -An -c | tr -d ' ')" = '\n' ] || { g3=1; bad "G3 $rel does not end in a newline"; }
  l1=$(head -n1 "$f")
  # An empty line 1 matches neither form, so it fails here too.
  if ! [[ $l1 =~ ^# || $l1 =~ ^[A-Za-z_][A-Za-z0-9_]*\(\)\ \{ ]]; then
    g3=1; bad "G3 $rel line 1 is '$l1' (want a '#' comment or a 'name() {' definition)"
  fi
done
[ "$g3" = 0 ] && ok "G3 every fragment is not empty, passes bash -n, ends in a newline, has a valid line 1"

# G4
g4=0; start=1
for rel in "${FRAGS[@]}"; do
  f="$REPO/$rel"; n=$(wc -l < "$f")
  if [ "$n" -gt 0 ] && ! cmp -s <(sed -n "${start},$((start + n - 1))p" "$SRC") "$f"; then
    g4=1; bad "G4 $rel is not at render line $start: missing from the render, or out of order"
    break
  fi
  start=$((start + n))
done
if [ "$g4" = 0 ]; then
  ok "G4 each fragment sits at its own offset in bin/fly-pool.sh"
fi
if [ "${#FRAGS[@]}" -gt 0 ] && cmp -s <(cd "$REPO" && cat "${FRAGS[@]}") "$SRC"; then
  ok "G4 cat of the fragments is bin/fly-pool.sh byte for byte"
else
  bad "G4 cat of the fragments differs from bin/fly-pool.sh"
fi

# G5
sum=0
for rel in "${FRAGS[@]}"; do sum=$((sum + $(wc -l < "$REPO/$rel"))); done
src_n=$(wc -l < "$SRC")
[ "$sum" = "$src_n" ] && ok "G5 the ${#FRAGS[@]} fragments sum to $sum lines = bin/fly-pool.sh" \
  || bad "G5 the ${#FRAGS[@]} fragments sum to $sum lines, bin/fly-pool.sh has $src_n"

echo "fly-pool-cut-tail: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
