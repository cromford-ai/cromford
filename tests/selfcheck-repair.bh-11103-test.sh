#!/bin/bash
# tests/selfcheck-repair.bh-11103-test.sh — BH-11103 (C0): a PR body the
# pre-review self-check refuses is repaired from the plan the PR diff carries
# (.harness/specs/*/plan.md), and the self-check runs again on the new body in
# the same tick (bin/lib/psc-body-repair.sh, lgsc_repair in
# bin/lib/lead-gates-selfcheck.sh, gates 75 and 78). Every case drives
# bin/lead-review.sh tick WHOLE over the worklist fixture
# (tests/lib/lead-worklist-fixture.bh-4956.sh, lead-gates-fixture.bh-5875.sh,
# lead-gates-fixture.bh-5876.sh, lead-gates-fixture.bh-11103.sh) on a real head.
#   R1  body-why, the plan has `## Why`: one PATCH that appends it, a job on the
#       same tick, no refusal comment, a `repaired <cksum>` marker line.
#   R2  body-why, the plan has no Why: the first paragraph of `## Scope ...`.
#   R3  body-acceptance: the plan's `## Acceptance tests`.
#   R4  test-ownership: the plan's `## Tests that must change` names the test
#       with a premise: a TEST-CHANGE line, the check passes.
#   R5  test-ownership, `## Tests that must change` = None: no PATCH, held.
#   R6  closes-not-met: no PATCH, held.
#   R7  plan-files: no PATCH, no "Files outside the plan" line.
#   R8  body-why, no plan in the diff: no PATCH, held.
#   R9  PR_SELF_CHECK_REPAIR=0: no PATCH, held.
#   R10 one PATCH per (head, body cksum): tick 2 on the same body sends none.
#   R11 the PATCH answers 500: a `repair-failed` line, one log line, held, and
#       no PATCH on tick 2.
#   R12 the body already holds a repair block for this head: no PATCH.
#   R13 the plan's Why has 2 words and no Scope: no PATCH.
#   R14 body-why + closes-not-met: PATCH, still held; the comment names
#       closes-not-met and not body-why.
#   R15 load-time sourcing (the attempt-1 defect, comment 7285721523): a
#       caller's stub psc_check survives `. lead-gates-selfcheck.sh` (a) and a
#       real lgsc_repair call (b); with nothing defined the source still loads
#       the real psc_check (c); pbr_build in $( ) leaves a caller's
#       _psc_section stub alone (d).
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/selfcheck-repair.bh-11103-test.sh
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
for f in bin/lib/psc-body-repair.sh bin/lib/lead-gates-selfcheck.sh bin/lib/lead-gates.d/78-body-lint.sh; do
  [ -r "$H/$f" ] && ok || bad "setup: $f not installed"
done

P=.harness/specs/BH-1/plan.md
WHY="The lead lane repairs a refused body from the build plan."
SCOPE="Repair the pull request body from the committed plan and check again."
ACC=$'- R1 drives the tick whole and counts the PATCH.\n- R2 reads the Scope paragraph.\n- R3 copies this section.'
PLAN_FULL="# BH-1 — demo

## Why
$WHY

## Scope (this slice)
$SCOPE

Second paragraph that is not copied.

## Acceptance tests
$ACC

## Tests that must change
None.
"
PLAN_NOWHY="# BH-1 — demo

## Scope (this slice)
$SCOPE

Second paragraph that is not copied.

## Acceptance tests
$ACC
"
PLAN_TC="# BH-1 — demo

## Why
$WHY

