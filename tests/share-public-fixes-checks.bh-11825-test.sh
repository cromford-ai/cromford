#!/usr/bin/env bash
# tests/share-public-fixes-checks.bh-11825-test.sh — the public tree's copy of
# worker/jobs/test/checks.bh-8961.test.js passes (BH-11825).
#
# The publish rewrite maps `project-3` and `project-3` to the same placeholder,
# `project-3`. W6 proves a box that lists `project-3` never gets an `project-3`
# check. In the public copy the box claimed ['project-3'] and the check was
# also project-3, so the claim took it and the nightly public-ci-green.bh-4083
# was red. Three `collapse` rows in bin/share/public_test_fixes.py (BH-9268)
# keep the longer project apart as `project-3-os`.
#
#   1. rewrite_js + every PATCHES row for the file applies (each anchor
#      present, replace once: the sanitize.main() rule), and >= 3 rows apply
#   2. in the patched public W6, the enqueued project is in no `box-...`
#      claim list, it is in the seed list, the seed list has no duplicate,
#      and (near miss) the claim project is a strict prefix of it
#   3. node --test of the patched public file reports `# fail 0`, in a scratch
#      copy of worker/jobs + catalog + bin + config + agent-core with the
#      catalogs composed
#   4. red proof: the same run without the three BH-11825 rows has a
#      `not ok` line for W6
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 tests/share-public-fixes-checks.bh-11825-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
NAME=share-public-fixes-checks.bh-11825-test
REL=worker/jobs/test/checks.bh-8961.test.js

if [ ! -f "$DIR/bin/share/sanitize.py" ]; then
  echo "SKIP: bin/share/ is not in this tree (the public mirror)"
  echo "$NAME: 0 pass, 0 fail, 1 skip"
  exit 0
fi

# rewrite_js, then the PATCHES rows for this path, the sanitize.main() way.
# $4 = "skip-bh11825" leaves out the rows whose new text holds project-3-os.
patch_public() {
  python3 -I - "$DIR" "$REL" "$1" "$2" <<'PY'
import sys
root, rel, out, mode = sys.argv[1:5]
sys.path.insert(0, root + "/bin/share")
import sanitize
text = sanitize.rewrite_js(open(root + "/" + rel, encoding="utf-8").read(),
                           sanitize.rewrite, rel)
n = 0
for path, old, new in sanitize.PATCHES:
    if path != rel:
        continue
    if mode == "skip-bh11825" and "project-3-os" in new:
        continue
    if text.count(old) < 1:
        print("patch anchor not found: %r" % old)
        sys.exit(1)
    text = text.replace(old, new, 1)
    n += 1
open(out, "w", encoding="utf-8").write(text)
print("rows applied: %d" % n)
if mode == "all" and n < 3:
    print("expected at least 3 rows for %s, applied %d" % (rel, n))
    sys.exit(1)
PY
}

# 1
patch_public "$T/public.js" all > "$T/patch.out" 2>&1; rc=$?
if [ "$rc" = 0 ]; then ok; else bad "1 rewrite + PATCHES failed (rc=$rc): $(cat "$T/patch.out")"; fi

# 2
if [ -s "$T/public.js" ]; then
  python3 -I - "$T/public.js" > "$T/rule.out" 2>&1 <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
errs = []
m = re.search(r"for \(const p of \[([^\]]*)\]\)", text)
seed = re.findall(r"'([^']*)'", m.group(1)) if m else []
if not seed:
    errs.append("no seed list found")
if len(seed) != len(set(seed)):
    errs.append("seed list has a duplicate: %r" % seed)
w6 = re.search(r"test\('W6 .*?\n\}\);", text, re.S)
if not w6:
    errs.append("no W6 test found")
else:
    body = w6.group(0)
    e = re.search(r"enqueue\(DB, \{ project: '([^']*)' \}\)", body)
    claims = [re.findall(r"'([^']*)'", c) for c in
              re.findall(r"claim\(DB, 'box-[^']*', \[([^\]]*)\]\)", body)]
    if not e:
        errs.append("no W6 enqueue project found")
    if not claims:
        errs.append("no W6 box claim list found")
    if e and claims:
        ep = e.group(1)
        for c in claims:
            if ep in c:
                errs.append("W6 enqueue project %r is in the claim list %r" % (ep, c))
            if not any(ep != p and ep.startswith(p) for p in c):
                errs.append("near miss lost: no claim project in %r is a strict prefix of %r" % (c, ep))
        if ep not in seed:
            errs.append("W6 enqueue project %r is not in the seed list %r" % (ep, seed))
        if not errs:
            print("seed %r; enqueue %r; claims %r" % (seed, ep, claims))
print("\n".join(errs))
sys.exit(1 if errs else 0)
PY
  rc=$?
  if [ "$rc" = 0 ]; then ok; else bad "2 public W6 projects: $(cat "$T/rule.out")"; fi
else
  bad "2 no patched public text to check"
fi

# 3 + 4: node --test in a scratch tree
command -v node >/dev/null || { bad "3 node is not on PATH"; echo "$NAME: $PASS pass, $FAIL fail, $SKIP skip"; exit 1; }
mkdir -p "$T/tree"
(cd "$DIR" && tar --exclude=node_modules -cf - worker/jobs catalog bin config agent-core) | tar -xf - -C "$T/tree"
NM=""
if [ -d "$DIR/worker/jobs/node_modules" ]; then NM="$DIR/worker/jobs/node_modules"
elif [ -d "${CI_NODE_BAKED_ROOT:-/opt/ci/node}/worker/jobs/node_modules" ]; then
  NM="${CI_NODE_BAKED_ROOT:-/opt/ci/node}/worker/jobs/node_modules"
fi
[ -n "$NM" ] && ln -s "$NM" "$T/tree/worker/jobs/node_modules"
if ! bash "$T/tree/bin/compose-test-catalogs.sh" > "$T/compose.out" 2>&1; then
  bad "3 compose-test-catalogs failed: $(tail -5 "$T/compose.out")"
  bad "4 compose-test-catalogs failed"
else
  if [ ! -s "$T/public.js" ]; then
    bad "3 no patched public text to run"
  else
    cp "$T/public.js" "$T/tree/$REL"
    (cd "$T/tree/worker/jobs" && node --test test/checks.bh-8961.test.js) > "$T/node.out" 2>&1; rc=$?
    if [ "$rc" = 0 ] && grep -Eq '^# fail 0$' "$T/node.out"; then ok; else
      bad "3 node --test of the public file exited $rc:
$(grep -E '^not ok|^# (pass|fail)' "$T/node.out")
$(tail -30 "$T/node.out")"
    fi
  fi
  if ! patch_public "$T/nofix.js" skip-bh11825 > "$T/nofix.out" 2>&1; then
    bad "4 rewrite + PATCHES without the BH-11825 rows failed: $(cat "$T/nofix.out")"
  else
    cp "$T/nofix.js" "$T/tree/$REL"
    (cd "$T/tree/worker/jobs" && node --test test/checks.bh-8961.test.js) > "$T/nofix-node.out" 2>&1
    if grep -Eq '^not ok [0-9]+ - W6 ' "$T/nofix-node.out" && grep -Eq '^# fail [1-9]' "$T/nofix-node.out"; then ok; else
      bad "4 without the BH-11825 rows, W6 did not fail (the test cannot see the defect):
$(grep -E '^not ok|^# (pass|fail)' "$T/nofix-node.out")"
    fi
  fi
fi

echo "$NAME: $PASS pass, $FAIL fail, $SKIP skip"
[ "$FAIL" = 0 ]
