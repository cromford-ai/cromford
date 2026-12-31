#!/bin/bash
# tests/hold-hg-done.bh-9581-test.sh — a gate answer's tagged done (BH-9581 r2).
# hgr_needs_human (bin/lib/human-gate-release.d/needs-human.sh) posts, for a
# person's `done: <what>` gate answer, ONE comment as the App:
#   HUMAN-STEP-DONE: <what>
#   <answerer> answered gate g-<id> through the console.
#   <!-- hg-done:g-<id> -->
# The two pause readers hear that bot comment ONLY when it opens with
# HUMAN-STEP-DONE:, carries the tag, and comes from an App in HARNESS_SELF_APPS:
#   bin/lib/hold.sh hold_classify          (the pause lifts)
#   bin/lib/needs-human/release.sh nh_release_evidence (the next build's evidence)
#
#   H1  our App's tagged done over the marker: clear lifted-by-human-step
#   H2  the hub App's tagged done over a marker the builder App placed: clear
#   H3  a person's done over the marker: clear (as before)
#   H4  an untagged done from our App: held waiting-on-human
#   H5  a tagged done from a bot not in the list (intercom[bot]): held
#   H6  a tagged done quoted (`> HUMAN-STEP-DONE:`): held
#   H7  a tagged done whose first line is `ANSWER: done`: held
#   H8  a tagged done with a person's HOLD newer than it: held hold:comment
#   H9  a tagged done from an App the list does not name: held
#   H10 a tag that is not digits (`hg-done:g-x`): held
#   H11 a tagged done older than the marker: held
#   H0  five threads with no `hg-done:` text read as before, and the reader
#       never loads bin/lib/harness-self.sh for them
#   E1  nh_release_evidence prints our App's tagged done as evidence
#   E2  a third-party tagged done, an untagged App done: no evidence
# Run from anywhere (exit 0 = pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
export HARNESS_TEST_SANDBOX=1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
export HARNESS_SELF_APPS="cromford cromford-builders"

HOLD="$DIR/bin/lib/hold.sh"
RELEASE="$DIR/bin/lib/needs-human/release.sh"
. "$HOLD" || { echo "FAIL: $HOLD does not source"; exit 1; }
. "$RELEASE" || { echo "FAIL: $RELEASE does not source"; exit 1; }

T1=2026-11-20T09:00:00Z; T2=2026-11-20T10:00:00Z; T3=2026-11-20T11:00:00Z; T4=2026-11-20T12:00:00Z
OPEN='{"state":"open","labels":[{"name":"ai-build"}],"title":"BH-1: a thing","body":"## Scope"}'
# CMT <body> <at> <login> <type> [id]
CMT() { jq -nc --arg b "$1" --arg c "$2" --arg l "$3" --arg u "$4" --argjson i "${5:-0}" \
  '{id:$i, body:$b, created_at:$c, html_url:("https://github.com/x/" + ($i | tostring)), author_association:"OWNER", user:{login:$l, type:$u}}'; }
CMTS() { local IFS=","; printf '[%s]' "$*"; }
ACT='rotate the deploy key'
MARK=$(CMT "NEEDS-HUMAN: $ACT
<!-- nh-fp:abc123def456 -->" "$T2" "cromford-builders[bot]" Bot 1)
DONE_BODY='HUMAN-STEP-DONE: rotated it

o@example.com answered gate g-12 through the console.
<!-- hg-done:g-12 -->'
HELD_SHORT="held|hold:waiting-on-human $T2 $ACT"

# row <want-rc> <want> <comments> <label> — <want> ending in * is a prefix.
row() {
  local out rc
  out=$(hold_classify "$OPEN" "$3" 2>/dev/null); rc=$?
  out=$(printf '%s' "$out" | tr '\t' '|')
  case "$2" in
    *'*') [ "$rc" = "$1" ] && [[ "$out" == "${2%\*}"* ]] && ok || bad "$4 — wanted rc $1 '$2', got rc $rc '$out'" ;;
    *)    [ "$rc" = "$1" ] && [ "$out" = "$2" ] && ok || bad "$4 — wanted rc $1 '$2', got rc $rc '$out'" ;;
  esac
}
# The marker's own line: what the held verdict quotes, whatever its tail.
row 1 "$HELD_SHORT*" "$(CMTS "$MARK")" "base: the tagged marker holds"

# ── H: the hold reader ─────────────────────────────────────────────────────
row 0 "clear|lifted-by-human-step $T3" "$(CMTS "$MARK" "$(CMT "$DONE_BODY" "$T3" "cromford[bot]" Bot 2)")" \
  "H1: our App's tagged done lifts the pause"
row 0 "clear|lifted-by-human-step $T3" "$(CMTS "$MARK" "$(CMT "$DONE_BODY" "$T3" "cromford-builders" Bot 2)")" \
  "H2: a tagged done from the other listed App (a bare slug on a Bot user) lifts it"
row 0 "clear|lifted-by-human-step $T3" "$(CMTS "$MARK" "$(CMT "HUMAN-STEP-DONE: rotated it" "$T3" operator User 2)")" \
  "H3: a person's done lifts it"
row 1 "$HELD_SHORT*" "$(CMTS "$MARK" "$(CMT "HUMAN-STEP-DONE: rotated it" "$T3" "cromford[bot]" Bot 2)")" \
  "H4: an untagged done from our App lifts nothing"
