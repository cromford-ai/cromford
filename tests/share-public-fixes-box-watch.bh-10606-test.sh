#!/usr/bin/env bash
# tests/share-public-fixes-box-watch.bh-10606-test.sh — the public tree's copy
# of console-ui/tests/staff-box-watch.bh-10231.test.js passes (BH-10606).
#
# The publish rewrite gives the W2 fixture's box names their placeholders, and
# the placeholders sort in another order than the private names. So W2's
# expected lists need an `order` row in bin/share/public_test_fixes.py
# (BH-9268). Without the rows the nightly public-ci-green.bh-4083 is red.
#
#   1. rewrite + every PATCHES row for the file applies (each anchor present,
#      replace once: the sanitize.main() rule)
#   2. the public W2 lists equal the sorted / reverse-sorted public box names,
#      and every public box name is already in its public form
#   3. node --test of the patched public file passes (SKIP with a reason when
#      there is no node_modules: the checkout's, or CI_NODE_BAKED_ROOT's)
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 tests/share-public-fixes-box-watch.bh-10606-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
skip() { SKIP=$((SKIP+1)); echo "SKIP: $1"; }
NAME=share-public-fixes-box-watch.bh-10606-test
REL=console-ui/tests/staff-box-watch.bh-10231.test.js

if [ ! -f "$DIR/bin/share/sanitize.py" ]; then
  echo "SKIP: bin/share/ is not in this tree (the public mirror)"
  echo "$NAME: 0 pass, 0 fail, 1 skip"
  exit 0
fi

# 1. rewrite, then the PATCHES rows for this path, the sanitize.main() way
python3 -I - "$DIR" "$REL" "$T/public.js" > "$T/patch.out" 2>&1 <<'PY'
import sys
root, rel, out = sys.argv[1:4]
sys.path.insert(0, root + "/bin/share")
import sanitize
text = sanitize.rewrite(open(root + "/" + rel, encoding="utf-8").read())
n = 0
for path, old, new in sanitize.PATCHES:
    if path != rel:
        continue
    if old not in text:
        print("patch anchor not found: %r" % old)
        sys.exit(1)
    text = text.replace(old, new, 1)
    n += 1
open(out, "w", encoding="utf-8").write(text)
print("rows applied: %d" % n)
PY
rc=$?
if [ "$rc" = 0 ]; then ok; else bad "1 rewrite + PATCHES failed (rc=$rc): $(cat "$T/patch.out")"; fi

# 2. the expected W2 lists agree with the public fixture
if [ -s "$T/public.js" ]; then
  python3 -I - "$DIR" "$T/public.js" > "$T/order.out" 2>&1 <<'PY'
import ast, re, sys
root, path = sys.argv[1:3]
sys.path.insert(0, root + "/bin/share")
import sanitize
text = open(path, encoding="utf-8").read()
boxes = re.findall(r"^\s*row\(\d+, '([^']+)'", text, re.M)
lists = [ast.literal_eval(m) for m in
         re.findall(r"assert\.deepEqual\(boxCells\(root\)\.map\(text\), (\[[^\]]*\])\);", text)]
errs = []
if len(boxes) != 3:
    errs.append("expected 3 fixture rows, found %r" % boxes)
if len(lists) != 2:
    errs.append("expected 2 W2 lists, found %r" % lists)
else:
    if lists[0] != sorted(boxes):
        errs.append("ascending %r != sorted fixture %r" % (lists[0], sorted(boxes)))
    if lists[1] != sorted(boxes, reverse=True):
        errs.append("descending %r != reverse-sorted fixture %r" % (lists[1], sorted(boxes, reverse=True)))
for b in boxes:
    if not b.startswith("box-") or sanitize.rewrite(b) != b:
        errs.append("box name %r is not in its public form" % b)
print("\n".join(errs) if errs else "boxes %r ok" % boxes)
sys.exit(1 if errs else 0)
PY
  rc=$?
  if [ "$rc" = 0 ]; then ok; else bad "2 public W2 order: $(cat "$T/order.out")"; fi
else
  bad "2 no patched public text to check"
fi

# 3. node --test of the patched public file
command -v node >/dev/null || { bad "3 node is not on PATH"; echo "$NAME: $PASS pass, $FAIL fail, $SKIP skip"; exit 1; }
NM=""
if [ -d "$DIR/console-ui/node_modules" ]; then NM="$DIR/console-ui/node_modules"
elif [ -d "${CI_NODE_BAKED_ROOT:-/opt/ci/node}/console-ui/node_modules" ]; then
  NM="${CI_NODE_BAKED_ROOT:-/opt/ci/node}/console-ui/node_modules"
fi
if [ -z "$NM" ]; then
  skip "3 no console-ui node_modules here (no checkout copy, no baked tree)"
elif [ ! -s "$T/public.js" ]; then
  bad "3 no patched public text to run"
else
  mkdir -p "$T/tree"
  (cd "$DIR" && tar --exclude=node_modules -cf - console-ui catalog) | tar -xf - -C "$T/tree"
  cp "$T/public.js" "$T/tree/$REL"
  ln -s "$NM" "$T/tree/console-ui/node_modules"
  (cd "$T/tree/console-ui" && node --test tests/staff-box-watch.bh-10231.test.js) > "$T/node.out" 2>&1; rc=$?
  if [ "$rc" = 0 ] && grep -Eq '^# fail 0$' "$T/node.out"; then ok; else
    bad "3 node --test of the public file exited $rc:
$(tail -30 "$T/node.out")"
  fi
fi

echo "$NAME: $PASS pass, $FAIL fail, $SKIP skip"
[ "$FAIL" = 0 ]
