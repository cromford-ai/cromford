#!/bin/bash
# tests/flow-agent-blockers.bh-9924-test.sh — BH-9924.6 (#9957): the blockers
# collector, the three blocker rules (waits_behind_green_pr,
# waits_behind_dead_blocker, dependency_not_done_but_on_staging) and the two
# arms, through the real flow_collect/flow_cause and the SHIPPED
# bin/flow-agent.sh, against the fake world (REAL jobs worker, fake gh with PR
# and check-run fixtures, a fake bg_scan_read, a fake launch-fastpath.sh, 0
# network, 0 model calls). Children are queued (the pool skips them), so no
# other rule takes them first.
#
#   O1   a hard blocker in the set, open PR, every check success, no BLOCK: green_pr
#   AB   the same for a blocker NOT in the set (one waiting/state read)
#   N6   one check failure: no      N7  a standing BLOCK: no      NP  a pending check: no
#   NU   the check runs are unreadable: inputs_unreadable
#   SO   a soft edge to a closed blocker: a `link looks wrong` report line, no action
#   O6   a hard blocker open, no job, no PR, no queue row: dead_blocker
#   N8   the blocker has a queued row: no
#   ST   the blocker's PR is merged, the blocker still open: staging (report only)
#   N12  the blocker is closed: none of the three
#   A4   act mode, 7 children behind one green PR: 7 stacked fastpath launches
#        (FASTPATH_STACK_BASE=<head>), 7 outcome done
#   A4D  the launcher declines: refused declined, no done
#   A5   act mode, a dead ready blocker: one untriaged nudge for the BLOCKER and
#        the marker state/dispatch-now/<p>/<BLOCKER> = `<epoch> flow-agent:<KEY>`
#   A5N  the blocker is not ready: a report line, refused reported blocker-not-ready
#   NEV  never: 0 ticket-edges writes, 0 gh writes, 0 merge calls
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/flow-agent-blockers.bh-9924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/fake-flow-world.bh-9924.sh" || exit 1
. "$(dirname "$0")/lib/flow-agent-suite.bh-9924.sh" || exit 1
fas_setup
for p in p-bk p-a4 p-a4d p-a5 p-a5n; do proj "$p"; done
ffw_fake_block "$H0"
# child <p> <n> <parent-n> [kind] — a ready, queued child with one edge.
child() { ffw_seed_ticket "$1" "FX-$2" ready "$(iso_ago 30)" queued; ffw_edge "$1" "$2" "$3" "${4:-hard}"; }
open_unlabeled() {
  jq -nc --argjson n "$2" '{number: $n, state: "open", title: "open", body: "", labels: [], html_url: null}' > "$T/ffw-open-$1-$2.json"
  ffw_gh_path "repos/fixture-org/$1/issues/$2" 200 "$T/ffw-open-$1-$2.json"
}
# open PRs of the repo (the collect.sh list): <p> <n:head>...
open_prs() {
  jq -nc '[$ARGS.positional[] | split(":") | {number: (.[0] | tonumber), head: {ref: .[1]}}]' --args "${@:2}" > "$T/ffw-gh/$1/pulls.1.json"
}

