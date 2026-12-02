#!/bin/bash
# tests/suite-fold.bh-10685-test.sh — bin/suite-fold.sh (BH-10685, wave 1 of
# BH-10665) driven over fixture repos. Every case builds its own git repo under
# $T/<case>/repo with a copy of tests/lib/scratch.sh and of the real
# config/suite-fold.registries.tsv, its own PR snapshot and quarantine list.
#
#   A1  equivalence: 3 members run in key order (1, 2, 10) print exactly what
#       the folded suite prints minus its `suite-fold: ` lines; both exit 0
#   A2  break-it: one false assertion in BH-2 makes the folded suite fail and
#       name BH-2; the output still equals the sequence output
#   A3  open PR #77 on a member: SKIP ... open-pr #77, file byte-identical, no block
#   A4  a rewrite registry row names the folded suite after the run
#   A5  a second fold --write changes 0 files (porcelain empty)
#   F4  a new member appends a block; old blocks stay byte for byte
#   F5  a dry run changes 0 files
#   F6  blocks share no variable and no function
#   P1  plan rows; P2 snapshot states (missing, bad json, incomplete, stale,
#       knob); P3 0 calls to a fake gh or curl on PATH
#   E1-E12  member eligibility verdicts; R1-R5 registries; X1-X2 refusals, usage
#   B1  the 4 batch files exist in the real tree and are empty
#   N2  the tool makes no model call
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/suite-fold.bh-10685-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
TOOL="$DIR/bin/suite-fold.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
mkdir -p "$T/h"
export HARNESS="$T/h"

