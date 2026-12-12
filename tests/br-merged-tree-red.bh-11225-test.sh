#!/bin/bash
# tests/br-merged-tree-red.bh-11225-test.sh — BH-11225 slice 3: the
# merged-tree-red rung. A PR whose own checks are green and whose merged tree
# (PR head + current main) fails a suite gets a fix round whose brief names the
# failing suite and its exact failing lines, says to reproduce on the merged
# tree, to fix in the PR's own files only, never to weaken a test or raise a
# ratchet bound, and names the rule that refused it. Attempts per (PR, head)
# are capped (knob BR_MTR_HEAD_ATTEMPTS, default 2); past the cap the park
# goes to the existing terminal (br_fix_terminal).
#
# THE INCIDENT (2026-11-30, 2026-12-01). #11079 sat 11 h at `queue-ejected —
# push a fix` after `PREQUEUE_RED ... tests/hold-push-ratchet.bh-2504-test.sh
# fail merged onto main`; about 15 batch culprits of this shape were fixed by
# hand on the Mac.
#
# Driven, not grepped: bin/lib/br/ladder.sh and the fragment are sourced as
# they are; every GitHub read and every record write is a stub over files in
# the scratch dir. No network.
#   L1-L9   the classifier (br_reason_of, br_ladder_class, br_skips_mechanical,
#           br_ladder_rung, br_action)
#   S1-S5   mtr_class and mtr_suites on the conductor's raw reasons
#   B1-B9   mtr_round's brief from the batch log (the ci-log reader)
#   C1-C3   the conductor's invariant comment as the failing-lines source
#   K1-K6   the (PR, head) attempt cap and the knob switch
#   D1-D3   the one driver call line and the knob files
# Run from anywhere: tests/br-merged-tree-red.bh-11225-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }

FRAG="$DIR/bin/blocked-resolver.d/bh-11225-merged-tree-red.sh"
LADDER="$DIR/bin/lib/br/ladder.sh"
[ -r "$FRAG" ] && ok || bad "the fragment $FRAG is missing"

HEAD40=0123456789abcdef0123456789abcdef01234567
OTHER40=fedcba9876543210fedcba9876543210fedcba98
SUITE=tests/hold-push-ratchet.bh-2504-test.sh
RAW_PQ="prequeue-red: $SUITE on main 9f8e7d6c5b4a — invariant: hold-push"
RAW_SOLO="prequeue-red: tests/a-one-test.sh, tests/b-two-test.sh (reproduced alone on 1234567890ab, batch #42)"
RAW_EJ="queue-ejected — tests/estate-limits.bh-10657-test.sh failed in draft #77 and only this PR reaches it (impact map)"

