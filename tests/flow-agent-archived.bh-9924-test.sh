#!/bin/bash
# tests/flow-agent-archived.bh-9924-test.sh — BH-9924.5 (#9957): the archived
# collector, the row_for_archived_ticket rule and its arm, through the real
# flow_collect/flow_cause and the SHIPPED bin/flow-agent.sh, against the fake
# world (REAL jobs worker, fake gh, fake read/write board, 0 network, 0 model calls).
#
#   O5   a queued row, its GitHub issue closed: row_for_archived_ticket
#   OB   a queued row, its board ticket status archived: match
#   N5   a queued row, its issue open (not in the ai-build list): no
#   ND   a board status done: no (done is not archived)
#   NN   the ticket read fails: archived null, never a match
#   NF   a failed row: not a live row, no record added
#   TR   a full queue page (knob FLOW_AGENT_QUEUE_PAGE=1, 2 queued rows): the
#        read asks limit=1, the row on the page still matches, one page-full
#        log line, and the archived area is unread on every record; with no
#        knob the read asks the 500 default
#   CL   a claimed row of a closed issue: a report line, no drop call
#   HA   a closed issue with a person's HOLD comment: the gate still holds
#   A3   act mode: 1 POST /api/queue/action drop, reason "DROPPED by
#        flow-agent (archived ticket)", actor flow-agent; the row is failed;
#        no claim of a queue row, no machine
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/flow-agent-archived.bh-9924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/fake-flow-world.bh-9924.sh" || exit 1
. "$(dirname "$0")/lib/flow-agent-suite.bh-9924.sh" || exit 1
fas_setup
for p in p-ar p-a3 p-cl p-tr; do proj "$p"; done
inapp p-arb
open_unlabeled() {
  jq -nc --argjson n "$2" '{number: $n, state: "open", title: "open", body: "", labels: [], html_url: null}' > "$T/ffw-open-$2.json"
  ffw_gh_path "repos/$1/issues/$2" 200 "$T/ffw-open-$2.json"
}

echo "R: the rule, through the real collector"
issues p-ar 1
ffw_seed_ticket p-ar FX-1 ready "$(iso_ago 5)" queued
ffw_queue_row p-ar FX-50 queued "$(iso_ago 120)"; ffw_closed_issue fixture-org/p-ar 50
ffw_queue_row p-ar FX-51 ready "$(iso_ago 120)"; open_unlabeled fixture-org/p-ar 51
ffw_queue_row p-ar FX-52 queued "$(iso_ago 120)"
echo '{"message":"boom"}' > "$T/ffw-500.json"; ffw_gh_path "repos/fixture-org/p-ar/issues/52" 500 "$T/ffw-500.json"
ffw_queue_row p-ar FX-53 failed "$(iso_ago 120)"; ffw_closed_issue fixture-org/p-ar 53
C=$(causes "$H0" p-ar)
R="$H0/causes.p-ar.jsonl"
eq "O5 a queued row of a closed issue: row_for_archived_ticket" "$(code_of FX-50 "$C")" row_for_archived_ticket
eq "O5 the added record: archived true, queue queued, episode queue:<enqueued_at>" \
  "$(jq -c 'select(.key == "FX-50") | [.archived, .queue.status, .episode, .id]' "$R")" "[true,\"queued\",\"queue:$(iso_ago 120)\",\"50\"]"
eq "N5 an open issue (not in the ai-build list): archived false, not_stalled" "$(jq -c 'select(.key == "FX-51") | .archived' "$R")|$(code_of FX-51 "$C")" 'false|not_stalled'
eq "NN the read fails: archived null, no match" "$(jq -c 'select(.key == "FX-52") | .archived' "$R")|$(code_of FX-52 "$C")" 'null|not_stalled'
eq "NF a failed row is not live: no record" "$(code_of FX-53 "$C")" ""
eq "R a ticket in the open set gets archived false" "$(jq -c 'select(.key == "FX-1") | .archived' "$R")" false
eq "R the open-set ticket is not a candidate (no ticket read for it)" "$(grep -c 'repos/fixture-org/p-ar/issues/1 ' "$T/ffw-gh.log")" 0
eq "TR no knob: each status read asks the 500 default" "$(grep -cE '^GET /api/queue\?project=p-ar&status=(queued|ready|claimed)&limit=500 ' "$FFW_WLOG")" 3

echo "TR: a full queue page"
ffw_queue_row p-tr FX-80 queued "$(iso_ago 120)"; ffw_closed_issue fixture-org/p-tr 80
ffw_queue_row p-tr FX-81 queued "$(iso_ago 110)"; ffw_closed_issue fixture-org/p-tr 81
: > "$FFW_WLOG"
export FLOW_AGENT_QUEUE_PAGE=1
C=$(causes "$H0" p-tr)
unset FLOW_AGENT_QUEUE_PAGE
eq "TR the read asks the knob's page size" "$(grep -c '^GET /api/queue?project=p-tr&status=queued&limit=1 ' "$FFW_WLOG")" 1
eq "TR the row on the page still matches" "$(code_of FX-80 "$C")" row_for_archived_ticket
eq "TR the row past the page is not read" "$(code_of FX-81 "$C")" ""
has "TR one page-full log line names the project, the status and the page size" ' archived p-tr page-full status=queued limit=1: live rows past it were not read$' "$(cat "$H0/logs/flow-agent.log" 2>/dev/null)"
eq "TR the archived area is unread on every record" "$(jq -s -c '[.[] | ((.unread // []) | index("archived")) != null] | unique' "$H0/causes.p-tr.jsonl")" '[true]'

