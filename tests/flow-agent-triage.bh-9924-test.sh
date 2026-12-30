#!/bin/bash
# tests/flow-agent-triage.bh-9924-test.sh — BH-9924.4 (#9957): the comments
# collector, the answered_not_retriaged rule, and the answered_not_retriaged
# and ready_not_queued arms, through the real flow_collect/flow_cause and the
# SHIPPED bin/flow-agent.sh, against the fake world (REAL jobs worker, fake gh,
# fake read/write in-app board, 0 network, 0 model calls).
#
#   O2   a person's comment 5 h after triage: answered_not_retriaged
#   N1   a comment 10 min after triage (under the 20 min stall): no
#   N2   a comment before triage: no
#   N18  the newest comment carries <!-- flow-agent: / <!-- tackler: or is a
#        [bot] author: no (the agent's own output never counts)
#   NV   verdict ready: no; a stale verdict: no
#   NU   the comments read fails: inputs_unreadable
#   A1   in-app board, act mode: exactly 1 POST <base>/x/tickets/<id>/triage,
#        outcome done after=triage:http200
#   S1   the board answers 500: outcome failed, the flow_actions row failed
#   A2   GitHub project, ready_not_queued in act mode: exactly 1 POST
#        /api/wakes/nudge, reason untriaged, dedupe flow:<issue>:<episode12>
#   OBS4 GitHub project, answered_not_retriaged in act mode: one nudge, done
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/flow-agent-triage.bh-9924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/fake-flow-world.bh-9924.sh" || exit 1
. "$(dirname "$0")/lib/flow-agent-suite.bh-9924.sh" || exit 1
fas_setup
for p in p-tr p-a2 p-obs4; do proj "$p"; done
inapp p-a1; inapp p-s1
# nc <p> <KEY> <triaged-min-ago> — a current needs_clarification verdict, not waiting on the client.
nc() { ffw_seed_ticket "$1" "$2" needs_clarification "$(iso_ago "$3")"; }
# comment <p> <n> <author> <min-ago> <body> — one more comment on issue n.
comment() {
  local f="$T/ffw-gh/$1/comments.$2.json"
  [ -f "$f" ] || echo '[]' > "$f"
  jq -c --arg u "$3" --arg at "$(iso_ago "$4")" --arg b "$5" '. + [{id: (7201 + length), user: {login: $u}, body: $b, created_at: $at}]' "$f" > "$f.t" && mv "$f.t" "$f"
}

echo "R: the rule, through the real collector"
issues p-tr 1 2 3 4 5 6 7 8 9
nc p-tr FX-1 360; comment p-tr 1 a-client 60 "Here is the answer."
nc p-tr FX-2 30;  comment p-tr 2 a-client 20 "Answer, 10 min after triage."
nc p-tr FX-3 30;  comment p-tr 3 a-client 90 "An old comment, before triage."
nc p-tr FX-4 360; comment p-tr 4 a-client 300 "The answer."; comment p-tr 4 fixture-bot 60 $'<!-- flow-agent:nudge -->\nnudged'
nc p-tr FX-5 360; comment p-tr 5 harness-app[bot] 60 "A bot status line."
nc p-tr FX-6 360; comment p-tr 6 a-person 60 $'<!-- tackler:triage -->\nquestions'
ffw_seed_ticket p-tr FX-7 needs_clarification "$(iso_ago 360)"
echo '{"message":"boom"}' > "$T/ffw-500.json"; ffw_gh_path "repos/fixture-org/p-tr/issues/7/comments*" 500 "$T/ffw-500.json"
ffw_seed_ticket p-tr FX-8 ready "$(iso_ago 360)" queued; comment p-tr 8 a-client 60 "A comment on a ready ticket."
ffw_sql "INSERT INTO triage_state (project, ticket_key, input_hash, verdict, waiting_on, verdict_hash, triaged_at, updated_at) VALUES ('p-tr','FX-9','h2','needs_clarification','team','h1',?,?)" "$(iso_ago 360)" "$(iso_ago 360)" >/dev/null
comment p-tr 9 a-client 60 "A comment on a stale verdict."
C=$(causes "$H0" p-tr)
eq "O2 a person's comment 5 h after triage: answered_not_retriaged" "$(code_of FX-1 "$C")" answered_not_retriaged
eq "O2 the record carries newest_human_comment_at" "$(jq -r 'select(.key == "FX-1") | .newest_human_comment_at' "$H0/causes.p-tr.jsonl")" "$(iso_ago 60)"
[ "$(code_of FX-2 "$C")" != answered_not_retriaged ] && ok "N1 a comment 10 min after triage: not answered_not_retriaged ($(code_of FX-2 "$C"))" || bad "N1 matched"
[ "$(code_of FX-3 "$C")" != answered_not_retriaged ] && ok "N2 a comment before triage: not answered_not_retriaged" || bad "N2 matched"
eq "N18 a flow-agent marker after the answer: the human answer at 300 min ago decides" "$(jq -r 'select(.key == "FX-4") | .newest_human_comment_at' "$H0/causes.p-tr.jsonl")" "$(iso_ago 300)"
eq "N18 the answer 300 min ago is 60 min after triage: still a match (the marker is not an answer)" "$(code_of FX-4 "$C")" answered_not_retriaged
eq "N18 a [bot] author only: no human comment" "$(jq -r 'select(.key == "FX-5") | .newest_human_comment_at' "$H0/causes.p-tr.jsonl")" null
[ "$(code_of FX-5 "$C")" != answered_not_retriaged ] && ok "N18 a [bot] author: no match" || bad "N18 bot matched"
[ "$(code_of FX-6 "$C")" != answered_not_retriaged ] && ok "N18 a tackler marker: no match" || bad "N18 tackler matched"
eq "NU the comments read fails: inputs_unreadable" "$(code_of FX-7 "$C")" inputs_unreadable
eq "NU the record marks comments unread" "$(jq -c 'select(.key == "FX-7") | [.newest_human_comment_at, (.unread | index("comments") != null)]' "$H0/causes.p-tr.jsonl")" '[null,true]'
eq "NV a ready verdict is not a candidate (no field)" "$(jq -c 'select(.key == "FX-8") | has("newest_human_comment_at")' "$H0/causes.p-tr.jsonl")" false
[ "$(code_of FX-9 "$C")" != answered_not_retriaged ] && ok "NV a stale verdict: no match" || bad "NV stale matched"
OUT=$(FLOW_AGENT_MAX_TICKETS=1 lib "$H0" 'flow_collect p-tr' | jq -c 'select(.key == "FX-2") | [.newest_human_comment_at, (.unread | index("comments") != null)]')
eq "B FLOW_AGENT_MAX_TICKETS=1: a candidate past the bound is null and unread" "$OUT" '[null,true]'

