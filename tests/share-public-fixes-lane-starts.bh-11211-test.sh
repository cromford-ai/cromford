#!/usr/bin/env bash
# tests/share-public-fixes-lane-starts.bh-11211-test.sh — the public tree's copy
# of worker/jobs/test/lane-starts.bh-10421.test.js passes (BH-11211).
#
# The publish rewrite maps `project-3` and `project-3` to the same placeholder,
# `project-3`. L2's case `project: 'project-3'` proves an upper-case slug is refused.
# In the public copy it became the `ok` value, the route answered 200, and the
# nightly public-ci-green.bh-4083 was red. A `collapse` row in
# bin/share/public_test_fixes.py (BH-9268) keeps the public case upper-case.
#
#   1. rewrite_js + every PATCHES row for the file applies (each anchor
#      present, replace once: the sanitize.main() rule)
#   2. every public L2 'project' refusal literal fails the route's slug rule
#      ^[a-z0-9._-]{1,64}$ (and is not '-'); the public ok project and the
#      near-miss '-' pass it
#   3. node --test of the patched public file passes, in a scratch copy of
#      worker/jobs + catalog + bin + config + agent-core with the catalogs
#      composed. The suite needs no install (worker/jobs/package.json); a
#      node_modules is linked when the checkout or CI_NODE_BAKED_ROOT has one.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 tests/share-public-fixes-lane-starts.bh-11211-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
NAME=share-public-fixes-lane-starts.bh-11211-test
REL=worker/jobs/test/lane-starts.bh-10421.test.js

if [ ! -f "$DIR/bin/share/sanitize.py" ]; then
  echo "SKIP: bin/share/ is not in this tree (the public mirror)"
  echo "$NAME: 0 pass, 0 fail, 1 skip"
  exit 0
fi

# 1. rewrite_js, then the PATCHES rows for this path, the sanitize.main() way
python3 -I - "$DIR" "$REL" "$T/public.js" > "$T/patch.out" 2>&1 <<'PY'
import sys
root, rel, out = sys.argv[1:4]
sys.path.insert(0, root + "/bin/share")
import sanitize
text = sanitize.rewrite_js(open(root + "/" + rel, encoding="utf-8").read(),
                           sanitize.rewrite, rel)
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

# 2. the public L2 project refusals are still refusals under the route's rule
if [ -s "$T/public.js" ]; then
  python3 -I - "$T/public.js" > "$T/rule.out" 2>&1 <<'PY'
import re, sys
text = open(sys.argv[1], encoding="utf-8").read()
SLUG = re.compile(r"^[a-z0-9._-]{1,64}$")   # LANE_RE, worker/jobs/src/routes/lane-starts.js
errs = []
m = re.search(r"const ok = \{[^}]*\bproject: '([^']*)'", text)
okp = m.group(1) if m else None
if okp is None:
    errs.append("no public ok project found")
elif not SLUG.match(okp):
    errs.append("public ok project %r fails the slug rule" % okp)
refused = re.findall(r"\[\{ \.\.\.ok, project: '([^']*)' \}, 'project'\]", text)
if len(refused) < 3:
    errs.append("expected at least 3 quoted project refusal cases, found %r" % refused)
for v in refused:
    if SLUG.match(v) and v != "-":
        errs.append("public refusal case project %r passes the slug rule (collapsed onto %r)" % (v, okp))
    if v == okp:
        errs.append("public refusal case project %r equals the public ok project" % v)
if "{ ...ok, project: '-' }" not in text:
    errs.append("the near miss project '-' is not in the public file")
elif not SLUG.match("-"):
    errs.append("the near miss '-' fails the slug rule")
print("\n".join(errs) if errs else "ok project %r; refused %r" % (okp, refused))
sys.exit(1 if errs else 0)
PY
  rc=$?
  if [ "$rc" = 0 ]; then ok; else bad "2 public L2 project cases: $(cat "$T/rule.out")"; fi
else
  bad "2 no patched public text to check"
fi

# 3. node --test of the patched public file
command -v node >/dev/null || { bad "3 node is not on PATH"; echo "$NAME: $PASS pass, $FAIL fail, $SKIP skip"; exit 1; }
if [ ! -s "$T/public.js" ]; then
  bad "3 no patched public text to run"
else
  mkdir -p "$T/tree"
  (cd "$DIR" && tar --exclude=node_modules -cf - worker/jobs catalog bin config agent-core) | tar -xf - -C "$T/tree"
  cp "$T/public.js" "$T/tree/$REL"
  NM=""
  if [ -d "$DIR/worker/jobs/node_modules" ]; then NM="$DIR/worker/jobs/node_modules"
  elif [ -d "${CI_NODE_BAKED_ROOT:-/opt/ci/node}/worker/jobs/node_modules" ]; then
    NM="${CI_NODE_BAKED_ROOT:-/opt/ci/node}/worker/jobs/node_modules"
  fi
  [ -n "$NM" ] && ln -s "$NM" "$T/tree/worker/jobs/node_modules"
  if ! bash "$T/tree/bin/compose-test-catalogs.sh" > "$T/compose.out" 2>&1; then
    bad "3 compose-test-catalogs failed: $(tail -5 "$T/compose.out")"
  else
    (cd "$T/tree/worker/jobs" && node --test test/lane-starts.bh-10421.test.js) > "$T/node.out" 2>&1; rc=$?
    if [ "$rc" = 0 ] && grep -Eq '^# fail 0$' "$T/node.out"; then ok; else
      bad "3 node --test of the public file exited $rc:
$(grep -E '^not ok|^# (pass|fail)' "$T/node.out")
$(tail -30 "$T/node.out")"
    fi
  fi
fi

echo "$NAME: $PASS pass, $FAIL fail, $SKIP skip"
[ "$FAIL" = 0 ]
