#!/bin/bash
# tests/evidence-scorer.bh-11812-test.sh — a planned test outside `tests/` is
# a planned removal, not staging (BH-11812).
#
# `_ev_planned_tests` (bin/lib/evidence.sh) read only a `tests/` path that
# started after a non-path character, so a plan line naming
# console-ui/tests/x.test.js or worker/jobs/test/y.test.js gave no planned
# path. Its drop then scored REFUTED `staged: assertions N->M`, the PR body
# said "not met" and pr-self-check rule plan-validate refused it (BH-11340 r5).
#
#   1-5  a planned drop under tests/, console-ui/tests/, worker/jobs/test/,
#        harness-core/test/ is INCONCLUSIVE `planned removal: N->M`.
#   2/2b the same drop with no plan line stays REFUTED (evidence rule 2).
#   6-7  a planned path outside every test root prints one EVIDENCE NOTE and
#        changes no verdict; `None` and a premise path print no NOTE.
#   8    an unreadable plan: rc 0, no output.
#   9    no new literal list of roots inside _ev_planned_tests.
#   D    the decision table of the plan's failure modes, row by row.
#   M1/M3 a `tests/`-only _ev_planned_root_ok turns cases 1 and 3 REFUTED.
#   R    replay of the reduced BH-11340 r5 input: 0 refuted.
#
# Every scored case drives the real `evidence_score` (the entry point
# bin/lib/rb/review.sh and bin/lib/rb/result.sh call) against its own scratch
# git repo and build dir under $T. No network.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/evidence-scorer.bh-11812-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
FIX="$DIR/tests/fixtures/bh-11812"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
has() { case "$2" in *"$3"*) ok ;; *) bad "$1: [$2] does not contain [$3]" ;; esac; }

# shellcheck source=../bin/lib/evidence.sh
. "$DIR/bin/lib/evidence.sh" || { echo "bh-11812: cannot source bin/lib/evidence.sh"; exit 1; }

G="-c user.name=t -c user.email=t@example.com"
# shellcheck disable=SC2086
gc() { git -C "$1" add -A >/dev/null 2>&1; git -C "$1" $G commit -q -m "$2" >/dev/null 2>&1; }
asserts() { # asserts <file> <n> — a test file with exactly n assertion lines
  local i
  mkdir -p "$(dirname "$1")"
  { for ((i = 1; i <= $2; i++)); do printf 'assert.ok(%s);\n' "$i"; done; } > "$1"
}
drop_repo() { # drop_repo <dir> <test> — <test> 5 -> 4 assert lines on the branch
  mkdir -p "$1"
  git -C "$1" init -q -b main >/dev/null 2>&1
  asserts "$1/$2" 5; gc "$1" main-state
  git -C "$1" checkout -q -b feature >/dev/null 2>&1
  asserts "$1/$2" 4; gc "$1" drop
}
plan1() { # plan1 <build> <test> [tail text] — a one-claim plan naming <test>
  mkdir -p "$1"
  printf '## Acceptance tests\n- the change works, proven by `%s`\n%s' "$2" "${3:-}" > "$1/plan.md"
}
mustchange() { printf '\n## Tests that must change\n\n- `%s`: one check moved.\n' "$1"; }
score() { SOUT=$(evidence_score "$1" "$1/plan.md" "${2:-}" "${3:-}" 2>&1); SRC=$?; }
j() { jq -r "$2" "$1/evidence.json" 2>/dev/null; }
notes() { grep -c '^EVIDENCE NOTE: planned test path not under a known test root:' <<<"$SOUT"; }

# planned_case <tag> <test> — a planned 5->4 drop of <test> scores INCONCLUSIVE
planned_case() {
  local R="$T/r-$1" B="$T/b-$1"
  drop_repo "$R" "$2"; plan1 "$B" "$2" "$(mustchange "$2")"
  score "$B" main "$R"
  eq "case $1 rc 0" "$SRC" "0"
  eq "case $1 $2 planned drop is INCONCLUSIVE" "$(j "$B" '.claims[0].verdict')" "INCONCLUSIVE"
  eq "case $1 note" "$(j "$B" '.claims[0].note')" "planned removal: 5->4"
  eq "case $1 refuted 0" "$(j "$B" '.refuted')" "0"
}
# unplanned_case <tag> <test> — the same drop with no plan line stays REFUTED
unplanned_case() {
  local R="$T/r-$1" B="$T/b-$1"
  drop_repo "$R" "$2"; plan1 "$B" "$2"
  score "$B" main "$R"
  eq "case $1 $2 unplanned drop is REFUTED" "$(j "$B" '.claims[0].verdict')" "REFUTED"
  has "case $1 staged note" "$(j "$B" '.claims[0].note')" "staged: assertions 5->4"
}

