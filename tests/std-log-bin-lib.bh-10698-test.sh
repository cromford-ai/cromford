#!/bin/bash
# tests/std-log-bin-lib.bh-10698-test.sh — BH-10698 (#10664 wave 3): the
# std-codemod run over bin/lib, every dir under it (not bin/lib/std) and every
# bin/*.d dir, for STAMP, log, say and die.
#
#   a  for each helper, over each dir that a grep finds a definition of it in,
#      bin/std-codemod.sh (no --write) exits 0 and reports no `identical` file
#      (a second --write would change 0 files). A dir with no grep hit holds
#      no definition, so the codemod has nothing to report there.
#   b  each guarded definition (`<guard> <helper> ... || <helper>() {`) in these
#      paths is reported with the word `fallback`, never as `nested`
#   c  each file the wave 3 --write changed has no definition of the helper,
#      exactly 1 lib/std/log.sh source line, and passes bash -n (the run
#      changed 0 files, so the list is empty)
#   d  the definitions of the 4 helpers in these paths are at most the 4 that
#      the wave 3 report names (4 before the run, minus 0 identical copies)
# Run from anywhere: tests/std-log-bin-lib.bh-10698-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
cd "$REPO_DIR" || { echo "FAIL: cannot cd $REPO_DIR"; exit 1; }

# The dirs of the wave 3 run, as repo paths.
DIRS=$( { find bin/lib -type d ! -path 'bin/lib/std' ! -path 'bin/lib/std/*'
          for d in bin/*.d; do [ -d "$d" ] && find "$d" -type d; done; } | sort -u)
[ -n "$DIRS" ] && grep -qx bin/lib <<<"$DIRS" && grep -qx bin/merge-conductor.d <<<"$DIRS" && ok \
  || bad "the dir list misses bin/lib or bin/merge-conductor.d"

# defs_in <dir> <helper-alternation> — the non-comment definition lines in <dir>/*.sh.
defs_in() {
  local f
  for f in "$1"/*.sh; do
    [ -f "$f" ] || continue
    grep -HnE "(^|[[:space:];&|(])($2)[[:space:]]*\(\)[[:space:]]*\{|(^|[[:space:];&|(])function[[:space:]]+($2)([[:space:]({]|$)" "$f" \
      | grep -vE '^[^:]+:[0-9]+:[[:space:]]*#'
  done
}

# --- a --------------------------------------------------------------------------
REPORT="$T/report.txt"; : > "$REPORT"
ran=0
for h in STAMP log say die; do
  while IFS= read -r d; do
    [ -n "$(defs_in "$d" "$h")" ] || continue
    out=$(bin/std-codemod.sh "$h" "$d" 2>"$T/err"); rc=$?
    ran=$((ran+1))
    printf '%s\n' "$out" >> "$REPORT"
    [ "$rc" = 0 ] && ok || bad "a std-codemod.sh $h $d rc=$rc: $(head -1 "$T/err")"
    grep -qE "^std-codemod: $h $d identical=0 .* written=0$" <<<"$out" && ok || bad "a $h $d: $(tail -1 <<<"$out")"
    if grep -q '^identical ' <<<"$out"; then bad "a $h $d still has an identical copy: $(grep '^identical ' <<<"$out" | tr '\n' ' ')"; else ok; fi
  done <<<"$DIRS"
done
[ "$ran" -ge 1 ] && ok || bad "a the codemod ran on no dir (the grep found no definition)"

# --- b --------------------------------------------------------------------------
GUARD='(command[[:space:]]+-v|declare[[:space:]]+-F|type)[[:space:]]+(STAMP|log|say|die)[^|]*\|\|[[:space:]]*(STAMP|log|say|die)[[:space:]]*\(\)'
nb=0
while IFS= read -r d; do
  for f in "$d"/*.sh; do
    [ -f "$f" ] || continue
    grep -qE "$GUARD" "$f" || continue
    nb=$((nb+1))
    if grep -qx "nested $f" "$REPORT"; then bad "b $f is reported nested"
    elif grep -qE "^(identical|differs) $f fallback$" "$REPORT"; then ok
    else bad "b $f is not reported with the word fallback"; fi
  done
done <<<"$DIRS"
[ "$nb" -ge 1 ] && ok || bad "b found no guarded definition (want the 2 the wave 3 report names)"

# --- c --------------------------------------------------------------------------
CHANGED=""   # the files the wave 3 --write changed: none (docs/notes/2026-12-04-BH-10698-std-log-bin-lib.md)
for f in $CHANGED; do
  [ -z "$(defs_in "$(dirname "$f")" 'STAMP|log|say|die' | grep "^$f:")" ] && ok || bad "c $f still defines a helper"
  [ "$(grep -cE '^[[:space:]]*.*(\.|source)[[:space:]].*lib/std/log\.sh' "$f")" = 1 ] && ok || bad "c $f want 1 std source line"
  bash -n "$f" && ok || bad "c $f fails bash -n"
done

# --- d --------------------------------------------------------------------------
# A ceiling, not an equality: a later PR that removes a copy keeps this green.
BEFORE=4; IDENT=0
n=0
while IFS= read -r d; do
  c=$(defs_in "$d" 'STAMP|log|say|die' | grep -c .)
  n=$((n+c))
done <<<"$DIRS"
[ "$n" -le $((BEFORE-IDENT)) ] && ok || bad "d $n definitions of STAMP/log/say/die in bin/lib/** and bin/*.d, want <= $((BEFORE-IDENT))"

echo "std-log-bin-lib.bh-10698: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
