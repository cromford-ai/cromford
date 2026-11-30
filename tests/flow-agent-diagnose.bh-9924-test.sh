#!/bin/bash
# tests/flow-agent-diagnose.bh-9924-test.sh — BH-9924.9 (#9958): flow_diagnose,
# the unknown-cause diagnosis, through the SHIPPED bin/flow-agent.sh against
# the fake world (the REAL jobs worker on node:sqlite, a fake agent-call.sh
# that answers from a file and records whether the claim row existed at call
# time, the fake lane-alert.sh, 0 network, 0 real model calls). Each case has
# its own project.
#
#   U4   no model route: 0 calls, the fallback text, model_calls=0 answer=no-route
#   U1   a route and a valid answer: 1 call AFTER the claim, 1 warn message
#        flow-unknown-<dk12>, 1 row unknown/escalated `reported model_calls=1
#        answer=ok`, log outcome=reported; 0 gh writes, 0 queue rows, 0 edges
#   U2   the second run: claim 409, 0 calls, 0 messages, log outcome=already
#   U3   an empty answer: answer=empty; no Action: line: answer=invalid; both
#        model_calls=1 and the fallback text
#   U5   agent-call rc 75 (refused before the spend): model_calls=0 answer=gate-refused
#   U6   a token in the answer is <redacted> in the message
#   E1   lane-alert rc 1: the row is failed, log outcome=failed
#   B1   60 unknown tickets in one pass: 5 calls, 5 messages, 55 deferred, 5 rows
#   B0   no network call outside 127.0.0.1, no PATH model call
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/flow-agent-diagnose.bh-9924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/fake-flow-world.bh-9924.sh" || exit 1
. "$(dirname "$0")/lib/flow-agent-suite.bh-9924.sh" || exit 1
fas_setup
: > "$T/ffw-agent-call.log"
# The lane reads its prompt from <root>/catalog/prompts (the closure copies bin/ only).
mkdir -p "$H0/catalog/prompts" && cp "$REPO/catalog/prompts/flow-diagnose.md" "$H0/catalog/prompts/"
# unknown <p> <n...> — ready tickets whose queue row is done, waiting 25 min:
# no cause rule matches them, so their code is unknown.
unknown() { local n; proj "$1"; issues "$1" "${@:2}"; for n in "${@:2}"; do ffw_seed_ticket "$1" "FX-$n" ready "$(iso_ago 25)" done; done; }
calls() { grep -c " $1 " "$T/ffw-agent-call.log"; }
alerts() { grep -cE "^--severity warn --id flow-unknown-[0-9a-f]{12} flow-agent FX-[0-9]+ on $1: " "$T/ffw-alert.log"; }
alert_of() { grep -E " flow-agent FX-[0-9]+ on $1: " "$T/ffw-alert.log" | tail -1; }
diag() { grep -E " diagnose $1 " "$H0/logs/flow-agent.log" | tail -1; }
unk_rows() { SQL "SELECT outcome, detail, action, decision_key FROM flow_actions WHERE project=? AND code='unknown' ORDER BY id" "$1"; }
dk_of() { # dk_of <p> <KEY> <minutes-ago> — sha256(unknown:p:KEY:sha256(ep|state|unread))
  local fp
  fp=$(printf '%s|%s|' "$(iso_ago "$3")" 'verdict:ready,queue:done,job:0,pr:none' | sha256sum | cut -d' ' -f1)
  printf 'unknown:%s:%s:%s' "$1" "$2" "$fp" | sha256sum | cut -d' ' -f1
}
printf 'Cause: the build finished and the ticket stayed open.\nEvidence: queue: done, verdict: ready.\nAction: we close the ticket or file the follow-up.\n' > "$T/ans-ok.txt"

echo "U4: no model route"
ffw_model_route flow.diagnose -
unknown p-u4 1
ffw_fake_agent_call "$H0" "$T/ans-ok.txt"
run_lane "$H0" run --project p-u4
eq "U4 0 agent-call lines" "$(calls p-u4)" 0
eq "U4 1 message" "$(alerts p-u4)" 1
has "U4 the fallback text" 'FX-1 on p-u4: Cause: unknown\. Evidence: state verdict:ready,queue:done,job:0,pr:none, episode .*, unread none, waited 25 min\. Action: look at the ticket\.$' "$(alert_of p-u4)"
eq "U4 the row" "$(unk_rows p-u4 | jq -c '[.[] | [.outcome, .detail]]')" '[["escalated","reported model_calls=0 answer=no-route"]]'

