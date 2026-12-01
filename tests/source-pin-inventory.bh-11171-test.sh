#!/bin/bash
# tests/source-pin-inventory.bh-11171-test.sh — BH-11171 (slice C0 of #10689):
# bin/source-pin-inventory.sh lists the source-text pin suites of tests/*.sh,
# proposes keep or open for each, writes the key comment on a kept suite, and
# prints the PR-body pin table.
#
#   D1-D18 one fixture suite each in $T/r/tests/: scan --root gives the
#          decision of the plan's table (pin / not a pin / keep class / open);
#          D13b a failure word only; D20 runs a repo script outside bin/ and
#          D21 copies the bin script into the scratch tree: neither is a pin
#   D19    an open pin on bin/foo.sh lists the suites that run bin/foo.sh as
#          cover candidates, never a suite that only greps it
#   K1     key order: file name > header comment > add-commit subject > none
#          (a fixture git repo in $T/k)
#   K2     a shallow clone: the boundary commit is not the add commit (no key)
#   R1     key-comment --write adds one `#` line after the header block, and a
#          re-scan reads the key from the header
#   R2     a second key-comment --write changes 0 bytes
#   R3     table rows = TSV rows; count line N pins, K keep, O open, K + O = N
#   E1     SOURCE_PIN_MAPPING_MAX 0 / abc are rc 2; unset keeps 3 greps;
#          4 keeps the 4-grep fixture; SOURCE_PIN_HEADER_LINES=1 drops the
#          header evidence; a bad header or table knob is rc 2
#   E2     SOURCE_PIN_TABLE_MAX_BYTES=100: table rc 3, empty stdout
#   E3     --root /nonexistent, a bad verb, --write on scan: rc 2
#   CORPUS scan on this repo: rc 0, at least 1 row, each keep row has a key
#
# The suite asserts the tool's output on fixtures; it never reads the tool's
# source text. No network, no clock; every fixture is in $T.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/source-pin-inventory.bh-11171-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
SPI="$REPO/bin/source-pin-inventory.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset SOURCE_PIN_HEADER_LINES SOURCE_PIN_MAPPING_MAX SOURCE_PIN_TABLE_MAX_BYTES

R="$T/r"
mkdir -p "$R/tests/lib" "$R/bin/lib" "$R/prompts" "$R/worker/jobs/src"
printf '#!/bin/bash\necho foo\n' > "$R/bin/foo.sh"
printf '#!/bin/bash\nx() { :; }\n' > "$R/bin/lib/x.sh"
printf 'prompt text\n' > "$R/prompts/p.md"
printf 'export const x = 1;\n' > "$R/worker/jobs/src/x.js"
: > "$R/tests/lib/scratch.sh"; : > "$R/tests/lib/rendered.sh"
# mk <name>: the fixture suite text on stdin, under a common head.
mk() {
  { printf '#!/bin/bash\n'; cat; } > "$R/tests/$1"
}
HEAD6='DIR=$(cd "$(dirname "$0")/.." && pwd)'