# --- L. the classifier ------------------------------------------------------------
lad() { bash -c '. "$1"; shift; "$@"' _ "$LADDER" "$@"; }
[ "$(lad br_reason_of "$RAW_EJ")" = merged-tree-red ] && ok || bad "L1 a queue ejection naming a suite is merged-tree-red: [$(lad br_reason_of "$RAW_EJ")]"
[ -z "$(lad br_reason_of "queue-ejected — push a fix; the next head is enqueued on its own merits")" ] && ok || bad "L2 a bare queue-ejected stays unmapped"
[ "$(lad br_reason_of "queue-ejected-twice: 1 checks (tests/x-test.sh)")" = queue-ejected-twice ] && ok || bad "L3 queue-ejected-twice keeps its own word"
[ -z "$(lad br_reason_of "queue-ejected: conflict (a.sh) — re-read (BH-9438); a rebase, not a fix round")" ] && ok || bad "L4 a conflict ejection stays unmapped"
[ "$(lad br_reason_of "$RAW_PQ")" = prequeue-red ] && ok || bad "L5 prequeue-red keeps its word"
[ "$(lad br_ladder_class merged-tree-red)" = merged-tree-red ] && ok || bad "L6 class merged-tree-red"
lad br_skips_mechanical merged-tree-red && ok || bad "L7 merged-tree-red skips the mechanical rung"
[ "$(lad br_ladder_rung merged-tree-red 0 0 1)" = fix-round ] && ok || bad "L8 rung 1 of merged-tree-red is the fix round"
[ "$(lad br_action merged-tree-red)" = ladder ] && ok || bad "L9 br_action merged-tree-red is ladder"
# BH-11225 fix: a one-culprit ejection that names a failing CHECK, not a suite.
RAW_CHK="queue-ejected — Pure-logic gate fixtures failed in draft #77 and only this PR reaches it (impact map)"
[ "$(lad br_reason_of "$RAW_CHK")" = merged-tree-red ] && ok || bad "L10 an ejection naming a failing check is merged-tree-red: [$(lad br_reason_of "$RAW_CHK")]"
[ -z "$(lad br_reason_of "queue-ejected — draft #77 failed Tests, traced (shard 7/11); 3 PRs reach it, waiting on the solo re-run")" ] && ok || bad "L11 a shared draft waiting on its solo re-run stays unmapped"
[ -z "$(lad br_reason_of "queue-ejected — main-red freeze is on; re-queued when it lifts")" ] && ok || bad "L12 a main-red freeze ejection stays unmapped"
[ -z "$(lad br_reason_of "queue-ejected — b at 1234 failed Tests for 3 PRs tested alone; re-queued once b moves")" ] && ok || bad "L13 a base-branch red stays unmapped"

# --- M. the fix round comes FIRST (BH-11225 fix, #11181) ---------------------------
# #11181 (prequeue-red) had spent the ticket's one fix round before slice 3. Its
# next parks resolved to rebuild-fresh, the supersede guard declined
# (head-moved) 15 times, and mtr_round never ran. br_fix_cap (record.sh) now
# asks mtr_fix_cap for these two reasons, at the rung choice and in the round.
cap_of() { bash -c '. "$1" && . "$2" && . "$3" && shift 3 && "$@"' _ "$DIR/bin/lib/br/record.sh" "$LADDER" "$FRAG" "$@"; }
rung_of() { # rung_of <state-json> <reason> [VAR=val...]
  local st="$1" r="$2"; shift 2
  env "$@" bash -c '. "$1" && . "$2" && . "$3" && c=$(br_fix_cap "$4" "$5" p) && br_ladder_rung "$(br_ladder_class "$5")" 0 "$(br_num "$4" fixrounds)" "$c"' _ "$DIR/bin/lib/br/record.sh" "$LADDER" "$FRAG" "$st" "$r"
}
[ "$(rung_of '{"fixrounds":1}' prequeue-red)" = fix-round ] && ok || bad "M1 a prequeue-red park whose ticket spent its one fix round on another class goes to the fix round, not rebuild-fresh (got $(rung_of '{"fixrounds":1}' prequeue-red))"
[ "$(rung_of '{"fixrounds":1}' merged-tree-red)" = fix-round ] && ok || bad "M2 the same for merged-tree-red"
[ "$(rung_of "$(jq -nc --arg a "$HEAD40#1" --arg b "$OTHER40#1" '{fixrounds: 3, mtr_heads: [$a, $b]}')" prequeue-red)" = rebuild-fresh ] && ok || bad "M3 after BR_MTR_HEAD_ATTEMPTS (2) merged-tree-red rounds on the ticket, the rebuild (bounded across heads)"
[ "$(rung_of '{"fixrounds":1}' prequeue-red BR_MTR_RUNG=0)" = rebuild-fresh ] && ok || bad "M4 BR_MTR_RUNG=0: the cap is the old ticket-wide one"
[ "$(cap_of br_fix_cap '{"fixrounds":1}' red-twice p)" = 1 ] && ok || bad "M5 another reason keeps its cap (got $(cap_of br_fix_cap '{"fixrounds":1}' red-twice p))"

# --- S. mtr_class / mtr_suites ----------------------------------------------------
frag() { bash -c '. "$1"; shift; "$@"' _ "$FRAG" "$@"; }
[ "$(frag mtr_class prequeue-red)" = merged-tree-red ] && ok || bad "S1 prequeue-red is a merged-tree-red round"
[ "$(frag mtr_class merged-tree-red)" = merged-tree-red ] && ok || bad "S2 merged-tree-red is a merged-tree-red round"
[ -z "$(frag mtr_class red-twice)" ] && ok || bad "S3 a ci-red reason is not"
[ "$(frag mtr_suites "$RAW_PQ")" = "$SUITE" ] && ok || bad "S4 the tracer reason's suite: [$(frag mtr_suites "$RAW_PQ")]"
[ "$(frag mtr_suites "$RAW_SOLO" | tr '\n' ' ')" = "tests/a-one-test.sh tests/b-two-test.sh " ] && ok || bad "S5 the batch-solo reason's suites: [$(frag mtr_suites "$RAW_SOLO" | tr '\n' ' ')]"
[ "$(frag mtr_suites "$RAW_EJ")" = tests/estate-limits.bh-10657-test.sh ] && ok || bad "S6 the ejection reason's suite"

# --- the round harness ------------------------------------------------------------
# run_round <name> <reason> <record-json> [VAR=val...] — source the fragment
# with stubs, call mtr_round the way the driver line does, and leave
#   $T/<name>.brief  the brief after the call
#   $T/<name>.rc     the driver line's outcome: "continue" or "stopped"
#   $T/<name>.calls  one line per stubbed side effect
#   $T/<name>.rec    the record after the call
WT="$T/wt"; mkdir -p "$WT/catalog" "$WT/docs"
printf '[]\n' > "$WT/catalog/estate-limits.json"
printf 'x\n' > "$WT/docs/TEST-DETERMINISM.md"
cat > "$T/batch.log" <<'EOF'

--- failing MERGE-QUEUE batch run 555 of o/r carrying #11079 ---
Tests	Set up job	2026-12-01T00:00:00Z Runner version 2.330
Tests	Run tests	2026-12-01T00:01:00Z ok: tests/other-test.sh
Tests	Run tests	2026-12-01T00:02:00Z --- tests/estate-limits.bh-10657-test.sh rc=1
Tests	Run tests	2026-12-01T00:02:01Z FAIL: helper-def: bin/new-lane.sh:12 defines die()
Tests	Run tests	2026-12-01T00:03:00Z noise line that is not a failure
EOF
run_round() {
  local name="$1" reason="$2" recj="$3"; shift 3
  printf '%s' "$recj" > "$T/$name.rec"
  : > "$T/$name.calls"
  env "$@" T="$T" FRAG="$FRAG" NAME="$name" WT="$WT" bash -c '
    REPOS="$T/repos"
    say() { printf "say %s\n" "$*" >> "$T/$NAME.calls"; }
    br_load() { cat "$T/$NAME.rec"; }
    br_push_field() { jq -c --arg k "$3" --arg v "$4" ".[\$k] = (((.[\$k] // []) + [\$v]) | unique)" "$T/$NAME.rec" > "$T/$NAME.rec.new" && mv "$T/$NAME.rec.new" "$T/$NAME.rec"; printf "push %s %s\n" "$3" "$4" >> "$T/$NAME.calls"; }
    br_event() { printf "event %s\n" "$5" >> "$T/$NAME.calls"; }
    br_wt_drop() { printf "wt_drop\n" >> "$T/$NAME.calls"; }
    mc_git_auth_clear() { :; }
    git() { printf "git %s\n" "$*" >> "$T/$NAME.calls"; }
    br_fix_terminal() { printf "terminal %s\n" "$3" >> "$T/$NAME.calls"; }
    mc_num_of_url() { printf "%s" "${1##*/}"; }
    mc_row_field() { [ -n "${ROW7:-}" ] && [ "$2" = 7 ] && printf "%s" "$ROW7"; }
    br_ci_log() { printf "ci_log %s %s %s\n" "$1" "${2:0:8}" "$3" >> "$T/$NAME.calls"; [ -n "${CILOG:-}" ] && cat "$CILOG"; }
    if [ -n "${COMMENTS:-}" ]; then
      gh_rest() { :; }
      harness_own_review_match() { [ "$1" = "bh-app[bot]" ]; }
      trk_gh_issue_raw() { printf "{\"comments\": 1}"; printf "issue_raw %s %s\n" "$TRK_SLUG" "$1" >> "$T/$NAME.calls"; }
      trk_gh_comments_page() { cat "$COMMENTS"; printf "comments_page %s %s\n" "$1" "$2" >> "$T/$NAME.calls"; }
    fi
    . "$FRAG" || exit 9
    p=proj; ck=ck1; rkey=K-1; url=https://github.com/o/r/pull/11079; rec=-; tkey=K-1
    slug=o/r; head='"$HEAD40"'; wt="$WT"; brief="BEFORE"
    reason="$1"
    out=continue
    command -v mtr_round >/dev/null 2>&1 && { mtr_round "$p" "$ck" "$rkey" "$reason" "$url" "$rec" "$tkey" "$slug" "${head:-}" "$wt" || out=stopped; }
    printf "%s" "$brief" > "$T/$NAME.brief"
    printf "%s" "$out" > "$T/$NAME.rc"
  ' _ "$reason"
}
has()  { grep -qF -- "$2" "$T/$1.brief"; }   # file reads, never a pipe
hasc() { grep -qF -- "$2" "$T/$1.calls"; }

# --- B. the brief from the batch log ----------------------------------------------
run_round b1 merged-tree-red '{}' ROW7="$RAW_EJ" CILOG="$T/batch.log"
[ "$(cat "$T/b1.rc")" = continue ] && ok || bad "B1 the first attempt runs the round"
has b1 BEFORE && ok || bad "B2 the brief keeps what was there"
has b1 "tests/estate-limits.bh-10657-test.sh" && ok || bad "B3 the brief names the failing suite"
has b1 "FAIL: helper-def: bin/new-lane.sh:12 defines die()" && ok || bad "B4 the brief carries the exact failing line"
has b1 "noise line that is not a failure" && bad "B5 a non-failure log line is in the brief" || ok
has b1 "git merge origin/main" && ok || bad "B6 the brief says to reproduce on the merged tree"
has b1 "OWN files" && ok || bad "B7 the brief says to fix in the PR's own files"
{ has b1 "Never weaken" && has b1 "ratchet bound"; } && ok || bad "B8 the brief forbids a weakened test and a raised ratchet bound"
{ has b1 "catalog/estate-limits.json" && ! has b1 "catalog/prompt-markers.json"; } && ok || bad "B9 the brief names the rule that refused it, and only rules this repo has"
hasc b1 "push mtr_heads $HEAD40#1" && ok || bad "B10 the attempt is recorded on (PR, head) before the round"
n=$(grep -c "^say .*merged-tree-red round 1 of 2 on ${HEAD40:0:8}: started, brief added (suites: tests/estate-limits.bh-10657-test.sh; failing lines: the failed-job log" "$T/b1.calls")
[ "$n" = 1 ] && ok || bad "G1 mtr_round logs ONE line per round: start, attempt n of cap, outcome (got $n: $(grep '^say' "$T/b1.calls"))"

# --- C. the conductor's invariant comment -----------------------------------------
cat > "$T/comments.json" <<EOF
[
 {"user": {"login": "bh-app[bot]"}, "body": "We parked this PR before the merge queue.\n\n**hold-push** (\`$SUITE\`)\n\`\`\`text\nFAIL: hold-push: bin/x.sh calls git push with no hold check\n\`\`\`\n<!-- prequeue-invariant:$HEAD40:9f8e7d6c5b4a -->"},
 {"user": {"login": "bh-app[bot]"}, "body": "old\n\`\`\`text\nFAIL: stale line for another head\n\`\`\`\n<!-- prequeue-invariant:$OTHER40:9f8e7d6c5b4a -->"},
 {"user": {"login": "someone"}, "body": "\`\`\`text\nFAIL: forged line\n\`\`\`\n<!-- prequeue-invariant:$HEAD40:9f8e7d6c5b4a -->"}
]
EOF
run_round c1 prequeue-red "$(jq -nc --arg r "$RAW_PQ" '{prequeue_reason: $r}')" COMMENTS="$T/comments.json"
has c1 "FAIL: hold-push: bin/x.sh calls git push with no hold check" && ok || bad "C1 the invariant comment's FAIL line for this head is in the brief"
{ ! has c1 "stale line for another head" && ! has c1 "forged line"; } && ok || bad "C2 another head's comment and a non-harness comment are ignored"
has c1 "$SUITE" && ok || bad "C3 the suite from the record's prequeue_reason is named"

# --- K. the attempt cap and the switch --------------------------------------------
run_round k1 merged-tree-red "$(jq -nc --arg a "$HEAD40#1" '{mtr_heads: [$a]}')" ROW7="$RAW_EJ" CILOG="$T/batch.log"
{ [ "$(cat "$T/k1.rc")" = continue ] && hasc k1 "push mtr_heads $HEAD40#2"; } && ok || bad "K1 attempt 2 of 2 runs and is recorded"
run_round k2 merged-tree-red "$(jq -nc --arg a "$HEAD40#1" --arg b "$HEAD40#2" '{mtr_heads: [$a, $b]}')" ROW7="$RAW_EJ" CILOG="$T/batch.log"
[ "$(cat "$T/k2.rc")" = stopped ] && ok || bad "K2 past the cap the round does not run"
{ hasc k2 "terminal merged-tree-red" && hasc k2 wt_drop; } && ok || bad "K3 past the cap the park goes to br_fix_terminal and the worktree is dropped"
hasc k2 ci_log && bad "K4 past the cap no log is read" || ok
run_round k5 merged-tree-red "$(jq -nc --arg a "$OTHER40#1" --arg b "$OTHER40#2" '{mtr_heads: [$a, $b]}')" ROW7="$RAW_EJ" CILOG="$T/batch.log" BR_MTR_HEAD_ATTEMPTS=2
[ "$(cat "$T/k5.rc")" = continue ] && ok || bad "K5 a new head restarts the count"
run_round k6 merged-tree-red '{}' ROW7="$RAW_EJ" CILOG="$T/batch.log" BR_MTR_RUNG=0
{ [ "$(cat "$T/k6.rc")" = continue ] && [ "$(cat "$T/k6.brief")" = BEFORE ] && [ ! -s "$T/k6.calls" ]; } && ok || bad "K6 BR_MTR_RUNG=0 changes nothing"
run_round k7 red-twice '{}' CILOG="$T/batch.log"
{ [ "$(cat "$T/k7.rc")" = continue ] && [ "$(cat "$T/k7.brief")" = BEFORE ]; } && ok || bad "K7 a ci-red round is left alone"
run_round k8 merged-tree-red "$(jq -nc --arg a "$HEAD40#1" '{mtr_heads: [$a]}')" ROW7="$RAW_EJ" CILOG="$T/batch.log" BR_MTR_HEAD_ATTEMPTS=1
[ "$(cat "$T/k8.rc")" = stopped ] && ok || bad "K8 the knob sets the cap"

# --- D. the driver call line and the knobs ----------------------------------------
BRD="$DIR/bin/blocked-resolver.sh"
n=$(grep -c 'mtr_round' "$BRD")
[ "$n" = 1 ] && ok || bad "D1 the driver calls mtr_round from exactly one line (found $n)"
start=$(grep -n '^br_fix_round()' "$BRD" | cut -d: -f1)
end=$(awk -v s="$start" 'NR > s && /^}/ { print NR; exit }' "$BRD")
at=$(grep -n 'mtr_round' "$BRD" | cut -d: -f1)
[ -n "$at" ] && [ "$at" -gt "$start" ] && [ "$at" -lt "$end" ] && ok || bad "D2 the call is inside br_fix_round"
# BH-11152: the count is this reason's family ($lfix, brff_used); for a merged-tree-red reason brff_used answers the total.
grep -qF 'br_ladder_rung "$class" "$(br_num "$st" mechanicals)" "$lfix" "$(br_fix_cap "$st" "$reason" "$p")"' "$BRD" && ok || bad "D4 the ladder reads br_fix_cap with the reason, so the rung chosen and the round that runs read one cap"
grep -qF 'lfix=$(br_num "$st" fixrounds); command -v brff_used >/dev/null 2>&1 && lfix=$(brff_used "$st" "$reason" "$lfix")' "$BRD" && ok || bad "D4b the ladder count starts at the ticket's total and is narrowed only by brff_used"
for k in BR_MTR_RUNG:1 BR_MTR_HEAD_ATTEMPTS:2 BR_MTR_LINES_BYTES:4000; do
  f="$DIR/catalog/lanes.d/blocked-resolver.knobs.d/${k%%:*}.json"
  [ "$(jq -r '.default' "$f" 2>/dev/null)" = "${k#*:}" ] && ok || bad "D3 knob ${k%%:*} has default ${k#*:}"
done

echo "br-merged-tree-red.bh-11225: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
