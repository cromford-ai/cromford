#!/bin/bash
# tests/flow-agent-gates.bh-9924-test.sh — BH-9924.3 (#9957): flow_gates and
# flow_gate_reread (bin/lib/flow-agent/gates.sh) through the SHIPPED
# bin/flow-agent.sh, against the fake world (REAL jobs worker, fake gh, fake
# board, fake lane-alert.sh, 0 network, 0 model calls). The arm is a counting
# arm in a clone, so a gate that lets a ticket through shows as an arm call.
#
#   G1   a ticket_holds `hold` row: held:ticket-hold, no claim, 0 arm calls
#   N13  a newer `resume` row: pass, the arm runs
#   HC   a HOLD comment on the issue: held:hold-comment; an unreadable issue: held:hold-unread
#   N14  an in-app board status paused: held:board-paused; in_progress: pass
#   G3   3 done actions in 24 h: ONE warn message (flow-esc-<key12>), one
#        escalated row, 0 arm calls; the same day again: 0 new messages;
#        2 done actions: pass
#   E    the count read fails: gate=failed, 0 arm calls
#   B1   60 capped tickets: 5 messages, 55 escalation=deferred lines (with
#        FLOW_AGENT_MAX_TICKETS=100); with the default bound 50, 10 tickets are
#        held:max-tickets
#   G5   flow_gate_reread: a queue row appeared -> refused state-moved, the arm
#        sends no nudge
#   D1   mutation: gates.sh with the hold read removed lets G1 through
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/flow-agent-gates.bh-9924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/fake-flow-world.bh-9924.sh" || exit 1
. "$(dirname "$0")/lib/flow-agent-suite.bh-9924.sh" || exit 1
fas_setup

counting_arm() {
  printf '#!/bin/bash\n# owner: fixture\nflow_arm_ready_not_queued() { echo "$(jq -r .key "$1")" >> "%s/arm.calls"; FLOW_ARM_AFTER="nudged"; echo nudged; return 0; }\n' "$1" \
    > "$1/bin/lib/flow-agent/arms/ready_not_queued.sh"
  : > "$1/arm.calls"
}
calls() { grep -c . "$1/arm.calls" | tr -d ' '; }
# done_rows <p> <KEY> <n> — n done flow_actions rows of KEY in the last hour.
done_rows() {
  local i
  for i in $(seq 1 "$3"); do
    ffw_sql "INSERT INTO flow_actions (decision_key, project, ticket_key, code, action, episode, outcome, created_at, updated_at) VALUES (?,?,?,'ready_not_queued','ready_not_queued',?,'done',?,?)" \
      "$(printf '%s|%s|%s' "$1" "$2" "$i" | sha256sum | cut -d' ' -f1)" "$1" "$2" "ep-$i" "$(iso_ago 30)" "$(iso_ago 30)" >/dev/null
  done
}
act_p() { setrow "flow_agent.project.$1.mode" act; }
# Every project, registered before any clone is taken.
for p in p-g1 p-n13 p-hc p-hu p-g3 p-g2 p-g3f p-e p-b1 p-b2 p-g5 p-d1; do proj "$p"; done
inapp p-n14

