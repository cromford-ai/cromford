#!/bin/bash
# tests/gh-fake-port-check.bh-11206-test.sh — BH-11206: bin/gh-fake-port-check.sh
# proves that a hand port of a suite's inline gh fake to
# tests/lib/gh-rest-stub.bh-10688.sh changes no observable result.
#
# Every case runs the real tool against a private git repo in $T: a base commit
# that holds the suites, then head edits in the working tree. The suites are
# tests/fixtures/gh-fake-port-check.bh-11206/: inline.sh (an inline gh fake),
# ported.sh (the same suite on the shared fake) and vsuite.sh (prints
# data/<name>.txt and exits data/<name>.rc, so a head can change a run's output
# without a diff in the suite). tests/lib in the repo is a link to the real
# tests/lib. No gh, no network.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
TOOL="$DIR/bin/gh-fake-port-check.sh"
CM="$DIR/bin/gh-fake-codemod.py"
FX="$DIR/tests/fixtures/gh-fake-port-check.bh-11206"
PASS=0; FAIL=0
# P1 (BH-1138): the tool must not leave bytecode in the checkout. -I ignores
# PYTHONDONTWRITEBYTECODE, so only -B stops exec_module writing bin/__pycache__.
PYC_BEFORE=$(ls "$DIR"/bin/__pycache__/gh-fake-codemod.*.pyc 2>/dev/null)
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# The tool's environment: no box harness (no settings GET), a private TMPDIR so
# a left-over base worktree dir is visible.
mkdir -p "$T/tmp"
pc() { env -u HARNESS -u H -u LANE_REGISTRY -u GH_FAKE_PORT_CHECK_TIMEOUT_S TMPDIR="$T/tmp" "$TOOL" "$@"; }

R="$T/repo"
mkdir -p "$R/tests/data" "$R/bin" "$R/docs" "$R/catalog/test-impact-learned.d" "$R/config/gh-fake.d" "$R/.harness/specs/BH-1"
ln -s "$DIR/tests/lib" "$R/tests/lib"
git -C "$R" init -q -b main
git -C "$R" config user.email fixture@example.invalid
git -C "$R" config user.name fixture

# vs <name> <base text> [base rc] — a data-driven suite tests/<name>-test.sh.
vs() {
  cp "$FX/vsuite.sh" "$R/tests/$1-test.sh"
  printf '%b' "$2" > "$R/tests/data/$1-test.txt"
  [ -n "${3:-}" ] && printf '%s\n' "$3" > "$R/tests/data/$1-test.rc"
  return 0
}
# head <name> <head text> [head rc] — the head run's data.
head_data() {
  printf '%b' "$2" > "$R/tests/data/$1-test.txt"
  if [ -n "${3:-}" ]; then printf '%s\n' "$3" > "$R/tests/data/$1-test.rc"; else rm -f "$R/tests/data/$1-test.rc"; fi
}

# ── base ────────────────────────────────────────────────────────────────────
# P cases (equal or diff)
vs p1 'PASS: a\nok 2 - b\n'
vs p2 'PASS: a\n'
vs p3 'PASS: a\nPASS: b\n'
vs p4 'PASS: a\nPASS: b\n'
vs p5 'PASS: a\nPASS: b\nRESULT: 2 passed\n'
vs p6 'FAIL: at @ROOT@/x is noted\nPASS: b\n'
vs p7 'FAIL: c\nPASS: d\n'
vs red 'PASS: a\n' 1
# verdict-line selection, one suite per line of verdicts.txt
n=0
while IFS=$'\t' read -r kind line; do
  n=$((n+1)); vs "v$n" "$line\n"; echo "$kind" > "$T/v$n.kind"; printf '%s\n' "$line" > "$T/v$n.line"
