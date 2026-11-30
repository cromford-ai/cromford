#!/bin/bash
# tests/mc/dequeue-requeue.bh-9557-test.sh — BH-9557 slice C0: dequeue-watch
# acts by default, and an UNKNOWN cause is requeued alone once before a second
# red on that head is treated as the cause. One kill flag per action kind.
#
# Part U sources the REAL bin/lib/dequeue-watch/act.sh and stubs only what it
# calls (the dqw_* ledger verbs as a file-backed fake under $T/db, the
# conductor helpers, fix_round_enqueue, and lane-alert / lead-verdict /
# needs-human-hold / box-for as scratch scripts). Every stub appends one line
# to $CALLS in call order. Part L runs the SHIPPED bin/dequeue-watch.sh through
# the fixture seam tests/fixtures/dequeue-watch/requeue-solo.bh-9557.sh, with
# the real conductor lib (its attempts.txt is the batchvictim mark). Part S
# applies the schema fragment to a node:sqlite settings table.
#
#   R-DEFAULT  no DEQUEUE_WATCH_ACT -> acts (unit); R-LANE proves it on the lane
#   R-SEED     the fragment flips a seed 0 to 1, keeps an operator 0, seeds kills
#   R-BYSTANDER, R-CULPRIT, R-UNKNOWN-SOLO, R-SECOND-RED, R-SECOND-RED-OTHER-CLASS,
#   R-SAME-RUN, R-CONDUCTOR-SOLO, R-MARK-FORMAT, R-NO-SOLO-QUEUE, R-NO-VERDICT,
#   R-NO-ATTR, R-LIST-UNREAD, R-LABEL-FAIL, R-OBSERVE, R-KILL, R-KILL-OTHER,
#   R-KILL-BAD, R-KILL-EACH, R-LANE (+ second red, + killed=), R-NOVENDOR,
#   R-SECOND-RED-BOUND (+ hold refused), R-SECOND-RED-HOLD-CLASS,
#   R-SECOND-RED-NOTE, R-SECOND-RED-THIRD-TICK, R-BYSTANDER-THEN-HOLD,
#   R-SOLO-THEN-BYSTANDER, R-KILL-HOLD-TAKEOVER,
#   R-RUN-EMPTY (+ after a solo try): no run id -> unread, nothing done,
#   R-LANE-settings-unread (+ explicit env): no settings answer and no cache
#   -> observe, one warn, err=settings-unread
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc/dequeue-requeue.bh-9557-test.sh
. "$(dirname "$0")/../lib/scratch.sh" || exit 1
. "$(dirname "$0")/../lib/jobs-schema.sh" && jobs_schema_render || exit 1
set -uo pipefail
DIR=$(cd "$(dirname "$0")/../.." && pwd)
PASS=0; FAIL=0
CASE=setup
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $CASE: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got '$2', wanted '$3'"; }

# ══ Part U: dqw_act with stubs ═══════════════════════════════════════════════
export HARNESS="$T/u"
mkdir -p "$HARNESS/bin" "$HARNESS/logs" "$HARNESS/config/mergify/repos"
CALLS="$T/calls.txt"; export CALLS
ULOG="$HARNESS/logs/dequeue-watch.log"
DB="$T/db"; MARKS="$T/marks.txt"
printf 'slug=example-org/cromford\nsolo_label=queue-solo\n' > "$HARNESS/config/mergify/repos/cromford.conf"
printf 'slug=example-org/project-3\n' > "$HARNESS/config/mergify/repos/project-3.conf"

for s in lead-verdict lane-alert; do
  printf '#!/bin/bash\necho "%s $*" >> "$CALLS"\nexit 0\n' "$s" > "$HARNESS/bin/$s.sh"
done
printf '#!/bin/bash\necho "needs-human-hold $*" >> "$CALLS"\nexit "${STUB_HOLD_RC:-0}"\n' > "$HARNESS/bin/needs-human-hold.sh"
printf '#!/bin/bash\necho "box-for $*" >> "$CALLS"\necho box-2\n' > "$HARNESS/bin/box-for.sh"
chmod +x "$HARNESS/bin/"*.sh

# shellcheck source=../../bin/lib/dequeue-watch/act.sh
. "$DIR/bin/lib/dequeue-watch/act.sh" || { echo "FAIL: bin/lib/dequeue-watch/act.sh could not be sourced"; exit 1; }

