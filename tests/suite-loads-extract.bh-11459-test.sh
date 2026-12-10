#!/bin/bash
# tests/suite-loads-extract.bh-11459-test.sh — BH-11459 (C0): bin/suite-loads.sh
# extract reads the files a suite really loaded out of its xtrace, and
# bin/test-trace-safety.sh --loads writes them per suite without changing a
# verdict. Every trace here is a REAL one: the fixtures run under the runner's
# own trace shape (BASH_ENV that sets PS4='+ ${BASH_SOURCE-}:${LINENO}|${PWD}| ',
# BASH_XTRACEFD=199, set -x), in a scratch git repo.
#   A1  a hub that sources a.sh, b.sh and c.sh and calls one function of a.sh
#       lists the suite, the hub and all three libs
#   A2  a hub that sources a.sh on demand inside the one function it calls
#       lists a.sh and not b.sh or c.sh
#   B   must count: `.` relative to the cwd, `builtin source` of a quoted path
#       with a space, a source inside a function and inside $( ), a scratch
#       copy /tmp/…/bin/lib/x.sh (its repo suffix), a relative source after a cd
#   C   must not count: echo 'source …', grep source <lib>, a function called
#       source_thing <lib>, a file outside the repo with no repo suffix, a
#       sourced untracked file
#   D   holes: env -i … bash <script> is @closure (also past the 16-token cap),
#       BASH_ENV=… bash <script> and env -u BASH_ENV are @closure, a bare
#       BASH_ENV= statement is @partial bash-env,
#       sh -c is @partial sh, set +x is @partial set+x, env -u OTHER bash
#       <script> is a plain row and no hole
#   E   bin/test-trace-safety.sh --gate --loads writes `<suite>\t<row>` rows;
#       its verdict lines and rc equal a run without --loads; without --loads
#       no rows file is written; a missing extractor is @partial extract-failed
# Run: HARNESS_TEST_SANDBOX=1 bash tests/suite-loads-extract.bh-11459-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SL="$DIR/bin/suite-loads.sh"
RUNNER="$DIR/bin/test-trace-safety.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
has_line() { grep -qxF -- "$1" <<<"$2"; }
if [ "$(id -u)" -eq 0 ]; then export HARNESS_TEST_SANDBOX=1; fi
command -v git >/dev/null 2>&1 || { echo "FAIL: git is not on PATH"; exit 1; }

R="$T/r"
mkdir -p "$R/bin/lib" "$R/tests" "$T/fx" "$T/s/bin/lib"
cat > "$R/bin/lib/a.sh" <<'EOF'
a_fn() { echo a; }
EOF
cat > "$R/bin/lib/b.sh" <<'EOF'
b_fn() { echo b; }
EOF
cat > "$R/bin/lib/c.sh" <<'EOF'
c_fn() { echo c; }
EOF
cat > "$R/bin/lib/e f.sh" <<'EOF'
ef_fn() { :; }
EOF
for n in g h i j k; do printf '%s_fn() { :; }\n' "$n" > "$R/bin/lib/$n.sh"; done
cat > "$R/bin/hub.sh" <<'EOF'
#!/bin/bash
D="$(cd "$(dirname "$0")" && pwd)"
. "$D/lib/a.sh"
. "$D/lib/b.sh"
. "$D/lib/c.sh"
a_fn
EOF
cat > "$R/bin/hub2.sh" <<'EOF'
#!/bin/bash
D="$(cd "$(dirname "$0")" && pwd)"
want_a() { . "$D/lib/a.sh"; a_fn; }
unused_b() { . "$D/lib/b.sh"; . "$D/lib/c.sh"; }
want_a
EOF
printf '#!/bin/bash\necho x\n' > "$R/bin/x.sh"
printf '#!/bin/bash\necho y\n' > "$R/bin/y.sh"
printf '#!/bin/bash\necho z\n' > "$R/bin/z.sh"
printf '#!/bin/bash\nexit 0\n' > "$R/tests/hub-test.sh"
( cd "$R" && git init -q . && git add -A ) || { echo "FAIL: cannot make the scratch repo"; exit 1; }
# Not tracked: added after `git add`.
printf 'u_fn() { :; }\n' > "$R/bin/lib/untracked.sh"
# Outside the repo: no repo suffix; and a scratch copy whose suffix is bin/lib/g.sh.
printf 'zz_fn() { :; }\n' > "$T/fx/zz.sh"
# scratch-closure-allow: copies a fixture this suite wrote into its own scratch repo ($R/bin/lib/g.sh), not a real bin/lib file
cp "$R/bin/lib/g.sh" "$T/s/bin/lib/g.sh"