done < "$FX/verdicts.txt"
NV=$n
# D cases (dependent)
for d in d1 d2 d3 d4 d5 d6 d7; do vs "$d" 'PASS: a\n'; done
cp "$FX/vsuite.sh" "$R/tests/d8-bar-test.sh"; printf 'PASS: a\n' > "$R/tests/data/d8-bar-test.txt"
printf '#!/bin/bash\nawk %s tests/d1-test.sh > "$T/copy.sh"\n' "'1'" > "$R/tests/copier-u10-test.sh"
printf '#!/bin/bash\nbash tests/d2-test.sh\n' > "$R/bin/runner.sh"
printf 'tests/d3-test.sh\t*\n' > "$R/catalog/test-impact-learned.d/x.tsv"
printf 'tests/d4-test.sh\n' > "$R/config/gh-fake.d/bh-1.txt"
printf 'see tests/d5-test.sh\n' > "$R/.harness/specs/BH-1/plan.md"
printf 'see tests/d6-test.sh\n' > "$R/docs/x.md"
printf '# this is tests/d7-test.sh\n' >> "$R/tests/d7-test.sh"
printf '#!/bin/bash\n# runs tests/d8 and more\n' > "$R/bin/other.sh"
# A cases (assert touched) and the port itself: every one starts inline.
for a in a0 a1 a2 a3 a4 a5 r1 still; do cp "$FX/inline.sh" "$R/tests/$a-test.sh"; done
# X4 (timeout)
vs slow 'PASS: a\n'; echo 30 > "$R/tests/data/slow-test.sleep"
# K1 (default timeout)
vs k1 'PASS: a\n'; echo 1 > "$R/tests/data/k1-test.sleep"
git -C "$R" add -A && git -C "$R" commit -qm base || bad "setup: base commit"
BASE=$(git -C "$R" rev-parse HEAD)

# The fixture is what it claims: inline.sh is an inline gh fake, ported.sh not.
L=$(python3 -I "$CM" list "$FX/inline.sh" "$FX/ported.sh")
case "$L" in *"inline.sh	6	"*) ok ;; *) bad "fixture: inline.sh is not listed at line 6: $L" ;; esac
case "$L" in *ported.sh*) bad "fixture: ported.sh is still listed: $L" ;; *) ok ;; esac

# ── head ────────────────────────────────────────────────────────────────────
head_data p2 'PASS: a\n' 1
head_data p3 'PASS: a\nPASS: b\nPASS: c\n'
head_data p4 'PASS: b\nPASS: a\n'
head_data p5 'nothing to see\n'
head_data p7 'PASS: c\nPASS: d\n'
for i in $(seq 1 "$NV"); do head_data "v$i" ''; done
for a in a0 a1 a2 a3 a4 r1; do cp "$FX/ported.sh" "$R/tests/$a-test.sh"; done
# A1: an assertion line removed (line 16 of the base).
sed -i '/A2 tool runs/d' "$R/tests/a1-test.sh"
# A2: an assertion line added.
sed -i 's/^echo "RESULT: done"$/[ "$out" = y ] \&\& echo "PASS: extra"\necho "RESULT: done"/' "$R/tests/a2-test.sh"
# A3: the chmod of another file (not the fake) changed.
sed -i 's#^chmod +x "$T/fakebin/tool"$#chmod 755 "$T/fakebin/tool"#' "$R/tests/a3-test.sh"
# A4: the line one after the heredoc terminator (base line 10) removed.
sed -i '/^export PATH=/d' "$R/tests/a4-test.sh"
# A5: the port with a comment, a blank line and a ghfake_route continued over
# a backslash and over an open single quote.
{
  sed -n '1,7p' "$FX/ported.sh"
  printf '# the shared fake answers every call with []\n\n'
  printf 'ghfake_route "$T/fakebin/gh" %s \\\n  --out %s\n' "'api repos/o/r/issues*'" "'[]'"
  printf 'ghfake_route "$T/fakebin/gh" %s --out %s\n' "'nothing*'" "'line one"
  printf 'line two'"'"'\n'
  sed -n '8,$p' "$FX/ported.sh"
} > "$R/tests/a5-test.sh"
# MISSING-BASE: a suite that is new at head.
cp "$FX/vsuite.sh" "$R/tests/new-test.sh"

