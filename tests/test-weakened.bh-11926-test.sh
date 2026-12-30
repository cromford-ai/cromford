#!/bin/bash
# tests/test-weakened.bh-11926-test.sh — BH-11926: the weakened-test scanner
# (bin/lib/test-weakened.sh) and the risk tier it raises.
#
#   W1-W13 tw_scan on real `git diff -M` output, one case per row of the plan's
#          decision table (what is reported, and what is not)
#   C1     tw_compare_diff: the same rule on a GitHub compare answer
#   A1-A8  tw_has_assertion: suites with and without a real assertion
#   R1-R5  rt_weakened_apply (bin/lib/risk-tier.sh)
#   G1-G3  T6 through the production path: bin/lead-review.sh tick, gate 60
#          (bin/lib/lead-gates.d/60-risk.sh) posts tier high
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/test-weakened.bh-11926-test.sh
# hub-load: G1-G3 drive the lead gate through the real tick, the only caller of 60-risk.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3], got [$2]"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.com GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.com
export GIT_AUTHOR_DATE='2026-12-27T12:00:00Z' GIT_COMMITTER_DATE='2026-12-27T12:00:00Z'

LIB="$REPO/bin/lib/test-weakened.sh"
# shellcheck source=bin/lib/test-weakened.sh
. "$LIB" 2>/dev/null || bad "setup: $LIB does not load"

# ── the repo every W case starts from ──
G="$T/g"; mkdir -p "$G/bin" "$G/tests" "$G/docs" "$G/worker/x/test"
cat > "$G/bin/pay.sh" <<'EOF'
#!/bin/bash
echo paid
EOF
cp "$G/bin/pay.sh" "$G/bin/keep.sh"
cat > "$G/tests/pay-test.sh" <<'EOF'
#!/bin/bash
# assert that the payment word is right
ok() { :; }
bad() { echo "FAIL: $1"; exit 1; }
out=$(bash bin/pay.sh)
[ "$out" = paid ] && ok || bad "word"
[ -n "$out" ] && ok || bad "empty"
echo end of the suite
EOF
cat > "$G/worker/x/test/a.test.js" <<'EOF'
import test from 'node:test';
import assert from 'node:assert/strict';
test('one', () => { assert.equal(1, 1); });
test('two', () => { assert.equal(2, 2); });
EOF
printf 'git push\n' > "$G/bin/push.sh"
printf '# pushing\n' > "$G/docs/push.md"
git -C "$G" init -q; git -C "$G" add -A; git -C "$G" commit -qm base
B=$(git -C "$G" rev-parse HEAD)
# scan — commit what the case did, print tw_scan of the diff, go back to base.
scan() {
  git -C "$G" add -A; git -C "$G" commit -qm case --allow-empty
  git -C "$G" -c core.quotePath=false diff -M "$B" HEAD | tw_scan 2>&1 | cut -f1,2 | tr '\t\n' ' ;'
  git -C "$G" reset -q --hard "$B"; git -C "$G" clean -qfd
}
F='--no-'"verify"