# ── 1-5 planned drops under every test root ──────────────────────────────────
planned_case 1 console-ui/tests/x.test.js
unplanned_case 2 console-ui/tests/x.test.js
unplanned_case 2b worker/jobs/test/y.test.js
planned_case 3 worker/jobs/test/y.test.js
planned_case 4 tests/feat-test.sh
planned_case 5 harness-core/test/z.test.js

# ── 6 a planned path outside every test root: one NOTE, no verdict change ────
R="$T/r6"; drop_repo "$R" console-ui/tests/x.test.js
B="$T/b6a"; plan1 "$B" console-ui/tests/x.test.js
score "$B" main "$R"
base_refuted=$(j "$B" '.refuted'); base_total=$(j "$B" '.claims|length')
B="$T/b6"; plan1 "$B" console-ui/tests/x.test.js \
  $'\n## Tests that must change\n\n- `console-ui/src/x.js`: premise\n- `console-ui/src/x.js`: again\n'
score "$B" main "$R"
eq "case 6 rc 0" "$SRC" "0"
eq "case 6 exactly 1 NOTE line" "$(grep -cxF 'EVIDENCE NOTE: planned test path not under a known test root: console-ui/src/x.js' <<<"$SOUT")" "1"
eq "case 6 refuted unchanged" "$(j "$B" '.refuted')" "$base_refuted"
eq "case 6 claim count unchanged" "$(j "$B" '.claims|length')" "$base_total"
eq "case 6 verdict stays REFUTED (path is not planned)" "$(j "$B" '.claims[0].verdict')" "REFUTED"
eq "case 6 NOTE prints after the CLAIM line" \
  "$(grep -nE '^(CLAIM 1:|EVIDENCE NOTE: planned)' <<<"$SOUT" | cut -d: -f2 | tr '\n' ' ')" "CLAIM 1 EVIDENCE NOTE "
eq "case 6 NOTE is not in evidence.json" "$(grep -c 'not under a known test root' "$B/evidence.json")" "0"

# ── 7 None and a premise path print no NOTE ─────────────────────────────────
B="$T/b7a"; plan1 "$B" console-ui/tests/x.test.js $'\n## Tests that must change\n\nNone\n'
score "$B" main "$R"
eq "case 7 None gives 0 NOTE lines" "$(notes)" "0"
B="$T/b7b"; plan1 "$B" console-ui/tests/x.test.js $'\n## Tests that must change\n\n- `tests/a-test.sh`: pins bin/lib/x.sh\n'
score "$B" main "$R"
eq "case 7 a premise path beside a test path gives 0 NOTE lines" "$(notes)" "0"

# ── 8 an unreadable plan ────────────────────────────────────────────────────
out=$(_ev_planned_tests /nonexistent/plan.md); rc=$?
eq "case 8 rc 0" "$rc" "0"
eq "case 8 empty output" "$out" ""

# ── 9 no literal list of roots in the helper ────────────────────────────────
body=$(declare -f _ev_planned_tests)
eq "case 9 no console-ui literal" "$(grep -c 'console-ui' <<<"$body")" "0"
eq "case 9 no worker/ literal" "$(grep -c 'worker/' <<<"$body")" "0"
eq "case 9 the helper calls the seam" "$(grep -c '_ev_planned_root_ok' <<<"$body")" "1"

# ── D the decision table, row by row ────────────────────────────────────────
# row: <section line> TAB <printed paths, space-joined> TAB <NOTE path or ->
D="$T/dt"; mkdir -p "$D"
while IFS=$'\t' read -r line want wnote; do
  [ -n "$line" ] || continue
  printf '## Tests that must change\n\n%s\n\n## Size\n\n- tests/after-test.sh\n' "$line" > "$D/plan.md"
  out=$(_ev_planned_tests "$D/plan.md")
  got=$(grep -v '^EVIDENCE NOTE:' <<<"$out" | tr '\n' ' ' | sed 's/ $//')
  gnote=$(sed -n 's/^EVIDENCE NOTE: planned test path not under a known test root: //p' <<<"$out")
  [ "$want" = - ] && want=""
  [ "$wnote" = - ] && wnote=""
  eq "D [$line] paths" "$got" "$want"
  eq "D [$line] note" "$gnote" "$wnote"