echo "R: the rules, through the real collector"
issues p-bk 11 12 13 14 15 16 17 18 19 20 21 22 101 102 103 104 105 106 107 108
open_prs p-bk 901:ticket/fx-101 902:ticket/fx-102 903:ticket/fx-103 904:ticket/fx-104 905:ticket/fx-105
for b in 101 102 103 104 105; do ffw_seed_ticket p-bk "FX-$b" ready "$(iso_ago 300)"; done
ffw_pr fixture-org/p-bk 901 ticket/fx-101 sha101 green;   child p-bk 11 101
ffw_pr fixture-org/p-bk 902 ticket/fx-102 sha102 red;     child p-bk 12 102
ffw_pr fixture-org/p-bk 903 ticket/fx-103 sha103 green;   child p-bk 13 103; touch "$T/ffw-block.903"
ffw_pr fixture-org/p-bk 904 ticket/fx-104 sha104 pending; child p-bk 14 104
ffw_pr fixture-org/p-bk 905 ticket/fx-105 sha105 green;   child p-bk 15 105
echo '{"message":"boom"}' > "$T/ffw-500.json"; ffw_gh_path "repos/fixture-org/p-bk/commits/sha105/check-runs*" 500 "$T/ffw-500.json"
child p-bk 16 101 soft
child p-bk 17 190 soft; ffw_closed_issue fixture-org/p-bk 190
ffw_seed_ticket p-bk FX-106 ready "$(iso_ago 300)"; child p-bk 18 106
ffw_seed_ticket p-bk FX-107 ready "$(iso_ago 300)" queued; child p-bk 19 107
ffw_seed_ticket p-bk FX-108 ready "$(iso_ago 300)"; child p-bk 20 108
ffw_pr fixture-org/p-bk 908 ticket/fx-108 sha108 merged
child p-bk 21 109; ffw_closed_issue fixture-org/p-bk 109
child p-bk 22 110; open_unlabeled p-bk 110; ffw_seed_ticket p-bk FX-110 ready "$(iso_ago 300)"
ffw_pr fixture-org/p-bk 910 ticket/fx-110 sha110 green
: > "$FFW_WLOG"
C=$(causes "$H0" p-bk)
R="$H0/causes.p-bk.jsonl"
eq "O1 a green PR, no BLOCK: waits_behind_green_pr" "$(code_of FX-11 "$C")" waits_behind_green_pr
eq "O1 the blocker facts" "$(jq -c 'select(.key == "FX-11") | .blockers[0] | [.key, .kind, .state, .in_set, .pr.number, .pr.head, .pr.sha, .pr.state, .pr.checks, .pr.block]' "$R")" \
  '["FX-101","hard","open",true,901,"ticket/fx-101","sha101","open","green",0]'
eq "AB a blocker NOT in the set, open, green: waits_behind_green_pr" "$(code_of FX-22 "$C")" waits_behind_green_pr
eq "AB its facts came from waiting/state and the ticket read" "$(jq -c 'select(.key == "FX-22") | .blockers[0] | [.key, .in_set, .state, .verdict, .verdict_current, .live_job]' "$R")" '["FX-110",false,"open","ready",true,false]'
eq "AB one POST /api/waiting/state for the absent blockers (plus collect.sh's own)" "$(grep -c '^POST /api/waiting/state ' "$FFW_WLOG")" 2
eq "N6 one check failure: not_stalled" "$(code_of FX-12 "$C")" not_stalled
eq "N7 a standing BLOCK: not_stalled" "$(code_of FX-13 "$C")" not_stalled
eq "NP a pending check: not_stalled" "$(code_of FX-14 "$C")" not_stalled
eq "NU the check runs are unreadable: inputs_unreadable" "$(code_of FX-15 "$C")" inputs_unreadable
eq "SO a soft edge (not in the hard set) to a green PR: no match" "$(code_of FX-16 "$C")" not_stalled
has "SO a soft edge to a closed blocker: one report line" ' report p-bk FX-17 link looks wrong: soft edge to closed #190$' "$(cat "$H0/logs/flow-agent.log")"
eq "O6 a dead blocker: waits_behind_dead_blocker" "$(code_of FX-18 "$C")" waits_behind_dead_blocker
eq "N8 the blocker has a queued row: not_stalled" "$(code_of FX-19 "$C")" not_stalled
eq "ST a merged PR, the blocker still open: dependency_not_done_but_on_staging" "$(code_of FX-20 "$C")" dependency_not_done_but_on_staging
eq "N12 a closed blocker: none of the three" "$(code_of FX-21 "$C")" not_stalled
eq "N12 the closed blocker's state is closed" "$(jq -r 'select(.key == "FX-21") | .blockers[0].state' "$R")" closed
run_lane "$H0" run --project p-bk
has "ST log mode: the staging code gets a would row (report only)" 'act p-bk FX-20 code=dependency_not_done_but_on_staging .*outcome=would ' "$(actline "$H0" p-bk FX-20)"