echo "A1: in-app board, act mode"
echo '[{"id":"board-1","keyPrefix":"KT","name":"Product"}]' > "$T/ffw-brw/boards.json"
jq -nc --arg at "$(iso_ago 60)" '[{id:"t-1", number:1, title:"one", status:"todo", triageVerdict:"needs_clarification", waitingOn:"team", updatedAt:$at}]' > "$T/ffw-brw/tickets.json"
jq -nc --arg at "$(iso_ago 60)" '{ticket: {id: "t-1", title: "one", status: "todo"}, comments: [{author: {name: "Client Person"}, body: "Answered.", createdAt: $at}]}' > "$T/ffw-brw/ticket.t-1.json"
setrow flow_agent.project.p-a1.mode act
nc p-a1 KT-1 360
: > "$T/ffw-brw/requests.log"
run_lane "$H0" run --project p-a1
eq "A1 exactly 1 POST <base>/x/tickets/t-1/triage, with the internal bearer" "$(grep -c '^POST /x/tickets/t-1/triage Bearer tok-fixture-p-a1$' "$T/ffw-brw/requests.log")" 1
has "A1 the act line: outcome done after=triage:http200" "act p-a1 KT-1 code=answered_not_retriaged action=answered_not_retriaged outcome=done before=verdict:needs_clarification,queue:none,job:0,pr:none after=triage:http200$" "$(actline "$H0" p-a1 KT-1)"
eq "A1 the row is done" "$(actions_of p-a1 | jq -c '[.[] | [.code, .outcome, .after_state]]')" '[["answered_not_retriaged","done","triage:http200"]]'
run_lane "$H0" run --project p-a1
eq "A1 a second pass: claim 409, no second POST" "$(grep -c '^POST ' "$T/ffw-brw/requests.log")" 1

echo "S1: the board answers 500"
setrow flow_agent.project.p-s1.mode act
nc p-s1 KT-1 360
echo 500 > "$T/ffw-brw/triage.status"
run_lane "$H0" run --project p-s1
rm -f "$T/ffw-brw/triage.status"
has "S1 outcome failed, never a fake done" 'code=answered_not_retriaged .*outcome=failed ' "$(actline "$H0" p-s1 KT-1)"
eq "S1 the row is failed, the detail names the status" "$(actions_of p-s1 | jq -c '[.[] | [.outcome, .detail]]')" '[["failed","triage http500"]]'

echo "A2: GitHub ready_not_queued, act mode"
issues p-a2 5
ffw_seed_ticket p-a2 FX-5 ready "$(iso_ago 30)"
setrow flow_agent.project.p-a2.mode act
: > "$FFW_WLOG"
run_lane "$H0" run --project p-a2
eq "A2 exactly 1 POST /api/wakes/nudge" "$(grep -c '^POST /api/wakes/nudge ' "$FFW_WLOG")" 1
EP12=$(printf '%s' "$(iso_ago 30)" | sha256sum | cut -c1-12)
eq "A2 the wake: repo, issue number, reason untriaged, dedupe flow:<issue>:<episode12>" \
  "$(SQL "SELECT repo, key, event, minute FROM wakes WHERE repo='fixture-org/p-a2'" | jq -c '.[0] | [.repo, .key, .event, .minute]')" \
  "[\"fixture-org/p-a2\",\"5\",\"nudge:untriaged\",\"nudge:flow:5:$EP12\"]"
has "A2 outcome done after=nudged" 'code=ready_not_queued .*outcome=done .*after=nudged$' "$(actline "$H0" p-a2 FX-5)"

echo "OBS4: GitHub answered_not_retriaged, act mode"
issues p-obs4 3
nc p-obs4 FX-3 360; comment p-obs4 3 a-client 60 "The answer."
setrow flow_agent.project.p-obs4.mode act
run_lane "$H0" run --project p-obs4
has "OBS4 the act line: answered_not_retriaged done after=nudged" 'act p-obs4 FX-3 code=answered_not_retriaged action=answered_not_retriaged outcome=done .*after=nudged$' "$(actline "$H0" p-obs4 FX-3)"
has "OBS4 the summary names the code" ' tick p-obs4 mode=act .*codes=answered_not_retriaged:1 actions=1 refused=0' "$(summary "$H0" p-obs4)"
fas_end flow-agent-triage