# The ledger, file-backed: one JSON file per (pr, head, class), as the worker's
# primary key. A claim on an existing file is refused and answers that row.
_rowf() { printf '%s/%s_%s_%s' "$DB" "$1" "$2" "$3"; }
dqw_action_claim() {
  echo "dqw_action_claim $*" >> "$CALLS"
  local f; f=$(_rowf "$2" "$3" "$4"); mkdir -p "$DB"
  if [ -e "$f" ]; then jq -c '{claimed: false, row: .}' "$f"; return 0; fi
  jq -nc --arg r "$1" --argjson pr "$2" --arg h "$3" --arg c "$4" --arg a "$5" \
    '{repo: $r, pr: $pr, head: $h, class: $c, action: $a, status: "claimed", note: null}' > "$f"
  jq -c '{claimed: true, row: .}' "$f"
}
dqw_action_set() {
  echo "dqw_action_set $*" >> "$CALLS"
  local f; f=$(_rowf "$2" "$3" "$4")
  [ -e "$f" ] || return 1
  jq -c --arg s "$5" --arg ref "${6:-}" --arg n "${7:-}" --arg a "${8:-}" \
    '.status = $s | (if $ref != "" then .ref = $ref else . end) | (if $n != "" then .note = $n else . end)
     | (if $a != "" then .action = $a else . end)' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}
dqw_actions_list() {
  echo "dqw_actions_list $*" >> "$CALLS"
  [ "${STUB_LIST_RC:-0}" = 0 ] || return "$STUB_LIST_RC"
  mkdir -p "$DB"
  { cat "$DB"/*_* 2>/dev/null || true; } | jq -sc --arg pr "${2:-}" --arg h "${3:-}" \
    '{rows: map(select(($pr == "" or (.pr | tostring) == $pr) and ($h == "" or .head == $h))), truncated: false}'
}
dqw_rounds_count() { echo "dqw_rounds_count $*" >> "$CALLS"; echo "${STUB_ROUNDS:-0}"; }
mc_requeued_mark() { echo "mc_requeued_mark $*" >> "$CALLS"; }
mc_requeued_record() { echo "mc_requeued_record $*" >> "$CALLS"; }
mc_requeue_mergify() { echo "mc_requeue_mergify $* QR_KEEP_SOLO=${QR_KEEP_SOLO:-}" >> "$CALLS"; return "${STUB_MERGIFY_RC:-0}"; }
mc_attempt_put() { echo "mc_attempt_put $*" >> "$CALLS"; echo "$1" >> "$MARKS"; }
mc_attempt_has() { echo "mc_attempt_has $*" >> "$CALLS"; grep -qxF -- "$1" "$MARKS" 2>/dev/null; }
mc_label_add() { echo "mc_label_add $*" >> "$CALLS"; return "${STUB_LABEL_RC:-0}"; }
fix_round_enqueue() { echo "fix_round_enqueue $*" >> "$CALLS"; echo '{"id":"job-77","status":"queued"}'; }
metric_flake() { echo "metric_flake $*" >> "$CALLS"; }
nh_fingerprint() { echo abcdef0123456789; }
# BH-10651: a requeue reads and writes the custody count first. No row, and the
# write is taken, so every requeue here is the first requeue of its PR. The cap
# itself is pinned by tests/mc/dequeue-requeue-cap.bh-10651-test.sh.
custody_row() { return 2; }
custody_claim() { echo '{"ok":true}'; }

HEAD=0123456789abcdef0123456789abcdef01234567
SLUG=example-org/cromford
# ctx <attribution|NONE> [verdict] [run_id] — NONE leaves the key out.
ctx() {
  jq -nc --arg a "$1" --arg v "${2-MERGE}" --arg run "${3-R1}" \
    '{rule_id: "D43", suite: "tests/a-test.sh", fail_lines: "FAIL: a broke\nFAIL: b broke", hint: "h", brief: "b",
      run_id: $run, run_url: "https://github.com/example-org/cromford/actions/runs/1", draft: false,
      head_ref: "ticket/bh-9557", verdict_word: $v} + (if $a == "NONE" then {} else {attribution: $a} end)'
}
reset() {
  CASE="$1"
  : > "$CALLS"; : > "$ULOG"; : > "$MARKS"
  scratch_rm "$DB" || exit 1
  unset STUB_LIST_RC STUB_MERGIFY_RC STUB_LABEL_RC STUB_ROUNDS STUB_HOLD_RC DEQUEUE_WATCH_HOLD_CLASSES \
        DEQUEUE_WATCH_ACT _DQW_KILL_WARNED \
        DEQUEUE_WATCH_ACT_REQUEUE DEQUEUE_WATCH_ACT_REQUEUE_SOLO DEQUEUE_WATCH_ACT_FIX_ROUND \
        DEQUEUE_WATCH_ACT_LEAD_REQUEST DEQUEUE_WATCH_ACT_HOLD
}
# act <num> <class> <ctx> [slug]
act() { local s="${4:-$SLUG}"; dqw_act proj "$s" "$1" "https://github.com/$s/pull/$1" "$HEAD" "$2" "$3"; }
n() { grep -c -- "$1" "$CALLS"; }
first() { grep -n -- "$1" "$CALLS" | head -1 | cut -d: -f1; }
row() { jq -r "$4" "$(_rowf "$1" "$2" "$3")" 2>/dev/null; }

# ── R-DEFAULT: no DEQUEUE_WATCH_ACT in env -> act ────────────────────────────
reset R-DEFAULT
act 4201 bystander "$(ctx bystander)"
eq "requeues" "$(n mc_requeue_mergify)" 1
eq "outcome" "$DQW_A_OUTCOME" acted
grep -q WOULD_ "$ULOG" && bad "a WOULD_ line with no knob set: $(cat "$ULOG")" || ok
grep -q "dqw_action_claim $SLUG 4201 $HEAD bystander requeue proj" "$CALLS" && ok || bad "the claim is not action requeue"

# ── R-OBSERVE: an operator's 0 still observes ────────────────────────────────
reset R-OBSERVE
DEQUEUE_WATCH_ACT=0 act 4202 semantic-test "$(ctx unknown)"
eq "label adds" "$(n mc_label_add)" 0
eq "requeues" "$(n mc_requeue_mergify)" 0
eq "outcome" "$DQW_A_OUTCOME" would
grep -q 'WOULD_REQUEUE_SOLO' "$ULOG" && ok || bad "no WOULD_REQUEUE_SOLO line: $(cat "$ULOG")"

# ── R-BYSTANDER: a plain requeue, no solo label ──────────────────────────────
reset R-BYSTANDER
act 4203 bystander "$(ctx bystander)"
eq "requeues" "$(n mc_requeue_mergify)" 1
eq "label adds" "$(n mc_label_add)" 0
grep -q "mc_requeue_mergify .* QR_KEEP_SOLO=$" "$CALLS" && ok || bad "a bystander requeue kept the solo label: $(grep mc_requeue_mergify "$CALLS")"
eq "batchvictim marks" "$(grep -c batchvictim "$MARKS")" 0
eq "list reads" "$(n dqw_actions_list)" 0

# ── R-CULPRIT: the cause -> a fix round with the failing output ──────────────
reset R-CULPRIT
act 4204 semantic-test "$(ctx culprit)"
eq "fix rounds" "$(n fix_round_enqueue)" 1
eq "requeues" "$(n mc_requeue_mergify)" 0
grep fix_round_enqueue "$CALLS" | grep -qF 'FAIL: a broke' && ok || bad "the fix-round record does not carry the FAIL line"
eq "list reads" "$(n dqw_actions_list)" 0
eq "row note (no solo-red prefix off the takeover path)" "$(row 4204 "$HEAD" semantic-test .note)" "fix round queued on box-2"
reset R-CULPRIT-unclassified
act 4205 unclassified "$(ctx culprit)"
eq "fix rounds (unclassified culprit, was a hold)" "$(n fix_round_enqueue)" 1
eq "holds" "$(n needs-human-hold)" 0

# ── R-UNKNOWN-SOLO: unknown -> requeued alone once ───────────────────────────
reset R-UNKNOWN-SOLO
act 4206 semantic-test "$(ctx unknown MERGE R1)"
grep -q "dqw_action_claim $SLUG 4206 $HEAD semantic-test requeue proj" "$CALLS" && ok || bad "the claim is not semantic-test/requeue: $(tr '\n' '|' < "$CALLS")"
note_at=$(first "dqw_action_set $SLUG 4206 $HEAD semantic-test claimed  solo run=R1 requeue")
mark_at=$(first "mc_attempt_put batchvictim $SLUG#4206 $HEAD")
label_at=$(first "mc_label_add $SLUG 4206 queue-solo")
req_at=$(first "mc_requeue_mergify $SLUG https://github.com/$SLUG/pull/4206 $HEAD QR_KEEP_SOLO=1")
done_at=$(first "dqw_action_set $SLUG 4206 $HEAD semantic-test done  solo run=R1: requeued")
[ -n "$note_at" ] && [ -n "$mark_at" ] && [ -n "$label_at" ] && [ -n "$req_at" ] && [ -n "$done_at" ] \
  && [ "$note_at" -lt "$label_at" ] && [ "$mark_at" -lt "$label_at" ] && [ "$label_at" -lt "$req_at" ] && [ "$req_at" -lt "$done_at" ] && ok \
  || bad "want note, mark, label, requeue (QR_KEEP_SOLO=1), done in that order: $(tr '\n' '|' < "$CALLS")"
eq "requeues" "$(n mc_requeue_mergify)" 1
eq "fix rounds" "$(n fix_round_enqueue)" 0
eq "row status" "$(row 4206 "$HEAD" semantic-test .status)" done
eq "outcome" "$DQW_A_OUTCOME" acted
reset R-UNKNOWN-SOLO-unclassified
act 4207 unclassified "$(ctx unknown MERGE-WITH-NOTES R1)"
eq "label adds (unclassified unknown)" "$(n "mc_label_add $SLUG 4207 queue-solo")" 1
eq "holds" "$(n needs-human-hold)" 0
reset R-UNKNOWN-SOLO-empty
act 4208 rule-break "$(ctx '' MERGE R1)"
eq "label adds (empty attribution)" "$(n mc_label_add)" 1
reset R-UNKNOWN-SOLO-waiting
STUB_MERGIFY_RC=3 act 4209 semantic-test "$(ctx unknown MERGE R1)"
eq "row status on rc 3" "$(row 4209 "$HEAD" semantic-test .status)" waiting

# ── R-MARK-FORMAT: the mark is the conductor's batchvictim key ───────────────
CASE=R-MARK-FORMAT
KEY="$SLUG#4209"
mc_attempt_has "batchvictim $KEY $HEAD" && ok || bad "mc_attempt_has \"batchvictim $KEY $HEAD\" is false; marks: $(cat "$MARKS")"

# ── R-SECOND-RED: tick 2, a new run on the same head and class -> the cause ──
reset R-SECOND-RED
act 4210 semantic-test "$(ctx unknown MERGE R1)"
: > "$CALLS"
act 4210 semantic-test "$(ctx unknown MERGE R2)"
grep -q "dqw_action_set $SLUG 4210 $HEAD semantic-test claimed  solo-red run=R2 fix-round" "$CALLS" && ok \
  || bad "no takeover of the solo row: $(tr '\n' '|' < "$CALLS")"
eq "tick 2 fix rounds" "$(n fix_round_enqueue)" 1
eq "tick 2 requeues" "$(n mc_requeue_mergify)" 0
eq "tick 2 label adds" "$(n mc_label_add)" 0
eq "row action" "$(row 4210 "$HEAD" semantic-test .action)" fix-round
eq "row status" "$(row 4210 "$HEAD" semantic-test .status)" done

# ── R-SECOND-RED-OTHER-CLASS: the second red fails another class ─────────────
reset R-SECOND-RED-OTHER-CLASS
act 4211 semantic-test "$(ctx unknown MERGE R1)"
: > "$CALLS"
act 4211 rule-break "$(ctx unknown MERGE R2)"
grep -q "dqw_action_claim $SLUG 4211 $HEAD rule-break fix-round proj" "$CALLS" && ok || bad "no new fix-round claim: $(tr '\n' '|' < "$CALLS")"
eq "fix rounds" "$(n fix_round_enqueue)" 1
eq "requeues" "$(n mc_requeue_mergify)" 0

# ── R-SECOND-RED-BOUND: rounds spent -> the second red takes over as a hold ───
reset R-SECOND-RED-BOUND
export STUB_ROUNDS=2
act 4240 semantic-test "$(ctx unknown MERGE R1)"
eq "tick 1 requeues" "$(n mc_requeue_mergify)" 1
: > "$CALLS"; : > "$ULOG"
act 4240 semantic-test "$(ctx unknown MERGE R2)"
grep -q "dqw_action_set $SLUG 4240 $HEAD semantic-test claimed  solo-red run=R2 hold" "$CALLS" && ok \
  || bad "no hold takeover of the solo row: $(tr '\n' '|' < "$CALLS")"
eq "tick 2 holds" "$(n needs-human-hold)" 1
eq "tick 2 fix rounds" "$(n fix_round_enqueue)" 0
eq "tick 2 requeues" "$(n mc_requeue_mergify)" 0
eq "tick 2 dqw-hold alerts" "$(n "lane-alert --severity critical --id dqw-hold:proj:4240:semantic-test dequeue-watch")" 1
grep -q 'already-owned' "$ULOG" && bad "tick 2 logged already-owned: $(cat "$ULOG")" || ok
eq "row action" "$(row 4240 "$HEAD" semantic-test .action)" hold
eq "row status" "$(row 4240 "$HEAD" semantic-test .status)" done
eq "row note" "$(row 4240 "$HEAD" semantic-test .note)" "solo-red run=R2: held: 2 fix rounds spent"
eq "outcome" "$DQW_A_OUTCOME" acted
reset R-SECOND-RED-BOUND-refused
export STUB_ROUNDS=2
act 4241 semantic-test "$(ctx unknown MERGE R1)"
: > "$CALLS"
export STUB_HOLD_RC=1
act 4241 semantic-test "$(ctx unknown MERGE R2)"
eq "tick 2 holds" "$(n needs-human-hold)" 1
eq "tick 2 dqw-hold alerts" "$(n "--id dqw-hold:proj:4241:semantic-test")" 1
eq "row action" "$(row 4241 "$HEAD" semantic-test .action)" hold
eq "row status" "$(row 4241 "$HEAD" semantic-test .status)" failed
case "$(row 4241 "$HEAD" semantic-test .note)" in "solo-red run=R2: hold not placed: 2 fix rounds spent"*) ok ;;
  *) bad "row note: $(row 4241 "$HEAD" semantic-test .note)" ;; esac

# ── R-SECOND-RED-HOLD-CLASS: a held class -> the takeover is a hold ──────────
reset R-SECOND-RED-HOLD-CLASS
export DEQUEUE_WATCH_HOLD_CLASSES=semantic-test
act 4242 semantic-test "$(ctx unknown MERGE R1)"
eq "tick 1 requeues" "$(n mc_requeue_mergify)" 1
: > "$CALLS"
act 4242 semantic-test "$(ctx unknown MERGE R2)"
grep -q "dqw_action_set $SLUG 4242 $HEAD semantic-test claimed  solo-red run=R2 hold" "$CALLS" && ok \
  || bad "no hold takeover of the solo row: $(tr '\n' '|' < "$CALLS")"
eq "tick 2 holds" "$(n needs-human-hold)" 1
eq "tick 2 fix rounds" "$(n fix_round_enqueue)" 0
eq "tick 2 dqw-hold alerts" "$(n "lane-alert --severity critical --id dqw-hold:proj:4242:semantic-test dequeue-watch")" 1
eq "row action" "$(row 4242 "$HEAD" semantic-test .action)" hold
eq "row note" "$(row 4242 "$HEAD" semantic-test .note)" "solo-red run=R2: held: class held by DEQUEUE_WATCH_HOLD_CLASSES"
eq "outcome" "$DQW_A_OUTCOME" acted

# ── R-SECOND-RED-NOTE: the fix-round row keeps the solo evidence ─────────────
reset R-SECOND-RED-NOTE
act 4243 semantic-test "$(ctx unknown MERGE R1)"
act 4243 semantic-test "$(ctx unknown MERGE R2)"
eq "row note" "$(row 4243 "$HEAD" semantic-test .note)" "solo-red run=R2: fix round queued on box-2"
eq "row ref" "$(row 4243 "$HEAD" semantic-test .ref)" job-77

# ── R-SECOND-RED-THIRD-TICK: a third red on the taken-over row -> owned ──────
reset R-SECOND-RED-THIRD-TICK
act 4244 semantic-test "$(ctx unknown MERGE R1)"
act 4244 semantic-test "$(ctx unknown MERGE R2)"
eq "tick 2 fix rounds" "$(n fix_round_enqueue)" 1
: > "$CALLS"
act 4244 semantic-test "$(ctx unknown MERGE R3)"
eq "outcome" "$DQW_A_OUTCOME" owned
eq "tick 3 side effects" "$(( $(n fix_round_enqueue) + $(n mc_requeue_mergify) + $(n needs-human-hold) + $(n mc_label_add) ))" 0
eq "tick 3 sets" "$(n dqw_action_set)" 0
eq "row note" "$(row 4244 "$HEAD" semantic-test .note)" "solo-red run=R2: fix round queued on box-2"

# ── R-BYSTANDER-THEN-HOLD: a plain requeue row is not a solo row -> owned ────
reset R-BYSTANDER-THEN-HOLD
export STUB_ROUNDS=2
mkdir -p "$DB"
jq -nc --arg r "$SLUG" --arg h "$HEAD" \
  '{repo: $r, pr: 4245, head: $h, class: "semantic-test", action: "requeue", status: "done", note: "requeued"}' \
  > "$(_rowf 4245 "$HEAD" semantic-test)"
echo "batchvictim $SLUG#4245 $HEAD" > "$MARKS"
act 4245 semantic-test "$(ctx unknown MERGE R2)"
eq "outcome" "$DQW_A_OUTCOME" owned
eq "sets" "$(n dqw_action_set)" 0
eq "holds" "$(n needs-human-hold)" 0
eq "row action" "$(row 4245 "$HEAD" semantic-test .action)" requeue

# ── R-SOLO-THEN-BYSTANDER: a bystander red after a solo row -> no takeover ───
reset R-SOLO-THEN-BYSTANDER
act 4246 semantic-test "$(ctx unknown MERGE R1)"
: > "$CALLS"
act 4246 bystander "$(ctx bystander MERGE R2)"
eq "solo-red sets" "$(n 'solo-red')" 0
grep -q "dqw_action_claim $SLUG 4246 $HEAD bystander requeue proj" "$CALLS" && ok || bad "no bystander claim: $(tr '\n' '|' < "$CALLS")"
eq "solo row action" "$(row 4246 "$HEAD" semantic-test .action)" requeue
eq "solo row note" "$(row 4246 "$HEAD" semantic-test .note)" "solo run=R1: requeued"
eq "fix rounds + holds" "$(( $(n fix_round_enqueue) + $(n needs-human-hold) ))" 0

# ── R-KILL-HOLD-TAKEOVER: the hold flag off -> nothing taken over ────────────
reset R-KILL-HOLD-TAKEOVER
export STUB_ROUNDS=2
act 4247 semantic-test "$(ctx unknown MERGE R1)"
: > "$CALLS"; : > "$ULOG"
export DEQUEUE_WATCH_ACT_HOLD=0
act 4247 semantic-test "$(ctx unknown MERGE R2)"
eq "outcome" "$DQW_A_OUTCOME" killed
eq "KILLED_HOLD lines" "$(grep -c "KILLED_HOLD $SLUG#4247 ${HEAD:0:12} semantic-test" "$ULOG")" 1
eq "tick 2 sets" "$(n dqw_action_set)" 0
eq "tick 2 holds" "$(n needs-human-hold)" 0
eq "row action" "$(row 4247 "$HEAD" semantic-test .action)" requeue

# ── R-SAME-RUN: the same run again -> nothing ────────────────────────────────
reset R-SAME-RUN
act 4212 semantic-test "$(ctx unknown MERGE R1)"
: > "$CALLS"
act 4212 semantic-test "$(ctx unknown MERGE R1)"
eq "tick 2 claims" "$(n dqw_action_claim)" 0
eq "tick 2 sets" "$(n dqw_action_set)" 0
eq "tick 2 requeues" "$(n mc_requeue_mergify)" 0
eq "tick 2 fix rounds" "$(n fix_round_enqueue)" 0
eq "outcome" "$DQW_A_OUTCOME" owned

# ── R-CONDUCTOR-SOLO: the conductor's batch-victim solo spent the try ────────
reset R-CONDUCTOR-SOLO
echo "batchvictim $SLUG#4213 $HEAD" > "$MARKS"
act 4213 semantic-test "$(ctx unknown MERGE R1)"
eq "fix rounds" "$(n fix_round_enqueue)" 1
eq "requeues" "$(n mc_requeue_mergify)" 0
eq "label adds" "$(n mc_label_add)" 0

# ── R-NO-SOLO-QUEUE: no solo_label= -> one plain requeue, still the one try ──
reset R-NO-SOLO-QUEUE
act 4214 semantic-test "$(ctx unknown MERGE R1)" example-org/project-3
eq "label adds" "$(n mc_label_add)" 0
eq "requeues" "$(n mc_requeue_mergify)" 1
grep -q "mc_requeue_mergify .* QR_KEEP_SOLO=$" "$CALLS" && ok || bad "a no-solo-queue requeue set QR_KEEP_SOLO"
eq "row note" "$(row 4214 "$HEAD" semantic-test .note)" "solo run=R1 no-solo-queue: requeued"
grep -q 'no-solo-queue' "$ULOG" && ok || bad "no no-solo-queue log line"
eq "batchvictim marks" "$(grep -c "batchvictim example-org/project-3#4214 $HEAD" "$MARKS")" 1

# ── R-NO-VERDICT: unknown with no standing verdict -> lead request ───────────
reset R-NO-VERDICT
act 4215 semantic-test "$(ctx unknown '' R1)"
grep -q "dqw_action_claim $SLUG 4215 $HEAD stale-status lead-request proj" "$CALLS" && ok || bad "not claimed as stale-status/lead-request"
eq "lead requests" "$(n 'lead-verdict request')" 1
eq "requeues" "$(n mc_requeue_mergify)" 0
eq "label adds" "$(n mc_label_add)" 0
eq "batchvictim marks" "$(grep -c batchvictim "$MARKS")" 0

# ── R-NO-ATTR: no attribution key -> today's behaviour ───────────────────────
reset R-NO-ATTR
act 4216 semantic-test "$(ctx NONE)"
eq "fix rounds" "$(n fix_round_enqueue)" 1
eq "list reads" "$(n dqw_actions_list)" 0
reset R-NO-ATTR-unclassified
act 4217 unclassified "$(ctx NONE)"
eq "holds" "$(n needs-human-hold)" 1

# ── R-TEXTUAL: a conflict is this PR's own, unknown or not ───────────────────
reset R-TEXTUAL
act 4218 textual-conflict "$(ctx unknown)"
eq "fix rounds" "$(n fix_round_enqueue)" 1
eq "label adds" "$(n mc_label_add)" 0

# ── R-LIST-UNREAD: the solo-try read failed -> nothing this tick ─────────────
reset R-LIST-UNREAD
STUB_LIST_RC=1 act 4219 semantic-test "$(ctx unknown)"
eq "claims" "$(n dqw_action_claim)" 0
eq "outcome" "$DQW_A_OUTCOME" unread
eq "requeues + fix rounds" "$(( $(n mc_requeue_mergify) + $(n fix_round_enqueue) ))" 0

# ── R-RUN-EMPTY: no run id -> the solo try cannot be told apart, nothing ─────
# A ctx with no run_id cannot say whether a solo row is this run's or an
# earlier one's, so a re-read of the same dequeue would start a fix round with
# no new red. It is a read failure: unread, nothing claimed, no side effect.
reset R-RUN-EMPTY
act 4225 semantic-test "$(ctx unknown MERGE '')"
eq "outcome" "$DQW_A_OUTCOME" unread
eq "claims" "$(n dqw_action_claim)" 0
eq "label adds + requeues + fix rounds" "$(( $(n mc_label_add) + $(n mc_requeue_mergify) + $(n fix_round_enqueue) ))" 0
eq "batchvictim marks" "$(grep -c batchvictim "$MARKS")" 0
reset R-RUN-EMPTY-after-solo
act 4226 semantic-test "$(ctx unknown MERGE R1)"
eq "tick 1 requeues" "$(n mc_requeue_mergify)" 1
: > "$CALLS"
act 4226 semantic-test "$(ctx unknown MERGE '')"
eq "outcome" "$DQW_A_OUTCOME" unread
eq "tick 2 sets" "$(n dqw_action_set)" 0
eq "tick 2 fix rounds + holds" "$(( $(n fix_round_enqueue) + $(n needs-human-hold) ))" 0
eq "row note" "$(row 4226 "$HEAD" semantic-test .note)" "solo run=R1: requeued"

# ── R-LABEL-FAIL: the label is refused -> failed, try spent, no requeue ──────
reset R-LABEL-FAIL
STUB_LABEL_RC=1 act 4220 semantic-test "$(ctx unknown MERGE R1)"
eq "row status" "$(row 4220 "$HEAD" semantic-test .status)" failed
case "$(row 4220 "$HEAD" semantic-test .note)" in "solo run=R1"*) ok ;; *) bad "row note: $(row 4220 "$HEAD" semantic-test .note)" ;; esac
eq "requeues" "$(n mc_requeue_mergify)" 0
eq "batchvictim marks" "$(grep -c "batchvictim $SLUG#4220 $HEAD" "$MARKS")" 1

# ── R-KILL: requeue-solo off -> nothing claimed, one warn for two PRs ────────
reset R-KILL
export DEQUEUE_WATCH_ACT_REQUEUE_SOLO=0
act 4221 semantic-test "$(ctx unknown)"
eq "outcome" "$DQW_A_OUTCOME" killed
act 4222 semantic-test "$(ctx unknown)"
eq "claims" "$(n dqw_action_claim)" 0
eq "label adds + requeues" "$(( $(n mc_label_add) + $(n mc_requeue_mergify) ))" 0
eq "KILLED_REQUEUE_SOLO lines" "$(grep -c "KILLED_REQUEUE_SOLO $SLUG#422[12] ${HEAD:0:12} semantic-test" "$ULOG")" 2
eq "dqw-kill warns" "$(n 'lane-alert --severity warn --id dqw-kill:requeue-solo dequeue-watch')" 1
unset DEQUEUE_WATCH_ACT_REQUEUE_SOLO

# ── R-KILL-OTHER: requeue-solo off does not stop a bystander requeue ─────────
reset R-KILL-OTHER
DEQUEUE_WATCH_ACT_REQUEUE_SOLO=0 act 4223 bystander "$(ctx bystander)"
eq "requeues" "$(n mc_requeue_mergify)" 1

# ── R-KILL-BAD: a value that is not 0 or 1 reads as on, one log line ─────────
reset R-KILL-BAD
DEQUEUE_WATCH_ACT_REQUEUE_SOLO=x act 4224 semantic-test "$(ctx unknown)"
eq "requeues" "$(n mc_requeue_mergify)" 1
eq "log lines naming the bad value" "$(grep -c "DEQUEUE_WATCH_ACT_REQUEUE_SOLO='x'" "$ULOG")" 1

# ── R-KILL-EACH: every action kind has its own flag ──────────────────────────
for kc in "REQUEUE requeue bystander bystander" "FIX_ROUND fix-round semantic-test culprit" \
          "LEAD_REQUEST lead-request stale-status unknown" "HOLD hold unclassified NONE"; do
  read -r K kind cls at <<<"$kc"
  reset "R-KILL-EACH-$kind"
  env_name="DEQUEUE_WATCH_ACT_$K"
  export "$env_name=0"
  act 4230 "$cls" "$(ctx "$at")"
  eq "claims" "$(n dqw_action_claim)" 0
  eq "outcome" "$DQW_A_OUTCOME" killed
  eq "KILLED_$K lines" "$(grep -c "KILLED_$K " "$ULOG")" 1
  eq "dqw-kill:$kind warns" "$(n "--id dqw-kill:$kind dequeue-watch")" 1
  unset "$env_name"
done

# ══ Part S: the schema fragment ══════════════════════════════════════════════
CASE=R-SEED
FRAG=$(ls "$DIR"/worker/jobs/schema.d/*-bh-9557-dequeue-watch-acts.sql 2>/dev/null | head -1)
if [ -z "$FRAG" ]; then
  bad "no worker/jobs/schema.d/*-bh-9557-dequeue-watch-acts.sql fragment"
else
  out=$(node -e '
    const { DatabaseSync } = require("node:sqlite");
    const fs = require("fs");
    const sql = fs.readFileSync(process.argv[1], "utf8");
    const run = (seed) => {
      const d = new DatabaseSync(":memory:");
      d.exec("CREATE TABLE settings (key TEXT PRIMARY KEY, value TEXT NOT NULL, note TEXT, actor TEXT, updated_at TEXT NOT NULL)");
      if (seed) d.prepare("INSERT INTO settings VALUES (?,?,?,?,?)").run("lane.dequeue-watch.dequeue_watch_act", seed[0], "n", seed[1], "2026-10-03T00:00:00Z");
      d.exec(sql);
      const once = JSON.stringify(d.prepare("SELECT key, value, actor FROM settings ORDER BY key").all());
      d.exec(sql);
      const twice = JSON.stringify(d.prepare("SELECT key, value, actor FROM settings ORDER BY key").all());
      const g = (k) => (d.prepare("SELECT value FROM settings WHERE key = ?").get(k) || {}).value;
      const kinds = ["requeue", "requeue_solo", "fix_round", "lead_request", "hold"].map((k) => g("lane.dequeue-watch.dequeue_watch_act_" + k)).join(",");
      return [g("lane.dequeue-watch.dequeue_watch_act"), kinds, once === twice ? "stable" : "moved"].join(" ");
    };
    console.log(run(["0", "seed"]));
    console.log(run(["0", "operator-mac-session"]));
    console.log(run(null));
  ' "$FRAG" 2>/dev/null)
  eq "seed 0" "$(sed -n 1p <<<"$out")" "1 1,1,1,1,1 stable"
  eq "operator 0" "$(sed -n 2p <<<"$out")" "0 1,1,1,1,1 stable"
  eq "no row" "$(sed -n 3p <<<"$out")" "1 1,1,1,1,1 stable"
fi
CASE=R-REGISTRY
REG="$DIR/catalog/lanes.d/dequeue-watch.json"
eq "DEQUEUE_WATCH_ACT default" "$(jq -r '.knobs[] | select(.env == "DEQUEUE_WATCH_ACT") | .default' "$REG")" 1
for K in REQUEUE REQUEUE_SOLO FIX_ROUND LEAD_REQUEST HOLD; do
  eq "DEQUEUE_WATCH_ACT_$K default/min/max/read_in" \
    "$(jq -r '"\(.default)/\(.min)/\(.max)/\(.read_in)"' "$DIR/catalog/lanes.d/dequeue-watch.knobs.d/DEQUEUE_WATCH_ACT_$K.json" 2>/dev/null)" \
    1/0/1/bin/lib/dequeue-watch/act.sh
done

# ══ Part L: the shipped lane ═════════════════════════════════════════════════
FX="$DIR/tests/fixtures/dequeue-watch"
NOW=$(date -u +%s)
LHEAD=b49a1b832b0d294ee7a46325ac2ace79dc50d235
H="$T/h"; F="$T/fix"; LOG="$H/logs/dequeue-watch.log"; REQ="$F/requests.log"
mkdir -p "$H/config/mergify/repos" "$T/shim"
cp -rs "$DIR/bin" "$H/bin"
cp -rs "$DIR/catalog" "$H/catalog"
cp "$DIR/config/mergify/repos/cromford.conf" "$H/config/mergify/repos/"
for s in lane-alert lead-verdict needs-human-hold box-for agent-call; do
  rm -f "$H/bin/$s.sh"
  printf '#!/bin/bash\nprintf "SCRIPT %%s %%s\\n" "$(basename "$0")" "$*" >> "$DQW_FIX_DIR/requests.log"\n' > "$H/bin/$s.sh"
done
echo 'echo box-2' >> "$H/bin/box-for.sh"
chmod +x "$H/bin/"{lane-alert,lead-verdict,needs-human-hold,box-for,agent-call}.sh
cat > "$T/shim/gh" <<'EOF'
#!/bin/bash
printf 'gh %s\n' "$*" >> "$DQW_FIX_DIR/requests.log"
case "$1 $2" in
  "api --paginate")
    n=$(printf '%s' "$3" | sed -n 's#.*/issues/\([0-9]*\)/comments.*#\1#p')
    [ -r "$DQW_FIX_DIR/comments-$n.json" ] && exec cat "$DQW_FIX_DIR/comments-$n.json" ;;
  "run view") [ -r "$DQW_FIX_DIR/log-$3.txt" ] && exec cat "$DQW_FIX_DIR/log-$3.txt" ;;
esac
exit 1
EOF
chmod +x "$T/shim/gh"
sed -i "2i . '$DIR/tests/lib/sdq-page-stub.bh-10467.sh'" "$T/shim/gh"  # TEST-CHANGE: BH-10467 — sdq_payload_last reads one page per GET now, not --paginate; the bridge answers page 1 from this stub's own --paginate arm (same log line, same count) and a later page with an empty page
rest() { mkdir -p "$F/rest"; cat > "$F/rest/$(printf '%s' "$1" | tr '/?&=' '____')"; }
payload() {    # payload <num> <payload-file> <age_s>
  local at; at=$(date -u -d "@$((NOW - $3))" +%FT%TZ)
  jq -n --rawfile b "$2" --arg at "$at" --argjson n "$1" \
    '[{id: (9000 + $n), user: {login: "mergify[bot]"}, body: $b, created_at: $at, updated_at: $at}]' > "$F/comments-$1.json"
  jq -n --rawfile b "$2" '{body: $b}' | rest "repos/$SLUG/issues/comments/$((9000 + $1))"
}
cnt() { grep -cF -- "$1" "$REQ" 2>/dev/null || true; }
lastsum() { grep -E '^[0-9-]+T[0-9:]+Z tick ' "$LOG" 2>/dev/null | tail -1; }
# lbase <case> — PR 101 dequeued from a #101+#102+#103 batch on run 5003. Its
# own files touch no failing source and the other members' files are unread,
# so the attribution is unknown/undecided; the failure is a rule break.
lbase() {
  CASE="$1"
  local d
  for d in "$F" "$H/logs" "$H/state" "$H/locks" "$H/flags" "$H/tmp"; do scratch_rm "$d" || exit 1; done
  mkdir -p "$F/rest" "$H/state/merge-conductor" "$H/logs"
  : > "$REQ"
  printf 'proj %s https://example.invalid - 5 box-2\n' "$SLUG" > "$H/fleet.conf"
  local l
  for l in merge-queue dequeued; do
    jq -nc '[{number: 101, pull_request: {url: "x"}, labels: [{name: "merge-queue"}, {name: "dequeued"}]}]' \
      | rest "repos/$SLUG/issues?labels=$l&state=open&per_page=100"
  done
  payload 101 "$FX/payload-dequeued-batch3.md" 120
  jq -nc --arg h "$LHEAD" '{head: {sha: $h, ref: "ticket/bh-9101"}, mergeable_state: "clean"}' | rest "repos/$SLUG/pulls/101"
  rest "repos/$SLUG/actions/runs?event=push&per_page=100" < "$FX/runs-batch3.json"
  cp "$FX/log-rule-break.txt" "$F/log-5003.txt"
  jq -n --arg c "$(base64 -w0 < "$FX/sources-lib-root.txt")" '{content: $c, encoding: "base64"}' \
    | rest "repos/$SLUG/contents/tests/lib-root-literal-ratchet.bh-2613-test.sh?ref=main"
  rest "repos/$SLUG/pulls/101/files?per_page=100" < "$FX/pr-files-101-none.json"
  echo MERGE > "$F/verdict"
  echo '{"statuses":[{"context":"lead-verdict","state":"success"}]}' | rest "repos/$SLUG/commits/$LHEAD/status"
  settings_fresh
}
# settings_fresh — a settings answer this tick with no operator row (the box
# cache lane_env_apply reads), so the lane runs on its registry and code
# defaults. Without it the lane cannot see an operator's kill rows.
settings_fresh() {
  mkdir -p "$H/state"
  jq -n --argjson fa "$(date -u +%s)" '{fetched_at: $fa, values: {}, seeded: {}}' > "$H/state/settings-cache.json"
}
# run_lane [VAR=val...] — the shipped entry, sandboxed, NO DEQUEUE_WATCH_ACT.
run_lane() {
  env -i PATH="$T/shim:$PATH" HOME="$T" HARNESS="$H" JOBS_URL= HARNESS_SECRET=test-secret \
    HARNESS_TEST_SANDBOX=1 DEQUEUE_WATCH_FIXTURE="$FX/requeue-solo.bh-9557.sh" DQW_FIX_DIR="$F" "$@" \
    bash "$H/bin/dequeue-watch.sh" > "$T/lane.out" 2> "$T/lane.err"
  RC=$?
  eq "lane rc" "$RC" 0
  cat "$REQ" >> "$T/all-requests.log" 2>/dev/null
}

# ── R-LANE: one tick, unknown cause, no knob -> one solo requeue ─────────────
lbase R-LANE
run_lane
eq "event attribution" "$(jq -r 'select(.run_id == "5003") | .attribution' "$F/db/events.jsonl")" unknown
eq "label adds" "$(cnt "FN mc_label_add $SLUG 101 queue-solo")" 1
eq "solo requeues" "$(cnt "FN mc_requeue_mergify $SLUG https://github.com/$SLUG/pull/101 $LHEAD QR_KEEP_SOLO=1")" 1
eq "fix-round POSTs" "$(cnt 'JOBS POST /api/fix-rounds')" 0
grep -q WOULD_ "$LOG" && bad "a WOULD_ line with no knob set" || ok
lastsum | grep -qE ' acted=1 would=0 ' && ok || bad "summary '$(lastsum)' should say acted=1 would=0"
grep -q 'killed=' <<<"$(lastsum)" && bad "summary '$(lastsum)' carries killed= with nothing killed" || ok
eq "batchvictim mark in attempts.txt" "$(grep -cxF "batchvictim $SLUG#101 $LHEAD" "$H/state/merge-conductor/attempts.txt" 2>/dev/null)" 1
eq "row note" "$(jq -r '.note' "$F/db/actions/example-org_cromford_101_${LHEAD}_rule-break")" "solo run=5003: requeued"
# The same run again: owned, nothing new.
: > "$REQ"
run_lane
eq "tick 2 claims" "$(cnt 'actions/claim')" 0
eq "tick 2 requeues" "$(cnt 'FN mc_requeue_mergify')" 0
# ── R-LANE-second-red: the solo run (5004) fails on the same head ────────────
CASE=R-LANE-second-red
sed 's#/runs/5003/#/runs/5004/#g' "$FX/payload-dequeued-batch3.md" > "$T/payload-5004.md"
payload 101 "$T/payload-5004.md" 60
cp "$FX/log-rule-break.txt" "$F/log-5004.txt"
: > "$REQ"
run_lane
eq "fix-round POSTs" "$(cnt 'JOBS POST /api/fix-rounds')" 1
eq "requeues" "$(cnt 'FN mc_requeue_mergify')" 0
eq "label adds" "$(cnt 'FN mc_label_add')" 0
eq "row action" "$(jq -r '.action' "$F/db/actions/example-org_cromford_101_${LHEAD}_rule-break")" fix-round
eq "row note" "$(jq -r '.note' "$F/db/actions/example-org_cromford_101_${LHEAD}_rule-break")" "solo-red run=5004: fix round queued on box-2"

# ── R-LANE-kill: the flag off -> summary ends killed=1, nothing claimed ──────
lbase R-LANE-kill
run_lane DEQUEUE_WATCH_ACT_REQUEUE_SOLO=0
eq "claims" "$(cnt 'actions/claim')" 0
eq "requeues" "$(cnt 'FN mc_requeue_mergify')" 0
eq "dqw-kill warns" "$(cnt 'SCRIPT lane-alert.sh --severity warn --id dqw-kill:requeue-solo dequeue-watch')" 1
lastsum | grep -qE ' acted=0 .* killed=1$' && ok || bad "summary '$(lastsum)' should end killed=1"

# ── R-LANE-settings-unread: no settings answer, no cache -> it does not act ──
# The worker did not answer and this box has no cached copy, so an operator's
# DEQUEUE_WATCH_ACT=0 or kill row cannot be seen. The tick observes (claims
# `observe`, logs WOULD_), raises ONE warn and says err=settings-unread.
lbase R-LANE-settings-unread
scratch_rm "$H/state" || exit 1
mkdir -p "$H/state/merge-conductor"
run_lane
eq "label adds" "$(cnt 'FN mc_label_add')" 0
eq "requeues" "$(cnt 'FN mc_requeue_mergify')" 0
eq "fix-round POSTs" "$(cnt 'JOBS POST /api/fix-rounds')" 0
eq "batchvictim marks" "$({ cat "$H/state/merge-conductor/attempts.txt" 2>/dev/null || true; } | grep -c batchvictim)" 0
grep -q 'WOULD_REQUEUE_SOLO' "$LOG" && ok || bad "no WOULD_REQUEUE_SOLO line: $(tail -5 "$LOG" | tr '\n' '|')"
eq "settings-unread warns" "$(cnt 'SCRIPT lane-alert.sh --severity warn --id dqw-settings-unread dequeue-watch')" 1
lastsum | grep -qE ' acted=0 would=1 .*err=settings-unread' && ok || bad "summary '$(lastsum)' should say acted=0 would=1 err=settings-unread"
eq "observe reports" "$(cnt 'observe-report:dequeue-watch')" 0
# An explicit env value is an operator's choice and is kept.
lbase R-LANE-settings-unread-env
scratch_rm "$H/state" || exit 1
mkdir -p "$H/state/merge-conductor"
run_lane DEQUEUE_WATCH_ACT=1
eq "solo requeues (explicit DEQUEUE_WATCH_ACT=1)" "$(cnt 'FN mc_requeue_mergify')" 1
eq "settings-unread warns" "$(cnt 'dqw-settings-unread')" 0

# ── R-NOVENDOR: no gh write and no GraphQL across the lane runs ──────────────
CASE=R-NOVENDOR
ALL="$T/all-requests.log"
grep -q '^gh run view ' "$ALL" && ok || bad "the request log holds no gh read, so the scan proves nothing"
eq "gh lines that are not a fixture read" "$(grep '^gh ' "$ALL" | grep -cvE '^gh (api --paginate |run view )')" 0
eq "graphql lines" "$(grep -ci graphql "$ALL")" 0

echo "dequeue-requeue: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
