#!/bin/bash
# tests/ratchet-delta-fold.bh-10687-test.sh — BH-10687. A suite-fold moves
# member suites byte for byte into one target. A diff ratchet built on
# tests/lib/ratchet-delta.sh rd_tree must read that target as the move it is:
# rd_fold_base gives a target its members' base text.
#
#   F1  a fold target's base is the base text of the members its markers name
#   F2  a file with markers but no `# suite-fold: topic=` header gets no base
#   F3  other paths are unchanged
#   S1  scratch-closure delta: a grandfathered suite folded byte for byte is green
#   S2  the same fold plus one new hand-copy line is red
# Hermetic git repos only; no network, no clock.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/ratchet-delta-fold.bh-10687-test.sh
set -uo pipefail
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/ratchet-delta.sh" || exit 1
. "$(dirname "$0")/lib/scratch-closure-lint.sh" || exit 1
NOTE="docs/notes/2026-10-05-BH-4552-scratch-install-closure.md"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
unset RATCHET_BASE TI_BASE RATCHET_MODE

# --- F: rd_tree on a fold target ------------------------------------------------
F="$T/fold"; mkdir -p "$F/tests"
printf '#!/bin/bash\nsite one\n' > "$F/tests/w.bh-1-test.sh"
printf '#!/bin/bash\nsite two\n' > "$F/tests/w.bh-2-test.sh"
printf '#!/bin/bash\nsite old\n' > "$F/tests/v-test.sh"
rd_fixture_repo "$F" >/dev/null || { bad "F0 rd_fixture_repo failed"; }
FB=$(rd_git "$F" rev-parse HEAD)
rm "$F/tests/w.bh-1-test.sh" "$F/tests/w.bh-2-test.sh"
printf '%s\n' '#!/bin/bash' '# suite-fold: topic=w' \
  '# >>> suite-fold BH-1 tests/w.bh-1-test.sh' '(' 'site one' ')' '# <<< suite-fold BH-1' \
  '# >>> suite-fold BH-2 tests/w.bh-2-test.sh' '(' 'site two' ')' '# <<< suite-fold BH-2' > "$F/tests/w-test.sh"
printf '%s\n' '#!/bin/bash' '# no fold header' '# >>> suite-fold BH-1 tests/w.bh-1-test.sh' > "$F/tests/x-test.sh"
rd_tree "$F" "$FB" "$T/f1" tests/w-test.sh tests/x-test.sh tests/v-test.sh; eq "F1 rc" "$?" 0
eq "F1 a fold target's base is its members' base text" "$(tr '\n' '|' < "$T/f1/tests/w-test.sh" 2>/dev/null)" '#!/bin/bash|site one|#!/bin/bash|site two|'
[ ! -e "$T/f1/tests/x-test.sh" ] && ok || bad "F2 a file with markers but no fold header gets no base"
eq "F3 other paths unchanged" "$(tr '\n' '|' < "$T/f1/tests/v-test.sh" 2>/dev/null)" '#!/bin/bash|site old|'

# --- S: the scratch-closure delta lint over a fold ------------------------------
# Fixture text is built from pieces so this suite's own lines never count.
L='bin/''lib'
old_suite() { printf '%s\n' "#!/bin/bash" "cp \"\$DIR/$L/env-path.sh\" \"\$T/$L/\"" > "$1/tests/old.bh-1-test.sh"; }
pr_fold_old() {
  { printf '%s\n' '#!/bin/bash' '# suite-fold: topic=old-fold-01' '# >>> suite-fold BH-1 tests/old.bh-1-test.sh' '('
    tail -n +2 "$1/tests/old.bh-1-test.sh"; printf '%s\n' ')' '# <<< suite-fold BH-1'; } > "$1/tests/old-fold-01-test.sh"
  rm "$1/tests/old.bh-1-test.sh"
}
pr_fold_grow() { pr_fold_old "$1"; printf '%s\n' "cp \"\$DIR/$L/hub-box.sh\" \"\$T/$L/\"" >> "$1/tests/old-fold-01-test.sh"; }
pr_commit() { rd_git "$1" add -A && rd_git "$1" commit -qm pr; }
scase() {
  local name="$1" want="$2" R="$T/repo-$1" out rc step; shift 2
  mkdir -p "$R/tests" && old_suite "$R" && rd_fixture_repo "$R" >/dev/null || { bad "$name: fixture repo"; return; }
  for step in "$@"; do "$step" "$R" >/dev/null 2>&1 || { bad "$name: step $step failed"; return; }; done
  out=$(RATCHET_BASE= TI_BASE= lint "$R" 2>&1); rc=$?
  [ "$rc" = "$want" ] && ok || bad "$name rc=$rc want $want: $out"
}
scase "S1 fold-moves-old" 0 pr_fold_old pr_commit
scase "S2 fold-then-grows" 1 pr_fold_grow pr_commit

echo "ratchet-delta-fold.bh-10687: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