## Tests that must change
- \`tests/x.bh-9-test.sh\` — the hold now repairs the body before it comments
"
PLAN_SHORT="# BH-1 — demo

## Why
Repair bodies.

## Acceptance tests
$ACC
"
PLAN_FILES="# BH-1 — demo

## Why
$WHY

## Files to touch
- other/file.sh
"
NOWHY=$'## Acceptance tests\nEvery case drives the tick whole and reads the log.\n'
NOACC=$'## Why\nThe gates move from the enqueue to the worklist.\n'
CLOSES="Closes #7

$LG6_BODY- [ ] the repair runs on the worklist
"
CLOSES_NOWHY="Closes #7

$NOWHY- [ ] the repair runs on the worklist
"
mk() { printf '%s/state/lead-review-enqueue/selfcheck-example-org_cromford-%s-%s' "$H" "$1" "${2:0:12}"; }
# one <pr> <head> <body> — the PR on <head> with <body>, the catalog in
one() { lg6_reset none; lgf_needs "$1:$2"; printf '%s' "$3" > "$FX/body.$1"; lg6_catalog; }
cmts() { lg6_comments "$1"; }

# ── R1: body-why repaired from the plan's Why, a job on the same tick ──
H1=$(lg11_head 121 - s/new.txt "a new file" "$P" "$PLAN_FULL") || bad "setup: R1 head"
one 121 "$H1" "$NOWHY"
lwf_tick
[ "$(lg11_patches 121)" = 1 ] && ok || bad "R1 patches=$(lg11_patches 121): $(cat "$L")"
grep -qx '## Why' "$T/log/patched.121" 2>/dev/null && ok || bad "R1 no ## Why in the patched body: $(lg11_patched 121)"
grep -qxF "$WHY" "$T/log/patched.121" 2>/dev/null && ok || bad "R1 the plan's Why is not in the patched body"
grep -qxF "<!-- psc-body-repair head=$H1 -->" "$T/log/patched.121" 2>/dev/null && ok || bad "R1 no repair block marker"
grep -qxF '<!-- /psc-body-repair -->' "$T/log/patched.121" 2>/dev/null && ok || bad "R1 no repair block end"
[ "$(sed -n 1,2p "$T/log/patched.121" 2>/dev/null)" = "$(sed -n 1,2p <<<"$NOWHY")" ] && ok || bad "R1 the old body is not kept at the top"
[ "$(lgf_jobs 121)" = 1 ] && ok || bad "R1 jobs=$(lgf_jobs 121): $(cat "$L")"
[ "$(cmts 121)" = 0 ] && ok || bad "R1 a refusal comment: $(cat "$T/log/comments.121" 2>/dev/null)"
grep -qE '^repaired [0-9]+$' "$(mk 121 "$H1")" && ok || bad "R1 marker: $(cat "$(mk 121 "$H1")" 2>/dev/null)"
[[ "$(head -1 "$(mk 121 "$H1")")" =~ ^[0-9]+$ ]] && ok || bad "R1 marker line 1 is not the epoch"
grep -q 'self-check repaired the body (body-why)' "$L" && ok || bad "R1 no repaired log line: $(cat "$L")"

# ── R2: no Why in the plan: the first Scope paragraph ──
H2=$(lg11_head 122 - s/new.txt "a new file" "$P" "$PLAN_NOWHY") || bad "setup: R2 head"
one 122 "$H2" "$NOWHY"
lwf_tick
[ "$(lg11_patches 122)" = 1 ] && ok || bad "R2 patches=$(lg11_patches 122): $(cat "$L")"
grep -qxF "$SCOPE" "$T/log/patched.122" 2>/dev/null && ok || bad "R2 the Scope paragraph is not in the body: $(lg11_patched 122)"
grep -q 'Second paragraph' "$T/log/patched.122" 2>/dev/null && bad "R2 the second Scope paragraph was copied" || ok
[ "$(lgf_jobs 122)" = 1 ] && ok || bad "R2 jobs=$(lgf_jobs 122)"

# ── R3: body-acceptance from the plan ──
H3=$(lg11_head 123 - s/new.txt "a new file" "$P" "$PLAN_FULL") || bad "setup: R3 head"
one 123 "$H3" "$NOACC"
lwf_tick
[ "$(lg11_patches 123)" = 1 ] && ok || bad "R3 patches=$(lg11_patches 123): $(cat "$L")"
grep -qx '## Acceptance tests' "$T/log/patched.123" 2>/dev/null && ok || bad "R3 no acceptance heading"
grep -qxF -- '- R3 copies this section.' "$T/log/patched.123" 2>/dev/null && ok || bad "R3 the plan's acceptance lines are not in the body"
[ "$(grep -cx '## Why' "$T/log/patched.123" 2>/dev/null)" = 1 ] && ok || bad "R3 a Why section was added to a body that had one"
[ "$(lgf_jobs 123)" = 1 ] && ok || bad "R3 jobs=$(lgf_jobs 123)"
[ "$(cmts 123)" = 0 ] && ok || bad "R3 comments=$(cmts 123)"

# ── R4 / R5: test-ownership ──
M4=$(lg6_main tests/x.bh-9-test.sh "echo one") || bad "setup: R4 main"
H4=$(lg11_head 124 "$M4" tests/x.bh-9-test.sh "echo two" "$P" "$PLAN_TC") || bad "setup: R4 head"
H5=$(lg11_head 125 "$M4" tests/x.bh-9-test.sh "echo two" "$P" "$PLAN_FULL") || bad "setup: R5 head"
one 124 "$H4" "$LG6_BODY"
lwf_tick
[ "$(lg11_patches 124)" = 1 ] && ok || bad "R4 patches=$(lg11_patches 124): $(cat "$L") $(cat "$T/log/comments.124" 2>/dev/null)"
grep -q '^TEST-CHANGE: tests/x.bh-9-test.sh — the hold now repairs' "$T/log/patched.124" 2>/dev/null && ok || bad "R4 no TEST-CHANGE line: $(lg11_patched 124)"
[ "$(lgf_jobs 124)" = 1 ] && ok || bad "R4 jobs=$(lgf_jobs 124)"
[ "$(cmts 124)" = 0 ] && ok || bad "R4 comments=$(cmts 124)"
one 125 "$H5" "$LG6_BODY"
lwf_tick
[ "$(lg11_patches 125)" = 0 ] && ok || bad "R5 a PATCH with no premise in the plan: $(lg11_patched 125)"
[ "$(lgf_jobs 125)" = 0 ] && ok || bad "R5 jobs=$(lgf_jobs 125)"
grep -q '^- test-ownership: tests/x.bh-9-test.sh' "$T/log/comments.125" 2>/dev/null && ok || bad "R5 the comment: $(cat "$T/log/comments.125" 2>/dev/null)"
lg6_main_back

# ── R6: closes-not-met is never repaired ──
H6=$(lg11_head 126 - s/new.txt "a new file" "$P" "$PLAN_FULL") || bad "setup: R6 head"
one 126 "$H6" "$CLOSES"
lwf_tick
[ "$(lg11_patches 126)" = 0 ] && ok || bad "R6 a PATCH on closes-not-met"
[ "$(lgf_jobs 126)" = 0 ] && ok || bad "R6 jobs=$(lgf_jobs 126)"
grep -q '^- closes-not-met: ' "$T/log/comments.126" 2>/dev/null && ok || bad "R6 the comment"

# ── R7: plan-files is never repaired ──
H7=$(lg11_head 127 - s/new.txt "a new file" "$P" "$PLAN_FILES") || bad "setup: R7 head"
one 127 "$H7" "$LG6_BODY"
lwf_tick
[ "$(lg11_patches 127)" = 0 ] && ok || bad "R7 a PATCH on plan-files: $(lg11_patched 127)"
grep -q '^- plan-files: ' "$T/log/comments.127" 2>/dev/null && ok || bad "R7 the comment: $(cat "$T/log/comments.127" 2>/dev/null) $(cat "$L")"
grep -qi 'files outside the plan' "$FX/body.127" && bad "R7 a Files outside the plan line was written" || ok
[ "$(lgf_jobs 127)" = 0 ] && ok || bad "R7 jobs=$(lgf_jobs 127)"

# ── R8: no plan in the diff ──
H8=$(lg11_head 128 - s/new.txt "a new file") || bad "setup: R8 head"
one 128 "$H8" "$NOWHY"
lwf_tick
[ "$(lg11_patches 128)" = 0 ] && ok || bad "R8 a PATCH with no plan"
[ "$(lgf_jobs 128)" = 0 ] && ok || bad "R8 jobs=$(lgf_jobs 128)"
grep -q '^- body-why: ' "$T/log/comments.128" 2>/dev/null && ok || bad "R8 the comment"

# ── R9: the kill knob ──
one 121 "$H1" "$NOWHY"
PR_SELF_CHECK_REPAIR=0 lwf_tick
[ "$(lg11_patches 121)" = 0 ] && ok || bad "R9 a PATCH with PR_SELF_CHECK_REPAIR=0"
[ "$(lgf_jobs 121)" = 0 ] && ok || bad "R9 jobs=$(lgf_jobs 121)"
[ "$(cmts 121)" = 1 ] && ok || bad "R9 comments=$(cmts 121)"

# ── R14: body-why + closes-not-met: repaired, still held on closes-not-met ──
H14=$(lg11_head 134 - s/new.txt "a new file" "$P" "$PLAN_FULL") || bad "setup: R14 head"
one 134 "$H14" "$CLOSES_NOWHY"
lwf_tick
[ "$(lg11_patches 134)" = 1 ] && ok || bad "R14 patches=$(lg11_patches 134): $(cat "$L")"
[ "$(lgf_jobs 134)" = 0 ] && ok || bad "R14 jobs=$(lgf_jobs 134)"
[ "$(cmts 134)" = 1 ] && ok || bad "R14 comments=$(cmts 134)"
grep -q '^- closes-not-met: ' "$T/log/comments.134" 2>/dev/null && ok || bad "R14 the comment does not name closes-not-met: $(cat "$T/log/comments.134" 2>/dev/null)"
grep -q 'body-why' "$T/log/comments.134" 2>/dev/null && bad "R14 the comment still names body-why" || ok

# ── R10: tick 2 on the same head and the same (old) body: no second PATCH ──
printf '%s' "$CLOSES_NOWHY" > "$FX/body.134"
lwf_tick
[ "$(lg11_patches 134)" = 1 ] && ok || bad "R10 patches=$(lg11_patches 134) after tick 2 on the same body"
# tick 3 on the repaired body: its block holds this head, nothing to repair
cp "$T/log/patched.134" "$FX/body.134"
lwf_tick
[ "$(lg11_patches 134)" = 1 ] && ok || bad "R10 patches=$(lg11_patches 134) after tick 3 on the repaired body"

# ── R11: the PATCH fails ──
one 121 "$H1" "$NOWHY"; : > "$FX/patchfail"
lwf_tick
[ "$(lg11_patches 121)" = 1 ] && ok || bad "R11 patches=$(lg11_patches 121)"
grep -qE '^repair-failed [0-9]+$' "$(mk 121 "$H1")" && ok || bad "R11 marker: $(cat "$(mk 121 "$H1")" 2>/dev/null)"
grep -qE '^repaired ' "$(mk 121 "$H1")" && bad "R11 a repaired line after a 500" || ok
[ "$(lwf_cnt 'self-check body repair did not post' "$L")" = 1 ] && ok || bad "R11 log lines: $(cat "$L")"
[ "$(lgf_jobs 121)" = 0 ] && ok || bad "R11 jobs=$(lgf_jobs 121)"
[ "$(cmts 121)" = 1 ] && ok || bad "R11 comments=$(cmts 121)"
lwf_tick
[ "$(lg11_patches 121)" = 1 ] && ok || bad "R11 a second PATCH on tick 2"
[ "$(lwf_cnt 'self-check body repair did not post' "$L")" = 1 ] && ok || bad "R11 a second log line"

# ── R12: the body already holds a repair block for this head ──
one 121 "$H1" "$NOWHY
<!-- psc-body-repair head=$H1 -->
<!-- /psc-body-repair -->
"
lwf_tick
[ "$(lg11_patches 121)" = 0 ] && ok || bad "R12 a PATCH over an existing block"
[ "$(lgf_jobs 121)" = 0 ] && ok || bad "R12 jobs=$(lgf_jobs 121)"

# ── R13: a 2-word Why and no Scope ──
H13=$(lg11_head 133 - s/new.txt "a new file" "$P" "$PLAN_SHORT") || bad "setup: R13 head"
one 133 "$H13" "$NOWHY"
lwf_tick
[ "$(lg11_patches 133)" = 0 ] && ok || bad "R13 a PATCH from a 2-word Why: $(lg11_patched 133)"
[ "$(lgf_jobs 133)" = 0 ] && ok || bad "R13 jobs=$(lgf_jobs 133)"

# ── R15: no lib replaces a caller's functions (comment 7285721523) ──
SRCL="$LWF_SRC/bin/lib"
R15A=$(bash -c 'psc_check() { echo stub-a; }
  . "$1/lead-gates-selfcheck.sh" || exit 9
  declare -f psc_check | grep -q stub-a && echo stub-kept
  command -v pbr_build >/dev/null 2>&1 && echo pbr-loaded
  :' _ "$SRCL" 2>&1)
[ "$R15A" = stub-kept ] && ok || bad "R15a a stub psc_check after sourcing the lib: $R15A"
mkdir -p "$T/r15/d" "$T/r15/h"
printf 'REFUSE body-why: no Why section\n' > "$T/r15/d/out"; printf '%s' "$NOWHY" > "$T/r15/d/body"
R15B=$(TT="$T/r15" HARNESS="$T/r15/h" bash -c 'psc_check() { echo stub-b; }
  . "$1/lead-gates-selfcheck.sh" || exit 9
  lgk_load() { LGK_PSC=1; LGK_PSCREPAIR=1; LGK_PSCMAX=30; }
  lgs_dir() { echo "$TT/d"; }
  gh_rest() { echo PATCH >> "$TT/patch"; return 0; }
  _lgt_log() { :; }
  LGSC_OUT="$TT/d/out"; LGSC_BODY="$TT/d/body"; LGSC_REPO="$2"; LGSC_BASE="$3"
  lgsc_repair example-org/cromford 1 "$4"; echo "rc=$?"
  declare -f psc_check | grep -q stub-b && echo stub-kept
  :' _ "$SRCL" "$T/repos/cromford" "$LG6_MAIN0" "$H1" 2>&1)
[ "$R15B" = $'rc=0\nstub-kept' ] && ok || bad "R15b lgsc_repair: $R15B"
[ "$(lwf_cnt '^PATCH$' "$T/r15/patch")" = 1 ] && ok || bad "R15b no PATCH: the repair did not run"
R15C=$(bash -c '. "$1/lead-gates-selfcheck.sh" || exit 9
  command -v psc_check >/dev/null && declare -f psc_check | grep -qv "stub" && echo real
  command -v pbr_build >/dev/null 2>&1 && echo pbr-loaded
  :' _ "$SRCL" 2>&1)
[ "$R15C" = real ] && ok || bad "R15c the real psc_check with nothing defined: $R15C"
R15D=$(bash -c '_psc_section() { echo stub-d; }
  . "$1/psc-body-repair.sh" || exit 9
  x=$(pbr_build "$2" "$3" "$4" "$5" "body-why: x" "$6"); echo "rc=$?"
  declare -f _psc_section | grep -q stub-d && echo stub-kept
  command -v psc_check >/dev/null 2>&1 && echo psc-leaked
  :' _ "$SRCL" "$T/repos/cromford" "$LG6_MAIN0" "$H1" "$T/r15/d/body" "$T/r15/d/rb" 2>&1)
[ "$R15D" = $'rc=0\nstub-kept' ] && ok || bad "R15d pbr_build in \$( ): $R15D"

echo "selfcheck-repair.bh-11103: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" -eq 0 ]