done <<'ROWS'
- `console-ui/tests/x.test.js`	console-ui/tests/x.test.js	-
- `worker/jobs/test/y.test.js`	worker/jobs/test/y.test.js	-
- `tests/feat-test.sh`	tests/feat-test.sh	-
- `harness-core/test/z.test.js`	harness-core/test/z.test.js	-
- `tests/x.d/`	tests/x.d/	-
- `worker/jobs/test/y.test.js:12`	worker/jobs/test/y.test.js	-
- `tests/feat-test.sh.bak`	tests/feat-test.sh.bak	-
- `console-ui/src/x.js`	-	console-ui/src/x.js
- `console-ui/testsuite/x.js`	-	console-ui/testsuite/x.js
None	-	-
- `tests/a-test.sh`: pins bin/lib/x.sh	tests/a-test.sh	-
```	-	-
- https://github.com/o/r/blob/main/tests/x	https://github.com/o/r/blob/main/tests/x	-
- tests/feat-test.sh — moved.	tests/feat-test.sh	-
ROWS
# A path only inside a fenced block, and a path only under ## Files to touch.
printf '## Tests that must change\n\n```\nconsole-ui/tests/x.test.js\n```\n' > "$D/plan.md"
eq "D fenced path is not planned" "$(_ev_planned_tests "$D/plan.md")" ""
printf '## Files to touch\n\n- `console-ui/tests/x.test.js`\n\n## Tests that must change\n\nNone\n' > "$D/plan.md"
eq "D Files-to-touch path is not planned" "$(_ev_planned_tests "$D/plan.md")" ""
B="$T/bdbak"; R2="$T/rdbak"; drop_repo "$R2" tests/feat-test.sh
plan1 "$B" tests/feat-test.sh $'\n## Tests that must change\n\n- `tests/feat-test.sh.bak`\n'
score "$B" main "$R2"
eq "D a .bak near miss stays REFUTED" "$(j "$B" '.claims[0].verdict')" "REFUTED"

# ── M1/M3 mutation: a tests/-only seam is caught ────────────────────────────
_ev_planned_root_ok() { case "$1" in tests/*) return 0 ;; esac; return 1; }
for c in 1:console-ui/tests/x.test.js 3:worker/jobs/test/y.test.js; do
  tag="m${c%%:*}"; t="${c#*:}"
  R="$T/r-$tag"; B="$T/b-$tag"
  drop_repo "$R" "$t"; plan1 "$B" "$t" "$(mustchange "$t")"
  score "$B" main "$R"
  eq "M${c%%:*} the tests/-only seam turns $t REFUTED" "$(j "$B" '.claims[0].verdict')" "REFUTED"
done
. "$DIR/bin/lib/evidence.sh" || { echo "bh-11812: cannot re-source bin/lib/evidence.sh"; exit 1; }
eq "M restored seam accepts console-ui/tests/" "$(_ev_planned_root_ok console-ui/tests/x.test.js && echo y)" "y"

# ── R replay of the reduced BH-11340 r5 input ───────────────────────────────
RT=console-ui/tests/log-period.bh-9120-4.test.js
R="$T/rr"; mkdir -p "$R/console-ui/tests"
git -C "$R" init -q -b main >/dev/null 2>&1
cp "$FIX/log-period.before.js.txt" "$R/$RT"; gc "$R" main-state
git -C "$R" checkout -q -b ticket/bh-11340-r5 >/dev/null 2>&1
cp "$FIX/log-period.after.js.txt" "$R/$RT"; gc "$R" r5
B="$T/br"; mkdir -p "$B"; cp "$FIX/plan.md" "$B/plan.md"
score "$B" main "$R"
eq "R rc 0" "$SRC" "0"
eq "R 4 claims" "$(j "$B" '.total')" "4"
eq "R refuted 0" "$(j "$B" '.refuted')" "0"
eq "R claim 4 is INCONCLUSIVE" "$(j "$B" '.claims[3].verdict')" "INCONCLUSIVE"
eq "R claim 4 note" "$(j "$B" '.claims[3].note')" "planned removal: 12->11"
has "R status line says 0 refuted" "$(grep '^EVIDENCE VERDICTS:' <<<"$SOUT")" "0 refuted"

echo "evidence-scorer.bh-11812: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
