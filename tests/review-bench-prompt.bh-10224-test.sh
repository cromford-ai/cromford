#!/bin/bash
# tests/review-bench-prompt.bh-10224-test.sh — BH-10224 (BH-10210.2): the
# review-bench prompt seam composes the LIVE lane prompt.
#   P1 review.trivial: the review-prs PROMPT= block, expanded with the case
#   P2 review-intent: lead-review.md + intent.md + the intent-mode sections
#   P3 a missing start or end marker -> rc 2, no prompt file
#   P4 an unknown lane -> rc 2 + one stderr line; a block with `$(` -> rc 2
#   P5 rb_verdict_norm MERGE -> approve; a diff with `$(...)` text composes literally
#   P6 bin/review-bench.sh --dry-run composes the live prompt with 0 calls
# Nothing here calls a model or the network: P6 runs with a recording fake.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
export HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR"

PL="$DIR/bin/lib/review-bench-prompt.sh"
CASE="$DIR/catalog/fixtures/review-bench/sample-defect-model-id"
compose() { # compose <lib> <lane> <case> <out> -> RC, $T/err
  bash -c 'set -u; . "$1"; rb_prompt "$2" "$3" "$4"' _ "$1" "$2" "$3" "$4" 2>"$T/err"; RC=$?
}

# ---- P1 review.trivial
compose "$PL" review.trivial "$CASE" "$T/p1.md"
[ "$RC" = 0 ] && ok || bad "P1 rc=$RC err=$(cat "$T/err")"
# The expected VERDICT line is read from the live review-prs.sh, not a copy.
vline=$(grep -m1 '^VERDICT: APPROVE or REQUEST_CHANGES' "$DIR/bin/review-prs.sh")
[ -n "$vline" ] && grep -qxF -- "$vline" "$T/p1.md" && ok || bad "P1 prompt lacks the live VERDICT line '$vline'"
# The whole diff, in order.
grep -qF -- "$(cat "$CASE/diff.patch")" "$T/p1.md" && ok || bad "P1 prompt lacks the whole diff.patch"
title=$(grep -m1 '^# ' "$CASE/ticket.md" | sed 's/^# //')
[ -n "$title" ] && grep -qF -- "\"$title\"" "$T/p1.md" && ok || bad "P1 prompt lacks the ticket title '$title'"
grep -qF '(no checkout: static benchmark)' "$T/p1.md" && ok || bad "P1 prompt lacks the no-checkout REPO_DIR"
grep -qF '(no review thread: static benchmark)' "$T/p1.md" && ok || bad "P1 prompt lacks the no-thread THREAD"
grep -qE '\$(DIFF|TITLE|BODY|SLUG)|\$\{RP_' "$T/p1.md" && bad "P1 prompt holds an unexpanded variable" || ok
grep -q '^Adversarial review of an EXTERNAL team PR on project-1/repo (#0 by author)' "$T/p1.md" \
  && ok || bad "P1 first line: $(head -1 "$T/p1.md")"
grep -q 'Scratch space' "$T/p1.md" && bad "P1 prompt holds the scratch line (RP_SCRATCH is empty)" || ok

# ---- P2 review-intent
compose "$PL" review-intent "$CASE" "$T/p2.md"
[ "$RC" = 0 ] && ok || bad "P2 rc=$RC err=$(cat "$T/err")"
[ "$(head -1 "$T/p2.md")" = "$(head -1 "$DIR/prompts/lead-review.md")" ] && ok || bad "P2 line 1 is not line 1 of lead-review.md"
grep -qxF -- "$(head -1 "$DIR/prompts/lead-review.d/intent.md")" "$T/p2.md" && ok || bad "P2 lacks the first line of intent.md"
grep -qx '## Diff' "$T/p2.md" && ok || bad "P2 lacks '## Diff'"
grep -qF -- "$(cat "$CASE/diff.patch")" "$T/p2.md" && ok || bad "P2 lacks the whole diff"
grep -qF 'VERDICT: MERGE|MERGE-WITH-NOTES|BLOCK' "$T/p2.md" && ok || bad "P2 lacks the lead-review VERDICT line"
order=$(grep -n -E '^## (PR|Ticket thread|Scope notes|Prior verdict|Rules pack|Host suite|CI local|Live probes|Main E2E|Conflict hotspots|Diff)$' "$T/p2.md" \
  | tail -11 | sed 's/^[0-9]*:## //' | paste -sd, -)
[ "$order" = "PR,Ticket thread,Scope notes,Prior verdict,Rules pack,Host suite,CI local,Live probes,Main E2E,Conflict hotspots,Diff" ] \
  && ok || bad "P2 section order: $order"
grep -qxF -- "$title" "$T/p2.md" && ok || bad "P2 lacks the title under ## PR"

