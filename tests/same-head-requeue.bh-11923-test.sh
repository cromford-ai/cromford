#!/bin/bash
# hub-load: drives the whole bin/merge-conductor.sh; the rule is its wiring
# tests/same-head-requeue.bh-11923-test.sh — rule B of BH-11923: an innocent PR
# goes back in the queue on the same head, and it is QUEUED only after Mergify
# confirmed it. The report reader, the guard and the marks are in
# tests/same-head-rule.bh-11923-test.sh. The rig is tests/lib/bh-11923-rig.sh.
#
#   Q1  a dequeued innocent head: label off, label on, `@mergifyio queue`, QUEUED
#   Q2  Mergify silent: WAIT_CI, one command per ask window, QUEUED when it
#       answers; one `requeued` mark and no strike
#   Q3  a near-miss title or our own label is not a confirmation
#   Q4  after the alert window: one alert, and no command on each tick
#   Q5  dequeued again after the requeue: the mark goes, queue-ejected-twice
#   Q6  a stop between the marks and the command: the next tick asks
#   Q7  merge mode off, main red, a culprit mark: no write
#   Q8  the gates, the budget and the solo label of a retry (the module alone)
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/same-head-requeue.bh-11923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
. "$(dirname "$0")/lib/bh-11923-rig.sh" || exit 1
vpf_export || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: same-head-requeue.bh-11923: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3], got [$2]"; fi; }
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null || { echo "jq missing"; exit 1; }
unset MC_REQUEUE_REASK_S MC_REQUEUE_CONFIRM_ALERT_MIN MC_MERGIFY_REASK_S MC_MERGIFY_REQUEUE_CMD LE_REASK_S MC_SAME_HEAD_RULE MC_QC_EXEMPT QC_OK P GH_TOKEN GH_ADMIN_TOKEN _GHAA_DEFAULT_TOK JOB_ID JOB_PHASE_ID MERGIFY_CI_KEY
rig_build || exit 1

st()   { cat "$C/$1.state"; }
cm()   { grep -c '^CMD @mergifyio queue$' "$C/$1.calls"; }
mk_n() { grep -c "^$2 $RKEY $RH1" "$C/$1.marks"; }
qlog() { printf '(row %s %s; calls %s; log %s)' "$(row_state)" "$(row_why)" "$(tr '\n' ',' < "$FX/calls")" "$(grep -E 'REQUEUE|EJECT|PARK' "$CLOG" | tail -3 | cut -c22-260 | tr '\n' '|')"; }
qeq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3], got [$2] $(qlog)"; fi; }
# out <case> <mergify> — an innocent head that Mergify dequeued.
out()  { rig_case "$1"; echo "$2" > "$FX/mergify"; echo dequeued > "$FX/labels"; echo "ejected $RKEY $RH1" >> "$A"; }
# asked — a head requeued <minutes> ago with no confirmation; the last command <age> old.
asked() { rig_case "$1"; echo silent > "$FX/mergify"; echo merge-queue > "$FX/labels"
  printf 'ejected %s %s\nrequeued %s %s %s\nrqwait %s %s\n' "$RKEY" "$RH1" "$RKEY" "$RH1" "$(( $(date +%s) - $2 * 60 ))" "$RKEY" "$RH1" >> "$A"
  [ -z "${3:-}" ] || { mkdir -p "$C/h/state/merge-conductor/mergify-asked"; printf '%s\t@mergifyio queue\n' "$RH1" > "$(af)"; age "$3"; }; }
af()   { echo "$C/h/state/merge-conductor/mergify-asked/example-org_mgfy-os_31"; }
age()  { touch -d "$1 ago" "$(af)"; }
# left <seconds from now> — Mergify's live status comment of #11807, with that leave time.
left() { jq -c --arg t "$(date -u -d "@$(( $(date +%s) + $1 ))" +%Y-%m-%dT%H:%M:%S.470594+00:00)" --arg h "$RH1" \
  'map(.body |= (gsub("\"left_at\": \"[^\"]*\""; "\"left_at\": \"" + $t + "\"") | gsub("1e745434cdc553ff3a0c0d784f68614c0ffc5350"; $h)))' "$FX11807" > "$FX/comments.json"; }
FX11807="$DIR/tests/fixtures/bh-11923/dequeue-11807.json"