ALL="p1 p2 p3 p4 p5 p6 p7 red d1 d2 d3 d4 d5 d6 d7 a0 a1 a2 a3 a4 a5 still"
ARGS=()
for s in $ALL; do ARGS+=("tests/$s-test.sh"); done
for i in $(seq 1 "$NV"); do ARGS+=("tests/v$i-test.sh"); done
ARGS+=("tests/d8-bar-test.sh" "tests/new-test.sh")
(cd "$R" && pc --base "$BASE" "${ARGS[@]}") > "$T/all.out" 2> "$T/all.err"; RC=$?
OUT=$(cat "$T/all.out")
has() { # <case> <exact line>
  local s; s=$(awk '{print $2}' <<<"$2")
  grep -qxF -- "$2" <<<"$OUT" && ok || bad "$1: want '$2', got: $(awk -v s="$s" '$2 == s || $1 == "port-check:"' <<<"$OUT" | head -1)"
}
row() { awk -v s="$1" '$2 == s' <<<"$OUT"; }

# X2: one or more not EQUAL → exit 1.
[ "$RC" = 1 ] && ok || bad "X2: rc $RC, want 1 ($(cat "$T/all.err"))"
# P1..P7
has P1 "EQUAL          tests/p1-test.sh rc=0 lines=2"
has P2 "DIFF           tests/p2-test.sh rc=0 | rc=1"
has P3 "DIFF           tests/p3-test.sh <none> | PASS: c"
has P4 "DIFF           tests/p4-test.sh PASS: a | PASS: b"
has P5 "DIFF           tests/p5-test.sh PASS: a | <none>"
has P6 "EQUAL          tests/p6-test.sh rc=0 lines=2"
has P7 "DIFF           tests/p7-test.sh FAIL: c | PASS: c"
has RED "RED-BASE       tests/red-test.sh rc=1"
# verdict-line selection: a selected line dropped at head is a DIFF; a line
# that is not a verdict line dropped at head changes nothing.
for i in $(seq 1 "$NV"); do
  k=$(cat "$T/v$i.kind"); l=$(cat "$T/v$i.line"); r=$(row "tests/v$i-test.sh")
  case "$k" in
    select) [ "$r" = "DIFF           tests/v$i-test.sh $l | <none>" ] && ok || bad "verdicts: '$l' must be a verdict line, got: $r" ;;
    skip)   [ "$r" = "EQUAL          tests/v$i-test.sh rc=0 lines=0" ] && ok || bad "verdicts: '$l' must not be a verdict line, got: $r" ;;
  esac
done
# D1..D8
has D1 "DEPENDENT      tests/d1-test.sh tests/copier-u10-test.sh"
has D2 "DEPENDENT      tests/d2-test.sh bin/runner.sh"
has D3 "EQUAL          tests/d3-test.sh rc=0 lines=1"
has D4 "EQUAL          tests/d4-test.sh rc=0 lines=1"
has D5 "EQUAL          tests/d5-test.sh rc=0 lines=1"
has D6 "EQUAL          tests/d6-test.sh rc=0 lines=1"
has D7 "EQUAL          tests/d7-test.sh rc=0 lines=1"
has D8 "EQUAL          tests/d8-bar-test.sh rc=0 lines=1"
# A0..A5: the clean port is EQUAL (the converted suite prints the same pass
# lines); every edit outside the fake is ASSERT-TOUCHED at its line.
has A0 "EQUAL          tests/a0-test.sh rc=0 lines=3"
has A1 "ASSERT-TOUCHED tests/a1-test.sh 16 tool && echo \"PASS: A2 tool runs\" || echo \"FAIL: A2 tool\""
has A2 "ASSERT-TOUCHED tests/a2-test.sh 15 [ \"\$out\" = y ] && echo \"PASS: extra\""
has A3 "ASSERT-TOUCHED tests/a3-test.sh 13 chmod +x \"\$T/fakebin/tool\""
has A4 "ASSERT-TOUCHED tests/a4-test.sh 10 export PATH=\"\$T/fakebin:\$PATH\""
has A5 "EQUAL          tests/a5-test.sh rc=0 lines=3"
has STILL "STILL-INLINE   tests/still-test.sh 6"
has MISSING "MISSING-BASE   tests/new-test.sh"
NALL=$(( $(wc -w <<<"$ALL") + NV + 2 ))
NEQ=$(grep -c '^EQUAL ' <<<"$OUT")
has SUMMARY "port-check: $NEQ equal of $NALL"
[ "$(grep -c '' <<<"$OUT")" = $((NALL + 1)) ] && ok || bad "X2: want one line per suite plus the summary, got $(grep -c '' <<<"$OUT") lines"

