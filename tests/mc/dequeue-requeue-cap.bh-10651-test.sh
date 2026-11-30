#!/bin/bash
# tests/mc/dequeue-requeue-cap.bh-10651-test.sh — BH-10651: dequeue-watch
# requeues a PR at most DEQUEUE_WATCH_REQUEUE_MAX times, counted across heads,
# with DEQUEUE_WATCH_REQUEUE_BACKOFF_S between two requeues. The dequeue after
# the last one sets the ticket's custody row to next_action=dead_letter and
# sends ONE alert dequeue-dead:<slug>#<n>. A person's custody write, or a lead
# MERGE on a new head, clears it.
#
# Sources the REAL bin/lib/dequeue-watch/act.sh (which sources the REAL
# bin/lib/dequeue-watch/requeue-cap.sh) and drives dqw_act and
# dqw_mainred_recheck, the lane's entry points. custody_row / custody_claim
# are stubbed over one JSON file per ticket under $T/cust, so every case
# seeds its own row under its own PR number. DQW_NOW (sandbox only) is the
# clock. 0 network calls.
# Run from anywhere: tests/mc/dequeue-requeue-cap.bh-10651-test.sh (exit 0 = all pass)
. "$(dirname "$0")/../lib/scratch.sh" || exit 1
set -uo pipefail
DIR=$(cd "$(dirname "$0")/../.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

export HARNESS="$T/h" HARNESS_TEST_SANDBOX=1
mkdir -p "$HARNESS/bin" "$HARNESS/logs" "$T/cust"
CALLS="$T/calls.txt"; export CALLS
CUST="$T/cust"
LOG="$HARNESS/logs/dequeue-watch.log"
unset DEQUEUE_WATCH_REQUEUE_MAX DEQUEUE_WATCH_REQUEUE_BACKOFF_S

cat > "$HARNESS/bin/lane-alert.sh" <<'EOF'
#!/bin/bash
echo "lane-alert $*" >> "$CALLS"
exit 0
EOF
cat > "$HARNESS/bin/lead-verdict.sh" <<'EOF'
#!/bin/bash
echo "lead-verdict $*" >> "$CALLS"
exit 0
EOF
cat > "$HARNESS/bin/needs-human-hold.sh" <<'EOF'
#!/bin/bash
echo "needs-human-hold $*" >> "$CALLS"
exit 0
EOF
chmod +x "$HARNESS/bin/"*.sh

# act.sh sources the cap from its own directory; the lane loads nothing else.
[ -r "$DIR/bin/lib/dequeue-watch/requeue-cap.sh" ] || { echo "FAIL: bin/lib/dequeue-watch/requeue-cap.sh is missing"; exit 1; }
# shellcheck source=../../bin/lib/dequeue-watch/act.sh
. "$DIR/bin/lib/dequeue-watch/act.sh" || { echo "FAIL: bin/lib/dequeue-watch/act.sh could not be sourced"; exit 1; }

# ── function stubs (defined after the lib so they win) ───────────────────────
dqw_action_claim() {
  echo "dqw_action_claim $*" >> "$CALLS"
  jq -nc --arg a "$5" '{claimed:true, row:{action:$a, status:"claimed"}}'
}
dqw_action_set() { echo "dqw_action_set $*" >> "$CALLS"; return 0; }
dqw_actions_list() { echo "dqw_actions_list $*" >> "$CALLS"; printf '%s\n' "$STUB_LIST"; }
main_red_flag() { return 1; }   # main is green
mc_requeued_mark() { echo "mc_requeued_mark $*" >> "$CALLS"; }
mc_requeued_record() { echo "mc_requeued_record $*" >> "$CALLS"; }
mc_requeue_mergify() { echo "mc_requeue_mergify $*" >> "$CALLS"; return 0; }
metric_flake() { echo "metric_flake $*" >> "$CALLS"; }
custody_row() {
  echo "custody_row $*" >> "$CALLS"
  [ "${STUB_ROW_RC:-0}" = 0 ] || return "$STUB_ROW_RC"
  [ -f "$CUST/$2.json" ] || return 2
  jq -c --argjson o "${STUB_OWNED:-false}" '{ok:true, row:., owned:$o}' "$CUST/$2.json"
}
custody_claim() {
  echo "custody_claim $*" >> "$CALLS"
  [ "${STUB_CC_RC:-0}" = 0 ] || return "$STUB_CC_RC"
  local p="$1" k="$2" l="$3" s="$4" na="$5" ev="" pr="null"
  shift 5
  while [ $# -ge 2 ]; do
    case "$1" in --evidence) ev="$2" ;; --pr) pr="$2" ;; esac
    shift 2
  done
  jq -nc --arg p "$p" --arg k "$k" --arg l "$l" --arg s "$s" --arg na "$na" --arg ev "$ev" --argjson pr "$pr" \
    '{project:$p, ticket:$k, owner_lane:$l, state:$s, next_action:$na, last_evidence:$ev, pr_number:$pr, settled_at:null}' \
    > "$CUST/$k.json"
  echo '{"ok":true}'
}

