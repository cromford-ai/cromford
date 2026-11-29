#!/bin/bash
# tests/repair-rule-topic.bh-10204-test.sh — BH-10204: the repair-tests rule
# topic reaches every box, the topic names the whole-repo lints of owner
# comment 7188403158 and the always set holds exactly the 2 the bound allows,
# and rules/settings.json registers the repair hook.
#
#   T-1 (AT-9) bin/render-rules.sh renders the topic for a fixture box (a
#       scratch copy of rules/), and the committed rules/CLAUDE.md holds the
#       heading and its Contents link
#   T-2 the 8 policy sentences of the ticket and the wrapper sentence
#   T-3 bin/test-impact.sh always lists the 2 always-set lints of comment
#       7188403158 and not the other 5 (the operator 2026-11-28: no always-set lines),
#       and the topic names all 7
#   T-4 rules/settings.json has the repair hook on PreToolUse `Bash`
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
HEAD_LINE='## Repair runs only the tied tests (BH-10204)'
LINK='- [Repair runs only the tied tests (BH-10204)](#repair-runs-only-the-tied-tests-bh-10204)'

# T-1 a fixture box: a scratch root with only rules/, rendered by the real renderer.
mkdir -p "$T/box/rules/topics" "$T/box/bin/lib"
cp "$DIR"/rules/topics/*.md "$T/box/rules/topics/"
scratch_install_closure bin/render-rules.sh "$T/box" > /dev/null || bad "T-1 setup: cannot install bin/render-rules.sh"
OUT=$(HARNESS_TEST_SANDBOX=1 bash "$T/box/bin/render-rules.sh" --root "$T/box" 2> "$T/rr.err"); rc=$?
[ "$rc" = 0 ] && ok || bad "T-1 render rc $rc: $(head -3 "$T/rr.err")"
grep -qxF "$HEAD_LINE" <<<"$OUT" && ok || bad "T-1 the rendered rules carry no '$HEAD_LINE'"
grep -qxF -- "$LINK" <<<"$OUT" && ok || bad "T-1 the rendered Contents carries no link to the topic"
grep -qxF "$HEAD_LINE" "$DIR/rules/CLAUDE.md" && ok || bad "T-1 the committed rules/CLAUDE.md has no '$HEAD_LINE' (run bin/render-rules.sh --write)"
grep -qxF -- "$LINK" "$DIR/rules/CLAUDE.md" && ok || bad "T-1 the committed rules/CLAUDE.md has no Contents link"

# T-2 the policy text, one sentence per ticket bullet.
TOPIC="$DIR/rules/topics/20-repair-tests.md"
while IFS= read -r s; do
  [ -n "$s" ] || continue
  grep -qF -- "$s" "$TOPIC" && ok || bad "T-2 the topic lacks: $s"
done <<'S'
A repair push runs the tied set plus the always set. It never runs the whole suite.
The tied set is the changed test files, the tests mapped from the changed source files, and the tests that failed on the earlier head.
The map comes from file paths. It never comes from a description of the change.
A path that the map does not cover runs everything.
An empty tied set with a changed source file runs everything. A run never has 0 tests.
The whole suite runs one time on the tree that lands (the queue) and nightly on main.
A re-run with no new commit runs only the failed tests.
Only the owner changes the always set or the run-all list.
Verify a repair with `"$HARNESS/bin/verify-repair.sh"`.
Never `npm run build`, `pnpm test:unit` or `npx vitest run` with no file in a fix round.
S

# T-3 the always set (owner comment 7188403158).
ALWAYS=$(cd "$DIR" && bin/test-impact.sh always 2> "$T/ti.err"); rc=$?
[ "$rc" = 0 ] && ok || bad "T-3 bin/test-impact.sh always rc $rc: $(head -3 "$T/ti.err")"
for s in tests/tracker-direct-calls-ratchet.bh-7919-test.sh tests/gh-rest-no-subshell-lint.sh; do
  grep -qxF "$s" <<<"$ALWAYS" && ok || bad "T-3 the always set lacks $s"
done
# the operator 2026-11-28 (PR #10287): these 5 stay out of the always set (its bound,
# test-impact-always-cut R3); the merge queue runs them.
for s in tests/lanes-registry-test.sh tests/no-state-files.bh-4159-test.sh tests/no-flag-files.bh-4154-test.sh \
         tests/say-is-a-function-not-tts-test.sh tests/render-split.bh-9704-test.sh; do
  grep -qxF "$s" <<<"$ALWAYS" && bad "T-3 the always set holds $s (dropped by owner decision)" || ok
done
for s in tests/tracker-direct-calls-ratchet.bh-7919-test.sh tests/lanes-registry-test.sh tests/no-state-files.bh-4159-test.sh \
         tests/no-flag-files.bh-4154-test.sh tests/gh-rest-no-subshell-lint.sh tests/say-is-a-function-not-tts-test.sh \
         tests/render-split.bh-9704-test.sh; do
  grep -qF "${s#tests/}" "$TOPIC" || grep -qF "$(basename "$s" | sed 's/-test\.sh$//; s/\.sh$//')" "$TOPIC" \
    && ok || bad "T-3 the topic does not name $s"
done
grep -qF 'bin/render-split.sh --check' "$TOPIC" && ok || bad "T-3 the topic does not name bin/render-split.sh --check"

# T-4 the hook is registered.
n=$(jq '[.hooks.PreToolUse[] | select(.matcher == "Bash") | .hooks[] | select(.command == "/root/harness/bin/repair-suite-guard.py")] | length' "$DIR/rules/settings.json" 2>/dev/null)
[ "$n" = 1 ] && ok || bad "T-4 rules/settings.json registers the repair hook $n time(s), want 1"

echo "repair-rule-topic.bh-10204: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