# mkrepo <case> — C=$T/<case>, R=$C/repo; empty snapshot, empty quarantine
mkrepo() {
  C="$T/$1"; R="$C/repo"
  mkdir -p "$R/tests/lib" "$R/config" "$R/catalog" "$R/docs"
  cp "$DIR/tests/lib/scratch.sh" "$R/tests/lib/scratch.sh"
  cp "$DIR/config/suite-fold.registries.tsv" "$R/config/suite-fold.registries.tsv"
  echo '[]' > "$C/prs.json"; : > "$C/q"
  git -C "$R" init -q
}
commit() { git -C "$R" add -A && git -C "$R" -c user.email=t@example.invalid -c user.name=t commit -qm "$1"; }
porcelain() { git -C "$R" status --porcelain; }
# mem <file> <tag> [body] — a member that sources scratch and prints 2 PASS lines
mem() {
  sed "s/@TAG@/$2/g" > "$R/tests/$1" <<'EOF'
#!/bin/bash
# fixture member @TAG@
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
FAIL=0
echo "x" > "$T/own-@TAG@"
echo "PASS: @TAG@ a"
echo "PASS: @TAG@ b" >&2
EOF
  [ $# -ge 3 ] && printf '%s\n' "$3" >> "$R/tests/$1"
  printf '[ "$FAIL" -eq 0 ]\n' >> "$R/tests/$1"
}
# run_fold <topic> [args...] — OUT, RC
run_fold() {
  local t="$1"; shift
  OUT=$("$TOOL" fold "$t" --repo "$R" --prs "$C/prs.json" --quarantine "$C/q" "$@" 2>&1); RC=$?
}
has() { grep -qxF -- "$1" <<<"$OUT"; }
seq_run() { local m; for m in "$@"; do ( cd "$R" && bash "tests/$m" ); done; }

# ── A1 / A4 / F5 / F6: equivalence, registry, dry run, isolation ─────────────
mkrepo a1
mem widget.bh-1-test.sh w1 'X_LEAK=1; leak_fn() { :; }'
mem widget.bh-2-test.sh w2 '[ -z "${X_LEAK:-}" ] && ! declare -F leak_fn >/dev/null && echo "PASS: w2 isolated" || { echo "FAIL: w2 sees block 1 state"; FAIL=1; }'
mem widget.bh-10-test.sh w10
printf 'tests/widget.bh-1-test.sh\ntests/other-test.sh\n' > "$R/catalog/test-impact-always.txt"
commit base
seq_run widget.bh-1-test.sh widget.bh-2-test.sh widget.bh-10-test.sh > "$C/seq.out" 2>&1; SEQ_RC=$?
run_fold widget
check "F5 dry run rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "F5 dry run changes 0 files" '[ -z "$(porcelain)" ]'
check "F5 dry run summary" 'has "suite-fold: widget folded 3, skipped 0, files changed 0, would change 5"'
run_fold widget --write
check "A1 fold --write rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "A1 summary counts 3 members + target + 1 registry" 'has "suite-fold: widget folded 3, skipped 0, files changed 5"'
check "A1 members deleted" '[ ! -e "$R/tests/widget.bh-1-test.sh" ] && [ ! -e "$R/tests/widget.bh-2-test.sh" ] && [ ! -e "$R/tests/widget.bh-10-test.sh" ]'
check "A1 TEST-CHANGE line" 'has "TEST-CHANGE: tests/widget.bh-2-test.sh — folded into tests/widget-test.sh; cases moved, no assertion changed"'
( cd "$R" && bash tests/widget-test.sh ) > "$C/fold.raw" 2>&1; FOLD_RC=$?
grep -v '^suite-fold: ' "$C/fold.raw" > "$C/fold.out"
check "A1 sequence exits 0 (got $SEQ_RC)" '[ "$SEQ_RC" = 0 ]'
check "A1 folded suite exits 0 (got $FOLD_RC)" '[ "$FOLD_RC" = 0 ]'
check "A1 outputs byte-identical: $(diff "$C/seq.out" "$C/fold.out" | head -5)" 'cmp -s "$C/seq.out" "$C/fold.out"'
check "A1 output has 7 lines" '[ "$(wc -l < "$C/fold.out")" = 7 ]'
check "F6 block 2 saw no state of block 1" 'grep -qx "PASS: w2 isolated" "$C/fold.out"'
check "A1 summary line of the folded run" 'grep -qx "suite-fold: widget 3 blocks, 0 failed" "$C/fold.raw"'
check "A1 key markers in key order" '[ "$(grep -o "^# >>> suite-fold BH-[0-9]*" "$R/tests/widget-test.sh" | paste -sd" ")" = "# >>> suite-fold BH-1 # >>> suite-fold BH-2 # >>> suite-fold BH-10" ]'
# each member body (shebang removed) appears byte for byte between its markers
git -C "$R" show HEAD:tests/widget.bh-2-test.sh | tail -n +2 > "$C/m2.body"
awk '/^# >>> suite-fold BH-2 /{f=1; getline; next} /^\)$/{if(f){f=0}} f' "$R/tests/widget-test.sh" > "$C/m2.block"
check "A1 member body moved verbatim" 'cmp -s "$C/m2.body" "$C/m2.block"'
check "A4 registry names the folded suite" 'grep -qx "tests/widget-test.sh" "$R/catalog/test-impact-always.txt" && ! grep -q "widget.bh-1" "$R/catalog/test-impact-always.txt"'
check "A4 REG line" 'has "REG  catalog/test-impact-always.txt tests/widget.bh-1-test.sh -> tests/widget-test.sh"'
check "A4 other rows untouched" 'grep -qx "tests/other-test.sh" "$R/catalog/test-impact-always.txt"'

# ── A5 / F4: idempotent, then append ─────────────────────────────────────────
commit folded
run_fold widget --write
check "A5 second write rc 0 (got $RC)" '[ "$RC" = 0 ]'
check "A5 second write changes 0 files" '[ -z "$(porcelain)" ] && has "suite-fold: widget folded 0, skipped 0, files changed 0"'
awk '/^# >>> suite-fold BH-1 /,/^# <<< suite-fold BH-10$/' "$R/tests/widget-test.sh" > "$C/old.blocks"
mem widget.bh-20-test.sh w20
commit add20
run_fold widget --write
check "F4 append rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ] && has "FOLD tests/widget.bh-20-test.sh BH-20"'
awk '/^# >>> suite-fold BH-1 /,/^# <<< suite-fold BH-10$/' "$R/tests/widget-test.sh" > "$C/new.blocks"
check "F4 old blocks byte for byte" 'cmp -s "$C/old.blocks" "$C/new.blocks"'
check "F4 new block last" '[ "$(grep -o "^# >>> suite-fold BH-[0-9]*" "$R/tests/widget-test.sh" | tail -1)" = "# >>> suite-fold BH-20" ]'
( cd "$R" && bash tests/widget-test.sh ) > "$C/f4.raw" 2>&1; F4_RC=$?
check "F4 folded suite still green with 4 blocks (rc $F4_RC)" '[ "$F4_RC" = 0 ] && grep -qx "suite-fold: widget 4 blocks, 0 failed" "$C/f4.raw"'

# ── A2: break-it ─────────────────────────────────────────────────────────────
mkrepo a2
mem widget.bh-1-test.sh w1
mem widget.bh-2-test.sh w2 'if [ 1 -eq 2 ]; then echo "PASS: case b"; else echo "FAIL: case b"; FAIL=1; fi'
mem widget.bh-10-test.sh w10
commit base
seq_run widget.bh-1-test.sh widget.bh-2-test.sh widget.bh-10-test.sh > "$C/seq.out" 2>&1
run_fold widget --write
( cd "$R" && bash tests/widget-test.sh ) > "$C/fold.raw" 2>&1; FOLD_RC=$?
grep -v '^suite-fold: ' "$C/fold.raw" > "$C/fold.out"
check "A2 folded suite fails" '[ "$FOLD_RC" != 0 ]'
check "A2 names BH-2" 'grep -qx "suite-fold: FAIL BH-2 (tests/widget.bh-2-test.sh) exit 1" "$C/fold.raw"'
check "A2 only BH-2 failed" 'grep -qx "suite-fold: widget 3 blocks, 1 failed BH-2" "$C/fold.raw"'
check "A2 later block still ran" 'grep -qx "PASS: w10 a" "$C/fold.out"'
check "A2 outputs byte-identical" 'cmp -s "$C/seq.out" "$C/fold.out"'

# ── A3 / E11: open PR ────────────────────────────────────────────────────────
mkrepo a3
mem widget.bh-1-test.sh w1
mem widget.bh-2-test.sh w2
mem widget.bh-3-test.sh w3
commit base
cat > "$C/prs.json" <<'EOF'
[{"number":77,"headRefName":"x","files":[{"path":"tests/widget.bh-2-test.sh"}]},
 {"number":0,"headRefName":"main@0123456789ab","files":[{"path":"tests/widget.bh-3-test.sh"}]}]
EOF
SUM=$(sha256sum < "$R/tests/widget.bh-2-test.sh")
run_fold widget --write
check "A3 rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "A3 SKIP open-pr #77" 'has "SKIP tests/widget.bh-2-test.sh BH-2 open-pr #77"'
check "A3 member byte-identical" '[ "$(sha256sum < "$R/tests/widget.bh-2-test.sh")" = "$SUM" ]'
check "A3 no BH-2 block" '! grep -q "^# >>> suite-fold BH-2 " "$R/tests/widget-test.sh"'
check "E11 a main@ row (number 0) is not an open PR" 'has "FOLD tests/widget.bh-3-test.sh BH-3"'

# ── E1-E10, E12: eligibility ─────────────────────────────────────────────────
mkrepo elig
mem elig.bh-1-test.sh e1
mem elig.bh-2-test.sh e2
sed -i '$d' "$R/tests/elig.bh-2-test.sh"; echo 'exit $FAIL' >> "$R/tests/elig.bh-2-test.sh"
mem elig.bh-3-test.sh e3 'if [ -n "${NOPE:-}" ]; then
  exit 0
fi'
mem elig.bh-4-test.sh e4 "cat > \"\$T/fake.sh\" <<'FAKE'
#!/bin/bash
echo \$0
exit 1
FAKE"
mem elig.bh-5-test.sh e5 'D1=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd); D2=$(dirname -- "$0")'
mem elig.bh-6-test.sh e6 'exit 0
echo after'
mem elig.bh-7-test.sh e7 '[ -x /nonexistent ] || { echo skip; exit 0; }'
mem elig.bh-8-test.sh e8
sed -i 's#lib/scratch.sh#lib/other.sh#' "$R/tests/elig.bh-8-test.sh"
mem elig.bh-9-test.sh e9 'echo "$(basename "$0")"'
mem elig.bh-19-test.sh e19 'X=${0%.sh}.d'
mem elig.BH-10-test.sh e10
mem elig.bh-12-test.sh e12
mem elig.bh-13-test.sh e13 "awk '{ print \$0 }' /dev/null"
printf 'tests/elig.bh-12-test.sh\n' > "$C/q"
commit base
run_fold elig
check "elig rc 0 (got $RC)" '[ "$RC" = 0 ]'
check "E1 plain member folds" 'has "FOLD tests/elig.bh-1-test.sh BH-1"'
check "E2 exit \$FAIL result line folds" 'has "FOLD tests/elig.bh-2-test.sh BH-2"'
check "E3 indented exit folds" 'has "FOLD tests/elig.bh-3-test.sh BH-3"'
check "E4 exit and \$0 in a quoted heredoc fold" 'has "FOLD tests/elig.bh-4-test.sh BH-4"'
check "E5 dirname forms fold" 'has "FOLD tests/elig.bh-5-test.sh BH-5"'
check "E6 column-0 exit skipped" "has \"SKIP tests/elig.bh-6-test.sh BH-6 top-level-exit line 9\""
check "E7 column-0 { exit; } skipped" "has \"SKIP tests/elig.bh-7-test.sh BH-7 top-level-exit line 9\""
check "E8 no scratch skipped" 'has "SKIP tests/elig.bh-8-test.sh BH-8 no-scratch"'
check "E9 basename \$0 skipped" 'has "SKIP tests/elig.bh-9-test.sh BH-9 self-path line 9"'
check "E9 \${0%.sh} skipped" 'has "SKIP tests/elig.bh-19-test.sh BH-19 self-path line 9"'
check "E10 upper-case name skipped" 'has "SKIP tests/elig.BH-10-test.sh name"'
check "E12 quarantined skipped" 'has "SKIP tests/elig.bh-12-test.sh BH-12 quarantined"'
check "E13 \$0 in single quotes (awk) folds" 'has "FOLD tests/elig.bh-13-test.sh BH-13"'
check "elig key order 1,2,...,9,12,13,19 then the bad name" '[ "$(grep -oE "^(FOLD|SKIP) tests/elig\.[a-zA-Z]+-[0-9]+" <<<"$OUT" | sed "s/.*-//" | paste -sd,)" = "1,2,3,4,5,6,7,8,9,12,13,19,10" ]'
OUT=$("$TOOL" fold elig --repo "$R" --prs "$C/prs.json" 2>&1)
check "E12 no --quarantine: quarantine-unread" 'has "SKIP tests/elig.bh-1-test.sh BH-1 quarantine-unread"'

# ── R1-R5: registries ────────────────────────────────────────────────────────
mkrepo reg
for k in 1 2 3 4 5; do mem "rw.bh-$k-test.sh" "r$k"; done
printf 'tests/rw.bh-1-test.sh\ntests/rw.bh-2-test.sh\ntests/z-test.sh\n' > "$R/catalog/test-impact-always.txt"
printf 'tests/rw.bh-3-test.sh\tslow\n' > "$R/catalog/test-tiers.tsv"
printf 'see tests/rw.bh-4-test.sh\n' > "$R/docs/x.md"
printf 'rw.bh-5-test.sh\n' > "$R/catalog/test-quarantine-protected.txt"
printf 'near: tests/rw.bh-11-test.sh tests/xrw.bh-1-test.sh rw.bh-1-test.shx\n' > "$R/docs/y.md"
commit base
run_fold rw --write
check "R rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "R1 rewrite row names the target" 'grep -qx "tests/rw-test.sh" "$R/catalog/test-impact-always.txt"'
check "R2 two members collapse to one row" '[ "$(cat "$R/catalog/test-impact-always.txt")" = "$(printf "tests/rw-test.sh\ntests/z-test.sh")" ]'
check "R3 refuse registry skips" 'has "SKIP tests/rw.bh-3-test.sh BH-3 registry catalog/test-tiers.tsv" && [ -e "$R/tests/rw.bh-3-test.sh" ]'
check "R4 unplaced skips, docs unchanged" 'has "SKIP tests/rw.bh-4-test.sh BH-4 unplaced docs/x.md" && [ "$(cat "$R/docs/x.md")" = "see tests/rw.bh-4-test.sh" ]'
check "R4 bare name in a rewrite registry skips" 'has "SKIP tests/rw.bh-5-test.sh BH-5 registry catalog/test-quarantine-protected.txt bare-name"'
check "R5 prefix near misses do not place bh-1" 'has "FOLD tests/rw.bh-1-test.sh BH-1"'
check "R5 docs/y.md unchanged" 'grep -q "tests/rw.bh-11-test.sh tests/xrw.bh-1-test.sh rw.bh-1-test.shx" "$R/docs/y.md"'

# ── X1 / X2: topic refusals, usage ───────────────────────────────────────────
mkrepo x1
mem hand.bh-1-test.sh h1
printf '#!/bin/bash\necho hand\n' > "$R/tests/hand-test.sh"
commit base
run_fold hand --write
check "X1 target-not-fold rc 1 (got $RC)" '[ "$RC" = 1 ] && has "REFUSE tests/hand-test.sh target-not-fold"'
check "X1 writes nothing" '[ -z "$(porcelain)" ]'
mkrepo x1b
mem gizmo.bh-1-test.sh g1
commit base
echo '[{"number":91,"files":[{"path":"tests/gizmo-test.sh"}]}]' > "$C/prs.json"
run_fold gizmo --write
check "X1 target-open-pr rc 1" '[ "$RC" = 1 ] && has "REFUSE tests/gizmo-test.sh target-open-pr #91" && [ -z "$(porcelain)" ]'
"$TOOL" fold >/dev/null 2>&1; check "X2 fold with no topic rc 2" '[ $? = 2 ]'
"$TOOL" fold 'Bad!' --repo "$R" >/dev/null 2>&1; check "X2 bad topic rc 2" '[ $? = 2 ]'
"$TOOL" bogus >/dev/null 2>&1; check "X2 unknown verb rc 2" '[ $? = 2 ]'
"$TOOL" plan --write --repo "$R" >/dev/null 2>&1; check "X2 plan --write rc 2" '[ $? = 2 ]'
check "X2 writes nothing" '[ -z "$(porcelain)" ]'

# ── P1-P3: plan, snapshot states, 0 vendor calls ─────────────────────────────
mkrepo plan
for k in 1 2 3; do mem "widget.bh-$k-test.sh" "p$k"; done
mem gadget.bh-42-test.sh g42
printf '#!/bin/bash\necho x\n' > "$R/tests/plain-test.sh"
cat > "$C/prs.json" <<'EOF'
[{"number":42,"files":[{"path":"tests/gadget.bh-42-test.sh"}]},
 {"number":8,"files":[{"path":"tests/gadget.bh-42-test.sh"},{"path":"bin/x.sh"}]},
 {"number":0,"headRefName":"main@0123456789ab","files":[{"path":"tests/widget.bh-1-test.sh"}]}]
EOF
WL=$(cat "$R"/tests/widget.bh-*-test.sh | wc -l); GL=$(wc -l < "$R/tests/gadget.bh-42-test.sh")
OUT=$("$TOOL" plan --repo "$R" --prs "$C/prs.json" 2>&1); RC=$?
check "P1 rc 0 (got $RC)" '[ "$RC" = 0 ]'
check "P1 header" 'has "suite-fold plan: 2 topics, 4 suites, prs=ok"'
check "P1 widget row" "has \"$(printf 'widget\t3\t%s\t-' "$WL")\""
check "P1 gadget row, PRs in numeric order" "has \"$(printf 'gadget\t1\t%s\t#8,#42' "$GL")\""
check "P1 rows sorted by suites desc" '[ "$(grep -v "^#" <<<"$OUT" | sed -n 2p | cut -f1)" = widget ]'
OUT=$("$TOOL" plan --repo "$R" --prs "$C/none.json" 2>&1)
check "P2 missing snapshot" 'has "suite-fold plan: 2 topics, 4 suites, prs=unread (missing)" && has "$(printf "gadget\t1\t%s\t?" "$GL")"'
echo 'not json' > "$C/bad.json"
OUT=$("$TOOL" plan --repo "$R" --prs "$C/bad.json" 2>&1)
check "P2 bad json is unread" 'grep -q "prs=unread (jq)" <<<"$OUT"'
cp "$C/prs.json" "$C/inc-prs.json"; echo 'more than 500' > "$C/inc-prs.incomplete"
OUT=$("$TOOL" plan --repo "$R" --prs "$C/inc-prs.json" 2>&1)
check "P2 incomplete marker" 'grep -q "prs=incomplete$" <<<"$OUT"'
cp "$C/prs.json" "$C/old.json"
touch -d "@$(( $(date +%s) - 7200 ))" "$C/old.json"   # determinism: ok the case needs a file 2 h older than now, and asserts only the age class
OUT=$("$TOOL" plan --repo "$R" --prs "$C/old.json" 2>&1)
check "P2 2 h old snapshot is stale at the default" 'grep -qE "prs=stale \(age 7[0-9]{3}s > max 3600s\)$" <<<"$OUT"'
OUT=$(SUITE_FOLD_PRS_MAX_AGE_S=86400 "$TOOL" plan --repo "$R" --prs "$C/old.json" 2>&1)
check "P2 knob 86400 makes it ok" 'grep -q "prs=ok$" <<<"$OUT"'
OUT=$("$TOOL" fold widget --repo "$R" --prs "$C/old.json" --quarantine "$C/q" --write 2>&1)
check "P2 fold on a stale snapshot skips every member" 'has "SKIP tests/widget.bh-1-test.sh BH-1 prs-stale" && [ -e "$R/tests/widget.bh-1-test.sh" ] && [ ! -e "$R/tests/widget-test.sh" ]'
mkdir -p "$C/bin"
for v in gh curl; do printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\nexit 1\n' "$v" "$C" > "$C/bin/$v"; chmod +x "$C/bin/$v"; done
: > "$C/calls"
PATH="$C/bin:$PATH" "$TOOL" plan --repo "$R" --prs "$C/prs.json" > /dev/null 2>&1
commit base
PATH="$C/bin:$PATH" "$TOOL" fold widget --repo "$R" --prs "$C/prs.json" --quarantine "$C/q" --write > "$C/p3.out" 2>&1
check "P3 the fold ran: $(tail -1 "$C/p3.out")" 'grep -q "^suite-fold: widget folded 3" "$C/p3.out"'
check "P3 0 calls to gh or curl: $(head -3 "$C/calls")" '[ ! -s "$C/calls" ]'

# ── B1 / N2 ──────────────────────────────────────────────────────────────────
for k in 10686 10687 10688 10689; do
  check "B1 config/suite-fold.d/bh-$k.txt exists and is empty" '[ -f "$DIR/config/suite-fold.d/bh-$k.txt" ] && [ ! -s "$DIR/config/suite-fold.d/bh-$k.txt" ]'
done
check "N2 no model call in the tool" '[ "$(grep -cE "agent-call|claude " "$TOOL")" = 0 ]'

echo "suite-fold.bh-10685: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
