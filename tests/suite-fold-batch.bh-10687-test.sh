#!/bin/bash
# tests/suite-fold-batch.bh-10687-test.sh — the group fold of bin/suite-fold.sh
# (--with, --allow-exit, the <key> <path> block key) and the batch driver
# bin/suite-fold-batch.sh (plan, run), driven over fixture git repos.
#
#   G1-G6  bin/suite-fold.sh fold --with / --allow-exit / block key
#   G7     --allow-spec-refs
#   G8     docs and allowlist registries (rewrite, rewrite-sorted, tracked only)
#   G9     --rewrite-comment-refs: comment-only references, open-PR files
#   P1-P6  bin/suite-fold-batch.sh plan: partition, order, caps, knobs, files
#   R1-R7  bin/suite-fold-batch.sh run: report, pass-line compare, moved bytes,
#          refusals, runner-minutes
#   R8-R9  the driver passes --allow-spec-refs, --allow-exit and
#          --rewrite-comment-refs
#   R10    a member that a folded member of an earlier line runs stays placed
#   R11    a base where every member stops at once is refused (vacuous-base)
#
# Every case builds its own repo under $T/<case>/repo with unique names.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/suite-fold-batch.bh-10687-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
TOOL="$DIR/bin/suite-fold.sh"
BATCH="$DIR/bin/suite-fold-batch.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
mkdir -p "$T/h"
export HARNESS="$T/h"
unset SUITE_FOLD_GROUP_MAX_MEMBERS SUITE_FOLD_BATCH_MAX_MEMBERS SUITE_FOLD_BATCH_MAX_KB SUITE_FOLD_BATCH_TOOL

# fake vendors: every call is logged to $T/calls
mkdir -p "$T/fakebin"; : > "$T/calls"
for v in gh curl claude; do printf '#!/bin/bash\necho "%s $*" >> "%s/calls"\nexit 1\n' "$v" "$T" > "$T/fakebin/$v"; chmod +x "$T/fakebin/$v"; done