HG=$(clone hg); counting_arm "$HG"
echo "G: holds"
act_p p-g1; issues p-g1 1; ffw_seed_ticket p-g1 FX-1 ready "$(iso_ago 30)"
ffw_hold p-g1 1 hold "$(iso_ago 50)"
run_lane "$HG" run --project p-g1
has "G1 a hold row: outcome held gate=held:ticket-hold" 'code=ready_not_queued .*outcome=held .* gate=held:ticket-hold$' "$(actline "$HG" p-g1 FX-1)"
eq "G1 no claim, 0 arm calls" "$(actions_of p-g1 | jq 'length')|$(calls "$HG")" '0|0'
act_p p-n13; issues p-n13 1; ffw_seed_ticket p-n13 FX-1 ready "$(iso_ago 30)"
ffw_hold p-n13 1 hold "$(iso_ago 50)"; ffw_hold p-n13 1 resume "$(iso_ago 40)"
run_lane "$HG" run --project p-n13
has "N13 a newer resume row: outcome done" 'outcome=done ' "$(actline "$HG" p-n13 FX-1)"
eq "N13 the arm ran once" "$(grep -c '^FX-1$' "$HG/arm.calls")" 1
act_p p-hc; issues p-hc 1; ffw_seed_ticket p-hc FX-1 ready "$(iso_ago 30)"
jq -nc --arg at "$(iso_ago 45)" '[{id: 7001, user: {login: "a-person"}, body: "HOLD: wait for the vendor", created_at: $at}]' > "$T/ffw-gh/p-hc/comments.1.json"
: > "$HG/arm.calls"
run_lane "$HG" run --project p-hc
has "HC a HOLD comment by a person: gate=held:hold-comment" 'outcome=held .* gate=held:hold-comment$' "$(actline "$HG" p-hc FX-1)"
act_p p-hu; issues p-hu 1; ffw_seed_ticket p-hu FX-1 ready "$(iso_ago 30)"
echo '{"message":"boom"}' > "$T/ffw-fix-500.json"
ffw_gh_path "repos/fixture-org/p-hu/issues/1" 500 "$T/ffw-fix-500.json"
run_lane "$HG" run --project p-hu
has "HC an unreadable issue: gate=held:hold-unread (fail closed)" 'outcome=held .* gate=held:hold-unread$' "$(actline "$HG" p-hu FX-1)"
eq "HC 0 arm calls for both" "$(calls "$HG")" 0

echo "N14: in-app board"
setrow flow_agent.project.p-n14.mode act
echo '[{"id":"board-1","keyPrefix":"KN","name":"Product"}]' > "$T/ffw-brw/boards.json"
jq -nc --arg at "$(iso_ago 60)" '[
  {id:"t-1", number:1, title:"one", status:"paused", triageVerdict:"ready", waitingOn:"team", updatedAt:$at},
  {id:"t-2", number:2, title:"two", status:"in_progress", triageVerdict:"ready", waitingOn:"team", updatedAt:$at}]' > "$T/ffw-brw/tickets.json"
jq -nc '{ticket: {id: "t-1", title: "one", status: "paused"}, comments: []}' > "$T/ffw-brw/ticket.t-1.json"
jq -nc '{ticket: {id: "t-2", title: "two", status: "in_progress"}, comments: []}' > "$T/ffw-brw/ticket.t-2.json"
ffw_seed_ticket p-n14 KN-1 ready "$(iso_ago 30)"; ffw_seed_ticket p-n14 KN-2 ready "$(iso_ago 30)"
: > "$HG/arm.calls"
run_lane "$HG" run --project p-n14
has "N14 board status paused: gate=held:board-paused" 'outcome=held .* gate=held:board-paused$' "$(actline "$HG" p-n14 KN-1)"
has "N14 near miss, status in_progress: the arm runs" 'outcome=done ' "$(actline "$HG" p-n14 KN-2)"
eq "N14 exactly one arm call, for KN-2" "$(cat "$HG/arm.calls")" KN-2

