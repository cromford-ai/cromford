#!/bin/bash
# tests/selfcheck-fallback.bh-11103-test.sh — BH-11103 (C0): the lead review
# request fires at the self-check fallback deadline (PR_SELF_CHECK_MAX_WAIT_MIN,
# lgsc_hold in bin/lib/lead-gates-selfcheck.sh) in every hold shape, and not
# before. Every case drives bin/lead-review.sh tick WHOLE over the worklist
# fixture (tests/lib/lead-worklist-fixture.bh-4956.sh,
# lead-gates-fixture.bh-5875.sh, lead-gates-fixture.bh-5876.sh,
# lead-gates-fixture.bh-11103.sh) on a real head, and counts the job from the
# fixture worker log (POST /api/jobs), never from log text.
#   F1  gate 7 refusal (closes-not-met), marker now-3600: 1 job, its notes
#       start `self-check: closes-not-met`.
#   F2  gate 8 refusal only (no `## Why`, no plan), marker now-3600: 1 job,
#       its notes name body-why.
#   F3  gate 7 + gate 8 refusals, marker now-3600: 1 job, 1 `starting anyway`.
#   F4  the body changed during the wait (a new cksum), marker now-3600: 1 job
#       (the clock is not reset) and 1 new comment.
#   F5  gate 7 refusal, marker now-60 (inside 30 min): 0 jobs (near miss).
#   F6  the marker's first line is not a number: 1 job (fails open).
#   F7  PR_SELF_CHECK_MAX_WAIT_MIN=0, no marker: 1 job on the first tick.
#   F8  the refusal comment POST fails, marker now-3600: 1 job.
#   F9  the repair PATCH fails (a plan in the diff), marker now-3600: 1 job.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/selfcheck-fallback.bh-11103-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/lead-worklist-fixture.bh-4956.sh" || exit 1
. "$(dirname "$0")/lib/lead-gates-fixture.bh-5875.sh" || exit 1
. "$(dirname "$0")/lib/lead-gates-fixture.bh-5876.sh" || exit 1
. "$(dirname "$0")/lib/lead-gates-fixture.bh-11103.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "FAIL: flock missing"; exit 1; }
lwf_setup
lgf_setup
lg6_setup
lg11_setup

P=.harness/specs/BH-1/plan.md
PLAN="# BH-1 — demo

## Why
The lead lane repairs a refused body from the build plan.
"
NOWHY=$'## Acceptance tests\nEvery case drives the tick whole and reads the log.\n'
CLOSES="Closes #7

$LG6_BODY- [ ] the fallback fires at the deadline
"
CLOSES_NOWHY="Closes #7

$NOWHY- [ ] the fallback fires at the deadline
"
mk() { printf '%s/state/lead-review-enqueue/selfcheck-example-org_cromford-%s-%s' "$H" "$1" "${2:0:12}"; }
# one <pr> <head> <body> [marker line 1] — the PR on <head> with <body>, the
# catalog in, and the hold marker seeded when a first line is given
one() {
  lg6_reset none; lgf_needs "$1:$2"; printf '%s' "$3" > "$FX/body.$1"; lg6_catalog
  if [ -n "${4:-}" ]; then mkdir -p "$H/state/lead-review-enqueue"; printf '%s\n' "$4" > "$(mk "$1" "$2")"; fi
}
OLD=$(( $(date +%s) - 3600 ))
anyway() { lwf_cnt "example-org/cromford#$1 @.*: self-check still refused after .*; starting anyway" "$L"; }

HN=$(lg11_head 141 - s/new.txt "a new file") || bad "setup: the plain head"
for n in 142 143 144 145 146 147 148; do
  git -C "$W" push -qf "$O" "$HN:refs/pull/$n/head" && git -C "$T/repos/cromford" fetch -q origin "refs/pull/$n/head" || bad "setup: PR $n head"
done
HP=$(lg11_head 149 - s/new.txt "a new file" "$P" "$PLAN") || bad "setup: the plan head"

# ── F1: gate 7 refusal past the bound ──
one 141 "$HN" "$CLOSES" "$OLD"
lwf_tick
[ "$(lgf_jobs 141)" = 1 ] && ok || bad "F1 jobs=$(lgf_jobs 141): $(cat "$L")"
[[ "$(lg6_meta 141 self_check_notes)" == "self-check: closes-not-met: "* ]] && ok || bad "F1 notes='$(lg6_meta 141 self_check_notes)'"
[ "$(anyway 141)" = 1 ] && ok || bad "F1 starting-anyway lines=$(anyway 141)"

