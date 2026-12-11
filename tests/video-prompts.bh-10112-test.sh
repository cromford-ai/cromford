#!/bin/bash
# tests/video-prompts.bh-10112-test.sh — the video notes of the execute, review
# and QA stages and the PR body table (BH-10112 T6, T7, T8; T4's plan note).
# Drives the REAL `execute prompt` block of bin/lib/rb/execute.sh and the REAL
# `review prompt` block of bin/lib/rb/review.sh (extracted by marker, like
# tests/run-build-test-home.bh-580-test.sh), with a stub CC, plus
# bin/lib/video-points-prompt.sh directly for QA, plan and the PR table.
#   P1 review: every point id, its plan mapping, the done|partial|missing rule
#      and [BLOCK wrong-data]
#   P2 execute: the mapped points only, each with its still and its transcript
#      line, and the built.tsv path; an unmapped point is not a build point
#   P3 qa: the look points only, each with its still, and `not checked`
#   P4 pr: one row per point; built from the tsv, `not built` with no row
#   P5 plan: every point, `list not confirmed`, the `## Video points` rule
#   P6 the point text rides inside an untrusted block; the rule is outside it
#   P7 no video (no file, or videos []) renders nothing: the four templates
#      render the same bytes as with the slot removed
#   P8 a writer/reader round trip: the plan note's rule format is what
#      plan-validate.py --video-points reads (VPOK 4 on the fixture plan)
# Run: HARNESS_TEST_SANDBOX=1 bash tests/video-prompts.bh-10112-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
FIX="$DIR/tests/fixtures/video/bh-10112"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: '$3' not in the output"; fi; }
hasnt() { if grep -qF -- "$3" <<<"$2"; then bad "$1: '$3' must not be in the output"; else ok; fi; }

H="$T/h"; B="$T/build"
mkdir -p "$H/bin/lib" "$B"
scratch_install_closure bin/lib/video-points-prompt.sh "$H" >/dev/null || bad "install closure"
sed "s|BUILDDIR|$B|g" "$FIX/context-4points.json" > "$B/video-context.json"
cp "$FIX/plan-4points.md" "$B/plan.md"
printf 'V1-P1\tbuilt\tsrc/members.tsx:42\n' > "$B/video-points-built.tsv"

xb() { awk -v n="$1" 'index($0, "# >>> " n)==1 {f=1;next} index($0, "# <<< " n)==1 {exit} f' "$2" > "$3"; }
xb 'execute prompt' "$DIR/bin/lib/rb/execute.sh" "$T/exec-block.sh"
xb 'review prompt' "$DIR/bin/lib/rb/review.sh" "$T/review-block.sh"
[ -s "$T/exec-block.sh" ] && [ -s "$T/review-block.sh" ] && ok || bad "could not extract the prompt blocks"