# The runner's trace shape, verbatim from bin/test-trace-safety.sh.
cat > "$T/trace-env.sh" <<'EOF'
case "$-" in
  *x*) ;;
  *) if { true >&199; } 2>/dev/null; then
       PS4='+ ${BASH_SOURCE-}:${LINENO}|${PWD}| '
       BASH_XTRACEFD=199
       set -x
     fi ;;
esac
EOF
# traced <name> — run $R/tests/<name> the way the runner does; the trace is $T/<name>.trace.
traced() {
  git -C "$R" add "tests/$1" || bad "cannot track tests/$1"
  ( cd "$R" && env BASH_ENV="$T/trace-env.sh" bash "$R/tests/$1" 199>"$T/$1.trace" ) >/dev/null 2>&1 </dev/null
}
rows_of() { "$SL" extract "$T/$1.trace" "$R"; }

# ── A1 ──────────────────────────────────────────────────────────────────────
printf '#!/bin/bash\nbash bin/hub.sh\n' > "$R/tests/a1-test.sh"
traced a1-test.sh
OUT=$(rows_of a1-test.sh); rc=$?
[ "$rc" -eq 0 ] && ok || bad "A1 extract rc=$rc"
for p in tests/a1-test.sh bin/hub.sh bin/lib/a.sh bin/lib/b.sh bin/lib/c.sh; do
  has_line "$p" "$OUT" && ok || bad "A1 the rows miss $p: $OUT"
done
[ "$(grep -c . <<<"$OUT")" = 5 ] && ok || bad "A1 exactly 5 rows expected, got: $OUT"

# ── A2 ──────────────────────────────────────────────────────────────────────
printf '#!/bin/bash\nbash bin/hub2.sh\n' > "$R/tests/a2-test.sh"
traced a2-test.sh
OUT=$(rows_of a2-test.sh)
has_line bin/lib/a.sh "$OUT" && ok || bad "A2 the on-demand a.sh is missing: $OUT"
has_line bin/hub2.sh "$OUT" && ok || bad "A2 the hub is missing: $OUT"
for p in bin/lib/b.sh bin/lib/c.sh; do
  has_line "$p" "$OUT" && bad "A2 $p was never loaded but is a row: $OUT" || ok
done

# ── B ───────────────────────────────────────────────────────────────────────
cat > "$R/tests/b-test.sh" <<EOF
#!/bin/bash
. bin/lib/b.sh
builtin source '$R/bin/lib/e f.sh'
inner() { source bin/lib/h.sh; }
inner
x=\$(. bin/lib/i.sh; echo hi)
source $T/s/bin/lib/g.sh
cd bin && . lib/j.sh && cd ..
EOF
traced b-test.sh
OUT=$(rows_of b-test.sh)
for p in bin/lib/b.sh "bin/lib/e f.sh" bin/lib/h.sh bin/lib/i.sh bin/lib/g.sh bin/lib/j.sh tests/b-test.sh; do
  has_line "$p" "$OUT" && ok || bad "B must count '$p': $OUT"
done
grep -q '^@' <<<"$OUT" && bad "B no hole expected: $OUT" || ok

# ── C ───────────────────────────────────────────────────────────────────────
cat > "$R/tests/c-test.sh" <<EOF
#!/bin/bash
echo 'source bin/lib/a.sh'
grep -n source bin/lib/b.sh
source_thing() { :; }
source_thing bin/lib/c.sh
. $T/fx/zz.sh
. bin/lib/untracked.sh
printf '%s\n' bin/lib/k.sh
EOF
traced c-test.sh
OUT=$(rows_of c-test.sh)
[ "$OUT" = "tests/c-test.sh" ] && ok || bad "C only the suite itself may be a row, got: $OUT"