# X1: every suite EQUAL → exit 0, and no worktree and no temp dir left.
(cd "$R" && pc --base "$BASE" tests/p1-test.sh tests/a0-test.sh) > "$T/x1.out" 2>&1; RC=$?
[ "$RC" = 0 ] && ok || bad "X1: rc $RC, want 0: $(cat "$T/x1.out")"
grep -qxF "port-check: 2 equal of 2" "$T/x1.out" && ok || bad "X1: summary: $(cat "$T/x1.out")"
[ "$(git -C "$R" worktree list --porcelain | grep -c '^worktree ')" = 1 ] && ok || bad "X1: a base worktree is left: $(git -C "$R" worktree list)"
[ -z "$(ls -A "$T/tmp")" ] && ok || bad "X1: a temp dir is left: $(ls -A "$T/tmp")"
# --root and an absolute suite path inside it give the same answer from anywhere.
(cd "$T" && pc --base "$BASE" --root "$R" "$R/tests/p1-test.sh") > "$T/x1b.out" 2>&1; RC=$?
[ "$RC" = 0 ] && grep -qxF "EQUAL          tests/p1-test.sh rc=0 lines=2" "$T/x1b.out" && ok || bad "X1b: --root: rc $RC: $(cat "$T/x1b.out")"

# X3: a bad argument or no base → exit 2, nothing created.
(cd "$R" && pc --base nosuchref tests/p1-test.sh) > "$T/x3.out" 2>&1; RC=$?
[ "$RC" = 2 ] && grep -qxF "port-check: no base" "$T/x3.out" && ok || bad "X3: rc $RC: $(cat "$T/x3.out")"
(cd "$R" && pc --base "$BASE" tests/nosuch-test.sh) > "$T/x3b.out" 2>&1; RC=$?
[ "$RC" = 2 ] && grep -qF "no such suite tests/nosuch-test.sh" "$T/x3b.out" && ok || bad "X3b: rc $RC: $(cat "$T/x3b.out")"
(cd "$R" && pc --base "$BASE") > "$T/x3c.out" 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "X3c: no suite: rc $RC"
(cd "$R" && pc --bogus tests/p1-test.sh) > "$T/x3d.out" 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "X3d: unknown option: rc $RC"
(cd "$R" && GH_FAKE_PORT_CHECK_TIMEOUT_S=5 TMPDIR="$T/tmp" env -u HARNESS -u H "$TOOL" --base "$BASE" tests/p1-test.sh) > "$T/x3e.out" 2>&1; RC=$?
[ "$RC" = 2 ] && grep -qF "outside 10..3600" "$T/x3e.out" && ok || bad "X3e: timeout 5: rc $RC: $(cat "$T/x3e.out")"
(cd "$R" && GH_FAKE_PORT_CHECK_TIMEOUT_S=abc TMPDIR="$T/tmp" env -u HARNESS -u H "$TOOL" --base "$BASE" tests/p1-test.sh) > "$T/x3f.out" 2>&1; RC=$?
[ "$RC" = 2 ] && grep -qF "not a whole number" "$T/x3f.out" && ok || bad "X3f: timeout abc: rc $RC: $(cat "$T/x3f.out")"
[ "$(git -C "$R" worktree list --porcelain | grep -c '^worktree ')" = 1 ] && [ -z "$(ls -A "$T/tmp")" ] && ok || bad "X3: something was created"

# X4: a run past the timeout counts with rc 124 (a base run → RED-BASE).
(cd "$R" && GH_FAKE_PORT_CHECK_TIMEOUT_S=10 TMPDIR="$T/tmp" env -u HARNESS -u H "$TOOL" --base "$BASE" tests/slow-test.sh) > "$T/x4.out" 2>&1; RC=$?
[ "$RC" = 1 ] && grep -qxF "RED-BASE       tests/slow-test.sh rc=124" "$T/x4.out" && ok || bad "X4: rc $RC: $(cat "$T/x4.out")"