mk d01.bh-901-test.sh <<EOF
# d01: one grep on a bin file.
$HEAD6
grep -q 'x' "\$DIR/bin/foo.sh" && ok || bad "d01"
EOF
mk d02.bh-902-test.sh <<EOF
# d02: a grep through a variable bound to a prompts/ path.
$HEAD6
F="\$DIR/prompts/p.md"
grep -qF x "\$F" && ok || bad "d02"
EOF
mk d03.bh-903-test.sh <<EOF
# d03: runs the script and greps its source.
$HEAD6
"\$DIR/bin/foo.sh" --x > "\$T/out"
grep -q 'x' "\$DIR/bin/foo.sh" && ok || bad "d03"
EOF
mk d04.bh-904-test.sh <<EOF
# d04: bash runs the script.
$HEAD6
bash "\$DIR/bin/foo.sh"
grep -q 'x' "\$DIR/bin/foo.sh" && ok || bad "d04"
EOF
mk d05.bh-905-test.sh <<EOF
# d05: sources a bin lib, then greps it.
$HEAD6
. "\$DIR/bin/lib/x.sh"
grep -q 'x' "\$DIR/bin/lib/x.sh" && ok || bad "d05"
EOF
mk d06.bh-906-test.sh <<EOF
# d06: greps the output of the script.
$HEAD6
out=\$("\$DIR/bin/foo.sh")
grep -q x <<<"\$out" && ok || bad "d06"
grep -q 'x' "\$DIR/bin/foo.sh" && ok || bad "d06 src"
EOF
mk d07.bh-907-test.sh <<EOF
# d07: runs the script through a variable.
$HEAD6
RUN="\$DIR/bin/foo.sh"
"\$RUN" > "\$T/o"
grep -q 'x' "\$RUN" && ok || bad "d07"
EOF
mk d08.bh-908-test.sh <<EOF
# d08: grep -q x "\$DIR/bin/foo.sh" is only in this comment.
$HEAD6
echo "grep -q x \$DIR/bin/foo.sh"
grep -q x "\$T/file" && ok || bad "d08"
EOF
mk d09.bh-909-test.sh <<EOF
# d09: the bin path is only in a heredoc body.
$HEAD6
cat > "\$T/s.sh" <<'INNER'
grep -q x "\$DIR/bin/foo.sh"
INNER
grep -q x "\$T/s.sh" && ok || bad "d09"
EOF
mk d10.bh-910-test.sh <<EOF
# d10: a grep on a worker source only.
$HEAD6
grep -q 'x' "\$DIR/worker/jobs/src/x.js" && ok || bad "d10"
EOF
mk d11.bh-911-test.sh <<EOF
# d11: sources another tests/lib helper, then greps a bin path.
$HEAD6
. "\$(dirname "\$0")/lib/rendered.sh" || exit 1
grep -q 'x' "\$DIR/bin/foo.sh" && ok || bad "d11"
EOF
mk d12.bh-912-test.sh <<EOF
# d12: a lint over the tree.
. "\$(dirname "\$0")/lib/scratch.sh" || exit 1
$HEAD6
grep -rn 'pat' "\$DIR/bin" && bad "d12" || ok
EOF
six() { local i; for i in 1 2 3 4 5 6; do printf 'grep -q "p%s" "$DIR/bin/foo.sh" && ok || bad "g%s"\n' "$i" "$i"; done; }
{ printf '# d13: #4126 moved this line.\n%s\n' "$HEAD6"; six; } | mk d13.bh-913-test.sh
{ printf '# d13b: this went red in the merge queue.\n%s\n' "$HEAD6"; six; } | mk d13b.bh-9131-test.sh
{ printf '# d14: step #2 of the flow.\n%s\n' "$HEAD6"; six; } | mk d14.bh-914-test.sh
{ printf '# d15: six greps.\n%s\nREGRESSION_NOTE=regression\n' "$HEAD6"; six; } | mk d15.bh-915-test.sh
three() { local i; for i in $(seq 1 "$1"); do printf 'grep -q "m%s" "$DIR/bin/%s" && ok || bad "m%s"\n' "$i" "$2" "$i"; done; }
{ printf '# d16: three greps on one file.\n%s\n' "$HEAD6"; three 3 foo.sh; } | mk d16.bh-916-test.sh
{ printf '# d16b: four greps on one file.\n%s\n' "$HEAD6"; three 4 foo.sh; } | mk d16b.bh-9161-test.sh
{ printf '# d16c: three greps on two files.\n%s\n' "$HEAD6"; three 2 foo.sh; three 1 lib/x.sh; } | mk d16c.bh-9162-test.sh
{ printf '# d17: the outage of last week.\n%s\n' "$HEAD6"; six; } | mk d17-test.sh
mkdir -p "$R/fly"; printf '#!/bin/bash\n' > "$R/fly/entry.sh"
mk d20.bh-920-test.sh <<EOF
# d20: runs a repo script outside bin/ and asserts its output, plus a grep on bin.
$HEAD6
bash "\$DIR/fly/entry.sh" > "\$T/e.out"
grep -q 'x' "\$DIR/bin/foo.sh" && ok || bad "d20"
EOF
mk d21.bh-921-test.sh <<EOF
# d21: copies the script into the scratch tree (to run it there).
$HEAD6
cp "\$DIR/bin/foo.sh" "\$T/foo.sh"
grep -q 'x' "\$DIR/bin/foo.sh" && ok || bad "d21"
EOF
mk d18.bh-918-test.sh <<EOF
# d18: a syntax check only.
$HEAD6
bash -n "\$DIR/bin/foo.sh" && ok || bad "d18"
EOF