echo "G3: the 24 h cap and the escalation"
act_p p-g3; issues p-g3 1; ffw_seed_ticket p-g3 FX-1 ready "$(iso_ago 30)"
done_rows p-g3 FX-1 3
: > "$HG/arm.calls"; : > "$T/ffw-alert.log"
run_lane "$HG" run --project p-g3
has "G3 count 3: gate=escalate" 'outcome=held .* gate=escalate$' "$(actline "$HG" p-g3 FX-1)"
eq "G3 exactly 1 warn message, id flow-esc-<key12>" "$(grep -cE -- '^--severity warn --id flow-esc-[0-9a-f]{12} flow-agent ' "$T/ffw-alert.log")" 1
has "G3 the message names the ticket, the evidence and one recommendation" 'FX-1 on p-g3: the flow agent acted 3 times in 24 h and the ticket still waits\. Evidence: code=ready_not_queued before=verdict:ready.*Recommendation: read the ticket thread and decide by hand' "$(cat "$T/ffw-alert.log")"
DK=$(printf 'esc:p-g3:FX-1:%s' "$(date -u -d "@$NOW" +%F)" | sha256sum | cut -d' ' -f1)
eq "G3 the escalated row is keyed sha256(esc:<p>:<KEY>:<UTC day>)" "$(SQL "SELECT outcome, action, detail FROM flow_actions WHERE decision_key=?" "$DK" | jq -c '.[0] | [.outcome, .action, .detail]')" '["escalated","escalate","lane-alert rc=0"]'
has "G3 the alert id is flow-esc-<key12>" "--id flow-esc-${DK:0:12} " "$(cat "$T/ffw-alert.log")"
eq "G3 0 arm calls" "$(calls "$HG")" 0
run_lane "$HG" run --project p-g3
eq "G3 a second pass the same day: 0 new messages" "$(grep -c . "$T/ffw-alert.log")" 1
has "G3 the second pass is still held escalate" 'gate=escalate$' "$(actline "$HG" p-g3 FX-1)"
act_p p-g2; issues p-g2 1; ffw_seed_ticket p-g2 FX-1 ready "$(iso_ago 30)"
done_rows p-g2 FX-1 2
run_lane "$HG" run --project p-g2
has "G3 count 2: under the cap, the arm runs" 'outcome=done ' "$(actline "$HG" p-g2 FX-1)"
echo 1 > "$T/ffw-alert.rc"
act_p p-g3f; issues p-g3f 1; ffw_seed_ticket p-g3f FX-1 ready "$(iso_ago 30)"; done_rows p-g3f FX-1 3
run_lane "$HG" run --project p-g3f
rm -f "$T/ffw-alert.rc"
eq "G3 a failed lane-alert records failed with its rc" "$(SQL "SELECT outcome, detail FROM flow_actions WHERE project='p-g3f' AND action='escalate'" | jq -c '.[0] | [.outcome, .detail]')" '["failed","lane-alert rc=1"]'

echo "E: an unreadable count"
HE=$(clone he); counting_arm "$HE"
printf '\n# fixture: the count read fails\nfa_count24h() { return 1; }\n' >> "$HE/bin/lib/jobs/flow-agent.sh"
act_p p-e; issues p-e 1; ffw_seed_ticket p-e FX-1 ready "$(iso_ago 30)"
run_lane "$HE" run --project p-e
has "E the count read fails: gate=failed (fail closed)" 'outcome=held .* gate=failed$' "$(actline "$HE" p-e FX-1)"
eq "E 0 arm calls, no claim" "$(calls "$HE")|$(actions_of p-e | jq 'length')" '0|0'

echo "B1: 60 capped tickets in one pass"
act_p p-b1
issues p-b1 $(seq 1 60)
V=""; A=""
for i in $(seq 1 60); do
  V="$V${V:+,}('p-b1','FX-$i','h1','ready','team','h1','$(iso_ago 30)','$(iso_ago 30)')"
  for j in 1 2 3; do A="$A${A:+,}('$(printf 'b1|%s|%s' "$i" "$j" | sha256sum | cut -c1-64)','p-b1','FX-$i','ready_not_queued','ready_not_queued','e$j','done','$(iso_ago 30)','$(iso_ago 30)')"; done