# mkrepo <case> — C=$T/<case>, R=$C/repo; empty PR snapshot, empty quarantine
mkrepo() {
  C="$T/$1"; R="$C/repo"
  mkdir -p "$R/tests/lib" "$R/config/suite-fold.d" "$R/catalog"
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
echo "PASS: @TAG@ a"
echo "PASS: @TAG@ b" >&2
EOF
  [ $# -ge 3 ] && printf '%s\n' "$3" >> "$R/tests/$1"
  printf '[ "$FAIL" -eq 0 ]\n' >> "$R/tests/$1"
}
# pad <file> <bytes> — append comment lines until the file has >= <bytes> bytes
pad() { while [ "$(wc -c < "$1")" -lt "$2" ]; do printf '# padding padding padding padding padding padding padding padding\n' >> "$1"; done; }
fold() { local t="$1"; shift; OUT=$("$TOOL" fold "$t" --repo "$R" --prs "$C/prs.json" --quarantine "$C/q" "$@" 2>&1); RC=$?; }
bplan() { OUT=$(PATH="$T/fakebin:$PATH" "$BATCH" plan --repo "$R" --prs "$C/prs.json" --quarantine "$C/q" "$@" 2>&1); RC=$?; }
brun() { OUT=$(PATH="$T/fakebin:$PATH" "$BATCH" run "$@" 2>&1); RC=$?; }
has() { grep -qxF -- "$1" <<<"$OUT"; }
markers() { grep -o '^# >>> suite-fold BH-[0-9.]* tests/[^ ]*' "$R/tests/$1" | cut -d' ' -f4,5 | paste -sd' '; }

# ── G1: --with folds three topics' members into one target, key order ───────
mkrepo g1
mem widget.bh-1-test.sh w1
mem widget.bh-3-test.sh w3
mem widget-extra.bh-2-test.sh x2
mem widgetx.bh-4-test.sh near
commit base
fold widget-fold-01 --with widget --with widget-extra --write
check "G1 rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "G1 blocks in key order 1,2,3" '[ "$(markers widget-fold-01-test.sh)" = "BH-1 tests/widget.bh-1-test.sh BH-2 tests/widget-extra.bh-2-test.sh BH-3 tests/widget.bh-3-test.sh" ]'
check "G1 members deleted" '[ ! -e "$R/tests/widget.bh-1-test.sh" ] && [ ! -e "$R/tests/widget.bh-3-test.sh" ] && [ ! -e "$R/tests/widget-extra.bh-2-test.sh" ]'
check "G1 partial-name topic widgetx untouched" '[ -e "$R/tests/widgetx.bh-4-test.sh" ] && ! grep -q widgetx <<<"$OUT"'
check "G1 header names the target topic" 'grep -qx "# suite-fold: topic=widget-fold-01" "$R/tests/widget-fold-01-test.sh"'
( cd "$R" && bash tests/widget-fold-01-test.sh ) > "$C/run.out" 2>&1
check "G1 folded suite green with 3 blocks" 'grep -qx "suite-fold: widget-fold-01 3 blocks, 0 failed" "$C/run.out"'

# ── G2: column-0 exit 0 skip guard ──────────────────────────────────────────
mkrepo g2
mem guard.bh-1-test.sh g1 'command -v no-such-tool-zz >/dev/null || { echo "skipping: no-such-tool-zz missing"; exit 0; }
echo "PASS: never reached"'
mem guard.bh-2-test.sh g2
commit base
( cd "$R" && bash tests/guard.bh-1-test.sh && bash tests/guard.bh-2-test.sh ) > "$C/seq.out" 2>&1
fold guard
check "G2 without --allow-exit: top-level-exit skip" 'grep -qE "^SKIP tests/guard.bh-1-test.sh BH-1 top-level-exit line [0-9]+$" <<<"$OUT"'
fold guard --allow-exit --write
check "G2 with --allow-exit: FOLD (rc $RC)" '[ "$RC" = 0 ] && has "FOLD tests/guard.bh-1-test.sh BH-1"'
( cd "$R" && bash tests/guard-test.sh ) > "$C/fold.raw" 2>&1; G2RC=$?
grep -v '^suite-fold: ' "$C/fold.raw" > "$C/fold.out"
check "G2 folded suite exits 0 (got $G2RC)" '[ "$G2RC" = 0 ]'
check "G2 folded output equals the members' output: $(diff "$C/seq.out" "$C/fold.out" | head -3)" 'cmp -s "$C/seq.out" "$C/fold.out"'
check "G2 the guard ended only its own block" 'grep -qx "PASS: g2 a" "$C/fold.out" && ! grep -q "never reached" "$C/fold.out"'

# ── G3: column-0 exit 1 after a false check ─────────────────────────────────
mkrepo g3
mem stop.bh-1-test.sh s1 '[ -e /nonexistent-zz-fixture ] || exit 1
echo "PASS: s1 after"'
mem stop.bh-2-test.sh s2
commit base
fold stop --allow-exit --write
check "G3 fold rc 0 (got $RC)" '[ "$RC" = 0 ] && has "FOLD tests/stop.bh-1-test.sh BH-1"'
( cd "$R" && bash tests/stop-test.sh ) > "$C/fold.raw" 2>&1; G3RC=$?
check "G3 folded suite exits non-zero" '[ "$G3RC" != 0 ]'
check "G3 names BH-1 with exit 1" 'grep -qx "suite-fold: FAIL BH-1 (tests/stop.bh-1-test.sh) exit 1" "$C/fold.raw"'
check "G3 next block still ran" 'grep -qx "PASS: s2 a" "$C/fold.raw"'

# ── G4: open PR on a --with member; --with topic with its own target ────────
mkrepo g4
mem gear.bh-1-test.sh r1
mem gear-box.bh-2-test.sh r2
mem gear-box.bh-3-test.sh r3
commit base
echo '[{"number":55,"files":[{"path":"tests/gear-box.bh-2-test.sh"}]}]' > "$C/prs.json"
SUM=$(sha256sum < "$R/tests/gear-box.bh-2-test.sh")
fold gear-fold-01 --with gear --with gear-box --write
check "G4 rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "G4 --with member in an open PR is skipped" 'has "SKIP tests/gear-box.bh-2-test.sh BH-2 open-pr #55"'
check "G4 skipped member byte-identical" '[ "$(sha256sum < "$R/tests/gear-box.bh-2-test.sh")" = "$SUM" ]'
check "G4 other --with member folded" 'has "FOLD tests/gear-box.bh-3-test.sh BH-3"'
mkrepo g4b
mem cog.bh-1-test.sh c1
mem cog.bh-2-test.sh c2
printf '#!/bin/bash\n# suite-fold: topic=cog\n' > "$R/tests/cog-test.sh"
commit base
fold cog-fold-01 --with cog --write
check "G4 with-has-target rc 1 (got $RC)" '[ "$RC" = 1 ] && grep -q "^REFUSE tests/cog-fold-01-test.sh with-has-target cog$" <<<"$OUT"'
check "G4 with-has-target changes 0 files" '[ -z "$(porcelain)" ]'
printf '#!/bin/bash\necho hand\n' > "$R/tests/cog-test.sh"; commit hand
fold cog-fold-01 --with cog --write
check "G4 a hand suite named like the topic is no fold target (rc $RC)" '[ "$RC" = 0 ] && has "FOLD tests/cog.bh-1-test.sh BH-1"'

# ── G5: same key in two topics; re-fold keeps both blocks ───────────────────
mkrepo g5
mem alpha.bh-7-test.sh a7
mem beta.bh-7-test.sh b7
commit base
fold ab-fold-01 --with alpha --with beta --write
check "G5 both BH-7 members fold (rc $RC)" '[ "$RC" = 0 ] && has "FOLD tests/alpha.bh-7-test.sh BH-7" && has "FOLD tests/beta.bh-7-test.sh BH-7"'
check "G5 two blocks, path order" '[ "$(markers ab-fold-01-test.sh)" = "BH-7 tests/alpha.bh-7-test.sh BH-7 tests/beta.bh-7-test.sh" ]'
commit fold1
mem alpha.bh-8-test.sh a8
commit add8
fold ab-fold-01 --with alpha --with beta --write
check "G5 re-fold keeps both BH-7 blocks and adds BH-8" '[ "$(markers ab-fold-01-test.sh)" = "BH-7 tests/alpha.bh-7-test.sh BH-7 tests/beta.bh-7-test.sh BH-8 tests/alpha.bh-8-test.sh" ]'
commit fold2
fold ab-fold-01 --with alpha --with beta --write
check "G5 a third write changes 0 files" '[ "$RC" = 0 ] && [ -z "$(porcelain)" ] && has "suite-fold: ab-fold-01 folded 0, skipped 0, files changed 0"'

# ── G7: --allow-spec-refs: a frozen plan under .harness/specs/ is no placement
mkrepo g7
mem spec.bh-1-test.sh sp1
mem spec.bh-2-test.sh sp2
mkdir -p "$R/.harness/specs/BH-1" "$R/docs"
printf 'Test: tests/spec.bh-1-test.sh\n' > "$R/.harness/specs/BH-1/plan.md"
printf 'see tests/spec.bh-2-test.sh\n' > "$R/docs/live.md"
commit base
fold spec
check "G7 without the flag: unplaced .harness/specs/BH-1/plan.md" 'has "SKIP tests/spec.bh-1-test.sh BH-1 unplaced .harness/specs/BH-1/plan.md"'
fold spec --allow-spec-refs --write
check "G7 with the flag the member folds (rc $RC)" '[ "$RC" = 0 ] && has "FOLD tests/spec.bh-1-test.sh BH-1"'
check "G7 a live doc still places its member" 'has "SKIP tests/spec.bh-2-test.sh BH-2 unplaced docs/live.md"'
check "G7 the spec plan is not edited" '[ "$(cat "$R/.harness/specs/BH-1/plan.md")" = "Test: tests/spec.bh-1-test.sh" ]'
mkrepo g7b
mem spx.bh-1-test.sh sx1
mkdir -p "$R/.harness/specsx"; printf 'tests/spx.bh-1-test.sh\n' > "$R/.harness/specsx/n.md"
commit base
fold spx --allow-spec-refs
check "G7 a near-miss dir .harness/specsx/ is still a placement" 'has "SKIP tests/spx.bh-1-test.sh BH-1 unplaced .harness/specsx/n.md"'
"$TOOL" plan --allow-spec-refs --repo "$R" >/dev/null 2>&1; check "G7 plan --allow-spec-refs rc 2" '[ $? = 2 ]'

# ── G6: usage ───────────────────────────────────────────────────────────────
"$TOOL" fold ab-fold-01 --with ab-fold-01 --repo "$R" >/dev/null 2>&1; check "G6 --with equal to the topic rc 2" '[ $? = 2 ]'
"$TOOL" fold ab-fold-01 --with alpha --with alpha --repo "$R" >/dev/null 2>&1; check "G6 repeated --with rc 2" '[ $? = 2 ]'
"$TOOL" fold ab-fold-01 --with 'Bad!' --repo "$R" >/dev/null 2>&1; check "G6 bad --with topic rc 2" '[ $? = 2 ]'
"$TOOL" plan --with alpha --repo "$R" >/dev/null 2>&1; check "G6 plan --with rc 2" '[ $? = 2 ]'
"$TOOL" plan --allow-exit --repo "$R" >/dev/null 2>&1; check "G6 plan --allow-exit rc 2" '[ $? = 2 ]'
check "G6 writes nothing" '[ -z "$(porcelain)" ]'

# ── G8: docs and allowlist registries ───────────────────────────────────────
mkrepo g8
mem dr.bh-1-test.sh d1
mem dr.bh-2-test.sh d2
mem dr.bh-3-test.sh d3
mkdir -p "$R/docs/notes" "$R/docs/verification-map/entries" "$R/tests/fixtures"
printf 'Pinned by tests/dr.bh-1-test.sh and tests/other-test.sh.\n' > "$R/docs/notes/2026-01-01-BH-1-x.md"
printf '| row | tests/dr.bh-2-test.sh |\n' > "$R/docs/verification-map/entries/BH-2.md"
printf '# header line\n# second header\ntests/a-test.sh\ntests/dr.a-test.sh\ntests/dr.bh-1-test.sh\ntests/dr.bh-3-test.sh\ntests/zz-test.sh\n' > "$R/tests/fixtures/suite-hub-allowlist.txt"
printf 'docs/verification-map/README.md\n' > "$R/.gitignore"
commit base
printf 'generated tests/dr.bh-3-test.sh\n' > "$R/docs/verification-map/README.md"
fold dr
check "G8 dry run: all 3 fold (rc $RC: $OUT)" '[ "$RC" = 0 ] && has "FOLD tests/dr.bh-1-test.sh BH-1" && has "FOLD tests/dr.bh-2-test.sh BH-2" && has "FOLD tests/dr.bh-3-test.sh BH-3"'
check "G8 dry run changes 0 files" '[ -z "$(porcelain)" ]'
fold dr --write
check "G8 write rc 0 (got $RC)" '[ "$RC" = 0 ]'
check "G8 a note names the target" '[ "$(cat "$R/docs/notes/2026-01-01-BH-1-x.md")" = "Pinned by tests/dr-test.sh and tests/other-test.sh." ]'
check "G8 a verification-map entry names the target" '[ "$(cat "$R/docs/verification-map/entries/BH-2.md")" = "| row | tests/dr-test.sh |" ]'
check "G8 the allowlist stays sorted and unique, header kept" '[ "$(cat "$R/tests/fixtures/suite-hub-allowlist.txt")" = "$(printf "# header line\n# second header\ntests/a-test.sh\ntests/dr-test.sh\ntests/dr.a-test.sh\ntests/zz-test.sh")" ]'
check "G8 REG line for the allowlist" 'has "REG  tests/fixtures/suite-hub-allowlist.txt tests/dr.bh-3-test.sh -> tests/dr-test.sh"'
check "G8 an untracked file that matches a registry glob is not edited" '[ "$(cat "$R/docs/verification-map/README.md")" = "generated tests/dr.bh-3-test.sh" ]'
mkrepo g8b
mem dq.bh-1-test.sh q1
mkdir -p "$R/docs/notes"
printf 'see dq.bh-1-test.sh\n' > "$R/docs/notes/n.md"
commit base
fold dq --write
check "G8 a bare name in a note skips the member" 'has "SKIP tests/dq.bh-1-test.sh BH-1 registry docs/notes/n.md bare-name" && [ -e "$R/tests/dq.bh-1-test.sh" ]'
mkrepo g8c
mem dp.bh-1-test.sh p1
mem dp.bh-2-test.sh p2
mkdir -p "$R/docs/notes"
printf 'see tests/dp.bh-1-test.sh\n' > "$R/docs/notes/n.md"
commit base
echo '[{"number":56,"files":[{"path":"docs/notes/n.md"}]}]' > "$C/prs.json"
fold dp --write
check "G8 a registry file in an open PR skips the member" 'has "SKIP tests/dp.bh-1-test.sh BH-1 registry-open-pr docs/notes/n.md #56" && [ "$(cat "$R/docs/notes/n.md")" = "see tests/dp.bh-1-test.sh" ]'
check "G8 the other member folds" 'has "FOLD tests/dp.bh-2-test.sh BH-2"'

# ── G9: --rewrite-comment-refs ───────────────────────────────────────────────
mkrepo g9
for k in 1 2 3 4 5 6 7 8 9; do mem "cm.bh-$k-test.sh" "c$k"; done
mem zz.bh-90-test.sh z90 '# the same shape as tests/cm.bh-7-test.sh'
mkdir -p "$R/bin" "$R/docs" "$R/tests/fixtures" "$R/worker"
printf '#!/bin/bash\n# see tests/cm.bh-1-test.sh for the cases\n  # and tests/cm.bh-1-test.sh again\necho hi\n' > "$R/bin/tool.sh"
printf '#!/bin/bash\nbash tests/cm.bh-2-test.sh\n' > "$R/bin/run.sh"
printf '#!/bin/bash\ncat > x <<EOF\n# tests/cm.bh-3-test.sh\nEOF\n' > "$R/bin/hd.sh"
printf '# cm.bh-4-test.sh is the model\n' > "$R/bin/bare.sh"
printf '# tests/cm.bh-5-test.sh\n' > "$R/docs/other.md"
printf '# tests/cm.bh-6-test.sh\n' > "$R/tests/fixtures/f.txt"
printf '#!/bin/bash\n# tests/cm.bh-8-test.sh\n' > "$R/bin/tool2.sh"
printf '// pinned by tests/cm.bh-9-test.sh\nexport const x = 1;\n' > "$R/worker/a.js"
commit base
echo '[{"number":55,"files":[{"path":"bin/tool2.sh"}]}]' > "$C/prs.json"
fold cm
check "G9 without the flag a comment places its member" 'has "SKIP tests/cm.bh-1-test.sh BH-1 unplaced bin/tool.sh"'
fold cm --rewrite-comment-refs
check "G9 dry run rc 0 (got $RC)" '[ "$RC" = 0 ]'
check "G9 dry run changes 0 files" '[ -z "$(porcelain)" ]'
check "G9 a comment-only file does not place the member" 'has "FOLD tests/cm.bh-1-test.sh BH-1"'
check "G9 a live line places the member" 'has "SKIP tests/cm.bh-2-test.sh BH-2 unplaced bin/run.sh"'
check "G9 a heredoc line places the member" 'has "SKIP tests/cm.bh-3-test.sh BH-3 unplaced bin/hd.sh"'
check "G9 a bare name in a comment places the member" 'has "SKIP tests/cm.bh-4-test.sh BH-4 unplaced bin/bare.sh"'
check "G9 a markdown heading places the member" 'has "SKIP tests/cm.bh-5-test.sh BH-5 unplaced docs/other.md"'
check "G9 a fixture places the member" 'has "SKIP tests/cm.bh-6-test.sh BH-6 unplaced tests/fixtures/f.txt"'
check "G9 a comment in another member does not place it" 'has "FOLD tests/cm.bh-7-test.sh BH-7"'
check "G9 a comment file in an open PR skips the member" 'has "SKIP tests/cm.bh-8-test.sh BH-8 ref-open-pr bin/tool2.sh #55"'
check "G9 a // comment in .js does not place the member" 'has "FOLD tests/cm.bh-9-test.sh BH-9"'
Z90=$(cat "$R/tests/zz.bh-90-test.sh")
fold cm --rewrite-comment-refs --write
check "G9 write rc 0 (got $RC)" '[ "$RC" = 0 ]'
check "G9 the comments name the target" '[ "$(cat "$R/bin/tool.sh")" = "$(printf "#!/bin/bash\n# see tests/cm-test.sh for the cases\n  # and tests/cm-test.sh again\necho hi")" ]'
check "G9 REF line" 'has "REF  bin/tool.sh tests/cm.bh-1-test.sh -> tests/cm-test.sh"'
check "G9 the .js comment names the target" 'grep -qx "// pinned by tests/cm-test.sh" "$R/worker/a.js"'
check "G9 the other member is byte for byte" '[ "$(cat "$R/tests/zz.bh-90-test.sh")" = "$Z90" ]'
check "G9 the live, heredoc, bare, md, fixture and open-PR files are unchanged" '[ -z "$(git -C "$R" status --porcelain -- bin/run.sh bin/hd.sh bin/bare.sh docs/other.md tests/fixtures/f.txt bin/tool2.sh)" ]'
"$TOOL" plan --rewrite-comment-refs --repo "$R" >/dev/null 2>&1; check "G9 plan --rewrite-comment-refs rc 2" '[ $? = 2 ]'

# ── P1/P2: partition and order ──────────────────────────────────────────────
mkrepo p1
mem solo.bh-1-test.sh so1
mem lone-x.bh-2-test.sh lx2
mem pair-a.bh-3-test.sh pa3
mem pair-b.bh-4-test.sh pb4
mem nohy.bh-5-test.sh n5
mem nohy.bh-6-test.sh n6
mem big-a.bh-7-test.sh ba7
mem big-a.bh-8-test.sh ba8
mem big-b.bh-9-test.sh bb9
mem big-c.bh-10-test.sh bc10
printf '#!/bin/bash\necho x\n' > "$R/tests/other-test.sh"
commit base
bplan
check "P1 rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "P1 partition lines in order" '[ "$(grep -v "^#" <<<"$OUT" | paste -sd"|")" = "big-fold-01 big-a big-b big-c|nohy-fold-01 nohy|pair-fold-01 pair-a pair-b" ]'
check "P1 1-member groups dropped" '! grep -qE "(solo|lone)" <<<"$(grep -v "^#" <<<"$OUT")"'
check "P1 projected count: 11 suites now, 8 members into 3 targets" 'has "# partition: 3 groups, 3 chunks, 8 members; suites now 11, after every chunk folds 6"'
check "P1 knob line at defaults" 'has "# knobs: group_max_members=25 batch_max_members=150 batch_max_kb=150"'
bplan --next
check "P2 next batch starts with the largest group (rc $RC)" '[ "$RC" = 0 ] && [ "$(grep -v "^#" <<<"$OUT" | head -1)" = "big-fold-01 big-a big-b big-c" ]'
check "P2 batch header" 'grep -qE "^# batch config/suite-fold.d/bh-10687.b001.txt: 3 chunks, 8 members, [0-9]+ KB$" <<<"$OUT"'
check "P2 dry plan writes nothing" '[ -z "$(porcelain)" ]'

# ── P3: batch caps ──────────────────────────────────────────────────────────
OUT=$(SUITE_FOLD_BATCH_MAX_MEMBERS=4 PATH="$T/fakebin:$PATH" "$BATCH" plan --next --repo "$R" --prs "$C/prs.json" --quarantine "$C/q" 2>&1)
check "P3 batch stops at 4 members" 'grep -qE "^# batch .*: 1 chunks, 4 members, " <<<"$OUT" && [ "$(grep -vc "^#" <<<"$OUT")" = 1 ]'
mkrepo p3
mem fat-a.bh-1-test.sh fa1; mem fat-a.bh-2-test.sh fa2
mem fat-b.bh-3-test.sh fb3; mem fat-b.bh-4-test.sh fb4
for f in "$R"/tests/fat-*.bh-*-test.sh; do pad "$f" 6144; done
commit base
KB_A=$(( ($(cat "$R"/tests/fat-a.bh-*-test.sh | wc -c) + 1023) / 1024 ))
OUT=$(SUITE_FOLD_BATCH_MAX_KB=20 PATH="$T/fakebin:$PATH" "$BATCH" plan --repo "$R" --prs "$C/prs.json" 2>&1)
check "P3 the KB cap splits the group into two chunks" '[ "$(grep -v "^#" <<<"$OUT" | paste -sd"|")" = "fat-fold-01 fat-a|fat-fold-02 fat-b" ]'
OUT=$(SUITE_FOLD_BATCH_MAX_KB=20 PATH="$T/fakebin:$PATH" "$BATCH" plan --next --repo "$R" --prs "$C/prs.json" --quarantine "$C/q" 2>&1)
check "P3 batch stops at the KB cap ($KB_A KB): $(head -3 <<<"$OUT")" 'has "# batch config/suite-fold.d/bh-10687.b001.txt: 1 chunks, 2 members, $KB_A KB"'

# ── P4: group cap; an exact topic is never split ────────────────────────────
mkrepo p4
mem tri-a.bh-1-test.sh t1
mem tri-b.bh-2-test.sh t2
mem tri-c.bh-3-test.sh t3; mem tri-c.bh-4-test.sh t4
mem trio.bh-5-test.sh o5; mem trio.bh-6-test.sh o6; mem trio.bh-7-test.sh o7
mem qu-a.bh-8-test.sh q8; mem qu-b.bh-9-test.sh q9; mem qu-b.bh-10-test.sh q10
commit base
OUT=$(SUITE_FOLD_GROUP_MAX_MEMBERS=2 PATH="$T/fakebin:$PATH" "$BATCH" plan --repo "$R" --prs "$C/prs.json" 2>&1)
check "P4 group cap 2: tri splits, trio stays whole: $(grep -v '^#' <<<"$OUT" | paste -sd'|')" '[ "$(grep -v "^#" <<<"$OUT" | paste -sd"|")" = "tri-fold-01 tri-a tri-b|tri-fold-02 tri-c|qu-fold-01 qu-b|trio-fold-01 trio" ]'
check "P4 a chunk of 1 member (qu-a) is dropped, its nn not used" '! grep -q "qu-a" <<<"$OUT"'

# ── P5: knob fallbacks; target name collision ───────────────────────────────
OUT=$(SUITE_FOLD_GROUP_MAX_MEMBERS=abc SUITE_FOLD_BATCH_MAX_MEMBERS=0 SUITE_FOLD_BATCH_MAX_KB=9999 PATH="$T/fakebin:$PATH" "$BATCH" plan --repo "$R" --prs "$C/prs.json" 2>&1)
check "P5 bad knob values fall back" 'has "# knobs: group_max_members=25 batch_max_members=150 batch_max_kb=150"'
check "P5 fallback group cap keeps tri whole" 'grep -qx "tri-fold-01 tri-a tri-b tri-c" <<<"$OUT"'
OUT=$(SUITE_FOLD_GROUP_MAX_MEMBERS=2 SUITE_FOLD_BATCH_MAX_MEMBERS=2 SUITE_FOLD_BATCH_MAX_KB=10 PATH="$T/fakebin:$PATH" "$BATCH" plan --repo "$R" --prs "$C/prs.json" 2>&1)
check "P5 in-range knob values are used" 'has "# knobs: group_max_members=2 batch_max_members=2 batch_max_kb=10"'
printf '#!/bin/bash\necho hand\n' > "$R/tests/tri-fold-01-test.sh"; commit hand
bplan
check "P5 a hand suite on the target name takes the next nn" 'grep -qx "tri-fold-02 tri-a tri-b tri-c" <<<"$OUT"'

# ── P6: batch files ─────────────────────────────────────────────────────────
mkrepo p6
for k in 1 2; do mem "cat-a.bh-$k-test.sh" "c$k"; done
for k in 3 4; do mem "dog.bh-$k-test.sh" "d$k"; done
: > "$R/config/suite-fold.d/bh-10687.txt"
commit base
bplan --next --write
F1="$R/config/suite-fold.d/bh-10687.b001.txt"
check "P6 --write writes b001 (rc $RC: $OUT)" '[ "$RC" = 0 ] && [ -s "$F1" ] && has "suite-fold-batch: wrote config/suite-fold.d/bh-10687.b001.txt"'
check "P6 b001 holds the batch lines" '[ "$(grep -v "^#" "$F1" | paste -sd"|")" = "cat-fold-01 cat-a|dog-fold-01 dog" ]'
check "P6 the wave file bh-10687.txt stays empty" '[ ! -s "$R/config/suite-fold.d/bh-10687.txt" ]'
S1=$(sha256sum < "$F1")
bplan --next --write
check "P6 a second --write writes b002, never rewrites b001" '[ "$RC" = 0 ] && [ -s "$R/config/suite-fold.d/bh-10687.b002.txt" ] && [ "$(sha256sum < "$F1")" = "$S1" ]'
rm "$R/config/suite-fold.d/bh-10687.b002.txt"; : > "$R/config/suite-fold.d/bh-10687.b002.txt"
bplan --next --write
check "P6 an empty b002 is filled" '[ -s "$R/config/suite-fold.d/bh-10687.b002.txt" ] && [ ! -e "$R/config/suite-fold.d/bh-10687.b003.txt" ]'
"$BATCH" plan --bogus --repo "$R" >/dev/null 2>&1; check "P6 unknown option rc 2" '[ $? = 2 ]'
"$BATCH" nope >/dev/null 2>&1; check "P6 unknown verb rc 2" '[ $? = 2 ]'

# ── P7: --next passes over a chunk that cannot fold ─────────────────────────
mkrepo p7
for k in 1 2 3 7; do mem "stuck-a.bh-$k-test.sh" "st$k"; done
mem ok-a.bh-4-test.sh ok4; mem ok-b.bh-5-test.sh ok5; mem ok-c.bh-6-test.sh ok6
printf 'stuck-a.bh-1-test.sh\nstuck-a.bh-2-test.sh\nstuck-a.bh-7-test.sh\nok-c.bh-6-test.sh\n' > "$C/q"
commit base
bplan --next
check "P7 rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "P7 the stuck chunk is passed over with its count" 'has "# pass-over stuck-fold-01: 1 of 4 members fold"'
check "P7 the next chunk is the batch" '[ "$(grep -v "^#" <<<"$OUT" | paste -sd"|")" = "ok-fold-01 ok-a ok-b ok-c" ]'
check "P7 the header counts folding members only (2 of 3)" 'grep -qE "^# batch config/suite-fold.d/bh-10687.b001.txt: 1 chunks, 2 members, [0-9]+ KB$" <<<"$OUT"'
: > "$C/q"
bplan --next
check "P7 with nothing quarantined the larger group comes first" '[ "$(grep -v "^#" <<<"$OUT" | head -1)" = "stuck-fold-01 stuck-a" ] && grep -qE "^# batch .*: 2 chunks, 7 members, " <<<"$OUT"'
OUT=$(PATH="$T/fakebin:$PATH" "$BATCH" plan --next --repo "$R" --prs "$C/prs.json" 2>&1)
check "P7 no --quarantine: nothing folds, no batch" 'has "# batch: 0 chunks (no chunk has 2 members that fold)"'

# ── R1: run --write on a 3-member batch ─────────────────────────────────────
mkrepo r1
mem rr-a.bh-1-test.sh ra1
mem rr-a.bh-2-test.sh ra2
mem rr-b.bh-3-test.sh rb3
printf '#!/bin/bash\necho "PASS: other"\n' > "$R/tests/other-test.sh"
echo 'rr-fold-01 rr-a rr-b' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
: > "$T/calls"
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R1 rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "R1 suite count line" 'has "suite count tests/*.sh: before 4 after 2"'
check "R1 members line" 'has "members folded 3, skipped 0"'
check "R1 pass-line line" 'has "pass lines: base 6 folded 6 equal=yes"'
check "R1 fail line" 'has "fails: base 0 folded 0"'
check "R1 moved-bytes line" 'has "moved-bytes: 3 blocks identical"'
check "R1 TEST-CHANGE lines" '[ "$(grep -c "^TEST-CHANGE: tests/rr-" <<<"$OUT")" = 3 ]'
check "R1 the fold happened" '[ -e "$R/tests/rr-fold-01-test.sh" ] && [ ! -e "$R/tests/rr-a.bh-1-test.sh" ]'
check "R1 runner-minutes line with no durations file" 'has "runner-minutes (merge-queue corpus): not measured (no --durations file)"'
check "R1 0 calls to gh, curl or claude: $(head -3 "$T/calls")" '[ ! -s "$T/calls" ]'
check "R1 wall seconds line" 'grep -qE "^wall seconds on this box \(one suite at a time\): folded members on the base [0-9]+\.[0-9], their folded targets [0-9]+\.[0-9]$" <<<"$OUT"'
check "R1 the run commits nothing" '[ "$(git -C "$R" rev-list --count HEAD)" = 1 ]'

# ── R2: temp paths normalize; a line on one side only is a mismatch ─────────
mkrepo r2
mem tmp.bh-1-test.sh tp1 'echo "PASS: wrote $T/out.txt"'
mem tmp.bh-2-test.sh tp2
echo 'tmp' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R2 different mktemp paths compare equal (rc $RC: $OUT)" '[ "$RC" = 0 ] && has "pass lines: base 5 folded 5 equal=yes"'
mkrepo r2b
mem odd.bh-1-test.sh od1 '[ -n "${SUITE_FOLD_FAIL+x}" ] && echo "PASS: only when folded"'
mem odd.bh-2-test.sh od2
echo 'odd' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R2 an extra folded pass line: rc 1 (got $RC)" '[ "$RC" = 1 ] && has "pass lines: base 4 folded 5 equal=no"'
check "R2 the mismatch names the line" 'has "only-folded: PASS: only when folded"'

# ── R3: a member red on base is red the same way when folded ────────────────
mkrepo r3
mem red.bh-1-test.sh rd1 'echo "FAIL: broken case"; FAIL=1'
mem red.bh-2-test.sh rd2
echo 'red' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R3 equal sets and fail counts: rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ] && has "pass lines: base 4 folded 4 equal=yes" && has "fails: base 2 folded 2"'
check "R3 the red member is named" 'has "red-on-base: tests/red.bh-1-test.sh exit 1 (red before the fold too)" && ! grep -q "red-on-base: tests/red.bh-2" <<<"$OUT"'

