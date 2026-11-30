#!/bin/bash
# tests/flow-agent-pr.bh-9924-test.sh — BH-9924.8 (#9958): the PR collector
# (collect.d/pr.sh), the rules pr_conflict and pr_red_same_test_as_main and
# their two arms, through the real flow_collect/flow_cause and the SHIPPED
# bin/flow-agent.sh, against the fake world (the REAL jobs worker on
# node:sqlite with its fix-rounds, pr-attempts and main-red routes, a fake gh
# with PR, files, compare and comment fixtures, 0 network, 0 model calls).
# Each case has its own project and its own ids.
#
#   C1   a dirty PR with 1 shared file: pr_facts, conflict_files, cause pr_conflict
#   C2   pulls/<n> answers 500: pr_facts.unread, the rule is rc 2
#   C3   the jobs worker answers 500: main_red.unread
#   C4   60 open-PR records, FLOW_AGENT_MAX_TICKETS=50: 50 pulls reads, 10 unread
#   R1-R16  the decision tables (plan Failure modes), record fixtures into the rules
#   O7   act mode, a dirty PR: 1 fix round, brief `merge conflict in <file>`, done
#   O7b  the files read fails: the brief says `files unknown`
#   A7   an open Tackler round on the head: done marker-found, still 1 row
#   D1   the re-read says the head moved: refused state-moved, 0 rows
#   D2   a new episode, the round is done: the enqueue answers duplicate
#   D3   the enqueue fails: failed fix-round-enqueue-failed, 0 done rows
#   A8   main red on `test`, the PR head failed on `test`: 1 comment, the marker
#   M1   the marker is already on the PR: 0 posts, done marker-found
#   M2   A8 again on a new episode: the marker holds, 0 new posts
#   D4   the comments read answers 500: refused comments-unread, 0 posts
#   D5   the post answers 422: failed comment-post-failed
#   B0   no network call outside 127.0.0.1, no model call
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/flow-agent-pr.bh-9924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/fake-flow-world.bh-9924.sh" || exit 1
. "$(dirname "$0")/lib/flow-agent-suite.bh-9924.sh" || exit 1
fas_setup
ffw_gh_comment_writable
ffw_fake_box_for "$H0" fixture-box
ffw_fake_agent_call "$H0" -
: > "$T/ffw-agent-call.log"
RULES='. "$HARNESS/bin/lib/flow-agent/rules/pr_conflict.sh"; . "$HARNESS/bin/lib/flow-agent/rules/pr_red_same_test_as_main.sh"'
# rule <code> <record-json> — the rc of flow_rule_<code> on that record.
rule() {
  printf '%s\n' "$2" > "$T/rule.json"
  lib "$H0" "$RULES"'; flow_rule_'"$1"' "$1"; echo $?' "$T/rule.json"
}
# rec <jq-edit> — the base record (an open, dirty PR, main not red) with an edit.
rec() {
  jq -nc "{project: \"p-r\", key: \"FX-1\", repo: \"fixture-org/p-r\", open_pr: {number: 5, head: \"ticket/fx-1\"}, unread: [],
           pr_facts: {number: 5, sha: \"s5\", ref: \"ticket/fx-1\", base: \"main\", url: \"u\", state: \"open\", mergeable_state: \"dirty\",
                      conflict_files: [\"a.sh\"], conflict_files_partial: false, error: null, unread: false},
           main_red: {decision: \"none\", sha: \"\", at: \"\", jobs: [], since: null, run_url: null, unread: false},
           pr_error_unread: false} | $1"
}
gh_posts() { grep -cE -- "-X POST repos/fixture-org/$1/issues/[0-9]+/comments" "$T/ffw-gh.log"; }
rounds() { SQL "SELECT cap_key, status, record_in FROM fix_round_jobs WHERE project=? ORDER BY id" "$1"; }
key12() { printf 'pr_red:%s#%s:%s' "$1" "$2" "$3" | sha256sum | cut -c1-12; }

echo "C: the collector"
proj p-col; issues p-col 1 2
ffw_seed_ticket p-col FX-1 ready "$(iso_ago 30)"; ffw_seed_ticket p-col FX-2 ready "$(iso_ago 30)"
FFW_BASE_FILES="a.sh z.sh" ffw_open_pr fixture-org/p-col 101 ticket/fx-1 sha-col-101-aaaaaaaa dirty a.sh b.sh
ffw_open_pr fixture-org/p-col 102 ticket/fx-2 sha-col-102-bbbbbbbb clean
echo '{"message":"boom"}' > "$T/ffw-500.json"
ffw_gh_path "repos/fixture-org/p-col/pulls/102" 500 "$T/ffw-500.json"
C=$(causes "$H0" p-col); R="$H0/causes.p-col.jsonl"
eq "C1 pr_facts of a dirty PR" "$(jq -c 'select(.key == "FX-1") | .pr_facts | [.number, .sha, .ref, .base, .state, .mergeable_state, .conflict_files, .conflict_files_partial, .unread]' "$R")" \
  '[101,"sha-col-101-aaaaaaaa","ticket/fx-1","main","open","dirty",["a.sh"],false,false]'
eq "C1 flow_cause on the collector's output is pr_conflict" "$(code_of FX-1 "$C")" pr_conflict
eq "C1 main_red is read (no verdict row: none)" "$(jq -c 'select(.key == "FX-1") | .main_red | [.decision, .jobs, .unread]' "$R")" '["none",[],false]'
eq "C2 pulls/<n> answers 500: pr_facts.unread" "$(jq -c 'select(.key == "FX-2") | .pr_facts' "$R")" '{"unread":true}'
eq "C2 the rule on that record is rc 2" "$(rule pr_conflict "$(jq -c 'select(.key == "FX-2")' "$R")")" 2
eq "C2 and the ticket is inputs_unreadable" "$(code_of FX-2 "$C")" inputs_unreadable
jq -c 'select(.key == "FX-1") | del(.pr_facts, .main_red, .pr_error_unread)' "$R" > "$T/c3.jsonl"
JOBS_URL="$(ffw_stub_http 500)" lib "$H0" '. "$HARNESS/bin/lib/flow-agent/collect.d/pr.sh"; flow_collect_pr "$1"; echo "rc=$?" > "$1.rc"' "$T/c3.jsonl"
eq "C3 /api/main-red answers 500: main_red.unread, the collector rc 0" "$(jq -c '.main_red.unread' "$T/c3.jsonl")|$(cat "$T/c3.jsonl.rc")" 'true|rc=0'
eq "C3 the red rule on it is rc 2" "$(rule pr_red_same_test_as_main "$(cat "$T/c3.jsonl")")" 2
jq -nc '{number: 1, state: "open", mergeable_state: "clean", head: {ref: "x", sha: "sha-c4"}, base: {ref: "main"}}' > "$T/c4.json"
ffw_gh_path "repos/fixture-org/p-c4/pulls/*" 200 "$T/c4.json"
: > "$T/c4.jsonl"
for i in $(seq 1 60); do
  jq -nc --argjson n "$((400 + i))" '{project: "p-c4", key: ("FX-" + ($n | tostring)), repo: "fixture-org/p-c4", open_pr: {number: $n, head: "h"}, unread: []}' >> "$T/c4.jsonl"
done
: > "$T/ffw-gh.log"
FLOW_AGENT_MAX_TICKETS=50 lib "$H0" '. "$HARNESS/bin/lib/flow-agent/collect.d/pr.sh"; flow_collect_pr "$1"' "$T/c4.jsonl"
eq "C4 50 pulls reads" "$(grep -cE 'repos/fixture-org/p-c4/pulls/[0-9]+( |$)' "$T/ffw-gh.log")" 50
eq "C4 10 records have pr_facts.unread" "$(jq -s '[.[] | select(.pr_facts.unread == true)] | length' "$T/c4.jsonl")" 10

echo "R: the decision tables"
eq "R1 open, dirty: match" "$(rule pr_conflict "$(rec .)")" 0
eq "R2 dirty, files unknown: match" "$(rule pr_conflict "$(rec '.pr_facts.conflict_files = null')")" 0
eq "R3 (N9) unknown: no match" "$(rule pr_conflict "$(rec '.pr_facts.mergeable_state = "unknown"')")" 1
eq "R4 (N9) blocked: no match" "$(rule pr_conflict "$(rec '.pr_facts.mergeable_state = "blocked"')")" 1
eq "R5 (N9) behind: no match" "$(rule pr_conflict "$(rec '.pr_facts.mergeable_state = "behind"')")" 1
for s in clean unstable draft has_hooks; do
  eq "R6 $s: no match" "$(rule pr_conflict "$(rec ".pr_facts.mergeable_state = \"$s\"")")" 1
done
eq "R6 mergeable_state null: no match" "$(rule pr_conflict "$(rec '.pr_facts.mergeable_state = null')")" 1
eq "R6 a closed PR, dirty: no match" "$(rule pr_conflict "$(rec '.pr_facts.state = "closed"')")" 1
eq "R7 no open PR, pr read: no match" "$(rule pr_conflict "$(rec '.open_pr = null | del(.pr_facts)')")" 1
eq "R7 no open PR, the PR list unread: no match (tracer D13: normal flow stays readable)" "$(rule pr_conflict "$(rec '.open_pr = null | del(.pr_facts) | .unread = ["pr"]')")" 1
eq "R8 an open PR, pr in unread (the PR collector failed): rc 2" "$(rule pr_conflict "$(rec '.unread = ["pr"]')")" 2
eq "R8 pulls read failed: rc 2" "$(rule pr_conflict "$(rec '.pr_facts = {unread: true}')")" 2
RED='.pr_facts.mergeable_state = "clean" | .main_red = {decision: "red", sha: "m1", at: "t", jobs: ["test"], since: "s", run_url: "u", unread: false} | .pr_facts.error = {job: "test", error: "boom"}'
eq "R9 red, main job test, PR job test: match" "$(rule pr_red_same_test_as_main "$(rec "$RED")")" 0
eq "R10 main jobs lint and test, PR job test: match" "$(rule pr_red_same_test_as_main "$(rec "$RED | .main_red.jobs = [\"lint\", \"test\"]")")" 0
eq "R11 (N10) main test, PR lint: no match" "$(rule pr_red_same_test_as_main "$(rec "$RED | .pr_facts.error.job = \"lint\"")")" 1
eq "R12 (N10) main test, PR test-e2e (a prefix): no match" "$(rule pr_red_same_test_as_main "$(rec "$RED | .pr_facts.error.job = \"test-e2e\"")")" 1
eq "R13 (N11) verdict green, the same job: no match" "$(rule pr_red_same_test_as_main "$(rec "$RED | .main_red.decision = \"green\"")")" 1
eq "R14 (N11) verdict none: no match" "$(rule pr_red_same_test_as_main "$(rec "$RED | .main_red.decision = \"none\"")")" 1
eq "R15 red, no pr_errors row for the head: no match" "$(rule pr_red_same_test_as_main "$(rec "$RED | .pr_facts.error = null")")" 1
eq "R15 red, the live freeze names no job: no match" "$(rule pr_red_same_test_as_main "$(rec "$RED | .main_red.jobs = []")")" 1
eq "R16 a main-red read failed: rc 2" "$(rule pr_red_same_test_as_main "$(rec "$RED | .main_red.unread = true")")" 2
eq "R16 the pr_errors read was partial: rc 2" "$(rule pr_red_same_test_as_main "$(rec "$RED | .pr_error_unread = true")")" 2
eq "R16 an open PR, pr in unread: rc 2" "$(rule pr_red_same_test_as_main "$(rec "$RED | .unread = [\"pr\"]")")" 2
eq "R16 no open PR, pr read: no match" "$(rule pr_red_same_test_as_main "$(rec '.open_pr = null | del(.pr_facts, .main_red)')")" 1

echo "O7: act mode, a dirty PR"
proj p-o7; issues p-o7 1; setrow flow_agent.project.p-o7.mode act
ffw_seed_ticket p-o7 FX-1 ready "$(iso_ago 30)"
FFW_BASE_FILES="lib/x.sh" ffw_open_pr fixture-org/p-o7 11 ticket/fx-1 sha-o7-0000000011 dirty lib/x.sh README.md
run_lane "$H0" run --project p-o7
RO=$(rounds p-o7)
eq "O7 1 fix_round_jobs row on the flow key" "$(jq -c '[.[] | [.cap_key, .status]]' <<<"$RO")" '[["flow-11-sha-o7-00000-pr_conflict","queued"]]'
eq "O7 record_in holds the brief" "$(jq -r '.[0].record_in | fromjson | .flow | [.code, .brief, .pr, .head] | @tsv' <<<"$RO")" "$(printf 'pr_conflict\tmerge conflict in lib/x.sh\t11\tsha-o7-0000000011')"
has "O7 the log: code=pr_conflict outcome=done after=round:<id>" 'act p-o7 FX-1 code=pr_conflict .*outcome=done .*after=round:[0-9]+$' "$(actline "$H0" p-o7 FX-1)"
eq "O7 1 pr_attempts row of kind fixround on the head" "$(SQL "SELECT COUNT(*) AS n FROM pr_attempts WHERE repo='fixture-org/p-o7' AND number=11 AND kind='fixround' AND sha='sha-o7-0000000011'" | jq -r '.[0].n')" 1
eq "O7 the detail" "$(actions_of p-o7 | jq -r '.[0].detail')" "queued $(jq -r '.[0].id // empty' <<<"$(SQL "SELECT id FROM fix_round_jobs WHERE project='p-o7'")")"

echo "O7b: the files read fails"
proj p-o7b; issues p-o7b 1; setrow flow_agent.project.p-o7b.mode act
ffw_seed_ticket p-o7b FX-1 ready "$(iso_ago 30)"
ffw_open_pr fixture-org/p-o7b 12 ticket/fx-1 sha-o7b-000000012 dirty a.sh
ffw_gh_path "repos/fixture-org/p-o7b/pulls/12/files*" 500 "$T/ffw-500.json"
run_lane "$H0" run --project p-o7b
eq "O7b the brief says files unknown" "$(rounds p-o7b | jq -r '.[0].record_in | fromjson | .flow.brief')" 'merge conflict in files unknown'

echo "A7: an open Tackler round on the head"
proj p-a7; issues p-a7 1; setrow flow_agent.project.p-a7.mode act
ffw_seed_ticket p-a7 FX-1 ready "$(iso_ago 30)"
ffw_open_pr fixture-org/p-a7 13 ticket/fx-1 sha-a7-0000000013 dirty a.sh
ffw_sql "INSERT INTO fix_round_jobs (project, cap_key, box, args, status, enqueued_at, updated_at) VALUES ('p-a7','unblock-13-sha-a7-00000-U14','fixture-box','[]','queued',?,?)" "$FFW_NOW_ISO" "$FFW_NOW_ISO" >/dev/null
run_lane "$H0" run --project p-a7
eq "A7 done, marker-found <cap_key>" "$(actions_of p-a7 | jq -c '[.[] | [.outcome, .detail]]')" '[["done","marker-found unblock-13-sha-a7-00000-U14"]]'
eq "A7 still 1 row" "$(rounds p-a7 | jq length)" 1

echo "D1: the head moved"
proj p-d1; issues p-d1 1
ffw_open_pr fixture-org/p-d1 14 ticket/fx-1 sha-d1-new00000014 dirty a.sh
rec '.project = "p-d1" | .repo = "fixture-org/p-d1" | .open_pr.number = 14 | .pr_facts.number = 14 | .pr_facts.sha = "sha-d1-old00000014"' > "$T/d1.json"
OUT=$(lib "$H0" '. "$HARNESS/bin/lib/flow-agent/arms/pr_conflict.sh"; flow_arm_pr_conflict "$1"; echo "rc=$?"' "$T/d1.json")
eq "D1 refused state-moved, rc 3" "$OUT" $'state-moved\nrc=3'
eq "D1 0 rows" "$(rounds p-d1 | jq length)" 0

echo "D2: a new episode, the round is done"
ffw_sql "UPDATE fix_round_jobs SET status='done' WHERE project='p-o7'" >/dev/null
ffw_sql "UPDATE triage_state SET triaged_at=? WHERE project='p-o7' AND ticket_key='FX-1'" "$(iso_ago 29)" >/dev/null
run_lane "$H0" run --project p-o7
eq "D2 done, marker-found duplicate" "$(actions_of p-o7 | jq -c '[.[] | [.outcome, .detail]] | .[1]')" '["done","marker-found duplicate"]'
eq "D2 still 1 row" "$(rounds p-o7 | jq length)" 1

echo "D3: the enqueue fails"
proj p-d3; issues p-d3 1; setrow flow_agent.project.p-d3.mode act
HD3=$(clone hd3); ffw_fake_box_for "$HD3" 'bad/box'
ffw_seed_ticket p-d3 FX-1 ready "$(iso_ago 30)"
ffw_open_pr fixture-org/p-d3 15 ticket/fx-1 sha-d3-0000000015 dirty a.sh
run_lane "$HD3" run --project p-d3
eq "D3 failed fix-round-enqueue-failed" "$(actions_of p-d3 | jq -c '[.[] | [.outcome, .detail]]')" '[["failed","fix-round-enqueue-failed"]]'
eq "D3 0 done rows for the ticket, 0 rounds" "$(SQL "SELECT COUNT(*) AS n FROM flow_actions WHERE project='p-d3' AND outcome='done'" | jq -r '.[0].n')|$(rounds p-d3 | jq length)" '0|0'

echo "A8: main red on the PR's own job"
proj p-a8; issues p-a8 1; setrow flow_agent.project.p-a8.mode act
ffw_seed_ticket p-a8 FX-1 ready "$(iso_ago 30)"
ffw_open_pr fixture-org/p-a8 21 ticket/fx-1 sha-a8-0000000021 clean
ffw_main_red fixture-org/p-a8 red test mainsha-a8-777777777
ffw_pr_error fixture-org/p-a8 sha-a8-0000000021 test "Error: expected 2, got 3"
K8=$(key12 fixture-org/p-a8 21 sha-a8-0000000021)
: > "$T/ffw-gh.log"
run_lane "$H0" run --project p-a8
has "A8 the act line: code=pr_red_same_test_as_main outcome=done" "act p-a8 FX-1 code=pr_red_same_test_as_main .*outcome=done .*after=comment:$K8\$" "$(actline "$H0" p-a8 FX-1)"
eq "A8 1 POST to issues/21/comments" "$(gh_posts p-a8)" 1
B=$(jq -r '.[-1].body' "$T/ffw-gh/p-a8/comments.21.json")
has "A8 the body names the job" 'the job `test`' "$B"
has "A8 the body names the PR error" 'Error: expected 2, got 3' "$B"
has "A8 the body names the red main sha (12)" 'Main is red at mainsha-a8-7 since ' "$B"
has "A8 the body names the main run" 'https://github.example/fixture-org/p-a8/actions/runs/77' "$B"
has "A8 the marker is the last line" "<!-- flow-agent:$K8 -->\$" "$B"
eq "A8 0 label, merge or PATCH calls" "$(grep -cE -- '/labels|/merge|-X (PATCH|PUT|DELETE)' "$T/ffw-gh.log")" 0
eq "A8 detail posted <key12>" "$(actions_of p-a8 | jq -r '.[0].detail')" "posted $K8"

echo "M2: a new episode, the marker holds"
ffw_sql "UPDATE triage_state SET triaged_at=? WHERE project='p-a8' AND ticket_key='FX-1'" "$(iso_ago 29)" >/dev/null
run_lane "$H0" run --project p-a8
eq "M2 2 flow_actions rows, the second done marker-found" "$(actions_of p-a8 | jq -c '[.[] | [.outcome, .detail]] | [length, .[1]]')" '[2,["done","marker-found"]]'
eq "M2 still 1 POST" "$(gh_posts p-a8)" 1

echo "M1: the marker is already on the PR"
proj p-m1; issues p-m1 1; setrow flow_agent.project.p-m1.mode act
ffw_seed_ticket p-m1 FX-1 ready "$(iso_ago 30)"
ffw_open_pr fixture-org/p-m1 22 ticket/fx-1 sha-m1-0000000022 clean
ffw_main_red fixture-org/p-m1 red test mainsha-m1-77777777
ffw_pr_error fixture-org/p-m1 sha-m1-0000000022 test "boom"
jq -nc --arg m "<!-- flow-agent:$(key12 fixture-org/p-m1 22 sha-m1-0000000022) -->" '[{id: 1, body: "old note"}, {id: 2, body: ("earlier\n" + $m)}]' > "$T/ffw-gh/p-m1/comments.22.json"
run_lane "$H0" run --project p-m1
eq "M1 done marker-found" "$(actions_of p-m1 | jq -c '[.[] | [.outcome, .detail]]')" '[["done","marker-found"]]'
eq "M1 0 POST" "$(gh_posts p-m1)" 0

echo "D4: the comments read fails"
proj p-d4; issues p-d4 1; setrow flow_agent.project.p-d4.mode act
ffw_seed_ticket p-d4 FX-1 ready "$(iso_ago 30)"
ffw_open_pr fixture-org/p-d4 23 ticket/fx-1 sha-d4-0000000023 clean
ffw_main_red fixture-org/p-d4 red test mainsha-d4-77777777
ffw_pr_error fixture-org/p-d4 sha-d4-0000000023 test "boom"
ffw_gh_path "repos/fixture-org/p-d4/issues/23/comments*" 500 "$T/ffw-500.json"
run_lane "$H0" run --project p-d4
eq "D4 refused comments-unread" "$(actions_of p-d4 | jq -c '[.[] | [.outcome, .detail]]')" '[["refused","comments-unread"]]'
eq "D4 0 POST" "$(gh_posts p-d4)" 0

echo "D5: the post fails"
proj p-d5; issues p-d5 1; setrow flow_agent.project.p-d5.mode act
ffw_seed_ticket p-d5 FX-1 ready "$(iso_ago 30)"
ffw_open_pr fixture-org/p-d5 24 ticket/fx-1 sha-d5-0000000024 clean
ffw_main_red fixture-org/p-d5 red test mainsha-d5-77777777
ffw_pr_error fixture-org/p-d5 sha-d5-0000000024 test "boom"
echo 422 > "$T/ffw-gh/p-d5/comments.24.post-status"
run_lane "$H0" run --project p-d5
eq "D5 failed comment-post-failed" "$(actions_of p-d5 | jq -c '[.[] | [.outcome, .detail]]')" '[["failed","comment-post-failed"]]'

echo "B0"
eq "B0 no network call outside 127.0.0.1" "$(cat "$T/ffw-net.log")" ""
eq "B0 no model call (PATH stubs and the fake agent-call.sh)" "$(cat "$T/ffw-model.log" "$T/ffw-agent-call.log")" ""
echo "flow-agent-pr: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