# S1: three suites, one DIFF → exit 1 and `2 equal of 3`.
(cd "$R" && pc --base "$BASE" tests/p1-test.sh tests/p3-test.sh tests/d3-test.sh) > "$T/s1.out" 2>/dev/null; RC=$?
[ "$RC" = 1 ] && grep -qxF "port-check: 2 equal of 3" "$T/s1.out" && ok || bad "S1: rc $RC: $(cat "$T/s1.out")"

# R1: a port child's batch file is read the same by the codemod's report and by
# the port check.
printf 'tests/r1-test.sh\n' > "$R/config/gh-fake.d/bh-r1.txt"
python3 -I "$CM" report --root "$R" --batch "$R/config/gh-fake.d/bh-r1.txt" > "$T/r1.report" 2>&1; RC=$?
[ "$RC" = 0 ] && grep -qF "TEST-CHANGE: tests/r1-test.sh:" "$T/r1.report" && grep -qxF "converted (batch files): 1" "$T/r1.report" \
  && ok || bad "R1: report rc $RC: $(cat "$T/r1.report")"
(cd "$R" && pc --base "$BASE" $(cat "$R/config/gh-fake.d/bh-r1.txt")) > "$T/r1.out" 2>/dev/null; RC=$?
[ "$RC" = 0 ] && grep -qxF "EQUAL          tests/r1-test.sh rc=0 lines=3" "$T/r1.out" && ok || bad "R1: port-check rc $RC: $(cat "$T/r1.out")"

# K1: no env and no registry → the 600 s fallback, and the suite runs.
(cd "$R" && pc --base "$BASE" tests/k1-test.sh) > "$T/k1.out" 2> "$T/k1.err"; RC=$?
[ "$RC" = 0 ] && grep -qxF "EQUAL          tests/k1-test.sh rc=0 lines=1" "$T/k1.out" && ok || bad "K1: rc $RC: $(cat "$T/k1.out" "$T/k1.err")"
grep -qF "timeout 600s" "$T/k1.err" && ok || bad "K1: the fallback is not 600: $(cat "$T/k1.err")"
grep -qF 'TIMEOUT_S=${GH_FAKE_PORT_CHECK_TIMEOUT_S:-600}' "$TOOL" && ok || bad "K1: the fallback read is gone"
grep -qF '# The per-suite timeout. Row: catalog/lanes.d/_lib.gh-fake-port-check.json,' "$TOOL" && ok || bad "K1: the comment that names the row is gone"
# K2: a settings row reaches the tool through lib_env_apply (no GET: the cache
# is fresh).
REG="$T/lanes.json"
"$DIR/bin/lanes-build.sh" --root "$DIR" --to "$REG" >/dev/null 2>&1 || bad "K2: lanes-build.sh could not compose the registry"
mkdir -p "$T/h/state"
jq -n --argjson fa "$(date -u +%s)" '{fetched_at:$fa,values:{"lib.gh-fake-port-check.gh_fake_port_check_timeout_s":"45"},seeded:{}}' > "$T/h/state/settings-cache.json"
(cd "$R" && env -u GH_FAKE_PORT_CHECK_TIMEOUT_S HARNESS="$T/h" LANE_REGISTRY="$REG" JOBS_URL='' TMPDIR="$T/tmp" "$TOOL" --base "$BASE" tests/p1-test.sh) > "$T/k2.out" 2> "$T/k2.err"; RC=$?
[ "$RC" = 0 ] && grep -qF "timeout 45s" "$T/k2.err" && ok || bad "K2: the settings row did not apply: rc $RC: $(cat "$T/k2.err")"

if [ -z "$PYC_BEFORE" ]; then
  PYC_AFTER=$(ls "$DIR"/bin/__pycache__/gh-fake-codemod.*.pyc 2>/dev/null)
  [ -z "$PYC_AFTER" ] && ok || bad "P1: the tool wrote bytecode into the checkout: $PYC_AFTER"
fi

echo "gh-fake-port-check: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
