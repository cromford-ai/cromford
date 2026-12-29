#!/bin/bash
# hub-load: installs the real bin/staff/mr-red*.sh into a scratch harness and runs it end to end there, as the staff runner ships
# tests/staff-mr-red-fix-tickets.bh-9541-test.sh — BH-9541 (BH-9532.2): Mr Red's fix levers on red
# approved PRs: big payloads, a failed act of the hub, and when the main ticket
# is filed.
# Every case runs bin/staff/mr-red.sh tick, and its lane row through the real
# bin/project-lane-run.sh, in the scratch harness of tests/lib/mr-red-fix.bh-9541.sh
# (its header says what is real, what is a fake and why no case reaches a
# non-local host).
#
# TEST-CHANGE (BH-9541): these cases moved here, unchanged, from
# the first file of the suite, staff-mr-red-fix (one file was too slow for the merge queue).
#
#   many-runs        a PR with 40 and with 90 more failed runs is fixed; so is
#                    one that waits in its row, and one that is offered again
#   act-failed       a hub act that failed after a skipped lever is tried again
#   long-evidence    too much evidence for one row: the pushed fix is still done
#   declined-no-ticket, main-ticket-dedupe, file-cap   when the issue is filed
#   exit-paths       every work outcome that these cases reach, and no other
#   net-budget       0 non-local URLs
#
# Run from anywhere: tests/staff-mr-red-fix-tickets.bh-9541-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
# The files under test, which the setup installs with their libs, and its fixtures. The
# impact map reads a suite's own text to find the changes that must run it, so they are
# named here and not in the setup.
LANE_FILES=("$REPO_DIR/bin/jobs-client.sh" "$REPO_DIR"/bin/staff/mr-red*.sh "$REPO_DIR"/bin/staff/mr-red-collect.d/*.sh \
  "$REPO_DIR"/bin/staff/mr-red.d/*.sh "$REPO_DIR/bin/lib/mr-red-fix.sh" "$REPO_DIR/bin/lib/plan-diff-bind.sh" \
  "$REPO_DIR/bin/project-lane-run.sh" "$REPO_DIR/bin/fleet-conf.sh")
FIX_PROMPT="$REPO_DIR/prompts/staff/mr-red-fix.md"
FX0="$REPO_DIR/tests/fixtures/mr-red/pr-red"
PDBFX="$REPO_DIR/tests/fixtures/mr-red/plan-diff-bind"
FRAG="$REPO_DIR/worker/jobs/schema.d/202612282341-bh-9541-mr-red-fix-route.sql"
# shellcheck source=tests/lib/mr-red-fix.bh-9541.sh
. "$(dirname "$0")/lib/mr-red-fix.bh-9541.sh" || exit 1

# --- many-runs (BH-9541 review) ------------------------------------------------------------------------------------------------------------------------
# many <n> <sha> <count> — the red run of PR <n> first, then <count> more failed runs, each with a log.
many() {
  local i k; k=$(fxkey "repos/$SLUG/actions/jobs/JOBID/logs")
  runs "$2" "$(run "${1}1" "$CHK" | jq -c --arg n "$1" --argjson c "$3" '., (. as $r | range(1; $c + 1) as $i | "\($n)\(100 + $i)" as $id | $r
    | .id = ($id | tonumber) | .name = "zz e2e / playwright (chromium, shard \($i) of \($c))" | .conclusion = (if $i % 2 == 0 then "cancelled" else "failure" end)
    | .details_url = "https://github.com/example-org/cromford/actions/runs/\(.id + 500000)/job/\($id)" | .html_url = .details_url)')"
  for i in $(seq 1 "$3"); do echo "2026-11-28T11:00:00.0000000Z nothing to read here" > "$GH_FX/${k/JOBID/$1$((100 + i))}.txt"; done
}
args1() { jget "SELECT args_json FROM lane_runs WHERE lane='mr-red' ORDER BY id DESC LIMIT 1" | jq -c '.[0].args_json | fromjson | .[2] | fromjson'; }
cf_case many-code 9781 bug_setup; many 9781 "$S" 40; agent fixer "$FIXER"
tick
eq "many-runs: codefix: 41 failed runs: dispatched, each run in the payload" "$(lrows codefix) $(args1 | jq '.failed_runs | length')" "codefix dispatched - 41"
work_all
eq "many-runs: codefix: fixed and pushed" "$(row codefix | jq -r '"\(.state) \(.verified_red_at != null) \(.verified_green_at != null)"') $(nagent) $(pushes)" "done true true 1 1"
RESET many-mech
RK=$((RK + 1)); B="ticket/bh-9782-r$RK"; S=$(branch "$B" at4_setup); pr 9782 "$B" "$S"; many 9782 "$S" 40; joblog 97821 "$L_PB"
tick; work_all
eq "many-runs: mechanical: 41 failed runs: done, 1 push" "$(lrows mechanical) $(pushes)" "mech:plan-bind done - 1"
cf_case many-90 9783 bug_setup; many 9783 "$S" 90; agent fixer "$FIXER"
tick; P=$(row codefix | jq -c .evidence.payload)
eq "many-runs: 91 failed runs: over the argument limit, the payload is in the row" "$(lrows codefix) $(args1 | jq -r .payload_in_row)" "codefix dispatched - true"
eq "many-runs: 91 failed runs: the payload has 60 of them and 60 checks, and says 91" "$(jq -r '"\(.failed_runs | length) \(.checks | length) \(.checks_total)"' <<<"$P") $(row codefix | jq '.evidence.checks | length')" "60 60 91 91"
work_all
eq "many-runs: 91 failed runs: done, 1 push" "$(row codefix | jq -r .state) $(pushes)" "done 1"
"$H/bin/staff/mr-red.sh" work "$(args1)" >> "$T/work.out" 2>&1
eq "many-runs: the lane row again: the row is closed, nothing more" "$? $(nagent) $(pushes) $(row codefix | jq -r .state)" "0 1 1 done"
cf_case few-runs 9784 bug_setup; tick
eq "many-runs: a small payload rides in the argument" "$(args1 | jq -c '[.payload_in_row, .failed_runs, .checks_total]') $(row codefix | jq -c .evidence.payload)" '[null,[{"id":97841,"conclusion":"failure"}],null] null'
# Two such PRs in one tick: the second waits in its row. The run dies: it is offered again.
RESET many-queue; agent fixer "$FIXER"
for n in 9785 9786; do RK=$((RK + 1)); B="ticket/bh-$n-r$RK"; S=$(branch "$B" bug_setup); pr "$n" "$B" "$S"; many "$n" "$S" 70; joblog "${n}1" "$L_CF"; done
tick
eq "many-runs: two PRs: both dispatched, 1 lane run, 1 queued" "$(rows | jq -c '[([.[] | select(.state == "dispatched")] | length), ([.[] | select(.evidence_json | fromjson | .queued == true)] | length)]') $(jget 'SELECT count(*) AS n FROM lane_runs' | jq -r '.[0].n')" "[2,1] 1"
work_all
eq "many-runs: one work run fixed both (the drain)" "$(rows | jq '[.[] | select(.lever == "codefix" and .state == "done")] | length') $(pushes)" "2 2"
RESET many-offer
for n in 9785 9786; do RK=$((RK + 1)); B="ticket/bh-$n-r$RK"; S=$(branch "$B" bug_setup); pr "$n" "$B" "$S"; many "$n" "$S" 70; joblog "${n}1" "$L_CF"; done
tick; jsql "UPDATE lane_runs SET status='died'"; tick
eq "many-runs: the run died: the queued one is offered again, by reference" "$(jget "SELECT count(*) AS n FROM lane_runs WHERE status='queued'" | jq -r '.[0].n') $(args1 | jq -r .payload_in_row)" "1 true"
# The row cannot be read on the pool: no work, and a retry.
cf_case many-unread 9787 bug_setup; many 9787 "$S" 70; agent fixer "$FIXER"; tick; FX_HISTGET_FAIL=1 work_all
eq "many-runs: the payload cannot be read: failed unread, 0 calls" "$(lrows codefix) $(nagent)" "codefix failed unread 0"
tick; work_all
eq "many-runs: and :r1 fixes it" "$(lrows codefix) $(nagent)" "codefix failed unread, codefix:r1 done - 1"

# --- act-failed (BH-9541 review) -----------------------------------------------------------------------------------------------------------------------
# Lever 2 is spent, so the tick writes why spent:mechanical into the next row.
# Then the hub's own act fails: that is no fix that did not work.
no_enq() { jsql "CREATE TRIGGER fx_no_enq BEFORE INSERT ON lane_runs BEGIN SELECT RAISE(ABORT, 'fixture'); END"; }
yes_enq() { jsql "DROP TRIGGER fx_no_enq"; }
red_pr act-failed 9788 "$L_PB"; seedr mechanical mech:plan-bind failed '{"why":"still-red"}' 9788 "$FP"
no_enq; tick; yes_enq
eq "act-failed: the enqueue fails: the row keeps the skipped lever and is failed" "$(row codefix | jq -r '"\(.state) \(.evidence.act_rc) \(.evidence.why)"')" "failed 1 spent:mechanical"
tick
eq "act-failed: the next tick tries the code fix again, 0 issues" "$(lrows codefix) $(issues)" "codefix failed spent:mechanical, codefix:r1 dispatched spent:mechanical 0"
red_pr act-failed-3 9789 "$L_PB"; seedr mechanical mech:plan-bind failed '{"why":"still-red"}' 9789 "$FP"
no_enq; for _ in 1 2 3 4; do tick; done; yes_enq
eq "act-failed: it never enqueues: 3 tries, an observe row, 0 issues (no code fix ran)" "$(rows | jq '[.[] | select(.lever == "codefix")] | length') $(row observe | jq -r .evidence.why) $(issues)" "3 spent:mechanical,spent:codefix 0"
red_pr act-ticket 9797 "$L_PB"; seedr mechanical mech:plan-bind failed '{"why":"still-red"}' 9797 "$FP"; seedr codefix codefix failed '{"why":"still-red"}' 9797 "$FP"
ISK="$GH_FX/$(fxkey "POST_repos/$SLUG/issues").status"
echo 502 > "$ISK"; tick; rm -f "$ISK"
eq "act-failed: the issue POST answers 502" "$(row codefix main-ticket | jq -r '"\(.state) \(.evidence.why)"')" "failed spent:mechanical"
tick
eq "act-failed: the next tick files the ticket" "$(row codefix main-ticket:r1 | jq -r '"\(.state) \(.evidence.issue)"')" "done 7002"
has "act-failed: the ticket names the end of the code fix" "one fix attempt ended still-red" "$(issue_body)"

# --- long-evidence (BH-9541 review) --------------------------------------------------------------------------------------------------------------------
# The report's text is longer than the row takes. The push landed, so the row must say done.
cf_case long-evidence 9798 hi_setup
fxw "repos/$SLUG/issues/9798" "$(jq -nc '{number: 9798, body: "The greeting becomes '"'"'hi'"'"' for every user."}')"
LONGT=${TESTER//BH-9905/BH-9798}
agent longtester "${LONGT/the ticket asks for hi\\\",\\\"loosened/LONGWHY\\\",\\\"loosened}
W=\$(head -c 20000 /dev/zero | tr '\\0' w); sed -i \"s/LONGWHY/\$W/\" \"\$1\""
tick; work_all
eq "long-evidence: done with the pushed sha, the evidence is trimmed" "$(row codefix | jq -r '"\(.state) \(.evidence.trimmed) \(.evidence.pushed_sha)"') $(pushes)" "done true $(otip "$B") 1"
eq "long-evidence: the judge's fields are kept" "$(row codefix | jq -c .evidence.test_changes)" '[{"file":"tests/fx.sh","loosened":false}]'

# --- declined-no-ticket (BH-9541 T6) -------------------------------------------------------------------------------------------------------------------
cf_case declined-no-ticket 9709 noop; agent fixer "$FIXER"
tick; work_all; tick
eq "declined-no-ticket: declined, then an observe row, 0 issues, 0 calls" "$(lrows codefix) / $(row observe | jq -r .evidence.why) $(issues) $(nagent)" "codefix declined not-red-here / spent:codefix 0 0"

# --- main-ticket-dedupe (BH-9541 T6) -------------------------------------------------------------------------------------------------------------------
tickets() { rows | jq -r '[.[] | select(.approach | startswith("main-ticket")) | "\(.target) \(.state) \(.evidence_json | fromjson | "\(.issue) \(.deduped // false)")"] | join(", ")'; }
RESET dedupe; for n in 9711 9712 9713; do add_pr "$n"; done
tick
eq "main-ticket-dedupe: 3 PRs red on one check: 1 issue POST" "$(issues)" 1
eq "main-ticket-dedupe: 3 done rows with the same issue" "$(tickets)" "#9711 done 7002 false, #9712 done 7002 true, #9713 done 7002 true"
# told <hours ago> <evidence> — PR 9714 with a ticket row of another PR that old.
told() { RESET "$1"; add_pr 9714; seedr codefix main-ticket done "$3" 1 "$(printf '%064x' 1)" "$CHK" $((RNOW - $2 * 3600)); }
told dedupe-23 23 '{"issue":61}'; tick
eq "main-ticket-dedupe: a ticket of 23 h ago is the ticket" "$(issues) $(row codefix main-ticket | jq -c '[.target, .evidence.issue, .evidence.deduped]')" '0 ["#9714",61,true]'
told dedupe-25 25 '{"issue":61}'; tick
eq "main-ticket-dedupe: one of 25 h ago is not" "$(issues) $(row codefix main-ticket | jq -r .evidence.issue)" "1 7002"
told dedupe-chain 1 '{"issue":61,"deduped":true}'; tick
eq "main-ticket-dedupe: a deduped row is no ticket: the window starts at the POST" "$(issues)" 1
told dedupe-other 1 '{"issue":61}'; jsql "UPDATE mr_red_actions SET red_check='other' WHERE target='#1'"; tick
eq "main-ticket-dedupe: another red check has its own ticket" "$(issues)" 1
# 101 newer done rows of the repo hide the ticket on page 1: the read goes on.
told dedupe-page 20 '{"issue":61}'
jsql "WITH RECURSIVE c(i) AS (SELECT 1 UNION ALL SELECT i + 1 FROM c WHERE i < 101)
      INSERT INTO mr_red_actions (action_key, fingerprint, repo, target, lever, approach, state, created_at, updated_at)
      SELECT printf('%064d', i), printf('%064d', i), '$SLUG', '#2', 'codefix', 'codefix', 'done', '$(iso "$RNOW")', '$(iso "$RNOW")' FROM c"
tick
eq "main-ticket-dedupe: the ticket is on page 2: 0 POSTs" "$(issues) $(row codefix main-ticket | jq -r .evidence.issue)" "0 61"
# The lookup cannot be read, or is not complete: no POST, no row, and a later tick files it.
told dedupe-unread 25 '{"issue":61}'; FX_TICKGET_FAIL=1 tick
eq "main-ticket-dedupe: an unread lookup: 0 POSTs, an observe row, no ticket row" "$(issues) $(row observe | jq -r .evidence.why) $(row codefix main-ticket | jq -r .target)" "0 wait:main-ticket #1"
tick
eq "main-ticket-dedupe: the next tick files it" "$(issues) $(row codefix main-ticket | jq -r '"\(.target) \(.state)"')" "1 #9714 done"
# GitHub refuses the POST: one more try. No answer: the issue may exist, so none.
RESET ticket-refused; add_pr 9715; ISK="$GH_FX/$(fxkey "POST_repos/$SLUG/issues").status"
echo 422 > "$ISK"; tick; rm -f "$ISK"; tick; tick
eq "main-ticket-dedupe: a refused POST is tried again once, then no more" "$(issues) $(rows | jq -r '[.[] | select(.approach | startswith("main-ticket")) | "\(.approach) \(.state)"] | join(", ")')" "2 main-ticket failed, main-ticket:r1 done"
RESET ticket-unread; add_pr 9716; echo none > "$GH_FX/$(fxkey "POST_repos/$SLUG/issues").status"; tick; tick
eq "main-ticket-dedupe: an unread POST answer is final" "$(issues) $(row codefix main-ticket | jq -r '"\(.state) \(.evidence.why)"') $(row observe | jq -r .evidence.why)" "1 failed issue-post-unread spent:codefix"

# --- file-cap (BH-9541 T6) -----------------------------------------------------------------------------------------------------------------------------
# One ticket of today (its time is one hour on, so midnight cannot move it out of today).
setk staff.mr-red.file_max_day 1
RESET file-cap; add_pr 9717; seedr codefix main-ticket done '{"issue":62}' 1 "$(printf '%064x' 1)" other $((RNOW + 3600))
tick
eq "file-cap: at the cap: 0 POSTs, an observe row" "$(issues) $(row observe | jq -r .evidence.why)" "0 wait:main-ticket"
jsql "UPDATE mr_red_actions SET created_at='$(iso $((RNOW - 90000)))' WHERE target='#1'"
tick
eq "file-cap: the next day: 1 POST" "$(issues)" 1
# The cap is one number for the lever, not one per repo; the dedupe stays per repo.
RESET file-cap-repos; add_pr 9717; seedr codefix main-ticket done '{"issue":62}' 1 "$(printf '%064x' 1)" "$CHK" $((RNOW + 3600))
jsql "UPDATE mr_red_actions SET repo='o/other' WHERE target='#1'"
tick
eq "file-cap: the ticket of today is in another repo: 0 POSTs, not linked" "$(issues) $(row observe | jq -r .evidence.why) $(row codefix main-ticket | jq -r .evidence.issue)" "0 wait:main-ticket 62"
setk staff.mr-red.file_max_day 2; tick
eq "file-cap: with room for one more: 1 POST" "$(issues)" 1
setk staff.mr-red.file_max_day 1
RESET file-cap-dup; add_pr 9718; seedr codefix main-ticket done '{"issue":62}' 1 "$(printf '%064x' 1)" "$CHK" "$RNOW"
seedr codefix main-ticket done '{"issue":63}' 2 "$(printf '%064x' 2)" other $((RNOW + 3600))
tick
eq "file-cap: at the cap a known ticket is still linked" "$(issues) $(row codefix main-ticket | jq -r '"\(.target) \(.evidence.issue)"')" "0 #9718 62"
setk staff.mr-red.file_max_day 10

suite_end 'declined done failed'