S1=$("$SPI" scan --root "$R"); RC=$?
[ "$RC" = 0 ] && ok || bad "scan rc=$RC"
printf '%s\n' "$S1" > "$T/scan.tsv"
# col <file> <fixture> <column>: one column of the fixture's row, or "absent".
col() { awk -F'\t' -v p="tests/$2" -v c="$3" '$1==p{print $c; f=1} END{if(!f)print "absent"}' "$1"; }
dec() { col "$T/scan.tsv" "$1" 2; }
cls() { col "$T/scan.tsv" "$1" 3 | cut -d: -f1; }

echo "--- D1-D18"
[ "$(dec d01.bh-901-test.sh)" != absent ] && ok || bad "D1 a grep on bin/foo.sh is a pin"
[ "$(dec d02.bh-902-test.sh)" != absent ] && ok || bad "D2 a grep through a prompts/ variable is a pin"
for n in d03.bh-903 d04.bh-904 d05.bh-905 d06.bh-906 d07.bh-907 d08.bh-908 d09.bh-909 d10.bh-910 d11.bh-911 d18.bh-918 d20.bh-920 d21.bh-921; do
  [ "$(dec "$n-test.sh")" = absent ] && ok || bad "$n is not a pin, got: $(dec "$n-test.sh")"
done
[ "$(dec d12.bh-912-test.sh) $(cls d12.bh-912-test.sh)" = "keep ratchet" ] && ok || bad "D12 keep ratchet, got: $(dec d12.bh-912-test.sh) $(cls d12.bh-912-test.sh)"
[ "$(dec d13.bh-913-test.sh) $(cls d13.bh-913-test.sh)" = "keep regression" ] && ok || bad "D13 keep regression, got: $(dec d13.bh-913-test.sh) $(cls d13.bh-913-test.sh)"
[ "$(dec d13b.bh-9131-test.sh) $(cls d13b.bh-9131-test.sh)" = "keep regression" ] && ok || bad "D13 a failure word: keep regression, got: $(dec d13b.bh-9131-test.sh) $(cls d13b.bh-9131-test.sh)"
[ "$(dec d14.bh-914-test.sh)" = open ] && ok || bad "D14 #2 and the shebang are no ref: want open, got $(dec d14.bh-914-test.sh) $(cls d14.bh-914-test.sh)"
[ "$(dec d15.bh-915-test.sh)" = open ] && ok || bad "D15 'regression' on a code line: want open, got $(dec d15.bh-915-test.sh) $(cls d15.bh-915-test.sh)"
[ "$(dec d16.bh-916-test.sh) $(cls d16.bh-916-test.sh)" = "keep mapping" ] && ok || bad "D16 3 greps on 1 file: keep mapping, got: $(dec d16.bh-916-test.sh) $(cls d16.bh-916-test.sh)"
[ "$(dec d16b.bh-9161-test.sh)" = open ] && ok || bad "D16 4 greps: want open, got $(dec d16b.bh-9161-test.sh)"
[ "$(dec d16c.bh-9162-test.sh)" = open ] && ok || bad "D16 3 greps on 2 files: want open, got $(dec d16c.bh-9162-test.sh)"
[ "$(dec d17-test.sh)" = open ] && [ "$(col "$T/scan.tsv" d17-test.sh 5)" = none ] && ok || bad "D17 keep evidence, no key: want open/none, got $(dec d17-test.sh) $(col "$T/scan.tsv" d17-test.sh 5)"
[ "$(col "$T/scan.tsv" d02.bh-902-test.sh 6)" = prompts/p.md ] && ok || bad "D2 pinned_paths: $(col "$T/scan.tsv" d02.bh-902-test.sh 6)"