# ── F2: gate 8 refusal only past the bound ──
one 142 "$HN" "$NOWHY" "$OLD"
lwf_tick
[ "$(lgf_jobs 142)" = 1 ] && ok || bad "F2 jobs=$(lgf_jobs 142): $(cat "$L")"
[[ "$(lg6_meta 142 self_check_notes)" == "self-check: body-why: "* ]] && ok || bad "F2 notes='$(lg6_meta 142 self_check_notes)'"
[ "$(lg11_patches 142)" = 0 ] && ok || bad "F2 a PATCH with no plan"

# ── F3: gate 7 and gate 8 refusals past the bound: one line ──
one 143 "$HN" "$CLOSES_NOWHY" "$OLD"
lwf_tick
[ "$(lgf_jobs 143)" = 1 ] && ok || bad "F3 jobs=$(lgf_jobs 143): $(cat "$L")"
[ "$(anyway 143)" = 1 ] && ok || bad "F3 starting-anyway lines=$(anyway 143)"
[[ "$(lg6_meta 143 self_check_notes)" == *closes-not-met*body-why* ]] && ok || bad "F3 notes='$(lg6_meta 143 self_check_notes)'"

# ── F4: the body changed during the wait: the clock is not reset ──
one 144 "$HN" "$CLOSES" "$OLD"
printf 'commented 1\n' >> "$(mk 144 "$HN")"
lwf_tick
[ "$(lgf_jobs 144)" = 1 ] && ok || bad "F4 jobs=$(lgf_jobs 144): $(cat "$L")"
[ "$(lg6_comments 144)" = 1 ] && ok || bad "F4 comments=$(lg6_comments 144)"
[ "$(head -1 "$(mk 144 "$HN")")" = "$OLD" ] && ok || bad "F4 marker line 1 changed: $(head -1 "$(mk 144 "$HN")")"

# ── F5: inside the bound: no job (near miss) ──
one 145 "$HN" "$CLOSES" "$(( $(date +%s) - 60 ))"
lwf_tick
[ "$(lgf_jobs 145)" = 0 ] && ok || bad "F5 a job inside the bound"
[ "$(lg6_skips selfcheck)" = 1 ] && ok || bad "F5 selfcheck lines=$(lg6_skips selfcheck)"
[ "$(anyway 145)" = 0 ] && ok || bad "F5 a starting-anyway line inside the bound"

# ── F6: a marker whose first line is not a number fails open ──
one 146 "$HN" "$CLOSES" "garbage"
lwf_tick
[ "$(lgf_jobs 146)" = 1 ] && ok || bad "F6 jobs=$(lgf_jobs 146): $(cat "$L")"

# ── F7: a 0-minute bound: a job on the first tick ──
one 147 "$HN" "$CLOSES"
PR_SELF_CHECK_MAX_WAIT_MIN=0 lwf_tick
[ "$(lgf_jobs 147)" = 1 ] && ok || bad "F7 jobs=$(lgf_jobs 147): $(cat "$L")"
grep -q 'The lead review is requested now' "$T/log/comments.147" 2>/dev/null && ok || bad "F7 the comment: $(cat "$T/log/comments.147" 2>/dev/null)"

# ── F8: the refusal comment does not post ──
one 148 "$HN" "$CLOSES" "$OLD"; : > "$FX/commentfail"
lwf_tick
[ "$(lgf_jobs 148)" = 1 ] && ok || bad "F8 jobs=$(lgf_jobs 148): $(cat "$L")"
grep -qF 'the self-check comment did not post' "$L" && ok || bad "F8 no comment-fail line"

# ── F9: the repair PATCH fails ──
one 149 "$HP" "$NOWHY" "$OLD"; : > "$FX/patchfail"
lwf_tick
[ "$(lg11_patches 149)" = 1 ] && ok || bad "F9 patches=$(lg11_patches 149)"
[ "$(lgf_jobs 149)" = 1 ] && ok || bad "F9 jobs=$(lgf_jobs 149): $(cat "$L")"
grep -qE '^repair-failed [0-9]+$' "$(mk 149 "$HP")" && ok || bad "F9 marker: $(cat "$(mk 149 "$HP")")"
[ "$(head -1 "$(mk 149 "$HP")")" = "$OLD" ] && ok || bad "F9 marker line 1 changed"

echo "selfcheck-fallback.bh-11103: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
