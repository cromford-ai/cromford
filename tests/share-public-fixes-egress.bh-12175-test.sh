#!/usr/bin/env bash
# tests/share-public-fixes-egress.bh-12175-test.sh — the public tree's copy of
# worker/jobs/test/egress-seed.bh-4492.test.js passes (BH-12175).
#
# The qa egress row covers two fleet.conf hosts through its Vercel wildcard.
# The publish rewrite maps both hosts to a `.example` placeholder, which that
# wildcard does not cover, so S4 was red in the public copy only. One
# `wildcard` row in bin/share/public_test_fixes.py names both placeholders.
#
#   C1  every PATCHES row for the files in the small public tree applies (the
#       sanitize.main() rule), exactly 1 row targets the egress seed file, and
#       its anchor occurs once before the patch
#   C2  the public qa row covers every host of the public fleet.conf. Near
#       misses: without the row both placeholders are missing, with only the
#       first one named the second is missing, and an unknown host is missing
#   C3  node --test of the public file reports `# fail 0`, and S4 ran
#   C4  red proof: the same run without the row fails S4 on the first host
#
# hub-load: S3 of the public test reads the text of bin/agent-call.sh; this suite copies it and never runs it
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 tests/share-public-fixes-egress.bh-12175-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
NAME=share-public-fixes-egress.bh-12175-test

if [ ! -f "$DIR/bin/share/sanitize.py" ]; then
  echo "SKIP: bin/share/ is not in this tree (the public mirror)"
  echo "$NAME: 0 pass, 0 fail, 1 skip"
  exit 0
fi

# One process does the rewrite (about 20 s): $T/public has every row, $T/nofix
# is the same tree with the egress seed file as the rewrite alone leaves it.
# It writes the errors of C1 and C2 to $T/c1.err and $T/c2.err.
python3 -I -B - "$DIR" "$T" > "$T/build.out" 2>&1 <<'PY'
import glob, os, re, shutil, sys
root, t = sys.argv[1:3]
sys.path.insert(0, root + "/bin/share")
import sanitize
SEED = "worker/jobs/schema.d/202612301124-bh-11957-egress-seeds.sql"
rels = ["fleet.conf", "bin/agent-call.sh", "worker/jobs/package.json",
        "worker/jobs/test/egress-seed.bh-4492.test.js"]
for d in ("worker/jobs/schema.d", "worker/jobs/test/lib"):
    rels += sorted(os.path.relpath(p, root) for p in glob.glob("%s/%s/*" % (root, d))
                   if os.path.isfile(p))
tree = {}
for rel in rels:
    text = open(os.path.join(root, rel), encoding="utf-8").read()
    tree[sanitize.rewrite_path(rel)] = (
        sanitize.rewrite_js(text, sanitize.rewrite, rel)
        if rel.endswith(sanitize.JS_EXTS) else sanitize.rewrite(text))

c1, c2 = [], []
raw = tree[SEED]
seed_rows = [(old, new) for rel, old, new in sanitize.PATCHES if rel == SEED]
if len(seed_rows) != 1:
    c1.append("expected 1 row for %s, found %d" % (SEED, len(seed_rows)))
for old, _ in seed_rows:
    if raw.count(old) != 1:
        c1.append("seed anchor %r occurs %d times" % (old, raw.count(old)))
applied = 0
for rel, old, new in sanitize.PATCHES:
    if rel not in tree:
        continue
    if old not in tree[rel]:
        c1.append("patch anchor not found in %s: %r" % (rel, old[:120]))
        continue
    tree[rel] = tree[rel].replace(old, new, 1)
    applied += 1


def qa_row(sql):
    m = re.search(r"\('egress\.stage\.qa\.hosts','([^']*)'", sql)
    return m.group(1).split() if m else []


def missing(row, hosts):
    """S4's rule: a host is named, or a `*.suffix` entry covers it."""
    return [h for h in hosts if h != "github.com" and not any(
        e == h or (e.startswith("*.") and h.endswith(e[1:])) for e in row)]


fleet = []
for line in tree["fleet.conf"].splitlines():
    c = line.split()
    if len(c) > 2 and not line.startswith("#") and c[2].startswith("https://"):
        fleet.append(c[2].split("/")[2])
FIRST, SECOND = "project-7.example", "project-14.example"
qa, qa_raw = qa_row(tree[SEED]), qa_row(raw)
if not qa or not qa_raw:
    c2.append("no qa row found")
for h in (FIRST, SECOND, "project-5.example", "os.example.com"):
    if h not in fleet:
        c2.append("the public fleet.conf has no host %s" % h)
for what, row, hosts, want in (
        ("with the row", qa, fleet, []),
        ("unknown host", qa, ["project-99.example"], ["project-99.example"]),
        ("without the row", qa_raw, fleet, [FIRST, SECOND]),
        ("only the first host named", qa_raw + [FIRST], fleet, [SECOND])):
    got = missing(row, hosts)
    if sorted(set(got)) != sorted(want):
        c2.append("%s: missing %r, expected %r" % (what, got, want))

for rel, text in tree.items():
    p = os.path.join(t, "public", rel)
    os.makedirs(os.path.dirname(p), exist_ok=True)
    open(p, "w", encoding="utf-8").write(text)
shutil.copytree(t + "/public", t + "/nofix")
open(os.path.join(t, "nofix", SEED), "w", encoding="utf-8").write(raw)
open(t + "/c1.err", "w").write("\n".join(c1))
open(t + "/c2.err", "w").write("\n".join(c2))
print("files: %d, rows applied: %d, fleet hosts: %d" % (len(tree), applied, len(fleet)))
PY
rc=$?
if [ "$rc" != 0 ]; then
  echo "FAIL: the public tree could not be built (rc=$rc): $(cat "$T/build.out")"
  echo "$NAME: 0 pass, 4 fail, 0 skip"
  exit 1
fi
cat "$T/build.out"

if [ -s "$T/c1.err" ]; then bad "C1 PATCHES rows: $(cat "$T/c1.err")"; else ok; fi
if [ -s "$T/c2.err" ]; then bad "C2 public qa row: $(cat "$T/c2.err")"; else ok; fi

# run_node <tree> <out>: the real test file, in that tree.
run_node() {
  (cd "$1/worker/jobs" && node --test --test-reporter=tap test/egress-seed.bh-4492.test.js) > "$2" 2>&1
}
SHOW="^(not )?ok|^# (pass|fail|skipped)|error:"

run_node "$T/public" "$T/c3.out"; rc=$?
s4=$(grep -E '^ok [0-9]+ - S4: ' "$T/c3.out")
if [ "$rc" = 0 ] && grep -Eq '^# fail 0$' "$T/c3.out" && [ -n "$s4" ] && [[ "$s4" != *"# SKIP"* ]]; then ok; else
  bad "C3 node --test of the public file exited $rc:
$(grep -E "$SHOW" "$T/c3.out")"
fi

run_node "$T/nofix" "$T/c4.out"
if grep -Eq '^not ok [0-9]+ - S4: ' "$T/c4.out" && grep -Fq 'qa is missing project-7.example' "$T/c4.out"; then ok; else
  bad "C4 without the BH-12175 row, S4 did not fail (the test cannot see the defect):
$(grep -E "$SHOW" "$T/c4.out")"
fi

echo "$NAME: $PASS pass, $FAIL fail, $SKIP skip"
[ "$FAIL" = 0 ]