echo "--- D19"
CV=$(col "$T/scan.tsv" d14.bh-914-test.sh 7)
for n in d03.bh-903 d04.bh-904 d06.bh-906 d07.bh-907; do
  grep -qF "tests/$n-test.sh" <<<"$CV" && ok || bad "D19 cover candidates lack $n: $CV"
done
grep -qF 'tests/d01.bh-901-test.sh' <<<"$CV" && bad "D19 a grep-only suite is named as a cover: $CV" || ok
grep -qF 'tests/d14.bh-914-test.sh' <<<"$CV" && bad "D19 the pin covers itself: $CV" || ok
[ "$(col "$T/scan.tsv" d16.bh-916-test.sh 7)" = - ] && ok || bad "D19 a keep row lists no cover: $(col "$T/scan.tsv" d16.bh-916-test.sh 7)"

echo "--- K1"
K="$T/k"; mkdir -p "$K/tests" "$K/bin"
printf '#!/bin/bash\n' > "$K/bin/foo.sh"
kmk() { { printf '#!/bin/bash\n%s\n%s\n' "$2" "$HEAD6"; printf 'grep -q "k" "$DIR/bin/foo.sh" && ok || bad k\n'; } > "$K/tests/$1"; }
kmk k1.bh-71-test.sh '# k1: header names BH-72.'
kmk k2-test.sh '# k2: header names TK-73.'
kmk k3-test.sh '# k3: no key in the header.'
kmk k4-test.sh '# k4: no key anywhere.'
g() { git -C "$K" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false "$@"; }
g init -q && g add bin tests/k1.bh-71-test.sh tests/k2-test.sh tests/k3-test.sh && g commit -qm 'BH-77: add x' \
  && g add tests/k4-test.sh && g commit -qm 'add k4 without a key' || bad "K1 fixture git repo"
"$SPI" scan --root "$K" > "$T/k.tsv"; RC=$?
[ "$RC" = 0 ] && ok || bad "K1 scan rc=$RC"
[ "$(col "$T/k.tsv" k1.bh-71-test.sh 4)/$(col "$T/k.tsv" k1.bh-71-test.sh 5)" = BH-71/name ] && ok || bad "K1 file name wins: $(col "$T/k.tsv" k1.bh-71-test.sh 4)/$(col "$T/k.tsv" k1.bh-71-test.sh 5)"
[ "$(col "$T/k.tsv" k2-test.sh 4)/$(col "$T/k.tsv" k2-test.sh 5)" = TK-73/header ] && ok || bad "K1 header wins over commit: $(col "$T/k.tsv" k2-test.sh 4)/$(col "$T/k.tsv" k2-test.sh 5)"
[ "$(col "$T/k.tsv" k3-test.sh 4)/$(col "$T/k.tsv" k3-test.sh 5)" = BH-77/commit ] && ok || bad "K1 add-commit key: $(col "$T/k.tsv" k3-test.sh 4)/$(col "$T/k.tsv" k3-test.sh 5)"
[ "$(col "$T/k.tsv" k4-test.sh 5)/$(col "$T/k.tsv" k4-test.sh 2)" = none/open ] && ok || bad "K1 no key: $(col "$T/k.tsv" k4-test.sh 5)/$(col "$T/k.tsv" k4-test.sh 2)"
[ "$(col "$T/k.tsv" k3-test.sh 2)" = keep ] && ok || bad "K1 k3 is a kept mapping: $(col "$T/k.tsv" k3-test.sh 2)"
# K2: in a shallow clone the boundary commit "adds" every file; it is no add.
printf '# later\n' >> "$K/bin/foo.sh"
g add bin/foo.sh && g commit -qm 'BH-99: a later change' || bad "K2 fixture commit"
git clone -q --depth 1 "file://$K" "$T/ks" 2>/dev/null || bad "K2 shallow clone"
[ "$(git -C "$T/ks" rev-parse --is-shallow-repository)" = true ] && ok || bad "K2 the clone is not shallow"
"$SPI" scan --root "$T/ks" > "$T/ks.tsv"; RC=$?
[ "$RC" = 0 ] && ok || bad "K2 scan rc=$RC"
[ "$(col "$T/ks.tsv" k3-test.sh 4)/$(col "$T/ks.tsv" k3-test.sh 5)" = -/none ] && ok || bad "K2 a boundary commit gave a key: $(col "$T/ks.tsv" k3-test.sh 4)/$(col "$T/ks.tsv" k3-test.sh 5)"
"$SPI" scan --root "$K" > "$T/k3.tsv"
[ "$(col "$T/k3.tsv" k3-test.sh 4)" = BH-77 ] && ok || bad "K2 a later commit moved the add key: $(col "$T/k3.tsv" k3-test.sh 4)"

