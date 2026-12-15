#!/bin/bash
# tests/suite-break-sample.bh-11172-test.sh — BH-11172 (BH-10689.2): the 5%
# break-it sample. bin/suite-break-sample.sh picks a seeded sample of
# tests/*.sh, breaks the bin/ file each suite runs, runs the suite in a
# snapshot and records whether it fails.
#
#   S1  the subject rule: one fixture suite per YES and NO shape; pct 100 lists
#       exactly the YES suites with their subject and break (stem match wins)
#   S2  pick twice gives byte-equal output
#   S3  --seed a and --seed b give a different order of the same suites
#   S4  N=40 files, 30 with a subject: pct 5 gives 2 rows; pct 100 gives 30
#       rows, rc 3 and a `short: 30 of 40` line
#   S5  the classifier: every broken/baseline rc pair from the plan
#   R1  good-test: fails-as-expected, broken rc != 0, baseline rc 0
#   R2  hollow-test: passes-broken, baseline `-`
#   R3  red-test: baseline-red
#   R4  hang-test: timeout, never passes-broken
#   R5  lib-test: fails-as-expected, break `emptied (no functions)`
#   R6  budget: the first call stops with `incomplete`, the second ends it,
#       no suite has two rows
#   R7  the caller's checkout is unchanged after run
#   R8  as root a suite runs as nobody; a run-as user that does not exist is
#       could-not-run rc 1 with no row; a run-as uid 0 is refused
#   T1  table on the TSV that run wrote: header, rows, the passes-broken list,
#       the summary counts
#   T2  a picked suite with no row: rc 3, `incomplete: 1 of`, no summary
#   T3  over SUITE_BREAK_TABLE_MAX_BYTES: rc 4, empty stdout, one stderr line
#   K1  each knob at min-1 and max+1: rc 2 and a stderr line naming the knob
#   P1  the population is tests/*.sh minus the C1 pin inventory: a suite a
#       fake inventory lists is never picked, N drops by 1, the stderr line
#       says `excluded 1`; the real bin/source-pin-inventory.sh over a fixture
#       excludes its one pin suite
#   P2  an inventory that exits 1: pick rc 1, `could-not-run why=pin-inventory`,
#       empty stdout
#   P3  SUITE_BREAK_PIN_INVENTORY names a missing path: rc 1, why=pin-inventory
# Run: HARNESS_TEST_SANDBOX=1 bash tests/suite-break-sample.bh-11172-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
CLI="$DIR/bin/suite-break-sample.sh"
[ -x "$CLI" ] || { echo "FAIL: $CLI is missing or not executable"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

# The fixture repos: fixed author and dates, so a hash never moves (D60).
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
  GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
  GIT_AUTHOR_DATE="2026-12-01T00:00:00Z" GIT_COMMITTER_DATE="2026-12-01T00:00:00Z"
# The knobs come from this suite only, never from the box.
unset SUITE_BREAK_SAMPLE_PCT SUITE_BREAK_TIMEOUT_S SUITE_BREAK_BUDGET_S SUITE_BREAK_TABLE_MAX_BYTES SUITE_BREAK_RUN_AS
# The S/R/T/K cases pin the pick rules, not the C1 inventory: their inventory
# lists no pin. P1 runs the real inventory.
printf '#!/bin/bash\nexit 0\n' > "$T/inv-empty.sh"; chmod +x "$T/inv-empty.sh"
export SUITE_BREAK_PIN_INVENTORY="$T/inv-empty.sh"

commit_all() { git -C "$1" add -A && git -C "$1" -c commit.gpgsign=false commit -qm "${2:-fixture}"; }
new_repo() { mkdir -p "$1/bin/lib" "$1/tests/lib" && git -C "$1" init -q && git -C "$1" config core.hooksPath /dev/null; }
suite() { # suite <repo> <name> <body lines...>
  local r="$1" n="$2"; shift 2
  { echo '#!/bin/bash'; echo 'DIR="$(cd "$(dirname "$0")/.." && pwd)"'; printf '%s\n' "$@"; } > "$r/tests/$n"
}

# ── S1: the subject rule ─────────────────────────────────────────────────────
S1R="$T/s1"; new_repo "$S1R"
printf '#!/bin/bash\necho x\n' > "$S1R/bin/x.sh"
printf '#!/bin/bash\necho stem\n' > "$S1R/bin/stemmy.sh"
printf 'y_fn() { echo y; }\n' > "$S1R/bin/lib/y.sh"
printf 'print("z")\n' > "$S1R/bin/z.py"
printf 'console.log("w")\n' > "$S1R/bin/w.js"
printf '#!/bin/bash\necho noext\n' > "$S1R/bin/noext"
printf 'text\n' > "$S1R/bin/x.txt"
printf '{}\n' > "$S1R/bin/data.json"
mkdir -p "$S1R/tests/lib/bin"; printf '#!/bin/bash\necho t\n' > "$S1R/tests/lib/bin/t.sh"
chmod +x "$S1R/bin/x.sh" "$S1R/bin/stemmy.sh" "$S1R/bin/noext"
# YES shapes
suite "$S1R" y1-test.sh 'bash "$DIR/bin/x.sh" arg'
suite "$S1R" y2-test.sh 'H="$DIR"' 'out=$("$H/bin/x.sh" --json)'
suite "$S1R" y3-test.sh 'ROOT="$DIR"' '. "$ROOT/bin/lib/y.sh"'
suite "$S1R" y4-test.sh 'HARNESS="$DIR"' 'source "${HARNESS}/bin/lib/y.sh" || exit 1'
suite "$S1R" y5-test.sh 'S="$DIR/bin/x.sh"' 'bash "$S"'
suite "$S1R" y6-test.sh 'S="$DIR/bin/x.sh"' '"${S}" run'
suite "$S1R" y7-test.sh 'scratch_install_closure bin/x.sh "$T"'
suite "$S1R" y8-test.sh 'python3 "$DIR/bin/z.py"'
suite "$S1R" y9-test.sh 'if "$DIR/bin/noext"; then echo ran; fi'
suite "$S1R" y10-test.sh 'node "$DIR/bin/w.js"'
suite "$S1R" stemmy.bh-77-test.sh 'bash "$DIR/bin/x.sh"' 'bash "$DIR/bin/stemmy.sh"'
# NO shapes (near misses)
suite "$S1R" n1-test.sh 'grep -q foo "$DIR/bin/x.sh"'
suite "$S1R" n2-test.sh 'sed -n 1,5p "$DIR/bin/x.sh"'
suite "$S1R" n3-test.sh '# bash bin/x.sh' '  # bash "$DIR/bin/x.sh"'
suite "$S1R" n4-test.sh 'echo "run bin/x.sh"' 'echo "use: bash bin/x.sh"' 'grep -q x "$DIR/bin/x.sh" # bash bin/x.sh'
suite "$S1R" n5-test.sh 'bash "$DIR/tests/lib/bin/t.sh"'
suite "$S1R" n6-test.sh 'bash "$DIR/bin/missing.sh"'
suite "$S1R" n7-test.sh 'S="$DIR/bin/x.sh"' 'grep -q foo "$S"'
suite "$S1R" n8-test.sh 'cat "$DIR/bin/x.txt"' 'bash "$DIR/bin/x.txt"'
suite "$S1R" n9-test.sh 'bash "$DIR/bin/data.json"'
suite "$S1R" n10-test.sh '[ -x "$DIR/bin/x.sh" ] || exit 1'
suite "$S1R" n11-test.sh 'bash "$T/bin/x.sh"'
suite "$S1R" n12-test.sh 'S="$DIR/bin/x.sh"' 'S=other' 'bash "$S"'
commit_all "$S1R"

WANT_S1=$(printf '%s\n' \
  $'tests/stemmy.bh-77-test.sh\tbin/stemmy.sh\tbin/stemmy.sh: exit-0 stub' \
  $'tests/y1-test.sh\tbin/x.sh\tbin/x.sh: exit-0 stub' \
  $'tests/y10-test.sh\tbin/w.js\tbin/w.js: exit-0 stub' \
  $'tests/y2-test.sh\tbin/x.sh\tbin/x.sh: exit-0 stub' \
  $'tests/y3-test.sh\tbin/lib/y.sh\tbin/lib/y.sh: emptied (no functions)' \
  $'tests/y4-test.sh\tbin/lib/y.sh\tbin/lib/y.sh: emptied (no functions)' \
  $'tests/y5-test.sh\tbin/x.sh\tbin/x.sh: exit-0 stub' \
  $'tests/y6-test.sh\tbin/x.sh\tbin/x.sh: exit-0 stub' \
  $'tests/y7-test.sh\tbin/x.sh\tbin/x.sh: exit-0 stub' \
  $'tests/y8-test.sh\tbin/z.py\tbin/z.py: exit-0 stub' \
  $'tests/y9-test.sh\tbin/noext\tbin/noext: exit-0 stub' | LC_ALL=C sort)
OUT=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$S1R" 2>"$T/s1.err"); RC=$?
GOT=$(LC_ALL=C sort <<<"$OUT")
if [ "$GOT" = "$WANT_S1" ]; then ok "S1 pct 100 lists exactly the 11 YES suites with subject and break"
else bad "S1 subject table"; diff <(echo "$WANT_S1") <(echo "$GOT"); fi
# 23 files, 11 with a subject: the sample size is 23 at 100%, so it is short.
if [ "$RC" = 3 ] && grep -q 'short: 11 of 23' "$T/s1.err"; then ok "S1b rc 3 and short: 11 of 23"
else bad "S1b rc=$RC err=$(cat "$T/s1.err")"; fi
if grep -q 'population 23, excluded 0 source-text pins (C1 inventory), sample size 23, walked past 12 with no subject' "$T/s1.err"; then ok "S1c the stderr summary names N, the size and the walked-past count"
else bad "S1c summary: $(cat "$T/s1.err")"; fi

# ── S2: deterministic ────────────────────────────────────────────────────────
A=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$S1R" 2>/dev/null)
B=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$S1R" 2>/dev/null)
if [ -n "$A" ] && [ "$A" = "$B" ]; then ok "S2 pick twice is byte-equal"; else bad "S2 pick output moved"; fi

# ── S3 / S4: the seed and the sample size ───────────────────────────────────
S4R="$T/s4"; new_repo "$S4R"
printf '#!/bin/bash\necho ok\n' > "$S4R/bin/good.sh"
for i in $(seq 1 30); do suite "$S4R" "sub$i-test.sh" 'bash "$DIR/bin/good.sh"'; done
for i in $(seq 1 10); do suite "$S4R" "pin$i-test.sh" 'grep -q ok "$DIR/bin/good.sh"'; done
commit_all "$S4R"
OA=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$S4R" --seed a 2>/dev/null | cut -f1)
OB=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$S4R" --seed b 2>/dev/null | cut -f1)
if [ "$(wc -l <<<"$OA")" = 30 ] && [ "$OA" != "$OB" ] && [ "$(sort <<<"$OA")" = "$(sort <<<"$OB")" ]; then
  ok "S3 seed a and seed b order the same 30 suites differently"
else bad "S3 seed order: a=[$(head -3 <<<"$OA" | tr '\n' ' ')] b=[$(head -3 <<<"$OB" | tr '\n' ' ')]"; fi
O5=$(SUITE_BREAK_SAMPLE_PCT=5 "$CLI" pick --root "$S4R" 2>"$T/s4.err"); RC=$?
if [ "$RC" = 0 ] && [ "$(grep -c . <<<"$O5")" = 2 ] && ! grep -q pin <<<"$O5"; then ok "S4 N=40 at 5% is 2 rows, both with a subject"
else bad "S4 pct 5: rc=$RC rows=$(grep -c . <<<"$O5")"; fi
O100=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$S4R" 2>"$T/s4b.err"); RC=$?
if [ "$RC" = 3 ] && [ "$(grep -c . <<<"$O100")" = 30 ] && grep -q 'short: 30 of 40' "$T/s4b.err"; then ok "S4b pct 100 is 30 rows, rc 3, short: 30 of 40"
else bad "S4b rc=$RC rows=$(grep -c . <<<"$O100") err=$(cat "$T/s4b.err")"; fi

# ── S5: the classifier ──────────────────────────────────────────────────────
S5_FAIL=0
while read -r b base want; do
  got=$(SUITE_BREAK_SOURCE_ONLY=1 bash -c '. "$1"; sbs_classify "$2" "$3"' _ "$CLI" "$b" "$base")
  [ "$got" = "$want" ] || { S5_FAIL=1; echo "  S5 $b/$base: got [$got] want [$want]"; }
done <<'EOF'
1 0 fails-as-expected
2 0 fails-as-expected
0 - passes-broken
1 1 baseline-red
1 124 timeout
124 - timeout
126 - could-not-run
127 - could-not-run
1 125 could-not-run
137 - could-not-run
1 137 could-not-run
- - could-not-run
EOF
[ "$S5_FAIL" = 0 ] && ok "S5 the classifier maps all ten rc pairs" || bad "S5 classifier"

# ── R1..R5, R7, T1..T3: run and table on one fixture repo ───────────────────
RR="$T/run"; new_repo "$RR"
cp "$DIR/tests/lib/wf-hold" "$RR/tests/lib/wf-hold"
printf '#!/bin/bash\necho ok\n' > "$RR/bin/good.sh"
printf '#!/bin/bash\necho hollow\n' > "$RR/bin/hollow.sh"
printf 'helper_ok() { echo helped; }\n' > "$RR/bin/lib/helper.sh"
chmod +x "$RR/bin/good.sh" "$RR/bin/hollow.sh"
suite "$RR" good-test.sh 'out=$(bash "$DIR/bin/good.sh")' '[ "$out" = ok ] || exit 1' 'exit 0'
suite "$RR" hollow-test.sh 'bash "$DIR/bin/hollow.sh" >/dev/null' 'exit 0'
suite "$RR" red-test.sh 'bash "$DIR/bin/good.sh" >/dev/null' 'exit 1'
suite "$RR" hang-test.sh 'out=$(bash "$DIR/bin/good.sh")' '[ "$out" = ok ] && exit 0' '"$DIR/tests/lib/wf-hold" 5' 'exit 1'
suite "$RR" lib-test.sh '. "$DIR/bin/lib/helper.sh"' '[ "$(helper_ok)" = helped ] || exit 1' 'exit 0'
commit_all "$RR"
cp "$RR/bin/good.sh" "$T/good.before"
TSV="$T/run.tsv"
SUITE_BREAK_SAMPLE_PCT=100 SUITE_BREAK_TIMEOUT_S=2 "$CLI" run --root "$RR" --out "$TSV" >"$T/run.out" 2>"$T/run.err"; RC=$?
[ "$RC" = 0 ] || { bad "R0 run rc=$RC"; cat "$T/run.err"; }
row() { awk -F'\t' -v s="$1" '$1 == s' "$TSV"; }
fld() { row "$1" | cut -f"$2"; }
r=$(row tests/good-test.sh)
if [ "$(fld tests/good-test.sh 4)" = fails-as-expected ] && [ "$(fld tests/good-test.sh 5)" != 0 ] \
   && [ "$(fld tests/good-test.sh 6)" = 0 ] && [ "$(fld tests/good-test.sh 3)" = "bin/good.sh: exit-0 stub" ]; then
  ok "R1 good-test is fails-as-expected, broken rc $(fld tests/good-test.sh 5), baseline rc 0"
else bad "R1 row: [$r]"; fi
if [ "$(fld tests/hollow-test.sh 4)" = passes-broken ] && [ "$(fld tests/hollow-test.sh 5)" = 0 ] && [ "$(fld tests/hollow-test.sh 6)" = - ]; then
  ok "R2 hollow-test is passes-broken, no baseline run"
else bad "R2 row: [$(row tests/hollow-test.sh)]"; fi
if [ "$(fld tests/red-test.sh 4)" = baseline-red ] && [ "$(fld tests/red-test.sh 6)" = 1 ]; then ok "R3 red-test is baseline-red"
else bad "R3 row: [$(row tests/red-test.sh)]"; fi
if [ "$(fld tests/hang-test.sh 4)" = timeout ] && [ "$(fld tests/hang-test.sh 5)" = 124 ]; then ok "R4 hang-test is timeout (rc 124), never passes-broken"
else bad "R4 row: [$(row tests/hang-test.sh)]"; fi
if [ "$(fld tests/lib-test.sh 4)" = fails-as-expected ] && [ "$(fld tests/lib-test.sh 3)" = "bin/lib/helper.sh: emptied (no functions)" ]; then
  ok "R5 lib-test is fails-as-expected with the lib emptied"
else bad "R5 row: [$(row tests/lib-test.sh)]"; fi
if [ "$(wc -l < "$TSV")" = 5 ] && awk -F'\t' 'NF != 7 { e = 1 } END { exit e }' "$TSV"; then ok "R1b 5 rows of 7 columns"
else bad "R1b TSV shape: $(cat "$TSV")"; fi
ST=$(git -C "$RR" status --porcelain)
if [ -z "$ST" ] && cmp -s "$RR/bin/good.sh" "$T/good.before"; then ok "R7 the caller's checkout is unchanged after run"
else bad "R7 status=[$ST]"; fi

# T1: the table from the TSV run wrote
TB=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" table --root "$RR" --in "$TSV" 2>"$T/t1.err"); RC=$?
T1OK=1
[ "$RC" = 0 ] || T1OK=0
grep -qxF '| suite | break | result |' <<<"$TB" || T1OK=0
[ "$(grep -c '^| tests/' <<<"$TB")" = 5 ] || T1OK=0
grep -qxF '| tests/hollow-test.sh | bin/hollow.sh: exit-0 stub | passes-broken |' <<<"$TB" || T1OK=0
grep -qxF 'Passes with the code broken:' <<<"$TB" || T1OK=0
grep -qxF -- '- tests/hollow-test.sh (bin/hollow.sh: exit-0 stub)' <<<"$TB" || T1OK=0
grep -qxF 'suite-break-sample: 5 sampled of 5 suites (seed BH-10689, 100%), 2 fail as expected, 1 pass with the code broken, 1 baseline red, 1 timeout, 0 could-not-run' <<<"$TB" || T1OK=0
[ "$T1OK" = 1 ] && ok "T1 table: header, 5 rows, the passes-broken list, the summary 2/1/1/1/0" || { bad "T1 rc=$RC"; echo "$TB"; }

# T1b: no suite passes broken -> the list says none
grep -v hollow "$TSV" > "$T/nohollow.tsv"
printf 'tests/hollow-test.sh\tbin/hollow.sh\tbin/hollow.sh: exit-0 stub\tfails-as-expected\t1\t0\t0\n' >> "$T/nohollow.tsv"
TB=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" table --root "$RR" --in "$T/nohollow.tsv" 2>/dev/null)
if grep -qxF 'Passes with the code broken: none' <<<"$TB"; then ok "T1b an empty passes-broken list says none"
else bad "T1b: $TB"; fi

# T2: a picked suite with no row
grep -v '^tests/red-test.sh' "$TSV" > "$T/short.tsv"
TB=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" table --root "$RR" --in "$T/short.tsv" 2>"$T/t2.err"); RC=$?
if [ "$RC" = 3 ] && grep -q 'incomplete: 1 of 5 not run' "$T/t2.err" && ! grep -q 'sampled of' <<<"$TB" \
   && [ "$(grep -c '^| tests/' <<<"$TB")" = 4 ]; then ok "T2 a missing row is rc 3, incomplete: 1 of 5, no summary line"
else bad "T2 rc=$RC err=$(cat "$T/t2.err")"; fi

# T3: the byte cap
SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$S4R" 2>/dev/null \
  | awk -F'\t' -v OFS='\t' '{ print $1, $2, $3, "fails-as-expected", 1, 0, 0 }' > "$T/long.tsv"
TB=$(SUITE_BREAK_SAMPLE_PCT=100 SUITE_BREAK_TABLE_MAX_BYTES=1000 "$CLI" table --root "$S4R" --in "$T/long.tsv" 2>"$T/t3.err"); RC=$?
if [ "$RC" = 4 ] && [ -z "$TB" ] && [ "$(grep -c . "$T/t3.err")" = 1 ] && grep -q SUITE_BREAK_TABLE_MAX_BYTES "$T/t3.err"; then
  ok "T3 over the byte cap: rc 4, empty stdout, one stderr line"
else bad "T3 rc=$RC out=${#TB} bytes err=$(cat "$T/t3.err")"; fi
TB=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" table --root "$S4R" --in "$T/long.tsv" 2>/dev/null); RC=$?
if [ "$RC" = 0 ] && [ "$(grep -c '^| tests/' <<<"$TB")" = 30 ]; then ok "T3b the same table under the default cap prints 30 rows"
else bad "T3b rc=$RC"; fi

# ── R6: the budget stops a run, a second run resumes ────────────────────────
R6R="$T/r6"; new_repo "$R6R"
cp "$DIR/tests/lib/wf-hold" "$R6R/tests/lib/wf-hold"
printf '#!/bin/bash\necho ok\n' > "$R6R/bin/good.sh"
suite "$R6R" one-test.sh 'bash "$DIR/bin/good.sh" >/dev/null' 'exit 0'
suite "$R6R" two-test.sh 'bash "$DIR/bin/good.sh" >/dev/null' 'exit 0'
commit_all "$R6R"
FIRST=$(SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$R6R" 2>/dev/null | head -1 | cut -f1)
# The first suite in rank order is the slow one: 11 s, over the 10 s budget.
suite "$R6R" "${FIRST#tests/}" '"$DIR/tests/lib/wf-hold" 11' 'bash "$DIR/bin/good.sh" >/dev/null' 'exit 0'
commit_all "$R6R" slow
R6T="$T/r6.tsv"
SUITE_BREAK_SAMPLE_PCT=100 SUITE_BREAK_BUDGET_S=10 "$CLI" run --root "$R6R" --out "$R6T" 2>"$T/r6a.err"; RC=$?
if [ "$RC" = 0 ] && [ "$(wc -l < "$R6T")" = 1 ] && grep -q 'incomplete: 1 of 2 not run' "$T/r6a.err"; then
  ok "R6 the first call stops at the budget: 1 row, incomplete: 1 of 2"
else bad "R6 rc=$RC rows=$(wc -l < "$R6T" 2>/dev/null) err=$(cat "$T/r6a.err")"; fi
SUITE_BREAK_SAMPLE_PCT=100 SUITE_BREAK_BUDGET_S=10 "$CLI" run --root "$R6R" --out "$R6T" 2>"$T/r6b.err"; RC=$?
if [ "$RC" = 0 ] && [ "$(wc -l < "$R6T")" = 2 ] && [ "$(cut -f1 "$R6T" | sort -u | wc -l)" = 2 ] && ! grep -q incomplete "$T/r6b.err"; then
  ok "R6b the second call resumes: 2 rows, no suite twice"
else bad "R6b rc=$RC rows=$(wc -l < "$R6T") err=$(cat "$T/r6b.err")"; fi
SUITE_BREAK_SAMPLE_PCT=100 "$CLI" table --root "$R6R" --in "$R6T" >/dev/null 2>&1; RC=$?
[ "$RC" = 0 ] && ok "R6c table on the resumed TSV is complete (rc 0)" || bad "R6c table rc=$RC"

# ── R8: never as root ───────────────────────────────────────────────────────
R8R="$T/r8"; new_repo "$R8R"
printf '#!/bin/bash\necho ok\n' > "$R8R/bin/good.sh"
suite "$R8R" who-test.sh 'out=$(bash "$DIR/bin/good.sh")' '[ "$out" = ok ] || exit 1' '[ "$(id -un)" = nobody ] || exit 1' 'exit 0'
commit_all "$R8R"
if [ "$(id -u)" -eq 0 ]; then
  SUITE_BREAK_SAMPLE_PCT=100 "$CLI" run --root "$R8R" --out "$T/r8.tsv" 2>"$T/r8.err"; RC=$?
  # As root the row is baseline-red (both runs fail the id check); as nobody it
  # is fails-as-expected.
  if [ "$RC" = 0 ] && [ "$(cut -f4 "$T/r8.tsv")" = fails-as-expected ]; then ok "R8 as root the suite runs as nobody"
  else bad "R8 rc=$RC row=[$(cat "$T/r8.tsv" 2>/dev/null)] err=$(cat "$T/r8.err")"; fi
  SUITE_BREAK_RUN_AS=no-such-user-fixture SUITE_BREAK_SAMPLE_PCT=100 "$CLI" run --root "$R8R" --out "$T/r8b.tsv" 2>"$T/r8b.err"; RC=$?
  if [ "$RC" = 1 ] && grep -q 'could-not-run why=no-nobody' "$T/r8b.err" && [ ! -s "$T/r8b.tsv" ]; then
    ok "R8b no run-as user: could-not-run why=no-nobody, rc 1, no row"
  else bad "R8b rc=$RC err=$(cat "$T/r8b.err")"; fi
  SUITE_BREAK_RUN_AS=root SUITE_BREAK_SAMPLE_PCT=100 "$CLI" run --root "$R8R" --out "$T/r8c.tsv" 2>"$T/r8c.err"; RC=$?
  if [ "$RC" = 1 ] && grep -q 'could-not-run why=run-as-root' "$T/r8c.err" && [ ! -s "$T/r8c.tsv" ]; then
    ok "R8c a run-as user with uid 0 is refused, no row"
  else bad "R8c rc=$RC err=$(cat "$T/r8c.err")"; fi
else
  echo "skip R8: not root"
fi

# ── K1: the knob ranges ─────────────────────────────────────────────────────
while read -r knob lo hi; do
  for v in "$lo" "$hi" abc; do
    env "$knob=$v" "$CLI" pick --root "$S4R" >/dev/null 2>"$T/k1.err"; RC=$?
    if [ "$RC" = 2 ] && grep -q "$knob" "$T/k1.err"; then ok "K1 $knob=$v is rc 2 naming the knob"
    else bad "K1 $knob=$v rc=$RC err=$(cat "$T/k1.err")"; fi
  done
done <<'EOF'
SUITE_BREAK_SAMPLE_PCT 0 101
SUITE_BREAK_TIMEOUT_S 0 1801
SUITE_BREAK_BUDGET_S 9 7201
SUITE_BREAK_TABLE_MAX_BYTES 999 400001
EOF

# ── P1..P3: the population from the C1 pin inventory ─────────────────────────
PR_="$T/p1"; new_repo "$PR_"
printf '#!/bin/bash\necho ok\n' > "$PR_/bin/good.sh"; chmod +x "$PR_/bin/good.sh"
suite "$PR_" runs-good-test.sh 'bash "$DIR/bin/good.sh"' '[ "$(bash "$DIR/bin/good.sh")" = ok ] || exit 1'
suite "$PR_" other-test.sh 'bash "$DIR/bin/good.sh"'
suite "$PR_" pinball-test.sh 'bash "$DIR/bin/good.sh"'
suite "$PR_" pin-only-test.sh 'grep -q ok "$DIR/bin/good.sh" || exit 1'
commit_all "$PR_"
# The fake inventory lists a suite that has a subject, with a CR and extra
# columns, plus a row of another root: only column 1 counts, exact match.
cat > "$T/inv-fake.sh" <<'EOF'
#!/bin/bash
printf 'tests/runs-good-test.sh\tkeep\tmapping\r\n'
printf 'tests/not-in-this-root-test.sh\tkeep\tmapping\n'
EOF
chmod +x "$T/inv-fake.sh"
OUT=$(SUITE_BREAK_PIN_INVENTORY="$T/inv-fake.sh" SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$PR_" 2>"$T/p1.err"); RC=$?
if ! grep -q 'runs-good-test' <<<"$OUT" && grep -q 'tests/other-test.sh' <<<"$OUT" && grep -q 'tests/pinball-test.sh' <<<"$OUT" \
   && grep -q 'population 3, excluded 1 source-text pins (C1 inventory), sample size 3' "$T/p1.err"; then
  ok "P1 a suite the inventory lists is never picked; N is 4 files minus 1 pin"
else bad "P1 fake inventory: rc=$RC out=[$(tr '\n' ' ' <<<"$OUT")] err=$(cat "$T/p1.err")"; fi
# The real C1 inventory beside the CLI, over the fixture: pin-only-test.sh is
# its one pin.
OUT=$(env -u SUITE_BREAK_PIN_INVENTORY SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$PR_" 2>"$T/p1b.err"); RC=$?
if [ "$RC" = 0 ] && grep -q 'population 3, excluded 1 source-text pins' "$T/p1b.err" && ! grep -q pin-only <<<"$OUT" \
   && [ "$(grep -c . <<<"$OUT")" = 3 ]; then
  ok "P1b the real source-pin-inventory.sh excludes the fixture's one pin"
else bad "P1b real inventory: rc=$RC out=[$(tr '\n' ' ' <<<"$OUT")] err=$(cat "$T/p1b.err")"; fi

printf '#!/bin/bash\necho boom >&2\nexit 1\n' > "$T/inv-fail.sh"; chmod +x "$T/inv-fail.sh"
OUT=$(SUITE_BREAK_PIN_INVENTORY="$T/inv-fail.sh" SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$PR_" 2>"$T/p2.err"); RC=$?
if [ "$RC" = 1 ] && [ -z "$OUT" ] && grep -q 'could-not-run why=pin-inventory' "$T/p2.err"; then
  ok "P2 a failing inventory is rc 1, could-not-run why=pin-inventory, no sample"
else bad "P2 rc=$RC out=[$OUT] err=$(cat "$T/p2.err")"; fi
SUITE_BREAK_PIN_INVENTORY="$T/inv-fail.sh" SUITE_BREAK_SAMPLE_PCT=100 "$CLI" table --root "$PR_" --in /dev/null >"$T/p2b.out" 2>"$T/p2b.err"; RC=$?
if [ "$RC" = 1 ] && [ ! -s "$T/p2b.out" ] && grep -q 'why=pin-inventory' "$T/p2b.err"; then
  ok "P2b table with a failing inventory is rc 1 and prints no table"
else bad "P2b rc=$RC out=$(cat "$T/p2b.out") err=$(cat "$T/p2b.err")"; fi

OUT=$(SUITE_BREAK_PIN_INVENTORY="$T/no-such-inventory.sh" SUITE_BREAK_SAMPLE_PCT=100 "$CLI" pick --root "$PR_" 2>"$T/p3.err"); RC=$?
if [ "$RC" = 1 ] && [ -z "$OUT" ] && grep -q 'could-not-run why=pin-inventory' "$T/p3.err"; then
  ok "P3 a missing inventory is rc 1, why=pin-inventory"
else bad "P3 rc=$RC out=[$OUT] err=$(cat "$T/p3.err")"; fi

echo "suite-break-sample: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
