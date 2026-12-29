#!/bin/bash
# hub-load: drives the whole bin/merge-conductor.sh and the real bin/lead-enqueue.sh; the rule is the wiring of the two
# tests/lead-auto-enqueue.bh-11923-test.sh — rule A of BH-11923: the conductor
# itself puts a cleared lead PR into the merge queue, and QUEUED is said only
# after Mergify confirmed it. Its gates are in tests/lead-auto-gates.bh-11923-test.sh,
# the tool by hand in tests/lead-tool-confirm.bh-11923-test.sh.
#
# The rig (tests/lib/bh-11923-rig.sh) is a fake GitHub and a fake Mergify that
# keep state. `calls` lists every write in order.
#   A1  cleared, same head: scopes, label, confirmation, a QUEUED row, no
#       comment on the PR; the next tick writes nothing
#   A2  a dequeued lead PR: exactly one `@mergifyio queue`, then QUEUED
#   A3  Mergify silent: UNCONFIRMED, no QUEUED word, no QUEUED row, one command
#       over two ticks; when Mergify answers, the next tick says QUEUED
#   A4  Mergify's near-miss titles are not a confirmation; a live check is
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/lead-auto-enqueue.bh-11923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
. "$(dirname "$0")/lib/bh-11923-rig.sh" || exit 1
vpf_export || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: lead-auto-enqueue.bh-11923: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3], got [$2] $(why)"; fi; }
why() { printf '(row %s %s; log: %s)' "$(row_state)" "$(row_why)" "$(grep -E 'LEAD_|lead-enqueue|REQUEUE|not merged' "$CLOG" | tail -3 | cut -c22-330 | tr '\n' '|')"; }
command -v jq >/dev/null || { echo "jq missing"; exit 1; }
unset MC_LEAD_ENQUEUE MC_LEAD_ENQUEUE_ALERT_N MC_SAME_HEAD_RULE MC_QC_EXEMPT QC_OK P JOB_ID JOB_PHASE_ID LE_REASK_S MC_MERGIFY_REASK_S
rig_build || exit 1

# Each case is a function: it drives its own copy of the rig in the background
# and saves the state after tick <n> as $C/<n>.*; the checks read those later.
lead() { rig_case "$1"; touch "$FX/lead"; }
g()    { cat "$C/$1" 2>/dev/null; }
n()    { grep -c "$1" "$C/$2.calls"; }
toollog() { cat "$C/h/logs/lead-enqueue.log" 2>/dev/null; }

a1()  { lead a1; echo onlabel > "$FX/mergify"; tk 1; tk 2; }
a2()  { lead a2; echo dequeued > "$FX/labels"; tk 1; tk 2; }
a3()  { lead a3; echo silent > "$FX/mergify"; tk 1; tk 2; echo queued >> "$FX/labels"; tk 3; }
a4()  { lead "a4$1"; echo silent > "$FX/mergify"; echo "$2" > "$FX/title"; tk 1; tk 2; }

IN="SCOPES $RH1
LABEL"
rig_go a1; rig_go a2; rig_go a3; wait
use a1
eq "A1 scopes, then the label, nothing else on the PR" "$(g 1.calls)" "$IN"
eq "A1 the row" "$(g 1.state)" QUEUED
grep -q "^[^ ]* LEAD-ENQUEUE QUEUED $RKEY ${RH1:0:12}: .*Mergify confirmed it" <<<"$(toollog)" && ok || bad "A1 the tool says QUEUED and why ($(toollog))"
eq "A1 the asked mark is cleared" "$(g 1.rqwait)" 0
eq "A1 the next tick writes nothing" "$(g 2.calls)" "$IN"
eq "A1 the next row" "$(g 2.state)" QUEUED

use a2
eq "A2 one queue command" "$(n '^CMD @mergifyio queue$' 2)" 1
eq "A2 and no other command" "$(n '^CMD' 2)" 1
eq "A2 the row" "$(g 1.state)" QUEUED
eq "A2 no comment for a person" "$(n '^NOTE' 2)" 0

use a3
eq "A3 tick 1 is not QUEUED" "$(g 1.state)" READY
eq "A3 tick 1: scopes, label, the command" "$(grep -v '^NOTE' "$C/1.calls")" "$IN
CMD @mergifyio queue"
eq "A3 the asked mark stands" "$(g 1.rqwait)" 1
eq "A3 tick 2 is not QUEUED" "$(g 2.state)" READY
eq "A3 one command over two ticks" "$(n '^CMD' 2)" 1
eq "A3 one comment for the lead over two ticks" "$(n '^NOTE' 2)" 1
eq "A3 tick 3, Mergify answered" "$(g 3.state)" QUEUED
eq "A3 the mark is cleared" "$(g 3.rqwait)" 0
eq "A3 the tool never said QUEUED before the answer" "$(toollog | head -2 | cut -d' ' -f3 | sort -u)" UNCONFIRMED
rig_group "A1 to A3"

rig_go a4 x 'neutral|Another queue action already ran'; rig_go a4 y '-|Waiting for queue conditions to match'
rig_go a4 z '-|No queue conditions matching'; rig_go a4 q '-|In merge queue'; wait
for x in x y z; do use "a4$x"
  eq "A4 [$(g fx/title)] is not a confirmation" "$(g 1.state) $(g 2.state) $(toollog | cut -d' ' -f3 | sort -u)" "READY READY UNCONFIRMED"; done
use a4q; eq "A4 a live queue check confirms" "$(g 1.state) $(toollog | cut -d' ' -f3)" "QUEUED QUEUED"
rig_group A4

U=$(cat "$T"/case-*/fx/unknown); [ -z "$U" ] && ok || bad "a call no stub knows: $U"
echo "lead-auto-enqueue.bh-11923: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