echo "--- R1"
LIST=$("$SPI" key-comment --root "$K"); RC=$?
[ "$RC" = 0 ] && ok || bad "R1 key-comment rc=$RC"
[ "$LIST" = "$(printf 'tests/k1.bh-71-test.sh\ntests/k3-test.sh')" ] && ok || bad "R1 the keyless kept suites: '$LIST'"
cp "$K/tests/k3-test.sh" "$T/k3.before"; cp "$K/tests/k2-test.sh" "$T/k2.before"
W1=$("$SPI" key-comment --write --root "$K"); RC=$?
[ "$RC" = 0 ] && [ "$W1" = "$LIST" ] && ok || bad "R1 --write rc=$RC wrote: '$W1'"
DF=$(diff "$T/k3.before" "$K/tests/k3-test.sh")
DF=$(grep -E '^[<>]' <<<"$DF")
[ "$DF" = '> # BH-77: source-text pin, kept (mapping) by BH-11171.' ] && ok || bad "R1 the k3 diff: '$DF'"
[ "$(sed -n 3p "$K/tests/k3-test.sh")" = '# BH-77: source-text pin, kept (mapping) by BH-11171.' ] && ok || bad "R1 the line follows the header block: $(sed -n 3p "$K/tests/k3-test.sh")"
cmp -s "$T/k2.before" "$K/tests/k2-test.sh" && ok || bad "R1 a suite with its key in the header changed"
"$SPI" scan --root "$K" > "$T/k2.tsv"
[ "$(col "$T/k2.tsv" k3-test.sh 4)/$(col "$T/k2.tsv" k3-test.sh 5)" = BH-77/header ] && ok || bad "R1 re-scan: $(col "$T/k2.tsv" k3-test.sh 4)/$(col "$T/k2.tsv" k3-test.sh 5)"
[ "$(col "$T/k2.tsv" k3-test.sh 3 | cut -d: -f1)" = mapping ] && ok || bad "R1 the key line changed the class: $(col "$T/k2.tsv" k3-test.sh 3)"
[ -x "$K/tests/k3-test.sh" ] || [ ! -x "$T/k3.before" ] && ok || bad "R1 the file mode changed"

echo "--- R2"
cp -r "$K/tests" "$T/k-tests.before"
W2=$("$SPI" key-comment --write --root "$K"); RC=$?
[ "$RC" = 0 ] && [ -z "$W2" ] && ok || bad "R2 a second --write rc=$RC wrote: '$W2'"
diff -r "$T/k-tests.before" "$K/tests" >/dev/null && ok || bad "R2 a second --write changed bytes"
LS=$(ls -a "$K/tests")
grep -q '^\.spi\.' <<<"$LS" && bad "R2 a temp file is left in tests/" || ok

echo "--- R3"
TB=$("$SPI" table --root "$R"); RC=$?
[ "$RC" = 0 ] && ok || bad "R3 table rc=$RC"
NT=$(grep -c . "$T/scan.tsv")
NR=$(grep -c '^| ' <<<"$TB")
[ "$NR" = $((NT + 2)) ] && ok || bad "R3 table rows $NR, want TSV rows $NT + 2"
CL=$(grep '^source-pins: ' <<<"$TB")
NK=$(awk -F'\t' '$2=="keep"' "$T/scan.tsv" | grep -c .)
NO=$(awk -F'\t' '$2=="open"' "$T/scan.tsv" | grep -c .)
[ "$CL" = "source-pins: $NT pins, $NK keep, $NO open (C1 of #11171)" ] && [ $((NK + NO)) = "$NT" ] && ok || bad "R3 count line '$CL' (keep $NK open $NO rows $NT)"
grep -qxF '| pin | decision | reason |' <<<"$TB" && ok || bad "R3 table header"
grep -q '^| d14\.bh-914 | open (C1 of #11171) | .*cover candidates: d03' <<<"$TB" && ok || bad "R3 open row: $(grep 'd14' <<<"$TB")"
grep -q '^| d16\.bh-916 | keep | mapping: 3 grep line(s) on bin/foo.sh (BH-916) |$' <<<"$TB" && ok || bad "R3 keep row: $(grep 'd16\.' <<<"$TB")"