done
ffw_sql "INSERT INTO triage_state (project, ticket_key, input_hash, verdict, waiting_on, verdict_hash, triaged_at, updated_at) VALUES $V" >/dev/null
ffw_sql "INSERT INTO flow_actions (decision_key, project, ticket_key, code, action, episode, outcome, created_at, updated_at) VALUES $A" >/dev/null
: > "$T/ffw-alert.log"; : > "$HG/arm.calls"
FLOW_AGENT_MAX_TICKETS=100 run_lane "$HG" run --project p-b1
eq "B1 5 messages (FLOW_AGENT_MAX_MESSAGES_TICK default 5)" "$(grep -c -- '--severity warn --id flow-esc-' "$T/ffw-alert.log")" 5
eq "B1 55 escalation=deferred lines" "$(grep -cE ' gate p-b1 FX-[0-9]+ code=ready_not_queued escalation=deferred$' "$HG/logs/flow-agent.log")" 55
eq "B1 5 escalation claims" "$(SQL "SELECT COUNT(*) AS n FROM flow_actions WHERE project='p-b1' AND action='escalate'" | jq -r '.[0].n')" 5
eq "B1 0 arm calls" "$(calls "$HG")" 0
act_p p-b2
issues p-b2 $(seq 1 60)
ffw_sql "INSERT INTO triage_state (project, ticket_key, input_hash, verdict, waiting_on, verdict_hash, triaged_at, updated_at) VALUES ${V//p-b1/p-b2}" >/dev/null
run_lane "$HG" run --project p-b2
eq "B1 the default bound 50: 10 tickets are held:max-tickets" "$(grep -cE ' act p-b2 FX-[0-9]+ .*gate=held:max-tickets$' "$HG/logs/flow-agent.log")" 10
eq "B1 the default bound 50: 50 tickets reach the arm" "$(calls "$HG")" 50

echo "G5: the re-read"
issues p-g5 1; ffw_seed_ticket p-g5 FX-1 ready "$(iso_ago 30)"
REC=$(lib "$H0" 'flow_collect p-g5')
printf '%s\n' "$REC" > "$T/g5.json"
OUT=$(lib "$H0" 'flow_gate_reread "$1" ready_not_queued; echo "rc=$?"' "$T/g5.json")
eq "G5 no queue row yet: pass" "$OUT" $'pass\nrc=0'
ffw_queue_row p-g5 FX-1 queued "$(iso_ago 1)"
OUT=$(lib "$H0" 'flow_gate_reread "$1" ready_not_queued; echo "rc=$?"' "$T/g5.json")
eq "G5 a queue row appeared: refused state-moved, rc 3" "$OUT" $'refused state-moved\nrc=3'
: > "$FFW_WLOG"
OUT=$(lib "$H0" '. "$HARNESS/bin/lib/flow-agent/arms/ready_not_queued.sh"; flow_arm_ready_not_queued "$1"; echo "rc=$?"' "$T/g5.json")
eq "G5 the arm refuses state-moved" "$OUT" $'state-moved\nrc=3'
eq "G5 the arm sent no nudge" "$(grep -c '^POST /api/wakes/nudge' "$FFW_WLOG")" 0
OUT=$(JOBS_URL="$(ffw_stub_http 500)" lib "$H0" 'flow_gate_reread "$1" ready_not_queued; echo "rc=$?"' "$T/g5.json")
eq "G5 the re-read fails: refused reread-unread" "$OUT" $'refused reread-unread\nrc=3'

echo "S: the seams this slice adds"
for f in bin/lib/flow-agent/common.sh bin/lib/flow-agent/gates.sh bin/lib/flow-agent/trigger.sh; do
  [ -f "$H0/$f" ] && bash -n "$H0/$f" && ok "S the closure of bin/flow-agent.sh carries $f" || bad "S no $f in the closure"
done
OUT=$(bash -c '. "$1"; declare -F _fa_proj_kind _fa_queue_rows _fa_board_env fa_max_tickets | wc -l' _ "$REPO/bin/lib/flow-agent/common.sh")
eq "S bin/lib/flow-agent/common.sh defines the shared helpers" "$OUT" 4

echo "D1: mutation"
HM=$(clone hm); counting_arm "$HM"
sed -i 's/h=\$(_fa_gate_holds "\$rec" "\$code")/h=clear/' "$HM/bin/lib/flow-agent/gates.sh"
grep -q '_fa_gate_holds "\$rec"' "$HM/bin/lib/flow-agent/gates.sh" && bad "D1 the mutation did not apply" || ok "D1 the mutant has no hold read"
act_p p-d1; issues p-d1 1; ffw_seed_ticket p-d1 FX-1 ready "$(iso_ago 30)"; ffw_hold p-d1 1 hold "$(iso_ago 50)"
run_lane "$HM" run --project p-d1
eq "D1 the mutant lets G1's held ticket reach the arm (so G1 catches the defect)" "$(calls "$HM")" 1
fas_end flow-agent-gates
