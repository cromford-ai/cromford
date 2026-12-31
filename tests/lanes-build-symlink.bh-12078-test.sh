#!/bin/bash
# tests/lanes-build-symlink.bh-12078-test.sh — bin/lanes-build.sh --write never
# writes through a link at catalog/lanes.json (BH-12078, finding F291).
#   L1. lanes.json is a link to a file, to nothing, or to a directory: the
#       target is unchanged, nothing is made there, lanes.json is a plain file.
#   L2. a normal write equals the stdout render, is mode 644 and leaves no temp
#       file. A refused composition leaves the old file as it was.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 tests/lanes-build-symlink.bh-12078-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "skipping: needs jq"; exit 0; }
LB="$DIR/bin/lanes-build.sh"

# fx <name> — a small registry root at $T/<name>
fx() {
  R="$T/$1"
  mkdir -p "$R/catalog/lanes.d"
  echo '{"version":1,"note":"fixture"}' > "$R/catalog/lanes.d/_registry.json"
  echo '{"id":"a","knobs":[]}' > "$R/catalog/lanes.d/a.json"
}
leftover() { find "$R/catalog" -maxdepth 1 -name '.lanes.json.*' | head -n 3; }

# --- L1 -------------------------------------------------------------------
for kind in file dangling dir; do
  fx "l1-$kind"
  case "$kind" in
    file)     echo intact > "$R/target" ;;
    dir)      mkdir "$R/target" ;;
  esac
  ln -s "$R/target" "$R/catalog/lanes.json"
  "$LB" --root "$R" --write > "$T/out" 2>&1; rc=$?
  [ "$rc" -eq 0 ] && ok || bad "L1 $kind rc $rc (want 0): $(cat "$T/out")"
  case "$kind" in
    file)     [ "$(cat "$R/target")" = intact ] && ok || bad "L1 file: the write went through the link" ;;
    dangling) [ ! -e "$R/target" ] && ok || bad "L1 dangling: a file was made at the link's target" ;;
    dir)      [ -z "$(ls -A "$R/target")" ] && ok || bad "L1 dir: a file was made in the link's target" ;;
  esac
  [ -f "$R/catalog/lanes.json" ] && [ ! -L "$R/catalog/lanes.json" ] && ok || bad "L1 $kind: lanes.json is not a plain file"
  [ -z "$(leftover)" ] && ok || bad "L1 $kind: a temp file is left: $(leftover)"
done

# --- L2 -------------------------------------------------------------------
fx l2
( umask 077; "$LB" --root "$R" --write > "$T/out" 2>&1 ); rc=$?
[ "$rc" -eq 0 ] && ok || bad "L2 write rc $rc: $(cat "$T/out")"
grep -qxF 'lanes-build.sh: wrote catalog/lanes.json (1 lanes)' "$T/out" && ok || bad "L2 message: $(cat "$T/out")"
"$LB" --root "$R" > "$T/stdout.json" 2>/dev/null
[ -s "$T/stdout.json" ] && cmp -s "$T/stdout.json" "$R/catalog/lanes.json" && ok || bad "L2 the file is not the stdout render"
[ "$(stat -c %a "$R/catalog/lanes.json")" = 644 ] && ok || bad "L2 mode $(stat -c %a "$R/catalog/lanes.json") (want 644)"
[ -z "$(leftover)" ] && ok || bad "L2 a temp file is left: $(leftover)"
echo '{"id":"wrong"}' > "$R/catalog/lanes.d/b.json"
"$LB" --root "$R" --write > "$T/out" 2>&1; rc=$?
[ "$rc" -ne 0 ] && ok || bad "L2 a refused composition answered rc 0"
cmp -s "$T/stdout.json" "$R/catalog/lanes.json" && ok || bad "L2 a refused composition changed lanes.json"
[ -z "$(leftover)" ] && ok || bad "L2 a refused composition left a temp file: $(leftover)"

echo "lanes-build-symlink.bh-12078: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