echo "OB ND: the in-app board"
echo '[{"id":"board-1","keyPrefix":"KB","name":"Product"}]' > "$T/ffw-brw/boards.json"
echo '[]' > "$T/ffw-brw/tickets.json"
ffw_queue_row p-arb KB-7 queued "$(iso_ago 120)"; echo '{"ticket":{"id":"KB-7","status":"ARCHIVED"},"comments":[]}' > "$T/ffw-brw/ticket.KB-7.json"
ffw_queue_row p-arb KB-8 queued "$(iso_ago 120)"; echo '{"ticket":{"id":"KB-8","status":"done"},"comments":[]}' > "$T/ffw-brw/ticket.KB-8.json"
C=$(causes "$H0" p-arb)
eq "OB a board status archived (any case): match" "$(code_of KB-7 "$C")" row_for_archived_ticket
eq "ND a board status done is not archived: no match" "$(code_of KB-8 "$C")" not_stalled
eq "OB the empty open set: the project still came from collect.sh" "$(jq -r 'select(.key == "KB-7") | .project' "$H0/causes.p-arb.jsonl")" p-arb

echo "CL: a claimed row"
issues p-cl 1
setrow flow_agent.project.p-cl.mode act
ffw_queue_row p-cl FX-60 claimed "$(iso_ago 120)"; ffw_closed_issue fixture-org/p-cl 60
: > "$FFW_WLOG"
run_lane "$H0" run --project p-cl
has "CL the report line" ' report p-cl FX-60 row_for_archived_ticket claimed row kept: a live build owns it$' "$(cat "$H0/logs/flow-agent.log")"
eq "CL no drop call" "$(grep -c '^POST /api/queue/action' "$FFW_WLOG")" 0
eq "CL the row stays claimed" "$(SQL "SELECT status FROM build_queue WHERE project='p-cl' AND ticket_key='FX-60'" | jq -r '.[0].status')" claimed
eq "CL the outcome is refused reported claimed-row" "$(actions_of p-cl | jq -c '[.[] | [.outcome, .detail]]')" '[["refused","reported claimed-row"]]'

echo "A3: the drop, act mode"
issues p-a3 1
setrow flow_agent.project.p-a3.mode act
ffw_queue_row p-a3 FX-70 queued "$(iso_ago 120)"; ffw_closed_issue fixture-org/p-a3 70
ffw_queue_row p-a3 FX-71 queued "$(iso_ago 120)"; ffw_closed_issue fixture-org/p-a3 71
jq -nc --arg at "$(iso_ago 100)" '[{id: 7101, user: {login: "a-person"}, body: "HOLD: keep this row", created_at: $at}]' > "$T/ffw-gh/p-a3/comments.71.json"
: > "$FFW_WLOG"
run_lane "$H0" run --project p-a3
eq "A3 exactly 1 POST /api/queue/action" "$(grep -c '^POST /api/queue/action 200' "$FFW_WLOG")" 1
eq "A3 the row is failed" "$(SQL "SELECT status FROM build_queue WHERE project='p-a3' AND ticket_key='FX-70'" | jq -r '.[0].status')" failed
has "A3 the stage event carries the fixed reason and the actor" 'DROPPED by flow-agent \(archived ticket\)' "$(SQL "SELECT * FROM stage_events WHERE job_id='queue:p-a3/FX-70'" | jq -c '.')"
has "A3 the actor is flow-agent" 'flow-agent' "$(SQL "SELECT * FROM stage_events WHERE job_id='queue:p-a3/FX-70'" | jq -c '.')"
has "A3 the act line: done after=queue:failed" 'act p-a3 FX-70 code=row_for_archived_ticket action=row_for_archived_ticket outcome=done before=verdict:none,queue:queued,job:0,pr:none after=queue:failed$' "$(actline "$H0" p-a3 FX-70)"
has "HA a closed issue with a person's HOLD comment: still held" 'act p-a3 FX-71 code=row_for_archived_ticket .*outcome=held .*gate=held:hold-comment$' "$(actline "$H0" p-a3 FX-71)"
eq "HA its row is still queued" "$(SQL "SELECT status FROM build_queue WHERE project='p-a3' AND ticket_key='FX-71'" | jq -r '.[0].status')" queued
eq "A3 no spawn: no /api/queue/claim, no fly call" "$(grep -cE '^POST /api/queue/claim|fly' "$FFW_WLOG")" 0
run_lane "$H0" run --project p-a3
eq "A3 a second pass: the row is not live any more, no second drop" "$(grep -c '^POST /api/queue/action' "$FFW_WLOG")" 1
fas_end flow-agent-archived