# ── D ───────────────────────────────────────────────────────────────────────
cat > "$R/tests/d1-test.sh" <<'EOF'
#!/bin/bash
env -i PATH="$PATH" bash bin/x.sh
EOF
cat > "$R/tests/d2-test.sh" <<'EOF'
#!/bin/bash
env -u BASH_ENV bash bin/y.sh
EOF
cat > "$R/tests/d3-test.sh" <<'EOF'
#!/bin/bash
sh -c 'true'
EOF
cat > "$R/tests/d4-test.sh" <<'EOF'
#!/bin/bash
set +x
. bin/lib/k.sh
EOF
cat > "$R/tests/d5-test.sh" <<'EOF'
#!/bin/bash
env -u HARNESS bash bin/z.sh
EOF
for t in d1 d2 d3 d4 d5; do traced "$t-test.sh"; done
OUT=$(rows_of d1-test.sh)
has_line "@closure	bin/x.sh" "$OUT" && ok || bad "D env -i … bash bin/x.sh must be @closure bin/x.sh: $OUT"
has_line bin/x.sh "$OUT" && bad "D the untraced child is not a plain row: $OUT" || ok
OUT=$(rows_of d2-test.sh)
has_line "@closure	bin/y.sh" "$OUT" && ok || bad "D env -u BASH_ENV must be @closure bin/y.sh: $OUT"
OUT=$(rows_of d3-test.sh)
has_line "@partial	sh" "$OUT" && ok || bad "D sh -c must be @partial sh: $OUT"
OUT=$(rows_of d4-test.sh)
has_line "@partial	set+x" "$OUT" && ok || bad "D set +x must be @partial set+x: $OUT"
OUT=$(rows_of d5-test.sh)
has_line bin/z.sh "$OUT" && ok || bad "D env -u HARNESS keeps the child traced, bin/z.sh is a row: $OUT"
grep -q '^@' <<<"$OUT" && bad "D env -u HARNESS is no hole: $OUT" || ok
# The order: paths, then @closure, then @partial.
printf '#!/bin/bash\nsh -c true\nenv -i bash bin/x.sh\n. bin/lib/a.sh\n' > "$R/tests/d6-test.sh"
traced d6-test.sh
OUT=$(rows_of d6-test.sh)
[ "$OUT" = "$(printf 'bin/lib/a.sh\ntests/d6-test.sh\n@closure\tbin/x.sh\n@partial\tsh')" ] && ok || bad "D order: $OUT"
# A NAME=value prefix in front of the command (BASH_ENV= is a hole), a hole
# whose script is past the first 16 tokens of the line, and a long assignment
# whose value holds verbs and dots: no row.
cat > "$R/tests/d7-test.sh" <<'EOF'
#!/bin/bash
BASH_ENV=/dev/null bash bin/y.sh
env -i A=1 B=2 C=3 D=4 E=5 F=6 G=7 H=8 I=9 J=10 K=11 L=12 M=13 N=14 O=15 P=16 bash bin/z.sh
x='a. b source bin/lib/k.sh sh bash env -i bin/x.sh'
EOF
cat > "$R/tests/d8-test.sh" <<'EOF'
#!/bin/bash
BASH_ENV=/dev/null
. bin/lib/k.sh
EOF
traced d7-test.sh
OUT=$(rows_of d7-test.sh)
[ "$OUT" = "$(printf 'tests/d7-test.sh\n@closure\tbin/y.sh\n@closure\tbin/z.sh')" ] && ok || bad "D7 assignment prefix, past-cap hole, verbs in a value: $OUT"
# A BASH_ENV= statement with no command after it changes every later child.
traced d8-test.sh
OUT=$(rows_of d8-test.sh)
[ "$OUT" = "$(printf 'bin/lib/k.sh\ntests/d8-test.sh\n@partial\tbash-env')" ] && ok || bad "D8 a bare BASH_ENV= is @partial bash-env: $OUT"
# The same as the last traced line of the suite.
printf '#!/bin/bash\n. bin/lib/k.sh\nBASH_ENV=/dev/null\n' > "$R/tests/d9-test.sh"
traced d9-test.sh
OUT=$(rows_of d9-test.sh)
[ "$OUT" = "$(printf 'bin/lib/k.sh\ntests/d9-test.sh\n@partial\tbash-env')" ] && ok || bad "D9 a bare BASH_ENV= on the last line is @partial bash-env: $OUT"