q1() { out q1 answers; tk 1; tk 2; }
q2() { out q2 silent; tk 1; tk 2; age '5 minutes'; tk 3; age '5 minutes'; echo answers > "$FX/mergify"; tk 4; }
q3() { asked "q3$1" 1 '1 minute'; echo "$2" > "$FX/title"; tk 1; }
q4() { asked "q4$1" "$2" "$3"; [ -z "${4:-}" ] || rig_rows "$4"; tk 1; tk 2; }
q5() { asked "q5$1" 10 '1 minute'; echo dequeued > "$FX/labels"; left "$2"; tk 1; }
q6() { asked q6 1; echo answers > "$FX/mergify"; tk 1; }
q7() { asked "q7$1" 10; echo answers > "$FX/mergify"
  case "$1" in m) rm "$C/h/flags/merge-conductor-merge" ;; c) echo "dqwculprit $RKEY $RH1" >> "$A" ;; esac; tk 1; }
rig_go q1; rig_go q2; rig_go q3 a 'neutral|Another queue action already ran'; rig_go q3 w '-|Waiting for queue conditions to match'
rig_go q3 l ''; rig_go q3 k '-|Running merge queue checks'; wait
use q1
qeq "Q1 the writes, in order" "$(cat "$C/1.calls")" "UNDEQUEUE
SCOPES $RH1
LABEL
CMD @mergifyio queue"
qeq "Q1 the row" "$(st 1)" QUEUED
qeq "Q1 marks: one requeue, nothing open" "$(mk_n 1 requeued) $(mk_n 1 rqwait)" "1 0"
qeq "Q1 the next tick writes nothing" "$(st 2) $(cm 2)" "QUEUED 1"
use q2
qeq "Q2 tick 1, silent" "$(st 1) $(cm 1) $(mk_n 1 rqwait)" "WAIT_CI 1 1"
qeq "Q2 tick 2, inside the ask window" "$(st 2) $(cm 2) $(mk_n 2 rqwait)" "WAIT_CI 1 1"
qeq "Q2 tick 3, after it: asked again" "$(st 3) $(cm 3) $(mk_n 3 rqwait)" "WAIT_CI 2 1"
qeq "Q2 tick 4, Mergify takes it" "$(st 4) $(cm 4) $(mk_n 4 rqwait)" "QUEUED 3 0"
qeq "Q2 one requeue mark, no strike" "$(mk_n 4 requeued) $(mk_n 4 reejected)" "1 0"
for x in a w l; do use "q3$x"; qeq "Q3 [$(cat "$FX/title")] is not a confirmation" "$(st 1) $(mk_n 1 rqwait)" "WAIT_CI 1"; done
use q3k; qeq "Q3 a live queue check is" "$(st 1) $(mk_n 1 rqwait)" "QUEUED 0"
rig_group "Q1 to Q3"

rig_go q4 y 61 '10 minutes'; rig_go q4 o 61 '7 hours'; rig_go q4 r 61 '10 minutes' '{"lane.merge-conductor.mc_requeue_confirm_alert_min":"abc"}'
rig_go q4 n 55 '10 minutes'; rig_go q4 s 6 '2 minutes' '{"lane.merge-conductor.mc_requeue_reask_s":"60"}'
rig_go q4 k 6 '2 minutes' '{"lane.merge-conductor.mc_requeue_confirm_alert_min":"5","lane.merge-conductor.mc_requeue_reask_s":"30"}'; wait
for x in y r; do use "q4$x"; qeq "Q4 $x: one alert over two ticks, no command, still waiting" "$(grep -c "requeue-unconfirmed:$RKEY:${RH1:0:12}" "$C/2.alerts") $(cm 2) $(st 2) $(mk_n 2 rqwait)" "1 0 WAIT_CI 1"; done
use q4y; grep -q -- '--severity warn' "$C/2.alerts" && ok || bad "Q4 the alert is a warning ($(cat "$C/2.alerts"))"
use q4o; qeq "Q4 after the slow interval one more command" "$(cm 2) $(grep -c . "$C/2.alerts")" "1 1"
use q4n; qeq "Q4 five minutes before the window: no alert, asked again" "$(grep -c . "$C/2.alerts") $(cm 2)" "0 1"
use q4k; qeq "Q4 the row sets the window" "$(grep -c . "$C/2.alerts") $(cm 2)" "1 0"
use q4s; qeq "Q4 the row sets the ask interval" "$(grep -c . "$C/2.alerts") $(cm 1)" "0 1"
rig_group Q4

