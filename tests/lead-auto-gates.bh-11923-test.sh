#!/bin/bash
# hub-load: drives the whole bin/merge-conductor.sh and the real bin/lead-enqueue.sh; the rule is the wiring of the two
# tests/lead-auto-gates.bh-11923-test.sh — rule A of BH-11923: what stops the
# conductor from putting a cleared lead PR into the merge queue, the knobs and
# the alert. The queueing itself is in tests/lead-auto-enqueue.bh-11923-test.sh.
#
#   A5  moved head, draft, no verdict, unread verdict, a standing BLOCK: 0
#       scope writes, 0 label writes, 0 commands
#   A6  the label add fails: not queued, the budget unit comes back, the next
#       tick finishes with no second scopes upload
#   A7  spent budget, observe mode, culprit head, lane-run machine: 0 writes
#   A8  MC_LEAD_ENQUEUE: no row = on, 0 = off, abc = on
#   A9  one alert after N failures in a row; 0 = none; a gate answer never counts
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/lead-auto-gates.bh-11923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
. "$(dirname "$0")/lib/bh-11923-rig.sh" || exit 1
vpf_export || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: lead-auto-gates.bh-11923: $1"; }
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

a5()  { lead "a5$1"; echo onlabel > "$FX/mergify"; echo "$3" > "$FX/$2"; tk 1; tk 2 ; }
a6()  { lead a6; echo onlabel > "$FX/mergify"; touch "$FX/labelfail"; tk 1; cat "$C/h/state/merge-conductor/tick"/* > "$C/1.count" 2>/dev/null; rm "$FX/labelfail"; tk 2; }
a7b() { lead a7b; echo onlabel > "$FX/mergify"; tk 1 MC_MERGE_BUDGET=0; }
a7o() { lead a7o; echo onlabel > "$FX/mergify"; rm "$C/h/flags/merge-conductor-merge"; tk 1; tk 2; }
a7c() { lead a7c; echo onlabel > "$FX/mergify"; echo "dqwculprit $RKEY $RH1" >> "$A"; tk 1; tk 2; }
a7m() { lead a7m; echo onlabel > "$FX/mergify"; tk 1 MC_ON_MACHINE=1; }
a8()  { lead "a8$1"; echo onlabel > "$FX/mergify"; rig_rows "$2"; tk 1; }
a9()  { lead "a9$1"; echo silent > "$FX/mergify"; echo "$3" > "$FX/verdict"; rig_rows "{\"lane.merge-conductor.mc_lead_enqueue_alert_n\":\"$2\"}"; tk 1; tk 2; tk 3; }

rig_go a5 h livehead "$RH2"; rig_go a5 d livedraft true; rig_go a5 n verdict none; rig_go a5 u verdict down; rig_go a5 b verdict BLOCK; wait
for x in h d n u b; do use "a5$x"
  eq "A5 $x: no scopes, no label, no command" "$(grep -cE '^(SCOPES|LABEL|CMD)' "$C/2.calls")" 0
  [ "$(g 2.state)" != QUEUED ] && ok || bad "A5 $x: never QUEUED"; done
use a5b; grep -q "$RKEY MERGE_REFUSED block-gate" "$CLOG" && ok || bad "A5 the standing BLOCK stops at the block gate $(why)"
use a5n; grep -q "HOLD $RKEY .*gate=lead-verdict" <<<"$(toollog)" && ok || bad "A5 no verdict is the tool's own gate ($(toollog)) $(why)"
rig_group A5

rig_go a6; rig_go a7b; rig_go a7o; rig_go a7c; rig_go a7m; wait
use a6
eq "A6 the label add failed: not queued" "$(g 1.state) $(grep -cE '^(LABEL|CMD)$' "$C/1.calls")" "READY 0"
grep -qE '^budget-merge 0$' "$C/1.count" && ok || bad "A6 the budget unit comes back ($(g 1.count))"
eq "A6 tick 2 finishes" "$(g 2.state) $(n '^LABEL$' 2)" "QUEUED 1"
eq "A6 the scopes went once" "$(n '^SCOPES' 2)" 1

for x in b o c m; do use "a7$x"; f=2; [ -e "$C/2.calls" ] || f=1
  eq "A7 $x: no write" "$(grep -cE '^(SCOPES|LABEL|CMD|UNDEQUEUE)' "$C/$f.calls")" 0
  [ "$(g $f.state)" != QUEUED ] && ok || bad "A7 $x: never QUEUED"; done
use a7o; grep -q "$RKEY READY on .* and NOT enqueued: merges are off" "$CLOG" && ok || bad "A7 observe mode says why $(why)"
use a7c; eq "A7 the culprit head is named once" "$(grep -c "LEAD_ENQUEUE_HELD $RKEY $RH1 .*only a new head clears it" "$CLOG")" 1
rig_group "A6 and A7"

rig_go a8 0 '{"lane.merge-conductor.mc_lead_enqueue":"0"}'; rig_go a8 abc '{"lane.merge-conductor.mc_lead_enqueue":"abc"}'
rig_go a9 two 2 MERGE; rig_go a9 zero 0 MERGE; rig_go a9 gate 1 none; rig_go a9 abc abc MERGE; wait
use a80
eq "A8 row 0: the tool does not run" "$(grep -cE '^(SCOPES|LABEL|CMD)' "$C/1.calls") $(toollog | grep -c .)" "0 0"
eq "A8 row 0: the lead gets the comment" "$(n '^NOTE' 1)" 1
use a8abc; eq "A8 row abc is on" "$(g 1.state)" QUEUED

use a9two
eq "A9 no alert after 1 failure" "$(grep -c . "$C/1.alerts")" 0
eq "A9 one alert after 2" "$(grep -c "lead-enqueue:$RKEY:${RH1:0:12}" "$C/2.alerts")" 1
eq "A9 and only one after 3" "$(grep -c . "$C/3.alerts")" 1
grep -q -- '--severity warn' "$C/3.alerts" && ok || bad "A9 the alert is a warning ($(g 3.alerts))"
use a9zero; eq "A9 row 0: no alert" "$(grep -c . "$C/3.alerts")" 0
use a9gate; eq "A9 a gate answer is not a failure" "$(grep -c . "$C/3.alerts") $(marks leadenqfail)" "0 0"
use a9abc; eq "A9 row abc is 6: no alert after 3" "$(grep -c . "$C/3.alerts") $(marks leadenqfail)" "0 3"

eq "A9 the gate did answer, each tick" "$(use a9gate; toollog | grep -c "gate=lead-verdict")" 3
rig_group "A8 and A9"

U=$(cat "$T"/case-*/fx/unknown); [ -z "$U" ] || bad "a call no stub knows: $U"
echo "lead-auto-gates.bh-11923: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
