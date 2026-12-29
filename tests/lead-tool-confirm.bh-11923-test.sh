#!/bin/bash
# hub-load: drives the real bin/lead-enqueue.sh; the rule is its own wiring
# tests/lead-tool-confirm.bh-11923-test.sh — BH-11923: bin/lead-enqueue.sh run by
# hand says QUEUED only after Mergify confirmed it, and the conductor's step
# (mc_lead_enqueue_step) alone in observe mode.
#
#   S   observe mode: the tool does not run; one WOULD line
#   T1  a dequeued PR: the queue command goes at once
#   T2  Mergify's answer cannot be read: rc 4, "unread"
#   T3  Mergify silent: rc 4, one command per ask window; rc 0 when it answers
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/lead-tool-confirm.bh-11923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
. "$(dirname "$0")/lib/bh-11923-rig.sh" || exit 1
vpf_export || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: lead-tool-confirm.bh-11923: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3], got [$2]"; fi; }
command -v jq >/dev/null || { echo "jq missing"; exit 1; }
unset MC_LEAD_ENQUEUE MC_LEAD_ENQUEUE_ALERT_N MC_SAME_HEAD_RULE MC_QC_EXEMPT QC_OK P JOB_ID JOB_PHASE_ID LE_REASK_S MC_MERGIFY_REASK_S
rig_build || exit 1

IN="SCOPES $RH1
LABEL"
# S — the step alone: observe mode writes nothing and says so once.
mkdir -p "$T/s/bin"
( MERGES=0; KEY=$RKEY; HEAD=$RH1; MC_H="$T/s"; : > "$T/s/log"; : > "$T/s/marks"
  printf 'touch "%s/s/ran"\n' "$T" > "$T/s/bin/lead-enqueue.sh"
  mc_attempt_has() { grep -qxF "$1" "$T/s/marks"; }; mc_attempt_put() { echo "$1" >> "$T/s/marks"; }; mc_log() { echo "$1" >> "$T/s/log"; }
  . "$T/rig/bin/merge-conductor.d/bh-11923-same-head.sh"; . "$T/rig/bin/merge-conductor.d/bh-11923-lead-enqueue.sh"
  mc_lead_enqueue_step; echo "rc $?" > "$T/s/rc"; mc_lead_enqueue_step ) 2> "$T/s/err"
eq "S observe mode" "$(cat "$T/s/rc") $(grep -c LEAD_ENQUEUE_WOULD "$T/s/log") $([ -e "$T/s/ran" ] && echo ran)" "rc 1 1 "
rig_group S

# T — the tool by hand.
rig_case t1; echo dequeued > "$FX/labels"
eq "T1 a dequeued PR: rc" "$(rig_tool)" 0
eq "T1 the command goes at once" "$(calls)" "$IN
CMD @mergifyio queue"
rig_case t2; echo silent > "$FX/mergify"; touch "$FX/lblread"
eq "T2 the answer could not be read: rc" "$(rig_tool)" 4
grep -q "^LEAD-ENQUEUE UNCONFIRMED .*unread" "$C/tool.out" && ok || bad "T2 says unread ($(cat "$C/tool.out"))"
rig_case t3; echo silent > "$FX/mergify"
eq "T3 silent: rc" "$(rig_tool)" 4
eq "T3 again, inside the window" "$(rig_tool LE_REASK_S=600) $(grep -c '^CMD' "$FX/calls")" "4 1"
touch -d '20 minutes ago' "$C/h/state/merge-conductor/mergify-asked"/*
eq "T3 after the window the command goes again" "$(rig_tool LE_REASK_S=600) $(grep -c '^CMD' "$FX/calls")" "4 2"
echo queued >> "$FX/labels"
eq "T3 Mergify answers" "$(rig_tool) $(grep -c '^CMD' "$FX/calls") $(marks rqwait)" "0 2 0"
rig_group T

U=$(cat "$T"/case-*/fx/unknown); [ -z "$U" ] || bad "a call no stub knows: $U"
echo "lead-tool-confirm.bh-11923: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