mkrepo r3b
mem flk.bh-1-test.sh fk1 '[ -n "${SUITE_FOLD_FAIL+x}" ] && echo "FAIL: only when folded"'
mem flk.bh-2-test.sh fk2
echo 'flk' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R3 a FAIL line only in the folded run: rc 1 (got $RC: $OUT)" '[ "$RC" = 1 ] && has "pass lines: base 4 folded 4 equal=yes" && has "fails: base 0 folded 1"'

# ── R4: okay / PASSWORD are not pass lines; 0-pass member by exit code ──────
mkrepo r4
mem near.bh-1-test.sh nr1 'echo "okay then"; echo "PASSWORD=fixture-not-a-secret"; echo "ok - tap style"'
mem near.bh-2-test.sh nr2
cat > "$R/tests/near.bh-3-test.sh" <<'EOF'
#!/bin/bash
. "$(dirname "$0")/lib/scratch.sh" || exit 1
echo "nothing to see"
EOF
echo 'near' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R4 only PASS and ok words count (rc $RC: $OUT)" '[ "$RC" = 0 ] && has "pass lines: base 5 folded 5 equal=yes"'
check "R4 a member with 0 pass lines is compared by exit code" 'has "no-pass-lines: tests/near.bh-3-test.sh exit base 0 folded 0"'