echo "A4: act mode, 7 children behind one green PR"
issues p-a4 1 2 3 4 5 6 7 100
setrow flow_agent.project.p-a4.mode act
ffw_seed_ticket p-a4 FX-100 ready "$(iso_ago 300)"
open_prs p-a4 950:ticket/fx-100
ffw_pr fixture-org/p-a4 950 ticket/fx-100 sha100 green
for i in 1 2 3 4 5 6 7; do child p-a4 "$i" 100; done
: > "$T/ffw-fastpath.log"
run_lane "$H0" run --project p-a4
eq "A4 7 stacked launches" "$(grep -c '^p-a4 [1-7] base=ticket/fx-100 parent=100 pr=https://github.example/fixture-org/p-a4/pull/950$' "$T/ffw-fastpath.log")" 7
eq "A4 7 outcome done after=launched:<head>" "$(grep -cE ' act p-a4 FX-[1-7] code=waits_behind_green_pr .*outcome=done .*after=launched:ticket_fx-100$' "$H0/logs/flow-agent.log")" 7
run_lane "$H0" run --project p-a4
eq "A4 a second pass: the claims hold, no second launch" "$(grep -c '^p-a4 ' "$T/ffw-fastpath.log")" 7
echo "A4D: the launcher declines"
issues p-a4d 1 100
setrow flow_agent.project.p-a4d.mode act
ffw_seed_ticket p-a4d FX-100 ready "$(iso_ago 300)"
open_prs p-a4d 960:ticket/fx-100
ffw_pr fixture-org/p-a4d 960 ticket/fx-100 sha100d green
child p-a4d 1 100
echo 1 > "$T/ffw-fastpath.rc"
run_lane "$H0" run --project p-a4d
rm -f "$T/ffw-fastpath.rc"
has "A4D a decline is refused declined, never done" 'act p-a4d FX-1 code=waits_behind_green_pr .*outcome=refused ' "$(actline "$H0" p-a4d FX-1)"
eq "A4D the detail" "$(actions_of p-a4d | jq -r '.[] | select(.ticket_key == "FX-1") | .detail')" declined

echo "A5: act mode, a dead ready blocker"
issues p-a5 1 200
setrow flow_agent.project.p-a5.mode act
ffw_seed_ticket p-a5 FX-200 ready "$(iso_ago 300)"
child p-a5 1 200
: > "$FFW_WLOG"
run_lane "$H0" run --project p-a5
has "A5 outcome done after=blocker-nudged" 'act p-a5 FX-1 code=waits_behind_dead_blocker .*outcome=done .*after=blocker-nudged$' "$(actline "$H0" p-a5 FX-1)"
eq "A5 the marker file, the cmd-dispatch-issue.sh format" "$(cat "$H0/state/dispatch-now/p-a5/FX-200" 2>/dev/null)" "$NOW flow-agent:FX-1"
EP12=$(printf '%s' "$(iso_ago 30)" | sha256sum | cut -c1-12)
eq "A5 an untriaged wake for the BLOCKER (deduped on the child's episode)" "$(SQL "SELECT key, event, minute FROM wakes WHERE repo='fixture-org/p-a5' AND minute=?" "nudge:flow:200:$EP12" | jq -c '.[0] | [.key, .event]')" '["200","nudge:untriaged"]'
echo "A5N: the blocker is not ready"
issues p-a5n 1 300
setrow flow_agent.project.p-a5n.mode act
ffw_seed_ticket p-a5n FX-300 needs_clarification "$(iso_ago 300)"
child p-a5n 1 300
run_lane "$H0" run --project p-a5n
has "A5N a report line" ' report p-a5n FX-1 waits_behind_dead_blocker blocker FX-300 is not ready \(verdict needs_clarification\): a person decides$' "$(cat "$H0/logs/flow-agent.log")"
eq "A5N refused reported blocker-not-ready, no marker" "$(actions_of p-a5n | jq -r '.[] | select(.ticket_key == "FX-1") | .detail')|$(ls "$H0/state/dispatch-now/p-a5n" 2>/dev/null | wc -l | tr -d ' ')" 'reported blocker-not-ready|0'

echo "NEV: never"
eq "NEV 0 ticket-edges writes" "$(grep -c '^POST /api/ticket-edges' "$FFW_WLOG")" 0
eq "NEV 0 merge calls (gh log and worker log)" "$(cat "$T/ffw-gh.log" "$FFW_WLOG" | grep -ci 'merge')" 0
fas_end flow-agent-blockers