rig_go q5 new -60; rig_go q5 old -1200; rig_go q6; rig_go q7 m; rig_go q7 c; wait
use q5new
qeq "Q5 dequeued after the requeue: out, a strike, no command" "$(st 1) $(mk_n 1 rqwait) $(mk_n 1 reejected) $(cm 1)" "BLOCKED_HUMAN 0 1 0"
case "$(cat "$C/1.why")" in queue-ejected-twice*) ok ;; *) bad "Q5 the resolver's own reason $(qlog)" ;; esac
use q5old; qeq "Q5 the old dequeue is not a second one" "$(st 1) $(mk_n 1 rqwait) $(mk_n 1 reejected)" "WAIT_CI 1 0"
use q6; qeq "Q6 the marks, no command: the next tick asks" "$(st 1) $(cm 1) $(mk_n 1 requeued)" "QUEUED 1 1"
use q7m; qeq "Q7 merge mode off" "$(st 1) $(grep -cE '^(LABEL|CMD|UNDEQUEUE)' "$C/1.calls")" "WAIT_CI 0"
use q7c; qeq "Q7 a culprit head" "$(st 1) $(grep -cE '^(LABEL|CMD|UNDEQUEUE)' "$C/1.calls") $(mk_n 1 rqwait)" "WAIT_CI 0 0"
rig_group "Q5 to Q7"

# Q8 — the module alone, with the module's verbs as stubs: q8 <name> <want> [NAME=value]..
# <want>: "<rc> <STATE> <requeue calls> <solo> <budget units kept>"
q8() {
  local name="$1" want="$2" got; shift 2
  got=$( cd "$T" && env -u MC_REQUEUE_CAP "$@" bash -c '
    M=$(mktemp -d "$PWD/m.XXXXXX"); mc_now() { echo 1000000; }
    printf "%s\n" "rqwait k h" $X > "$M/a"; tr "+" " " < "$M/a" > "$M/b"; mv "$M/b" "$M/a"; : > "$M/calls"; echo 0 > "$M/bud"
    mc_attempt_has() { grep -qxF "$1" "$M/a"; }; mc_attempt_put() { echo "$1" >> "$M/a"; }; mc_attempt_clear() { sed -i "/^$1 $2 $3\$/d" "$M/a"; }
    mc_attempt_tail() { echo 999990; }; mc_log() { :; }
    mc_rqwait_on() { mc_attempt_has "rqwait $1 $2"; }; mc_rqwait_clear() { mc_attempt_clear rqwait "$1" "$2"; }
    mc_mergify_witness() { return 1; }; mc_rest_var() { return 75; }; mc_mergify_ask_file() { :; }; mc_mergify_ask_due() { return 0; }
    main_red_exempt() { [ "${EXEMPT:-0}" = 1 ]; }
    mc_tick_budget_take() { [ "${NOBUD:-0}" = 0 ] && echo 1 > "$M/bud"; }; mc_tick_budget_give() { echo 0 > "$M/bud"; }
    mc_requeue_mergify() { echo "$QR_KEEP_SOLO" >> "$M/calls"; echo refusal; return "${RQ:-0}"; }
    PROVIDER=${PROVIDER:-mergify} P=p SLUG=s NUM=1 KEY=k HEAD=h URL=u BR=b STATE=READY WHY="" MERGES=${MERGES:-1} VERDICT=${VERDICT:-APPROVE} REVIEWED=${REVIEWED:-h} MGABLE=${MGABLE:-MERGEABLE} MAIN_RED=${MAIN_RED:-} RAWLBL="" MC_H=/nonexistent
    . "$1"; mc_rqc_retry; rc=$?
    echo "$rc $STATE $(grep -c . "$M/calls") $(cat "$M/calls") $(cat "$M/bud")" | tr -s " "' _ "$DIR/bin/merge-conductor.d/bh-11923-same-head.sh" 2>&1 )
  eq "Q8 $name" "$got" "$want"
}
q8 "asked and confirmed" "0 QUEUED 1 0 1"
q8 "merged meanwhile" "0 QUEUED 1 0 1" RQ=2
q8 "no answer" "0 WAIT_CI 1 0 1" RQ=3
q8 "the label was refused" "0 WAIT_CI 1 0 1" RQ=1
q8 "refused before a write: the unit comes back" "0 WAIT_CI 1 0 0" RQ=4
q8 "a solo head keeps its solo label" "0 QUEUED 1 1 1" X=batchvictim+k+h
q8 "no approval" "0 WAIT_CI 0 0" VERDICT=BLOCK
q8 "an approval of another head" "0 WAIT_CI 0 0" REVIEWED=x
q8 "a conflict" "0 WAIT_CI 0 0" MGABLE=CONFLICTING
q8 "main is red" "0 WAIT_CI 0 0" MAIN_RED=f
q8 "main is red, an exempt PR" "0 QUEUED 1 0 1" MAIN_RED=f EXEMPT=1
q8 "the budget is spent" "0 WAIT_CI 0 0" NOBUD=1
q8 "another queue" "1 READY 0 0" PROVIDER=github
q8 "re-entry is off" "1 READY 0 0" MC_QUEUE_REENTRY=0
rig_group Q8

U=$(cat "$T"/case-*/fx/unknown); [ -z "$U" ] && ok || bad "a call no stub knows: $U"
echo "same-head-requeue.bh-11923: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