ffw_model_route flow.diagnose fixture-model
echo "U1: a route and a valid answer"
unknown p-u1 1
: > "$FFW_WLOG"; : > "$T/ffw-gh.log"
run_lane "$H0" run --project p-u1
DK=$(dk_of p-u1 FX-1 25)
eq "U1 1 agent-call line" "$(calls p-u1)" 1
has "U1 the call: stage, project, model, timeout, fp, lane, no tools" "^flow-diagnose p-u1 fixture-model 120 .* @.* fp=flow-diagnose:$DK lane=flow-agent notools=1 " "$(grep ' p-u1 ' "$T/ffw-agent-call.log")"
has "U1 the claim row existed (outcome claimed) when the model was called" ' claimed=1$' "$(grep ' p-u1 ' "$T/ffw-agent-call.log")"
P1=$(grep -l '"key":"FX-1","id"' "$T"/ffw-agent-prompt.*.txt 2>/dev/null | head -1)
has "U1 the prompt: the catalog prompt, then the record in an UNTRUSTED fence" '^UNTRUSTED>>>$' "$(cat "$P1" 2>/dev/null)"
has "U1 the prompt names the three-line answer" '^Action: <one sentence' "$(cat "$P1" 2>/dev/null)"
eq "U1 1 message" "$(alerts p-u1)" 1
eq "U1 the message id is flow-unknown-<dk12>" "$(alert_of p-u1 | awk '{print $4}')" "flow-unknown-${DK:0:12}"
has "U1 the message is the answer, one line" 'FX-1 on p-u1: Cause: the build finished and the ticket stayed open\. Evidence: queue: done, verdict: ready\. Action: we close the ticket or file the follow-up\.$' "$(alert_of p-u1)"
eq "U1 1 row: unknown, diagnose, escalated, reported model_calls=1 answer=ok, on the key" "$(unk_rows p-u1 | jq -c '[.[] | [.outcome, .detail, .action, .decision_key]]')" "[[\"escalated\",\"reported model_calls=1 answer=ok\",\"diagnose\",\"$DK\"]]"
has "U1 the log line" " diagnose p-u1 FX-1 outcome=reported model_calls=1 answer=ok$" "$(diag p-u1)"
eq "U1 0 gh writes" "$(grep -cE -- '-X (POST|PATCH|PUT|DELETE)' "$T/ffw-gh.log")" 0
eq "U1 the build_queue holds only the seeded row" "$(SQL "SELECT COUNT(*) AS n FROM build_queue WHERE project='p-u1'" | jq -r '.[0].n')" 1
eq "U1 ticket_edges is unchanged (0 rows)" "$(SQL "SELECT COUNT(*) AS n FROM ticket_edges" | jq -r '.[0].n')" 0
eq "U1 no queue or edge write in the worker log" "$(grep -cE '^(POST|PUT) /api/(queue|ticket-edges|build-queue)' "$FFW_WLOG")" 0

echo "U2: the second run"
run_lane "$H0" run --project p-u1
eq "U2 0 new agent-call lines, 0 new messages" "$(calls p-u1)|$(alerts p-u1)" '1|1'
has "U2 log outcome=already" " diagnose p-u1 FX-1 outcome=already$" "$(diag p-u1)"
eq "U2 still 1 row" "$(unk_rows p-u1 | jq length)" 1

echo "U3: an empty and an invalid answer"
unknown p-u3 1
ffw_fake_agent_call "$H0" -
run_lane "$H0" run --project p-u3
has "U3 empty: the fallback text" 'FX-1 on p-u3: Cause: unknown\..* Action: look at the ticket\.$' "$(alert_of p-u3)"
eq "U3 empty: billed and terminal" "$(unk_rows p-u3 | jq -r '.[0].detail')|$(calls p-u3)" 'reported model_calls=1 answer=empty|1'
unknown p-u3i 1
printf 'Cause: something.\nEvidence: the record.\n' > "$T/ans-noaction.txt"
ffw_fake_agent_call "$H0" "$T/ans-noaction.txt"
run_lane "$H0" run --project p-u3i
eq "U3 no Action: line: invalid" "$(unk_rows p-u3i | jq -r '.[0].detail')" 'reported model_calls=1 answer=invalid'
has "U3 invalid: the fallback text" 'FX-1 on p-u3i: Cause: unknown\..* Action: look at the ticket\.$' "$(alert_of p-u3i)"

echo "U5: refused before the spend"
unknown p-u5 1
ffw_fake_agent_call "$H0" "$T/ans-ok.txt" 75
run_lane "$H0" run --project p-u5
eq "U5 model_calls=0 answer=gate-refused" "$(unk_rows p-u5 | jq -r '.[0].detail')" 'reported model_calls=0 answer=gate-refused'
has "U5 the fallback text" 'Action: look at the ticket\.$' "$(alert_of p-u5)"

echo "U6: a token in the answer"
unknown p-u6 1
TOKN="GITHUB_$(printf 'TO%s' KEN)"; TOKV="abc$((100 + 23))"   # built at run time, so no literal secret shape sits in the file
printf 'Cause: a bad env.\nEvidence: %s=%s in the record.\nAction: we rotate it.\n' "$TOKN" "$TOKV" > "$T/ans-tok.txt"
ffw_fake_agent_call "$H0" "$T/ans-tok.txt"
run_lane "$H0" run --project p-u6
has "U6 the message holds <redacted>" "$TOKN=<redacted>" "$(alert_of p-u6)"
hasnt "U6 the message does not hold the value" "$TOKV" "$(alert_of p-u6)"

echo "E1: lane-alert fails"
unknown p-e1 1
ffw_fake_agent_call "$H0" "$T/ans-ok.txt"
echo 1 > "$T/ffw-alert.rc"
run_lane "$H0" run --project p-e1
rm -f "$T/ffw-alert.rc"
eq "E1 the row is failed" "$(unk_rows p-e1 | jq -c '[.[] | [.outcome, .detail]]')" '[["failed","lane-alert rc=1 model_calls=1"]]'
has "E1 log outcome=failed" " diagnose p-e1 FX-1 outcome=failed model_calls=1 answer=ok$" "$(diag p-e1)"

echo "B1: 60 unknown tickets in one pass"
unknown p-b1 $(seq 1 60)
run_lane "$H0" run --project p-b1
eq "B1 5 agent-call lines" "$(calls p-b1)" 5
eq "B1 5 messages" "$(alerts p-b1)" 5
eq "B1 55 deferred lines" "$(grep -cE ' diagnose p-b1 FX-[0-9]+ outcome=deferred$' "$H0/logs/flow-agent.log")" 55
eq "B1 5 flow_actions rows with code unknown (the deferred are not claimed)" "$(unk_rows p-b1 | jq length)" 5

echo "B0"
eq "B0 no network call outside 127.0.0.1" "$(cat "$T/ffw-net.log")" ""
eq "B0 no PATH model call (claude, agent-call)" "$(cat "$T/ffw-model.log")" ""
echo "flow-agent-diagnose: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