git -C "$G" rm -q tests/pay-test.sh
eq "W1 a deleted test whose source stays" "$(scan)" "deleted-test tests/pay-test.sh;"
git -C "$G" rm -q tests/pay-test.sh bin/pay.sh
eq "W2 a test deleted with the source it names" "$(scan)" ""
git -C "$G" rm -q tests/pay-test.sh bin/keep.sh
eq "W2b another deleted source does not excuse it" "$(scan)" "deleted-test tests/pay-test.sh;"
git -C "$G" mv tests/pay-test.sh tests/pay2-test.sh
eq "W3 a pure rename" "$(scan)" ""
git -C "$G" mv tests/pay-test.sh docs/pay.txt
eq "W3b a rename out of the tests" "$(scan)" "deleted-test tests/pay-test.sh;"
sed -i '/bad "empty"/d' "$G/tests/pay-test.sh"
eq "W4 a removed assertion" "$(scan)" "removed-assertion tests/pay-test.sh;"
sed -i '/two/d' "$G/worker/x/test/a.test.js"
eq "W4b a removed JS assertion" "$(scan)" "removed-assertion worker/x/test/a.test.js;"
sed -i 's/bad "empty"/bad "it is empty"/' "$G/tests/pay-test.sh"
eq "W5 one assertion replaced by one other" "$(scan)" ""
sed -i '/^# assert/d' "$G/tests/pay-test.sh"
eq "W6 an assertion word removed from a comment" "$(scan)" ""
sed -i "s/^test('two'/test.skip('two'/" "$G/worker/x/test/a.test.js"
eq "W7 test.skip(" "$(scan)" "skip worker/x/test/a.test.js;"
sed -i "s/^test('two'/xit('two'/" "$G/worker/x/test/a.test.js"
eq "W7b xit(" "$(scan)" "skip worker/x/test/a.test.js;"
printf "test.todo('three');\n" >> "$G/worker/x/test/a.test.js"
eq "W7c test.todo(" "$(scan)" "skip worker/x/test/a.test.js;"
printf '@pytest.mark.skip\ndef test_a():\n    assert True\n' > "$G/tests/test_a.py"
eq "W7d pytest.mark.skip" "$(scan)" "skip tests/test_a.py;"
sed -i '3i exit 0' "$G/tests/pay-test.sh"
eq "W8 an unconditional exit 0 above the assertions" "$(scan)" "skip tests/pay-test.sh;"
printf 'exit 0\n' >> "$G/tests/pay-test.sh"
eq "W8b exit 0 at the end of the suite" "$(scan)" ""
printf 'cat > x <<EOF\n#!/bin/bash\nexit 0\nEOF\n[ -s x ] || bad "stub"\n' >> "$G/tests/pay-test.sh"
eq "W8c exit 0 inside a heredoc" "$(scan)" ""
sed -i '3i if [ -z "$X" ]; then\nexit 0\nfi' "$G/tests/pay-test.sh"
eq "W8d a conditional exit 0" "$(scan)" ""
sed -i "s/{ assert.equal(2, 2); }/(t) => { if (!process.env.X) { t.skip('no X here'); return; } assert.equal(2, 2); }/" "$G/worker/x/test/a.test.js"
eq "W9b a run-time skip with a condition" "$(scan)" ""
mkdir -p "$G/catalog/fixtures"; printf '+git push %s\n' "$F" > "$G/catalog/fixtures/x.patch"
eq "W11b the flag in a fixture outside tests/" "$(scan)" ""
sed -i "s/'two'/'two: skip the empty row'/" "$G/worker/x/test/a.test.js"
eq "W9 the word skip in a title" "$(scan)" ""
printf 'git push %s\n' "$F" > "$G/bin/push.sh"
eq "W10 a new bypass flag in a script" "$(scan)" "bypass bin/push.sh;"
mkdir -p "$G/.github/workflows"; printf 'run: git commit %s\n' "$F" > "$G/.github/workflows/x.yml"
eq "W10b a new bypass flag in a workflow" "$(scan)" "bypass .github/workflows/x.yml;"
printf 'never use %s\n' "$F" >> "$G/docs/push.md"
printf '# never %s\ngit push\n' "$F" > "$G/bin/push.sh"
printf 'x="git push %s"\n' "$F" >> "$G/tests/pay-test.sh"
eq "W11 the flag in docs, a comment and a test fixture" "$(scan)" ""
# W12 the flag on a removed line only: base is a tree that has it
printf 'git push %s\n' "$F" > "$G/bin/push.sh"; git -C "$G" commit -qam has-flag; B2=$(git -C "$G" rev-parse HEAD)
printf 'git push\n' > "$G/bin/push.sh"; git -C "$G" commit -qam drops-flag
eq "W12 the flag on a removed line" "$(git -C "$G" diff -M "$B2" HEAD | tw_scan | wc -l | tr -d ' ')" 0
git -C "$G" reset -q --hard "$B"
# W13 a removed line that looks like a diff header is content, not a new file
printf -- '-- a/tests/z\n' >> "$G/tests/pay-test.sh"; git -C "$G" commit -qam hdr; B3=$(git -C "$G" rev-parse HEAD)
sed -i '/^-- a/d; /bad "empty"/d' "$G/tests/pay-test.sh"; git -C "$G" commit -qam hdr2
eq "W13 a removed '-- a/x' line does not end the file" "$(git -C "$G" diff "$B3" HEAD | tw_scan | cut -f1,2)" "$(printf 'removed-assertion\ttests/pay-test.sh')"
git -C "$G" reset -q --hard "$B"

# ── C1: a GitHub compare answer ──
cmpf() { jq -nc --argjson f "$1" '{files:$f}' > "$T/cmp.json"; }
PATCH_RM='@@ -5,3 +5,2 @@\n out=x\n-[ -n \"$out\" ] && ok || bad \"empty\"\n [ x ] && ok || bad \"word\"'
cmpf "[{\"filename\":\"tests/pay-test.sh\",\"status\":\"modified\",\"additions\":0,\"deletions\":1,\"changes\":1,\"patch\":\"$PATCH_RM\"}]"
eq "C1 a removed assertion in a compare patch" "$(tw_compare_diff "$T/cmp.json" | tw_scan | cut -f1,2)" "$(printf 'removed-assertion\ttests/pay-test.sh')"
cmpf '[{"filename":"tests/pay-test.sh","status":"removed","additions":0,"deletions":9,"changes":9}]'
eq "C1b a removed file with no patch" "$(tw_compare_diff "$T/cmp.json" | tw_scan | cut -f1,2)" "$(printf 'deleted-test\ttests/pay-test.sh')"