# Bad arguments are rc 2, never an empty success.
"$SL" extract "$T/none.trace" "$R" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && ok || bad "D an unreadable trace must be rc 2, got $rc"
"$SL" extract "$T/d6-test.sh.trace" "$T/fx" >/dev/null 2>&1; rc=$?
[ "$rc" -eq 2 ] && ok || bad "D a root that is no git checkout must be rc 2, got $rc"

# ── E ───────────────────────────────────────────────────────────────────────
if ! command -v timeout >/dev/null 2>&1; then
  [ -n "${CI:-}" ] && { echo "FAIL: no timeout(1) on a CI runner"; exit 1; }
  echo "suite-loads-extract: no timeout(1) — E skipped on this dev machine"
else
  E="$T/e"
  mkdir -p "$E/bin/lib" "$E/tests"
  # scratch-closure-allow: copies a fixture this suite wrote into its own scratch repo ($R/bin/lib/a.sh), not a real bin/lib file
  cp "$R/bin/lib/a.sh" "$E/bin/lib/a.sh"
  printf '#!/bin/bash\n. bin/lib/a.sh\na_fn >/dev/null\n' > "$E/tests/fx-test.sh"
  printf '#!/bin/bash\nexit 3\n' > "$E/tests/red-test.sh"
  ( cd "$E" && git init -q . && git add -A )
  printf 'tests/fx-test.sh\ntests/red-test.sh\n' > "$T/only.txt"
  OUT1=$(TMPDIR="$T" "$RUNNER" --gate --loads "$T/loads.tsv" --only-file "$T/only.txt" "$E" 2>&1); rc1=$?
  OUT0=$(TMPDIR="$T" "$RUNNER" --gate --only-file "$T/only.txt" "$E" 2>&1); rc0=$?
  LOADS=$(cat "$T/loads.tsv" 2>/dev/null)
  has_line "tests/fx-test.sh	bin/lib/a.sh" "$LOADS" && ok || bad "E the rows file misses fx-test.sh -> bin/lib/a.sh: $LOADS"
  has_line "tests/red-test.sh	tests/red-test.sh" "$LOADS" && ok || bad "E a red suite is recorded too: $LOADS"
  [ "$rc1" = "$rc0" ] && [ "$rc1" = 1 ] && ok || bad "E rc with --loads $rc1, without $rc0 (both must be 1: red-test fails)"
  V1=$(grep -E '^(---|GATE:|TRACE:|EXIT|HIT)' <<<"$OUT1" | sed 's/ [0-9]*s$//')
  V0=$(grep -E '^(---|GATE:|TRACE:|EXIT|HIT)' <<<"$OUT0" | sed 's/ [0-9]*s$//')
  [ -n "$V1" ] && [ "$V1" = "$V0" ] && ok || bad "E the verdict lines differ with --loads: [$V1] vs [$V0]"
  # A runner copy with no extractor beside it: the suite is @partial
  # extract-failed and its verdict still stands.
  mkdir -p "$T/lone"
  cp "$RUNNER" "$T/lone/test-trace-safety.sh"
  printf 'tests/fx-test.sh\n' > "$T/only1.txt"
  OUT2=$(TMPDIR="$T" "$T/lone/test-trace-safety.sh" --gate --loads "$T/loads2.tsv" --only-file "$T/only1.txt" "$E" 2>&1); rc2=$?
  [ "$rc2" = 0 ] && ok || bad "E a failed extract must not change the verdict, rc=$rc2: $OUT2"
  has_line "tests/fx-test.sh	@partial	extract-failed" "$(cat "$T/loads2.tsv" 2>/dev/null)" && ok \
    || bad "E a failed extract must be @partial extract-failed: $(cat "$T/loads2.tsv" 2>/dev/null)"
  # --loads is only meaningful with --gate, like --timings.
  OUT3=$(TMPDIR="$T" "$RUNNER" --loads "$T/loads3.tsv" --only-file "$T/only1.txt" "$E" 2>&1); rc3=$?
  [ "$rc3" = 2 ] && ok || bad "E --loads without --gate must be rc 2, got $rc3: $OUT3"
fi

echo "suite-loads-extract: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
