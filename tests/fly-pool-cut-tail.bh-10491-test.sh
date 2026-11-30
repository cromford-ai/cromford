#!/bin/bash
# tests/fly-pool-cut-tail.bh-10491-test.sh — BH-10491: the fly-pool cut-tail
# test (tests/fly-pool-cut-tail.bh-8740-test.sh) reads the fragment folder, not
# a hand list, and holds no pinned fragment count.
#
# Each case copies the bh-8740 test, tests/lib/scratch.sh, the generator and
# its bin/lib closure, config/fly-pool.d/ and bin/fly-pool.sh into its own dir
# $T/<case>, changes that copy, and runs the copied test there. Nothing here
# writes to the real tree, and no case reads another case's dir.
#   A0 an unchanged copy passes
#   A1 a new fragment with a "# >>>" line 1, re-rendered, passes with no test edit
#   A2 a new fragment whose line 1 is a function definition passes
#   R1 a fragment missing from the render fails G4 and names it
#   R2 a render with 3600 and 3700 swapped fails G4 and names 3600
#   R3 two fragments with one 4-digit prefix fail G2 and name both files
#   R4 adjacent prefixes (3740, 3741) pass: no false duplicate
#   R5 a fragment with an empty line 1 fails G3 and names it
#   R6 a fragment whose line 1 is a bare "#" passes
#
# Run from anywhere: tests/fly-pool-cut-tail.bh-10491-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
export LC_ALL=C
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }

# mk <case> — build the scratch repo $T/<case>; print its path.
mk() {
  local root="$T/$1"
  mkdir -p "$root/tests/lib" "$root/config"
  cp "$REPO/tests/fly-pool-cut-tail.bh-8740-test.sh" "$root/tests/"
  cp "$REPO/tests/lib/scratch.sh" "$root/tests/lib/"
  # The generator and every bin/lib file it sources.
  scratch_install_closure bin/fly-pool-build.sh "$root" >/dev/null || return 1
  cp -R "$REPO/config/fly-pool.d" "$root/config/"
  cp "$REPO/bin/fly-pool.sh" "$root/bin/"
  printf '%s\n' "$root"
}

# rerender <root> — write root's render with root's own generator.
rerender() {
  ( . "$1/bin/fly-pool-build.sh" && fpb_render "$1/bin/fly-pool.sh" "$1" )
}

# run_case <root> — run the copied bh-8740 test; sets OUT and RC.
run_case() {
  OUT=$(bash "$1/tests/fly-pool-cut-tail.bh-8740-test.sh" 2>&1); RC=$?
}

# expect_pass <id> <what>
expect_pass() {
  if [ "$RC" = 0 ]; then ok "$1 $2: rc 0"
  else bad "$1 $2: rc $RC, want 0; FAIL lines: $(grep -F 'FAIL' <<< "$OUT" | tr '\n' ' ')"; fi
}

# expect_fail <id> <what> <fixed string a FAIL line must hold>...
expect_fail() {
  local id=$1 what=$2 s miss=""; shift 2
  for s in "$@"; do
    awk -v s="$s" 'index($0, "  FAIL ") && index($0, s) { f = 1 } END { exit !f }' <<< "$OUT" || miss="$miss [$s]"
  done
  if [ "$RC" != 0 ] && [ -z "$miss" ]; then ok "$id $what: rc $RC and a FAIL line names$(printf ' [%s]' "$@")"
  else bad "$id $what: rc $RC, missing FAIL text:$miss; FAIL lines: $(grep -F 'FAIL' <<< "$OUT" | tr '\n' ' ')"; fi
}

# A0
r=$(mk a0); run_case "$r"; expect_pass A0 "unchanged copy of the real tree"

# A1
r=$(mk a1)
printf '# >>> probe (BH-10491)\n: probe\n' > "$r/config/fly-pool.d/3750-bh-10491-probe.sh"
rerender "$r"; run_case "$r"
expect_pass A1 "new fragment 3750-bh-10491-probe.sh, no test edit"

# A2
r=$(mk a2)
printf 'bh10491_probe() { # probe\n  :\n}\n' > "$r/config/fly-pool.d/3750-bh-10491-fn.sh"
rerender "$r"; run_case "$r"
expect_pass A2 "new fragment whose line 1 is a function definition"

# R1 — delete the 3600 block from the render.
r=$(mk r1); rerender "$r"
start=1
while IFS= read -r f; do
  [ "${f##*/}" = 3600-bundle-reason.sh ] && break
  start=$((start + $(wc -l < "$f")))
done < <(printf '%s\n' "$r"/config/fly-pool.d/[0-9][0-9][0-9][0-9]-*.sh)
end=$((start + $(wc -l < "$r/config/fly-pool.d/3600-bundle-reason.sh") - 1))
sed -i "${start},${end}d" "$r/bin/fly-pool.sh"
run_case "$r"
expect_fail R1 "3600 missing from the render" 'G4 config/fly-pool.d/3600-bundle-reason.sh'

# R2 — render with the 3600 and 3700 blocks swapped.
r=$(mk r2)
: > "$r/bin/fly-pool.sh"
for f in "$r"/config/fly-pool.d/[0-9][0-9][0-9][0-9]-*.sh; do
  case "${f##*/}" in
    3600-*) cat "$r/config/fly-pool.d/3700-warmup-note.sh" >> "$r/bin/fly-pool.sh" ;;
    3700-*) cat "$r/config/fly-pool.d/3600-bundle-reason.sh" >> "$r/bin/fly-pool.sh" ;;
    *) cat "$f" >> "$r/bin/fly-pool.sh" ;;
  esac
done
run_case "$r"
expect_fail R2 "3600 and 3700 swapped in the render" 'G4 config/fly-pool.d/3600-bundle-reason.sh'

# R3 — duplicate prefix 3740; render and fragments agree, so only G2 can see it.
r=$(mk r3)
printf '# >>> dup a (BH-10491)\n: a\n' > "$r/config/fly-pool.d/3740-bh-10491-a.sh"
printf '# >>> dup b (BH-10491)\n: b\n' > "$r/config/fly-pool.d/3740-bh-10491-b.sh"
rerender "$r"; run_case "$r"
expect_fail R3 "two fragments share prefix 3740" \
  'G2 duplicate number prefix 3740' '3740-bh-10491-a.sh' '3740-bh-10491-b.sh'

# R4 — adjacent prefixes are not a duplicate.
r=$(mk r4)
printf '# >>> near a (BH-10491)\n: a\n' > "$r/config/fly-pool.d/3740-x.sh"
printf '# >>> near b (BH-10491)\n: b\n' > "$r/config/fly-pool.d/3741-x.sh"
rerender "$r"; run_case "$r"
expect_pass R4 "prefixes 3740 and 3741 (adjacent, not equal)"

# R5 — empty line 1.
r=$(mk r5)
printf '\n: x\n' > "$r/config/fly-pool.d/3750-bh-10491-blank.sh"
rerender "$r"; run_case "$r"
expect_fail R5 "fragment with an empty line 1" 'G3 config/fly-pool.d/3750-bh-10491-blank.sh'

# R6 — a bare "#" line 1 is valid.
r=$(mk r6)
printf '#\n: x\n' > "$r/config/fly-pool.d/3750-bh-10491-bare.sh"
rerender "$r"; run_case "$r"
expect_pass R6 "fragment whose line 1 is a bare '#'"

echo "fly-pool-cut-tail.bh-10491: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