SLUG=example-org/cromford
T0=1800000000
hd() { printf 'ab%038d' "$1"; }           # head <i>: a distinct 40-hex sha
ctx() {  # ctx <head_ref> [verdict]
  jq -nc --arg r "$1" --arg v "${2-MERGE}" \
    '{rule_id:"", suite:"tests/a-test.sh", fail_lines:"FAIL: a", hint:"", brief:"", run_id:"9",
      run_url:"https://github.com/example-org/cromford/actions/runs/9", draft:false, head_ref:$r, verdict_word:$v}'
}
# act <num> <head> <class> <head_ref> [verdict] — one dequeue through dqw_act, act mode 1.
act() {
  DEQUEUE_WATCH_ACT="${DEQUEUE_WATCH_ACT:-1}" dqw_act cromford "$SLUG" "$1" \
    "https://github.com/$SLUG/pull/$1" "$2" "$3" "$(ctx "$4" "${5-MERGE}")"
}
reset() { : > "$CALLS"; : > "$LOG"; unset STUB_ROW_RC STUB_CC_RC STUB_OWNED; }
n() { grep -c -- "$1" "$CALLS"; }
tok() { jq -r '.last_evidence' "$CUST/$1.json" 2>/dev/null; }
na() { jq -r '.next_action' "$CUST/$1.json" 2>/dev/null; }
calls() { tr '\n' '|' < "$CALLS"; }
seed() {  # seed <key> <next_action> <evidence> [owner]
  jq -nc --arg k "$1" --arg na "$2" --arg ev "$3" --arg o "${4:-dequeue-watch}" \
    '{project:"cromford", ticket:$k, owner_lane:$o, state:"in_queue", next_action:$na, last_evidence:$ev, settled_at:null}' > "$CUST/$1.json"
}