# ── R5: a block that differs by one byte from HEAD ──────────────────────────
mkrepo r5
mem mv.bh-1-test.sh mv1
mem mv.bh-2-test.sh mv2
echo 'mv' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
cat > "$C/tool.sh" <<EOF
#!/bin/bash
"$TOOL" "\$@"; rc=\$?
[ -f "$R/tests/mv-test.sh" ] && sed -i 's/PASS: mv2 a/PASS: mv2 A/' "$R/tests/mv-test.sh"
exit \$rc
EOF
chmod +x "$C/tool.sh"
OUT=$(HARNESS_TEST_SANDBOX=1 SUITE_FOLD_BATCH_TOOL="$C/tool.sh" "$BATCH" run "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q" 2>&1); RC=$?
check "R5 a changed byte: rc 1 (got $RC: $OUT)" '[ "$RC" = 1 ] && has "moved-bytes: MISMATCH tests/mv.bh-2-test.sh"'
check "R5 the 1-byte change is the only mismatch" '! grep -q "MISMATCH tests/mv.bh-1-test.sh" <<<"$OUT"'

# ── R6: refusals ────────────────────────────────────────────────────────────
mkrepo r6
mem ref-a.bh-1-test.sh f1; mem ref-a.bh-2-test.sh f2
mem ref-b.bh-3-test.sh f3; mem ref-b.bh-4-test.sh f4
printf 'ref-fold-01 ref-a\nref-fold-02 ref-b\n' > "$R/config/suite-fold.d/bh-10687.b001.txt"
printf 'ref-fold-01 ref-a\nref-fold-02 ref-a\n' > "$R/config/suite-fold.d/bh-10687.b002.txt"
commit base
echo scratch > "$R/untracked.txt"
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R6 dirty tree: rc 1 (got $RC: $OUT)" '[ "$RC" = 1 ] && grep -q "dirty" <<<"$OUT"'
check "R6 dirty tree: 0 files changed" '[ "$(porcelain)" = "?? untracked.txt" ]'
rm "$R/untracked.txt"
OUT=$(SUITE_FOLD_BATCH_MAX_MEMBERS=3 PATH="$T/fakebin:$PATH" "$BATCH" run "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q" 2>&1); RC=$?
check "R6 over the member cap: rc 1 (got $RC: $OUT)" '[ "$RC" = 1 ] && grep -q "over-cap members 4 > 3" <<<"$OUT"'
check "R6 over cap: 0 files changed" '[ -z "$(porcelain)" ]'
OUT=$(SUITE_FOLD_BATCH_MAX_KB=10 PATH="$T/fakebin:$PATH" "$BATCH" run "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --prs "$C/prs.json" --quarantine "$C/q" 2>&1); RC=$?
check "R6 under both caps, dry run: rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ] && [ -z "$(porcelain)" ] && has "would fold 4 members in 2 lines (1 KB), skip 0"'
brun "$R/config/suite-fold.d/bh-10687.b002.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R6 a topic named twice: rc 1 (got $RC)" '[ "$RC" = 1 ] && grep -q "topic-twice ref-a" <<<"$OUT" && [ -z "$(porcelain)" ]'
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --quarantine "$C/q" --prs "$C/none.json"
check "R6 an unread PR snapshot folds nothing: rc 1 (got $RC)" '[ "$RC" = 1 ] && grep -q "nothing folded" <<<"$OUT" && [ -z "$(porcelain)" ]'

# ── R7: runner-minutes from a durations file ────────────────────────────────
mkrepo r7
mem du-a.bh-1-test.sh da1
mem du-a.bh-2-test.sh da2
mem du-b.bh-3-test.sh db3
printf '#!/bin/bash\necho "PASS: other"\n' > "$R/tests/other-test.sh"
echo 'du-fold-01 du-a du-b' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
printf '# source: fixture\ntests/du-a.bh-1-test.sh\t30\t1\ntests/du-a.bh-2-test.sh\t90\t1\ntests/other-test.sh\t60\t1\ntests/gone-test.sh\t600\t1\n' > "$C/dur.tsv"
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q" --durations "$C/dur.tsv"
check "R7 rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "R7 runner-minutes line" 'has "runner-minutes (merge-queue corpus): before 3.0 after 3.0 (estimate; 1 suites with no duration row; source: fixture)"'
printf 'tests/du-fold-01-test.sh\t45\t2\ntests/other-test.sh\t60\t2\n' > "$C/dur2.tsv"
git -C "$R" checkout -q -- . && git -C "$R" clean -qfd
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q" --durations "$C/dur2.tsv"
check "R7 a measured target row is used, not the estimate (rc $RC: $(grep runner <<<"$OUT"))" 'has "runner-minutes (merge-queue corpus): before 1.0 after 1.8 (estimate; 3 suites with no duration row; source: -)"'
printf '# source: none\n# no artifact and no seed\n' > "$C/dur0.tsv"
git -C "$R" checkout -q -- . && git -C "$R" clean -qfd
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q" --durations "$C/dur0.tsv"
check "R7 a durations file with 0 rows is not measured (rc $RC: $(grep runner <<<"$OUT"))" 'has "runner-minutes (merge-queue corpus): not measured (the durations file has 0 rows; source: none)"'

# ── R8: the driver passes --allow-spec-refs and --allow-exit ────────────────
mkrepo r8
mem sp-a.bh-1-test.sh s81
mem sp-b.bh-2-test.sh s82 'command -v no-such-tool-zz >/dev/null || { echo "skipping: no tool"; exit 0; }'
mkdir -p "$R/.harness/specs/BH-1"
printf 'Tests: tests/sp-a.bh-1-test.sh tests/sp-b.bh-2-test.sh\n' > "$R/.harness/specs/BH-1/plan.md"
echo 'sp-fold-01 sp-a sp-b' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R8 spec-plan names do not block the batch (rc $RC: $OUT)" '[ "$RC" = 0 ] && has "members folded 2, skipped 0"'
check "R8 the spec plan is not edited" 'grep -qx "Tests: tests/sp-a.bh-1-test.sh tests/sp-b.bh-2-test.sh" "$R/.harness/specs/BH-1/plan.md"'

# ── R9: the driver passes --rewrite-comment-refs ────────────────────────────
mkrepo r9
mem cr-a.bh-1-test.sh c91
mem cr-b.bh-2-test.sh c92
mkdir -p "$R/bin"
printf '#!/bin/bash\n# the cases: tests/cr-a.bh-1-test.sh and tests/cr-b.bh-2-test.sh\n' > "$R/bin/cr.sh"
echo 'cr-fold-01 cr-a cr-b' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R9 comment references do not block the batch (rc $RC: $OUT)" '[ "$RC" = 0 ] && has "members folded 2, skipped 0"'
check "R9 the report carries the REF lines" '[ "$(grep -c "^REF  bin/cr.sh " <<<"$OUT")" = 2 ]'
check "R9 the comment names the target" 'grep -qx "# the cases: tests/cr-fold-01-test.sh and tests/cr-fold-01-test.sh" "$R/bin/cr.sh"'

# ── R10: a member a line-1 member runs stays placed after line 1 folds ──────
# xa.bh-1 runs tests/xb.bh-3-test.sh (a live reference). The dry run skips
# xb.bh-3 as unplaced; the write must skip it too, though line 1's target is
# a new (untracked) file when line 2 folds.
mkrepo r10
mem xa.bh-1-test.sh x1 'bash "$(dirname "$0")/xb.bh-3-test.sh" >/dev/null 2>&1 || true'
mem xa.bh-2-test.sh x2
mem xb.bh-3-test.sh x3
mem xb.bh-4-test.sh x4
mem xb.bh-5-test.sh x5
printf 'xa-fold-01 xa\nxb-fold-01 xb\n' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R10 rc 0 (got $RC: $OUT)" '[ "$RC" = 0 ]'
check "R10 the referenced member is skipped as unplaced" 'grep -q "^  SKIP tests/xb.bh-3-test.sh BH-3 unplaced tests/xa.bh-1-test.sh$" <<<"$OUT"'
check "R10 the referenced member is still a file" '[ -e "$R/tests/xb.bh-3-test.sh" ] && ! grep -q "suite-fold BH-3 " "$R/tests/xb-fold-01-test.sh"'
check "R10 members folded 4" 'has "members folded 4, skipped 1"'
check "R10 the index is left as found (no intent-to-add entry)" '[ -z "$(git -C "$R" ls-files -- tests/xa-fold-01-test.sh tests/xb-fold-01-test.sh)" ]'

# ── R11: a base where every member stops at once proves nothing ─────────────
mkrepo r11
for k in 1 2; do
  printf '#!/bin/bash\n. "$(dirname "$0")/lib/scratch.sh" || exit 1\necho "guard: refused"\nexit 3\n' > "$R/tests/vb.bh-$k-test.sh"
done
echo 'vb-fold-01 vb' > "$R/config/suite-fold.d/bh-10687.b001.txt"
commit base
brun "$R/config/suite-fold.d/bh-10687.b001.txt" --repo "$R" --write --prs "$C/prs.json" --quarantine "$C/q"
check "R11 rc 1 (got $RC: $OUT)" '[ "$RC" = 1 ]'
check "R11 REFUSE vacuous-base" 'grep -q "^suite-fold-batch: REFUSE vacuous-base: all 2 members exited non-zero with 0 pass lines" <<<"$OUT"'
check "R11 0 files changed" '[ -z "$(porcelain)" ]'

echo "suite-fold-batch.bh-10687: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