# drive <block> <capture> — run one block under set -u with a stub CC.
drive() {
  ( env HARNESS="$H" BUILD="$B" KEY=VX-1 TICKET=1 PROJECT=x-os BRANCH=ticket/vx-1 BASE=main \
        EXECUTE_MODEL=m SPLIB="$DIR/bin/lib/stage-prompt.sh" CAP="$2" \
    bash -c 'set -uo pipefail
             CC() { printf "%s" "$5" > "$CAP"; }
             STAMP() { date -u +%FT%TZ; }; RESULT() { :; }
             . "$SPLIB"
             . "$0"
             [ -n "${REVIEW_PROMPT:-}" ] && printf "%s" "$REVIEW_PROMPT" > "$CAP"
             exit 0' "$1" ) > "$T/drive.out" 2>&1
}

# P1 review
drive "$T/review-block.sh" "$T/review.txt"
rv=$(cat "$T/review.txt" 2>/dev/null)
for id in V1-P1 V1-P2 V1-P3 V1-P4; do has "P1 review has $id" "$rv" "$id"; done
has "P1 review mark rule" "$rv" "done|partial|missing"
has "P1 review block class" "$rv" "that the diff does not deliver (missing) is [BLOCK wrong-data]"
has "P1 review shows the mapping" "$rv" "plan: not in this ticket: the copy ticket BH-1"
has "P1 the review text is still there" "$rv" "MECHANICAL GATES ran before you"

# P2 execute
drive "$T/exec-block.sh" "$T/exec.txt"
ex=$(cat "$T/exec.txt" 2>/dev/null)
for id in V1-P1 V1-P2 V1-P4; do has "P2 execute has $id" "$ex" "$id ["; done
hasnt "P2 the unmapped point is no build point" "$ex" "V1-P3 ["
has "P2 still of V1-P1" "$ex" "still: $B/video/1/still-0.0.jpg"
has "P2 still of V1-P4" "$ex" "still: $B/video/1/still-68.0.jpg"
has "P2 transcript line by time mark" "$ex" "transcript 0:14: The total is wrong here."
# Window 15 s: V1-P1 (3 s) gets 0:02 and 0:14, V1-P2 (15 s) the same two,
# V1-P4 (71 s) gets 1:10. 0:40 is no point's line.
[ "$(grep -c '^  transcript ' <<<"$ex")" = 5 ] && ok || bad "P2 5 transcript lines in the window, got $(grep -c '^  transcript ' <<<"$ex")"
hasnt "P2 a line outside every window" "$ex" "transcript 0:40:"
has "P2 the built tsv" "$ex" "$B/video-points-built.tsv"
has "P2 the whole set" "$ex" "$B/video-context.json"
has "P2 the execute text is still there" "$ex" "Execute the plan at $B/plan.md"

# P3 qa
qa=$(HARNESS="$H" bash -c '. "$1" && vpp_render qa "$2" "$3"' _ "$H/bin/lib/video-points-prompt.sh" "$B/video-context.json" "$B/plan.md")
has "P3 qa V1-P1" "$qa" "V1-P1 [0:03]"
has "P3 qa V1-P4 still" "$qa" "client still: $B/video/1/still-68.0.jpg"
hasnt "P3 qa no data point" "$qa" "V1-P2"
hasnt "P3 qa no copy point" "$qa" "V1-P3"
has "P3 not checked" "$qa" "'not checked', never 'pass'"

# P4 pr table
pr=$(HARNESS="$H" bash -c '. "$1" && vpp_render pr "$2" "$3" "$4"' _ "$H/bin/lib/video-points-prompt.sh" "$B/video-context.json" "$B/plan.md" "$B/video-points-built.tsv")
has "P4 header" "$pr" "| id | time | point | plan mapping | built / not built |"
[ "$(grep -c '^| V1-P' <<<"$pr")" = 4 ] && ok || bad "P4 one row per point: $(grep -c '^| V1-P' <<<"$pr")"
has "P4 built from the tsv" "$pr" "| T1 | built: src/members.tsx:42 |"
has "P4 not built with no row" "$pr" "| V1-P2 | 0:15 | The total must match the sum of the rows. | T2 | not built: no row in video-points-built.tsv |"
has "P4 list not confirmed" "$pr" "List not confirmed by a person."

# P5 plan
pl=$(HARNESS="$H" bash -c '. "$1" && vpp_render plan "$2"' _ "$H/bin/lib/video-points-prompt.sh" "$B/video-context.json")
for id in V1-P1 V1-P2 V1-P3 V1-P4; do has "P5 plan has $id" "$pl" "$id ["; done
has "P5 list not confirmed" "$pl" "list not confirmed"
has "P5 the table rule" "$pl" "'## Video points'"
has "P5 the still paths" "$pl" "$B/video/1/still-38.0.jpg"

# P6 untrusted wrapping: the points between the markers, the rule after END.
awk '/^=== UNTRUSTED INPUT /{f=1} f && /V1-P2 \[/{print "in"} /^=== END UNTRUSTED INPUT /{f=0; e=1} e && /VIDEO POINTS RULE/{print "rule-after"}' <<<"$pl" > "$T/wrap.txt"
grep -qx in "$T/wrap.txt" && ok || bad "P6 the point text must be inside the untrusted block"
grep -qx rule-after "$T/wrap.txt" && ok || bad "P6 the rule must be outside, after the block"

# P7 no video: nothing, and each template renders the same bytes without the slot.
for st in plan execute review qa pr; do
  out=$(HARNESS="$H" bash -c '. "$1" && vpp_render "$2" "$3" "$4"' _ "$H/bin/lib/video-points-prompt.sh" "$st" "$T/absent.json" "$B/plan.md")
  [ -z "$out" ] && ok || bad "P7 $st with no file must print nothing"
done
printf '{"source":"board","videoCheck":"processing","listConfirmed":false,"note":"","videos":[]}\n' > "$T/empty.json"
out=$(HARNESS="$H" bash -c '. "$1" && vpp_render review "$2"' _ "$H/bin/lib/video-points-prompt.sh" "$T/empty.json")
[ -z "$out" ] && ok || bad "P7 videos [] must print nothing"
mkdir -p "$T/stages-noslot"
for k in plan execute review qa; do
  case "$k" in plan) v=SP_PLAN_VIDEO ;; execute) v=SP_EXEC_VIDEO ;; review) v=SP_REVIEW_VIDEO ;; qa) v=SP_QA_VIDEO ;; esac
  grep -qF "\${$v}" "$DIR/prompts/stages/$k.md" && ok || bad "P7 prompts/stages/$k.md must carry \${$v}"
  sed "s/\${$v}//" "$DIR/prompts/stages/$k.md" > "$T/stages-noslot/$k.md"
  a=$(KEY=VX-1 TICKET=1 PROJECT=x-os BUILD="$B" bash -c '. "$1"; sp_render "$2"' _ "$DIR/bin/lib/stage-prompt.sh" "$k" | sha256sum)
  b=$(KEY=VX-1 TICKET=1 PROJECT=x-os BUILD="$B" SP_STAGES_DIR="$T/stages-noslot" bash -c '. "$1"; sp_render "$2"' _ "$DIR/bin/lib/stage-prompt.sh" "$k" | sha256sum)
  [ "$a" = "$b" ] && ok || bad "P7 $k: an empty slot must render the bytes of the template without it"
done

# P8 round trip with the plan gate's reader.
vp=$(python3 -I "$DIR/bin/lib/plan-validate.py" --video-points "$B/video-context.json" --plan-file "$B/plan.md"); rc=$?
[ "$rc" = 0 ] && grep -qx 'VPOK 4' <<<"$vp" && ok || bad "P8 plan-validate must read the fixture plan as VPOK 4 (rc $rc: $vp)"

echo "video-prompts: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