# ---- P3 a scratch tree with a marker removed
mk_tree() { # mk_tree <name> -> the lib closure + review-prs.sh + prompts under $T/<name>
  mkdir -p "$T/$1/prompts"
  ( cd "$DIR" && scratch_install_closure bin/lib/review-bench-prompt.sh "$T/$1" && scratch_install_closure bin/review-prs.sh "$T/$1" ) >/dev/null \
    || bad "mk_tree $1: scratch_install_closure failed"
  cp -a "$DIR/prompts/." "$T/$1/prompts/"
}
mk_tree nostart; sed -i '/# >>> review-prs prompt (BH-10210)/d' "$T/nostart/bin/review-prs.sh"
compose "$T/nostart/bin/lib/review-bench-prompt.sh" review.trivial "$CASE" "$T/p3a.md"
[ "$RC" = 2 ] && [ ! -e "$T/p3a.md" ] && [ ! -e "$T/p3a.md.tmp" ] && ok || bad "P3 no start marker: rc=$RC (want 2, no file)"
mk_tree noend; sed -i '/# <<< review-prs prompt (BH-10210)/d' "$T/noend/bin/review-prs.sh"
compose "$T/noend/bin/lib/review-bench-prompt.sh" review.trivial "$CASE" "$T/p3b.md"
[ "$RC" = 2 ] && [ ! -e "$T/p3b.md" ] && ok || bad "P3 no end marker: rc=$RC (want 2, no file)"
mk_tree nointent; rm "$T/nointent/prompts/lead-review.d/intent.md"
compose "$T/nointent/bin/lib/review-bench-prompt.sh" review-intent "$CASE" "$T/p3c.md"
[ "$RC" = 2 ] && [ ! -e "$T/p3c.md" ] && ok || bad "P3 no intent.md: rc=$RC (want 2, no file)"

# ---- P4 unknown lane; a block that would run a command
compose "$PL" review.foo "$CASE" "$T/p4.md"
[ "$RC" = 2 ] && [ ! -e "$T/p4.md" ] && [ "$(grep -c . "$T/err")" = 1 ] \
  && grep -qx 'review-bench: no prompt for lane review.foo' "$T/err" && ok || bad "P4 unknown lane: rc=$RC err=$(cat "$T/err")"
mk_tree cmdsub
sed -i '/# >>> review-prs prompt (BH-10210)/{n;s/$/ $(touch '"${T//\//\\/}"'\/ran)/}' "$T/cmdsub/bin/review-prs.sh"
grep -qF '$(touch' "$T/cmdsub/bin/review-prs.sh" || bad "P4 setup: the \$( line was not added"
compose "$T/cmdsub/bin/lib/review-bench-prompt.sh" review.trivial "$CASE" "$T/p4b.md"
[ "$RC" = 2 ] && [ ! -e "$T/p4b.md" ] && [ ! -e "$T/ran" ] && ok || bad "P4 block with \$(: rc=$RC (want 2, nothing run)"
mk_tree backtick
sed -i '/# >>> review-prs prompt (BH-10210)/{n;s/$/ `true`/}' "$T/backtick/bin/review-prs.sh"
compose "$T/backtick/bin/lib/review-bench-prompt.sh" review.trivial "$CASE" "$T/p4c.md"
[ "$RC" = 2 ] && [ ! -e "$T/p4c.md" ] && ok || bad "P4 block with a backtick: rc=$RC (want 2)"
mk_tree noprompt
sed -i '/# >>> review-prs prompt (BH-10210)/a\  X=1' "$T/noprompt/bin/review-prs.sh"
compose "$T/noprompt/bin/lib/review-bench-prompt.sh" review.trivial "$CASE" "$T/p4d.md"
[ "$RC" = 2 ] && [ ! -e "$T/p4d.md" ] && ok || bad "P4 block whose first line is not PROMPT=: rc=$RC (want 2)"
mkdir -p "$T/nocase"; printf '# t\n' > "$T/nocase/ticket.md"
compose "$PL" review.trivial "$T/nocase" "$T/p4e.md"
[ "$RC" = 1 ] && [ ! -e "$T/p4e.md" ] && ok || bad "P4 no diff.patch: rc=$RC (want 1)"

# ---- P5 MERGE is approve; diff text with $( composes literally
v=$(bash -c '. "$1"; rb_verdict_norm MERGE' _ "$DIR/bin/lib/review-bench-judge.sh")
[ "$v" = approve ] && ok || bad "P5 rb_verdict_norm MERGE -> '$v'"
mkdir -p "$T/evil"; cp "$CASE/ticket.md" "$CASE/meta.json" "$T/evil/"
printf '%s\n' '+++ b/x.sh' "+echo \$(touch $T/evil-ran) \`touch $T/evil-ran2\`" > "$T/evil/diff.patch"
for lane in review.trivial review-intent; do
  compose "$PL" "$lane" "$T/evil" "$T/p5-$lane.md"
  [ "$RC" = 0 ] && grep -qF -- "+echo \$(touch $T/evil-ran) \`touch $T/evil-ran2\`" "$T/p5-$lane.md" \
    && [ ! -e "$T/evil-ran" ] && [ ! -e "$T/evil-ran2" ] && ok || bad "P5 $lane: rc=$RC, the diff text did not compose literally or it ran"
done

# ---- P6 the production entry point: bin/review-bench.sh --dry-run
cat > "$T/fake.sh" <<EOF
#!/bin/bash
echo x >> "$T/calls"
exit 0
EOF
chmod +x "$T/fake.sh"
mkdir -p "$T/h"
env HARNESS="$T/h" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
  "$DIR/bin/review-bench.sh" --dry-run --model m@claude --lane review.trivial --case sample-defect-model-id >"$T/o6" 2>"$T/e6"; RC=$?
[ "$RC" = 0 ] && grep -q '0 calls' "$T/o6" && [ ! -e "$T/calls" ] && ok || bad "P6 rc=$RC calls=$(cat "$T/calls" 2>/dev/null | wc -l) out=$(cat "$T/o6") err=$(cat "$T/e6")"
p6=$(sed -n 's/^DRY .* prompt=//p' "$T/o6" | head -1)
[ -n "$p6" ] && grep -qxF -- "$vline" "$p6" && grep -qF -- "$(cat "$CASE/diff.patch")" "$p6" \
  && ok || bad "P6 prompt '$p6' lacks the live VERDICT line or the case diff"

echo "review-bench-prompt: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