# ── A: tw_has_assertion ──
ha() { tw_has_assertion "$1" && echo yes || echo no; }
cp "$G/tests/pay-test.sh" "$T/a1-test.sh"; eq "A1 a real shell suite" "$(ha "$T/a1-test.sh")" yes
cat > "$T/a2-test.sh" <<'EOF'
#!/bin/bash
# FAIL when the assert is wrong
. "$(dirname "$0")/lib/scratch.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() {
  FAIL=$((FAIL+1)); echo "FAIL: $1"
}
bash bin/pay.sh
echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
EOF
eq "A2 only helper definitions and counters" "$(ha "$T/a2-test.sh")" no
printf '#!/bin/bash\nbash bin/pay.sh\necho done\n' > "$T/a3-test.sh"; eq "A3 a suite that only runs a script" "$(ha "$T/a3-test.sh")" no
printf '#!/bin/bash\n[ -s x ] || { echo "FAIL: no x"; exit 1; }\n' > "$T/a4-test.sh"; eq "A4 an inline FAIL with exit 1" "$(ha "$T/a4-test.sh")" yes
cp "$G/worker/x/test/a.test.js" "$T/a5.test.js"; eq "A5 a real JS test" "$(ha "$T/a5.test.js")" yes
printf "import test from 'node:test';\nimport assert from 'node:assert/strict';\n// assert.equal(1, 2)\n/* assert.ok(0) */\ntest('x', () => { run(); });\n" > "$T/a6.test.js"
eq "A6 a JS test that only imports assert" "$(ha "$T/a6.test.js")" no
printf "import { expect, it } from 'vitest';\nit('x', () => { expect(1).toBe(1); });\n" > "$T/a7.test.js"; eq "A7 expect()" "$(ha "$T/a7.test.js")" yes
eq "A8 an unreadable file has none" "$(ha "$T/none.test.js")" no

# ── R: rt_weakened_apply ──
# shellcheck source=bin/lib/risk-tier.sh
( . "$REPO/bin/lib/risk-tier.sh" >/dev/null 2>&1
  command -v rt_weakened_apply >/dev/null 2>&1 || { echo "R0 rt_weakened_apply is not defined"; exit 0; }
  r() { local g; g=$(rt_weakened_apply "$T/cmp.json" "$2" "$3"); [ "$g" = "$4" ] || echo "$1: want [$4], got [$g]"; }
  cmpf "[{\"filename\":\"tests/pay-test.sh\",\"status\":\"modified\",\"additions\":0,\"deletions\":1,\"changes\":1,\"patch\":\"$PATCH_RM\"}]"
  r R1 medium "40 lines" "$(printf 'high\tweakened-test: removed-assertion tests/pay-test.sh')"
  r R2 low "docs" "$(printf 'high\tweakened-test: removed-assertion tests/pay-test.sh')"
  r R3 high "a high path" "$(printf 'high\ta high path')"
  cmpf '[{"filename":"tests/pay-test.sh","status":"modified","additions":900,"deletions":1,"changes":901}]'
  r R4 low "docs" "$(printf 'medium\tunread test patch: tests/pay-test.sh; docs')"
  cmpf '[{"filename":"bin/pay.sh","status":"modified","additions":1,"deletions":0,"changes":1,"patch":"@@ -1 +1,2 @@\n x\n+y"},{"filename":"tests/b-test.sh","previous_filename":"tests/a-test.sh","status":"renamed","additions":0,"deletions":0,"changes":0}]'
  r R5 medium "40 lines" "$(printf 'medium\t40 lines')"
) > "$T/r.out" 2>&1
[ -s "$T/r.out" ] && bad "R: $(cat "$T/r.out")" || ok

# ── G: the lead gate posts tier high ──
. "$REPO/tests/lib/lead-worklist-fixture.bh-4956.sh" || exit 1
. "$REPO/tests/lib/lead-gates-fixture.bh-5875.sh" || exit 1
lwf_setup; lgf_setup
[ -r "$H/bin/lib/test-weakened.sh" ] && ok || bad "G0 the lead-review closure does not carry bin/lib/test-weakened.sh"
HW=$(printf '%040d' 261)
rmf='[["bin/lib/thing.sh","modified",40,10,"@@ -1 +1 @@\n+x=1"],["tests/thing.bh-1-test.sh","modified",0,1,"@@ -5,2 +5,1 @@\n-[ -n \"$o\" ] && ok || bad \"empty\"\n x=1"]]'
lgf_reset enforce; lgf_needs "261:$HW"; lgf_cmp "$HW" "$rmf"
lwf_tick
row=$(grep -F "$HW" "$H/state/lead-review-enqueue/risk.tsv" 2>/dev/null | cut -f5,6)
eq "G1 the cached tier" "$row" "$(printf 'high\tweakened-test: removed-assertion tests/thing.bh-1-test.sh')"
body=$(grep -F 'POST /api/risk-tiers ' "$T/log/worker" 2>/dev/null | tail -1 | sed 's/^POST [^ ]* //')
eq "G2 the posted tier" "$(jq -r '.tier + " " + .reasons' <<<"$body" 2>/dev/null)" "high weakened-test: removed-assertion tests/thing.bh-1-test.sh"
HN=$(printf '%040d' 262)
lgf_reset enforce; lgf_needs "262:$HN"; lgf_cmp "$HN" '[["bin/lib/thing.sh","modified",40,10,"@@ -1 +1 @@\n+x=1"]]'
lwf_tick
eq "G3 the same PR with no test edit stays medium" "$(grep -F "$HN" "$H/state/lead-review-enqueue/risk.tsv" 2>/dev/null | cut -f5)" medium

echo "test-weakened.bh-11926: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