row 1 "$HELD_SHORT*" "$(CMTS "$MARK" "$(CMT "$DONE_BODY" "$T3" "intercom[bot]" Bot 2)")" \
  "H5: a third-party bot's tagged done lifts nothing"
row 1 "$HELD_SHORT*" "$(CMTS "$MARK" "$(CMT "> $DONE_BODY" "$T3" "cromford[bot]" Bot 2)")" \
  "H6: a quoted tagged done lifts nothing"
row 1 "$HELD_SHORT*" "$(CMTS "$MARK" "$(CMT "ANSWER: done
$DONE_BODY" "$T3" "cromford[bot]" Bot 2)")" \
  "H7: a tagged done that does not open the comment lifts nothing"
row 1 "held|hold:comment $T4*" "$(CMTS "$MARK" "$(CMT "$DONE_BODY" "$T3" "cromford[bot]" Bot 2)" "$(CMT "HOLD: wait for legal" "$T4" operator User 3)")" \
  "H8: a person's HOLD newer than the tagged done still holds"
V=$(HARNESS_SELF_APPS="some-other-app" hold_classify "$OPEN" "$(CMTS "$MARK" "$(CMT "$DONE_BODY" "$T3" "cromford[bot]" Bot 2)")" | tr '\t' '|')
[[ "$V" == "$HELD_SHORT"* ]] && ok || bad "H9: an App the list does not name lifted the pause: '$V'"
row 1 "$HELD_SHORT*" "$(CMTS "$MARK" "$(CMT "${DONE_BODY//g-12 -->/g-x -->}" "$T3" "cromford[bot]" Bot 2)")" \
  "H10: a tag that is not digits lifts nothing"
row 1 "$HELD_SHORT*" "$(CMTS "$(CMT "$DONE_BODY" "$T1" "cromford[bot]" Bot 2)" "$MARK")" \
  "H11: a tagged done older than the marker lifts nothing"

# ── H0: a thread with no hg-done: text reads as before ──────────────────────
# In a fresh shell: the five base shapes of hold-needs-human.bh-3443, and the
# reader never loads harness-self.sh (no harness_self_apps_json afterwards).
OUT=$(bash -c '
  . "$1" >/dev/null 2>&1 || exit 9
  O=$2
  for c in "$3" "$4" "$5" "$6" "$7"; do hold_classify "$O" "$c" | tr "\t" "|"; done
  command -v harness_self_apps_json >/dev/null 2>&1 && echo LOADED
' _ "$HOLD" "$OPEN" \
  "$(CMTS "$(CMT "NEEDS-HUMAN: $ACT" "$T2" operator User 1)")" \
  "$(CMTS "$(CMT "NEEDS-HUMAN: $ACT" "$T2" operator User 1)" "$(CMT "HUMAN-STEP-DONE: did it" "$T3" operator User 2)")" \
  "$(CMTS "$MARK" "$(CMT "HUMAN-STEP-DONE: did it" "$T3" "cromford[bot]" Bot 2)")" \
  "$(CMTS "$MARK" "$(CMT "RESUME" "$T3" operator User 2)")" \
  "$(CMTS "$(CMT "HUMAN-STEP-DONE: did it" "$T3" operator User 2)")")
WANT="held|hold:waiting-on-human $T2 $ACT
clear|lifted-by-human-step $T3
$HELD_SHORT
clear|lifted-by-comment $T3
clear|no-hold"
[ "$OUT" = "$WANT" ] && ok || bad "H0: the base shapes changed:
--- want
$WANT
--- got
$OUT"

# ── E: the evidence reader ─────────────────────────────────────────────────
# gh_rest is the REST seam nh_release_evidence reads through; here a local
# function over one fixture file (0 network calls).
gh_rest() { cat "$T/thread.json"; }
ev() { printf '%s\n' "$1" > "$T/thread.json"; nh_release_evidence example-org/cromford 1; }
E=$(ev "$(CMTS "$MARK" "$(CMT "$DONE_BODY" "$T3" "cromford[bot]" Bot 2)")"); rc=$?
[ "$rc" = 0 ] && [ "$(sed -n 1p <<<"$E")" = "comment: https://github.com/x/2" ] \
  && [ "$(sed -n 2p <<<"$E")" = "author: @cromford[bot] at $T3" ] && [ "$(sed -n 3p <<<"$E")" = "HUMAN-STEP-DONE: rotated it" ] && ok \
  || bad "E1: our App's tagged done is not evidence: rc $rc [$E]"
E=$(ev "$(CMTS "$MARK" "$(CMT "$DONE_BODY" "$T3" "intercom[bot]" Bot 2)")"); rc=$?
[ "$rc" = 0 ] && [ -z "$E" ] && ok || bad "E2: a third-party tagged done is evidence: rc $rc [$E]"
E=$(ev "$(CMTS "$MARK" "$(CMT "HUMAN-STEP-DONE: rotated it" "$T3" "cromford[bot]" Bot 2)")"); rc=$?
[ "$rc" = 0 ] && [ -z "$E" ] && ok || bad "E2: an untagged App done is evidence: rc $rc [$E]"
E=$(ev "$(CMTS "$MARK" "$(CMT "HUMAN-STEP-DONE: rotated it" "$T3" operator User 2)")"); rc=$?
[ "$(sed -n 2p <<<"$E")" = "author: @operator at $T3" ] && ok || bad "E1: a person's done is no longer evidence: [$E]"

echo "hold-hg-done.bh-9581: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