# ── C1: dequeues 1, 2 and 3 on three heads requeue, each after the backoff ───
for i in 1 2 3; do
  reset
  DQW_NOW=$((T0 + (i - 1) * 600)) act 101 "$(hd "$i")" bystander ticket/bh-101
  [ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "C1: dequeue $i must requeue once, calls: $(calls)"
  [ "$(tok BH-101)" = "dqw-requeue pr=101 n=$i head=$(hd "$i") at=$((T0 + (i - 1) * 600))" ] && ok \
    || bad "C1: after dequeue $i the token must be n=$i on head $i, got '$(tok BH-101)'"
  [ "$(na BH-101)" = wait ] && ok || bad "C1: dequeue $i next_action must be wait, got $(na BH-101)"
  grep -q "^custody_claim cromford BH-101 dequeue-watch in_queue wait --pr 101 " "$CALLS" && ok \
    || bad "C1: dequeue $i must claim custody in_queue wait for PR 101, calls: $(calls)"
  # the count is written BEFORE the conductor mark and the requeue
  first=$(grep -n -m1 -e '^custody_claim' -e '^mc_requeued_record' -e '^mc_requeue_mergify' "$CALLS" | cut -d' ' -f1)
  [ "$first" = "$(grep -n -m1 '^custody_claim' "$CALLS" | cut -d' ' -f1)" ] && ok || bad "C1: the count must be written before the requeue"
done

# ── C2: inside the backoff a dequeue is deferred: no claim, no requeue ───────
reset; DQW_NOW=$T0 act 102 "$(hd 1)" bystander ticket/bh-102
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "C2: the first requeue must not wait"
reset; DQW_NOW=$((T0 + 599)) act 102 "$(hd 2)" flake ticket/bh-102
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C2: at +599 s nothing must requeue, calls: $(calls)"
[ "$(n dqw_action_claim)" = 0 ] && ok || bad "C2: a deferral must not spend the (pr, head, class) claim"
[ "$(n custody_claim)" = 0 ] && ok || bad "C2: a deferral must not write custody"
[ "$DQW_A_OUTCOME" = deferred ] && ok || bad "C2: outcome must be deferred, got '$DQW_A_OUTCOME'"
grep -q 'requeue backoff (1 of 3)' "$LOG" && ok || bad "C2: the backoff must be logged, log: $(tr '\n' '|' < "$LOG")"
reset; DQW_NOW=$((T0 + 600)) act 102 "$(hd 2)" flake ticket/bh-102
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "C2: at +600 s the requeue must run"
[ "$(tok BH-102)" = "dqw-requeue pr=102 n=2 head=$(hd 2) at=$((T0 + 600))" ] && ok || bad "C2: token must be n=2, got '$(tok BH-102)'"

# ── C3: DEQUEUE_WATCH_REQUEUE_MAX=0 is the unbounded #9557 behaviour ─────────
reset
for i in 1 2 3 4 5; do DEQUEUE_WATCH_REQUEUE_MAX=0 DQW_NOW=$T0 act 103 "$(hd "$i")" bystander ticket/bh-103; done
[ "$(n mc_requeue_mergify)" = 5 ] && ok || bad "C3: MAX=0 must requeue all 5, calls: $(calls)"
[ "$(n custody_)" = 0 ] && ok || bad "C3: MAX=0 must make 0 custody calls"

# ── C4: an unreadable custody row is never read as 0 ─────────────────────────
reset; STUB_ROW_RC=1 DQW_NOW=$T0 act 104 "$(hd 1)" bystander ticket/bh-104
[ "$DQW_A_OUTCOME" = unread ] && ok || bad "C4: outcome must be unread, got '$DQW_A_OUTCOME'"
[ "$(n dqw_action_claim)" = 0 ] && ok || bad "C4: no dqw claim on an unread count"
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C4: no requeue on an unread count"
[ "$(n custody_claim)" = 0 ] && ok || bad "C4: no custody write on an unread count"

# ── C5: dequeue 4 sets dead_letter and sends exactly one alert ───────────────
reset; DQW_NOW=$((T0 + 1800)) act 101 "$(hd 4)" bystander ticket/bh-101
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C5: dequeue 4 must not requeue, calls: $(calls)"
[ "$(n 'custody_claim cromford BH-101 dequeue-watch ejected dead_letter --pr 101 ')" = 1 ] && ok \
  || bad "C5: dequeue 4 must claim custody ejected dead_letter once, calls: $(calls)"
[ "$(na BH-101)" = dead_letter ] && ok || bad "C5: next_action must be dead_letter, got $(na BH-101)"
[ "$(n '^lane-alert')" = 1 ] && ok || bad "C5: exactly one alert, got $(n '^lane-alert')"
[ "$(n "lane-alert --severity critical --id dequeue-dead:$SLUG#101 ")" = 1 ] && ok || bad "C5: the alert must be dequeue-dead:$SLUG#101"
grep -q "^dqw_action_claim $SLUG 101 $(hd 4) bystander hold " "$CALLS" && ok || bad "C5: the dqw row must be claimed as hold"
grep -q "^dqw_action_set $SLUG 101 $(hd 4) bystander done  dead-letter: 3 requeues spent hold" "$CALLS" && ok \
  || bad "C5: the dqw row must be done 'dead-letter: 3 requeues spent', calls: $(calls)"
[ "$(n needs-human-hold)" = 0 ] && ok || bad "C5: a dead-letter places no needs-human hold"

# ── C6: a 5th dequeue sends no second alert and does not requeue ────────────
reset; DQW_NOW=$((T0 + 9000)) act 101 "$(hd 4)" flake ticket/bh-101        # same head, MERGE
DQW_NOW=$((T0 + 9000)) act 101 "$(hd 5)" bystander ticket/bh-101 ''        # new head, no verdict
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C6: no requeue after the dead-letter, calls: $(calls)"
[ "$(n '^lane-alert')" = 0 ] && ok || bad "C6: no second alert"
[ "$(n custody_claim)" = 0 ] && ok || bad "C6: no custody write after the dead-letter"
grep -q "^dqw_action_set $SLUG 101 $(hd 4) flake done  dead-letter (already) hold" "$CALLS" && ok \
  || bad "C6: the same-head dequeue must be done 'dead-letter (already)', calls: $(calls)"
[ "$(na BH-101)" = dead_letter ] && ok || bad "C6: the row must stay dead_letter"
[ "$(dqw_rq_gate cromford "$SLUG" 101 "$(hd 5)" BH-101 '')" = "dead 3" ] && ok || bad "C6: gate, new head no verdict must be 'dead 3'"
[ "$(dqw_rq_gate cromford "$SLUG" 101 "$(hd 5)" BH-101 BLOCK)" = "dead 3" ] && ok || bad "C6: gate, new head BLOCK must be 'dead 3'"
[ "$(dqw_rq_gate cromford "$SLUG" 101 "$(hd 4)" BH-101 MERGE)" = "dead 3" ] && ok || bad "C6: gate, same head MERGE must be 'dead 3'"

# ── C7: a lead MERGE on a new head clears it and the count starts at 0 ──────
reset; DQW_NOW=$((T0 + 9600)) act 101 "$(hd 6)" bystander ticket/bh-101 MERGE-WITH-NOTES
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "C7: new head + lead MERGE must requeue, calls: $(calls)"
[ "$(tok BH-101)" = "dqw-requeue pr=101 n=1 head=$(hd 6) at=$((T0 + 9600))" ] && ok || bad "C7: count must restart at n=1, got '$(tok BH-101)'"
[ "$(na BH-101)" = wait ] && ok || bad "C7: next_action must be wait again"
grep -q 'cleared by lead MERGE' "$LOG" && ok || bad "C7: the clear must be logged"
seed BH-107 dead_letter "dqw-requeue pr=107 n=3 head=$(hd 1) at=$T0 dead-letter"
reset; DQW_NOW=$((T0 + 9600)) act 107 "$(hd 2)" bystander ticket/bh-107 BLOCK
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C7: new head + BLOCK must not requeue"
[ "$(na BH-107)" = dead_letter ] && ok || bad "C7: new head + BLOCK must leave dead_letter"

# ── C8: a person's clear restarts the count; a failed dead write sends no alert
seed BH-108 wait "dqw cleared by a person" operator
reset; DQW_NOW=$T0 act 108 "$(hd 1)" bystander ticket/bh-108
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "C8: after a person's clear the requeue must run"
[ "$(tok BH-108)" = "dqw-requeue pr=108 n=1 head=$(hd 1) at=$T0" ] && ok || bad "C8: count must be n=1, got '$(tok BH-108)'"
seed BH-109 wait "dqw-requeue pr=109 n=3 head=$(hd 1) at=$T0"
reset; STUB_CC_RC=1 DQW_NOW=$((T0 + 600)) act 109 "$(hd 2)" bystander ticket/bh-109
[ "$(n '^lane-alert')" = 0 ] && ok || bad "C8: a failed dead-letter write must send no alert"
grep -q "^dqw_action_set $SLUG 109 $(hd 2) bystander failed  dead-letter could not be written (rc 1) hold" "$CALLS" && ok \
  || bad "C8: a failed dead-letter write must leave the dqw row failed, calls: $(calls)"
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C8: a failed dead-letter write must not requeue"
# a count that cannot be written is no requeue
reset; STUB_CC_RC=9 DQW_NOW=$T0 act 118 "$(hd 1)" bystander ticket/bh-118
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C8: a count write refused (rc 9) must not requeue"
grep -q "^dqw_action_set $SLUG 118 $(hd 1) bystander failed  requeue count could not be written (rc 9)" "$CALLS" && ok \
  || bad "C8: a refused count write must leave the dqw row failed, calls: $(calls)"

# ── C9: the knobs: defaults, registry rows, a bad value ──────────────────────
[ "$(dqw_rq_max)" = 3 ] && ok || bad "C9: MAX default must be 3"
[ "$(dqw_rq_backoff)" = 600 ] && ok || bad "C9: BACKOFF default must be 600"
K="$DIR/catalog/lanes.d/dequeue-watch.knobs.d"
[ "$(jq -r '.default' "$K/DEQUEUE_WATCH_REQUEUE_MAX.json")" = 3 ] && ok || bad "C9: the MAX knob row must default to 3"
[ "$(jq -r '.default' "$K/DEQUEUE_WATCH_REQUEUE_BACKOFF_S.json")" = 600 ] && ok || bad "C9: the BACKOFF knob row must default to 600"
reset
[ "$(DEQUEUE_WATCH_REQUEUE_MAX=abc dqw_rq_max)" = 3 ] && ok || bad "C9: MAX=abc must fall back to 3"
[ "$(n 'lane-alert --severity warn --id dqw-knob:DEQUEUE_WATCH_REQUEUE_MAX ')" = 1 ] && ok || bad "C9: MAX=abc must warn once"
[ "$(DEQUEUE_WATCH_REQUEUE_BACKOFF_S=5 dqw_rq_backoff)" = 5 ] && ok || bad "C9: BACKOFF=5 must be read"

# ── C10: the main-red path carries the ticket and runs the gate ──────────────
reset; DQW_NOW=$T0 act 110 "$(hd 1)" main-red ticket/bh-110
grep -q "^dqw_action_set $SLUG 110 $(hd 1) main-red waiting  verdict=MERGE ticket=BH-110\$" "$CALLS" && ok \
  || bad "C10: the main-red-wait note must carry ticket=BH-110, calls: $(calls)"
seed BH-110 wait "dqw-requeue pr=110 n=3 head=$(hd 0) at=$T0"
STUB_LIST=$(jq -nc --arg h "$(hd 1)" '{rows:[{pr:110, head:$h, note:"verdict=MERGE ticket=BH-110"}]}')
reset; DQW_NOW=$((T0 + 600)) dqw_mainred_recheck cromford "$SLUG"
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C10: a capped main-red row must not requeue, calls: $(calls)"
[ "$(n "lane-alert --severity critical --id dequeue-dead:$SLUG#110 ")" = 1 ] && ok || bad "C10: one dead-letter alert"
[ "$(na BH-110)" = dead_letter ] && ok || bad "C10: the main-red cap must set dead_letter"
STUB_LIST=$(jq -nc --arg h "$(hd 2)" '{rows:[{pr:111, head:$h, note:"verdict=MERGE"}]}')
reset; DQW_NOW=$T0 dqw_mainred_recheck cromford "$SLUG"
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "C10: a row note with no ticket= must still requeue"
[ "$(n custody_)" = 0 ] && ok || bad "C10: a row with no ticket= makes no custody call"
grep -q 'no ticket in the row note, requeue cap not applied' "$LOG" && ok || bad "C10: the missing ticket= must be logged"
seed BH-112 wait "dqw-requeue pr=112 n=1 head=$(hd 0) at=$T0"
STUB_LIST=$(jq -nc --arg h "$(hd 3)" '{rows:[{pr:112, head:$h, note:"verdict=MERGE ticket=BH-112"}]}')
reset; DQW_NOW=$T0 dqw_mainred_recheck cromford "$SLUG"
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C10: a main-red row inside the backoff must not requeue"
[ "$(n dqw_action_set)" = 0 ] && ok || bad "C10: a main-red row inside the backoff stays waiting (no set)"
reset; DQW_NOW=$((T0 + 600)) dqw_mainred_recheck cromford "$SLUG"
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "C10: a main-red row past the backoff must requeue"
[ "$(tok BH-112)" = "dqw-requeue pr=112 n=2 head=$(hd 3) at=$((T0 + 600))" ] && ok || bad "C10: main-red requeue must count n=2, got '$(tok BH-112)'"

# ── C11: a non-ticket branch is not bounded, and that is logged ──────────────
reset; DQW_NOW=$T0 act 113 "$(hd 1)" bystander mac/foo
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "C11: mac/foo must requeue"
[ "$(n custody_)" = 0 ] && ok || bad "C11: mac/foo makes no custody call"
grep -q 'no ticket branch, requeue cap not applied' "$LOG" && ok || bad "C11: the unbounded requeue must be logged"

# ── C12: another lane's live lease defers the requeue ───────────────────────
seed BH-114 wait "built" pool
reset; STUB_OWNED=true DQW_NOW=$T0 act 114 "$(hd 1)" bystander ticket/bh-114
[ "$DQW_A_OUTCOME" = deferred ] && ok || bad "C12: a held row must defer, got '$DQW_A_OUTCOME'"
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "C12: a held row must not requeue"
[ "$(n dqw_action_claim)" = 0 ] && ok || bad "C12: a held row must not spend the dqw claim"

# ── C13: observe mode logs WOULD_DEAD_LETTER and writes nothing ─────────────
seed BH-115 wait "dqw-requeue pr=115 n=3 head=$(hd 1) at=$T0"
reset; DEQUEUE_WATCH_ACT=0 DQW_NOW=$((T0 + 600)) act 115 "$(hd 2)" bystander ticket/bh-115
grep -q "bystander WOULD_DEAD_LETTER (dead-letter: 3 requeues spent)" "$LOG" && ok || bad "C13: observe must log WOULD_DEAD_LETTER, log: $(tr '\n' '|' < "$LOG")"
[ "$(n custody_claim)" = 0 ] && ok || bad "C13: observe writes no custody"
[ "$(n '^lane-alert')" = 0 ] && ok || bad "C13: observe sends no alert"
[ "$(na BH-115)" = wait ] && ok || bad "C13: observe leaves the row as it was"

# ── C14: a settled row (PR merged or closed) starts at 0 ────────────────────
jq -nc --arg h "$(hd 1)" '{ticket:"BH-116", next_action:null, last_evidence:("dqw-requeue pr=116 n=3 head=" + $h + " at=1"), settled_at:"2026-11-01T00:00:00Z"}' > "$CUST/BH-116.json"
[ "$(dqw_rq_gate cromford "$SLUG" 116 "$(hd 2)" BH-116 MERGE)" = "go 0" ] && ok || bad "C14: a settled row must be 'go 0'"

# ═══ The ticket's acceptance list (plan A1-A4), on PR #9101 of ticket/bh-77 ═══
# A1: dequeues 1, 2 and 3 on three heads requeue, each after the backoff; a
# dequeue inside the backoff is deferred and spends nothing.
for i in 1 2 3; do
  reset
  DQW_NOW=$((T0 + (i - 1) * 601)) act 9101 "$(hd "$i")" bystander ticket/bh-77
  [ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "A1: dequeue $i must requeue once, calls: $(calls)"
  [ "$(tok BH-77)" = "dqw-requeue pr=9101 n=$i head=$(hd "$i") at=$((T0 + (i - 1) * 601))" ] && ok \
    || bad "A1: after dequeue $i the token must be n=$i, got '$(tok BH-77)'"
  if [ "$i" = 1 ]; then
    reset; DQW_NOW=$((T0 + 599)) act 9101 "$(hd 11)" bystander ticket/bh-77
    [ "$DQW_A_OUTCOME" = deferred ] && ok || bad "A1: +599 s must be deferred, got '$DQW_A_OUTCOME'"
    [ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "A1: +599 s must not requeue"
    [ "$(tok BH-77)" = "dqw-requeue pr=9101 n=1 head=$(hd 1) at=$T0" ] && ok || bad "A1: a deferral must leave n=1, got '$(tok BH-77)'"
  fi
done
# A2: dequeue 4 dead-letters and sends exactly one alert.
reset; DQW_NOW=$((T0 + 3 * 601)) act 9101 "$(hd 4)" bystander ticket/bh-77
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "A2: dequeue 4 must not requeue, calls: $(calls)"
[ "$(na BH-77)" = dead_letter ] && ok || bad "A2: next_action must be dead_letter, got $(na BH-77)"
[ "$(jq -r .state "$CUST/BH-77.json")" = ejected ] && ok || bad "A2: state must be ejected"
[ "$(tok BH-77)" = "dqw-requeue pr=9101 n=3 head=$(hd 4) at=$((T0 + 3 * 601)) dead-letter" ] && ok || bad "A2: dead-letter token, got '$(tok BH-77)'"
[ "$(n '^lane-alert')" = 1 ] && ok || bad "A2: exactly one alert, got $(n '^lane-alert')"
[ "$(n "lane-alert --severity critical --id dequeue-dead:$SLUG#9101 ")" = 1 ] && ok || bad "A2: the alert id must be dequeue-dead:$SLUG#9101"
grep -q "^dqw_action_set $SLUG 9101 $(hd 4) bystander done  dead-letter: 3 requeues spent hold" "$CALLS" && ok \
  || bad "A2: the action row must be done 'dead-letter: 3 requeues spent', calls: $(calls)"
# A3: a 5th tick (another head, no verdict) sends no second alert and no requeue.
reset; DQW_NOW=$((T0 + 9000)) act 9101 "$(hd 5)" bystander ticket/bh-77 ''
DQW_NOW=$((T0 + 9000)) act 9101 "$(hd 4)" bystander ticket/bh-77
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "A3: no requeue after the dead-letter, calls: $(calls)"
[ "$(n '^lane-alert')" = 0 ] && ok || bad "A3: no second alert"
grep -q "^dqw_action_set $SLUG 9101 $(hd 4) bystander done  dead-letter (already) hold" "$CALLS" && ok \
  || bad "A3: the action row must be 'dead-letter (already)', calls: $(calls)"
# A4c: a new head with verdict BLOCK does not clear it.
reset; DQW_NOW=$((T0 + 9600)) act 9101 "$(hd 6)" bystander ticket/bh-77 BLOCK
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "A4c: new head + BLOCK must not requeue"
[ "$(na BH-77)" = dead_letter ] && ok || bad "A4c: new head + BLOCK must leave dead_letter"
[ "$(dqw_rq_gate cromford "$SLUG" 9101 "$(hd 6)" BH-77 'MERGE ')" = "dead 3" ] && ok || bad "A4c: 'MERGE ' (space) must not clear"
[ "$(dqw_rq_gate cromford "$SLUG" 9101 "$(hd 6)" BH-77 MERGE-ish)" = "dead 3" ] && ok || bad "A4c: MERGE-ish must not clear"
# A4a: a new head with a lead MERGE clears it; the count starts at 0.
reset; DQW_NOW=$((T0 + 9600)) act 9101 "$(hd 7)" bystander ticket/bh-77 MERGE
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "A4a: new head + MERGE must requeue, calls: $(calls)"
[ "$(tok BH-77)" = "dqw-requeue pr=9101 n=1 head=$(hd 7) at=$((T0 + 9600))" ] && ok || bad "A4a: count must restart at n=1, got '$(tok BH-77)'"
# A4b: a person's custody claim (lane operator, next_action wait) clears a
# dead-letter, even when that write keeps the old token text.
seed BH-78 dead_letter "dqw-requeue pr=9102 n=3 head=$(hd 1) at=$T0 dead-letter"
jq -c '.owner_lane = "operator" | .next_action = "wait"' "$CUST/BH-78.json" > "$T/x.json" && mv "$T/x.json" "$CUST/BH-78.json"
reset; DQW_NOW=$((T0 + 60)) act 9102 "$(hd 1)" bystander ticket/bh-78
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "A4b: a person's clear (token kept) must requeue on the same head, calls: $(calls)"
[ "$(tok BH-78)" = "dqw-requeue pr=9102 n=1 head=$(hd 1) at=$((T0 + 60))" ] && ok || bad "A4b: count must restart at n=1, got '$(tok BH-78)'"
grep -q 'dead-letter cleared by a custody write' "$LOG" && ok || bad "A4b: the person's clear must be logged"
seed BH-79 wait "requeued by hand" operator
reset; DQW_NOW=$T0 act 9103 "$(hd 2)" bystander ticket/bh-79
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "A4b: a person's write that drops the token must requeue"
[ "$(tok BH-79)" = "dqw-requeue pr=9103 n=1 head=$(hd 2) at=$T0" ] && ok || bad "A4b: dropped token restarts at n=1, got '$(tok BH-79)'"

# ═══ The gate's decision table and exit paths (plan G-cases) ═══
gate() { DQW_NOW="$1" dqw_rq_gate cromford "$SLUG" "$2" "$3" "$4" "${5-MERGE}"; }
# G2/G3/G4: the backoff edges
seed BH-80 wait "dqw-requeue pr=9200 n=1 head=$(hd 1) at=$T0"
[ "$(gate $((T0 + 601)) 9200 "$(hd 2)" BH-80)" = "go 1" ] && ok || bad "G2: now-601 must be 'go 1'"
[ "$(gate $((T0 + 599)) 9200 "$(hd 2)" BH-80)" = "backoff 1" ] && ok || bad "G3: now-599 must be 'backoff 1'"
[ "$(gate $((T0 + 600)) 9200 "$(hd 2)" BH-80)" = "go 1" ] && ok || bad "G4: now-600 (equal) must be 'go 1'"
# G6: near miss n=2 of 3
seed BH-81 wait "dqw-requeue pr=9201 n=2 head=$(hd 1) at=$T0"
[ "$(gate $((T0 + 600)) 9201 "$(hd 2)" BH-81)" = "go 2" ] && ok || bad "G6: n=2 must be 'go 2'"
# G7: a token for another PR of the same ticket is no token (wait and dead_letter)
seed BH-82 wait "dqw-requeue pr=9202 n=3 head=$(hd 1) at=$T0"
[ "$(gate $T0 9203 "$(hd 2)" BH-82)" = "go 0" ] && ok || bad "G7: another PR's n=3 must be 'go 0' for a new PR"
[ "$(gate $T0 9202 "$(hd 2)" BH-82)" = "cap 3" ] && ok || bad "G7: the same PR's n=3 must be 'cap 3'"
seed BH-83 dead_letter "dqw-requeue pr=9204 n=3 head=$(hd 1) at=$T0 dead-letter"
[ "$(gate $T0 9205 "$(hd 2)" BH-83 '')" = "go 0" ] && ok || bad "G7: another PR's dead-letter must be 'go 0' for a new PR"
[ "$(gate $T0 9204 "$(hd 2)" BH-83 '')" = "dead 3" ] && ok || bad "G7: the same PR stays 'dead 3'"
# G8: dead_letter with no token (a person dropped it) is cleared
seed BH-84 dead_letter "set by hand"
[ "$(gate $T0 9206 "$(hd 1)" BH-84)" = "go 0" ] && ok || bad "G8: dead_letter with no token must be 'go 0'"
# G11: token says dead-letter, next_action is not dead_letter: a person cleared it
seed BH-85 wait "dqw-requeue pr=9207 n=3 head=$(hd 1) at=$T0 dead-letter" operator
[ "$(gate $T0 9207 "$(hd 1)" BH-85)" = "go 0" ] && ok || bad "G11: a person's clear must be 'go 0', not cap"
# G12: a malformed token is no token, logged
seed BH-86 wait "dqw-requeue n=x"
reset; [ "$(gate $T0 9208 "$(hd 1)" BH-86)" = "go 0" ] && ok || bad "G12: a malformed token must be 'go 0'"
grep -q 'token unreadable' "$LOG" && ok || bad "G12: a malformed token must be logged"
# G13: owner custodian, not owned, token n=1: the token rules decide
seed BH-87 wait "dqw-requeue pr=9209 n=1 head=$(hd 1) at=$T0" custodian
[ "$(gate $((T0 + 600)) 9209 "$(hd 2)" BH-87)" = "go 1" ] && ok || bad "G13: an unowned custodian row must be 'go 1'"
# G14: owned by pool on a live lease
STUB_OWNED=true; seed BH-88 wait "built" pool
[ "$(gate $T0 9210 "$(hd 1)" BH-88)" = "held 0" ] && ok || bad "G14: a live pool lease must be 'held 0'"
unset STUB_OWNED
# G15: an unreadable row, and a body with no row object, are unread
[ "$(STUB_ROW_RC=1 gate $T0 9211 "$(hd 1)" BH-89)" = "unread 0" ] && ok || bad "G15: custody_row rc 1 must be 'unread 0'"
[ "$(gate $T0 9211 "$(hd 1)" BH-89)" = "go 0" ] && ok || bad "G15: custody_row 404 must be 'go 0'"
# G16: MAX=0 is unbounded with 0 custody calls
reset; [ "$(DEQUEUE_WATCH_REQUEUE_MAX=0 gate $T0 9101 "$(hd 9)" BH-77)" = "unbounded 0" ] && ok || bad "G16: MAX=0 must be 'unbounded 0'"
[ "$(n custody_)" = 0 ] && ok || bad "G16: MAX=0 makes 0 custody calls"
# G19: Mergify fails after the count is written: action row failed, never done
reset; mc_requeue_mergify() { echo "mc_requeue_mergify $*" >> "$CALLS"; echo "mergify said no"; return 1; }
DQW_NOW=$T0 act 9212 "$(hd 1)" bystander ticket/bh-90
grep -q "^dqw_action_set $SLUG 9212 $(hd 1) bystander failed  mergify said no" "$CALLS" && ok || bad "G19: a failed Mergify requeue must be a failed row, calls: $(calls)"
grep -q "^dqw_action_set $SLUG 9212 .* done " "$CALLS" && bad "G19: a failed Mergify requeue must never be done" || ok
[ "$(tok BH-90)" = "dqw-requeue pr=9212 n=1 head=$(hd 1) at=$T0" ] && ok || bad "G19: the count is spent before the requeue, got '$(tok BH-90)'"
mc_requeue_mergify() { echo "mc_requeue_mergify $*" >> "$CALLS"; return 0; }
# G20: a head the conductor already requeued spends no count
reset; mc_requeued_mark() { echo "mc_requeued_mark $*" >> "$CALLS"; echo marked; }
DQW_NOW=$T0 act 9213 "$(hd 1)" bystander ticket/bh-91
[ "$(n custody_claim)" = 0 ] && ok || bad "G20: a conductor-marked head must spend no count"
mc_requeued_mark() { echo "mc_requeued_mark $*" >> "$CALLS"; }
# G21: the dead-letter is written but the alert fails: failed row, so the watchdog pages
seed BH-92 wait "dqw-requeue pr=9214 n=3 head=$(hd 1) at=$T0"
printf '#!/bin/bash\necho "lane-alert $*" >> "$CALLS"\nexit 1\n' > "$HARNESS/bin/lane-alert.sh"
reset; DQW_NOW=$((T0 + 600)) act 9214 "$(hd 2)" bystander ticket/bh-92
grep -q "^dqw_action_set $SLUG 9214 $(hd 2) bystander failed  dead-letter written, alert not sent (rc 1) hold" "$CALLS" && ok \
  || bad "G21: an alert that fails must leave a failed row, calls: $(calls)"
[ "$(na BH-92)" = dead_letter ] && ok || bad "G21: the dead-letter stays written"
printf '#!/bin/bash\necho "lane-alert $*" >> "$CALLS"\nexit 0\n' > "$HARNESS/bin/lane-alert.sh"
# G25: the first tick after deploy on 5 PRs with no rows sends 0 alerts
reset; for i in 1 2 3 4 5; do DQW_NOW=$T0 act "93$i" "$(hd "$i")" bystander "ticket/bh-93$i"; done
[ "$(n '^lane-alert')" = 0 ] && ok || bad "G25: the first tick must send 0 alerts"
[ "$(n mc_requeue_mergify)" = 5 ] && ok || bad "G25: the first tick must requeue all 5"
# G26: 3 requeues spread over 3 PRs of one ticket never dead-letter
reset; for i in 1 2 3; do DQW_NOW=$((T0 + i * 601)) act "940$i" "$(hd "$i")" bystander ticket/bh-94; done
DQW_NOW=$((T0 + 4 * 601)) act 9404 "$(hd 4)" bystander ticket/bh-94
[ "$(n mc_requeue_mergify)" = 4 ] && ok || bad "G26: 4 PRs of one ticket must each requeue"
[ "$(na BH-94)" = wait ] && ok || bad "G26: no dead-letter across PRs"
# G27: a requeue killed by DEQUEUE_WATCH_ACT_REQUEUE=0 writes no count
reset; DEQUEUE_WATCH_ACT_REQUEUE=0 DQW_NOW=$T0 act 9501 "$(hd 1)" bystander ticket/bh-95
[ "$DQW_A_OUTCOME" = killed ] && ok || bad "G27: outcome must be killed, got '$DQW_A_OUTCOME'"
[ "$(n custody_claim)" = 0 ] && ok || bad "G27: a killed requeue writes no count"
# G29: the solo path (attribution unknown, run id set) spends a count
solo_act() {
  DEQUEUE_WATCH_ACT=1 dqw_act cromford "$SLUG" "$1" "https://github.com/$SLUG/pull/$1" "$2" rule-break \
    "$(ctx "$3" MERGE | jq -c '. + {attribution:"unknown"}')"
}
mc_attempt_has() { return 1; }
mc_attempt_put() { echo "mc_attempt_put $*" >> "$CALLS"; }
STUB_LIST='{"rows":[]}'
reset; DQW_NOW=$T0 solo_act 9601 "$(hd 1)" ticket/bh-96
[ "$(n mc_requeue_mergify)" = 1 ] && ok || bad "G29: the solo try must requeue, calls: $(calls)"
[ "$(tok BH-96)" = "dqw-requeue pr=9601 n=1 head=$(hd 1) at=$T0" ] && ok || bad "G29: the solo try must spend a count, got '$(tok BH-96)'"
seed BH-97 wait "dqw-requeue pr=9602 n=3 head=$(hd 1) at=$T0"
reset; DQW_NOW=$((T0 + 600)) solo_act 9602 "$(hd 2)" ticket/bh-97
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "G29: a capped solo try must not requeue"
[ "$(na BH-97)" = dead_letter ] && ok || bad "G29: a capped solo try dead-letters"
[ "$(n mc_attempt_put)" = 0 ] && ok || bad "G29: a capped solo try writes no batchvictim mark"

# G17: the gate is not loaded: unread, nothing claimed, no requeue (never "go")
unset -f dqw_rq_gate
reset; DQW_NOW=$T0 act 9701 "$(hd 1)" bystander ticket/bh-98
[ "$DQW_A_OUTCOME" = unread ] && ok || bad "G17: no gate must be unread, got '$DQW_A_OUTCOME'"
[ "$(n mc_requeue_mergify)" = 0 ] && ok || bad "G17: no gate must not requeue"
grep -q 'requeue-cap.sh not loaded' "$LOG" && ok || bad "G17: the missing gate must be logged"
. "$DIR/bin/lib/dequeue-watch/requeue-cap.sh" || bad "G17: requeue-cap.sh could not be sourced again"

echo "dequeue-requeue-cap.bh-10651: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