echo "--- E1"
for v in 0 abc 51; do
  out=$(SOURCE_PIN_MAPPING_MAX=$v "$SPI" scan --root "$R" 2>/dev/null); RC=$?
  [ "$RC" = 2 ] && [ -z "$out" ] && ok || bad "E1 SOURCE_PIN_MAPPING_MAX=$v rc=$RC (want 2, empty stdout)"
done
SOURCE_PIN_HEADER_LINES=0 "$SPI" scan --root "$R" >/dev/null 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "E1 SOURCE_PIN_HEADER_LINES=0 rc=$RC"
SOURCE_PIN_TABLE_MAX_BYTES=x "$SPI" table --root "$R" >/dev/null 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "E1 SOURCE_PIN_TABLE_MAX_BYTES=x rc=$RC"
SOURCE_PIN_MAPPING_MAX=4 "$SPI" scan --root "$R" > "$T/m4.tsv"
[ "$(col "$T/m4.tsv" d16b.bh-9161-test.sh 2)" = keep ] && ok || bad "E1 MAPPING_MAX=4 keeps 4 greps: $(col "$T/m4.tsv" d16b.bh-9161-test.sh 2)"
SOURCE_PIN_MAPPING_MAX=2 "$SPI" scan --root "$R" > "$T/m2.tsv"
[ "$(col "$T/m2.tsv" d16.bh-916-test.sh 2)" = open ] && ok || bad "E1 MAPPING_MAX=2 opens 3 greps: $(col "$T/m2.tsv" d16.bh-916-test.sh 2)"
SOURCE_PIN_HEADER_LINES=1 "$SPI" scan --root "$R" > "$T/h1.tsv"
[ "$(col "$T/h1.tsv" d13.bh-913-test.sh 2)" = open ] && ok || bad "E1 HEADER_LINES=1 drops line 2: $(col "$T/h1.tsv" d13.bh-913-test.sh 2)"

echo "--- E2"
out=$(SOURCE_PIN_TABLE_MAX_BYTES=100 "$SPI" table --root "$R" 2>/dev/null); RC=$?
[ "$RC" = 3 ] && [ -z "$out" ] && ok || bad "E2 cap 100: rc=$RC stdout='${out:0:40}'"

echo "--- E3"
out=$("$SPI" scan --root "$T/nonexistent" 2>/dev/null); RC=$?
[ "$RC" = 2 ] && [ -z "$out" ] && ok || bad "E3 bad root rc=$RC"
"$SPI" nope >/dev/null 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "E3 bad verb rc=$RC"
"$SPI" scan --write --root "$R" >/dev/null 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "E3 --write on scan rc=$RC"
# A bad --project name is refused before any settings read (a good name reads
# the settings table through lib_env_apply, which this suite does not reach).
"$SPI" scan --project 'bad name;x' --root "$R" >/dev/null 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "E3 bad --project rc=$RC"

echo "--- CORPUS"
"$SPI" scan > "$T/corpus.tsv"; RC=$?
[ "$RC" = 0 ] && ok || bad "CORPUS scan rc=$RC"
[ "$(grep -c . "$T/corpus.tsv")" -ge 1 ] && ok || bad "CORPUS no row"
NOKEY=$(awk -F'\t' '$2=="keep" && $4=="-"' "$T/corpus.tsv")
[ -z "$NOKEY" ] && ok || bad "CORPUS a keep row has no key: $NOKEY"
BADDEC=$(awk -F'\t' '$2!="keep" && $2!="open"' "$T/corpus.tsv")
[ -z "$BADDEC" ] && ok || bad "CORPUS a decision is not keep/open: $BADDEC"

echo "source-pin-inventory: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
