#!/bin/bash
# hub-load: installs the real bin/staff/mr-red*.sh into a scratch harness and runs it end to end there, as the staff runner ships
# tests/staff-mr-red-main-red.bh-12004-test.sh — BH-12004: a red main with a
# real merge goes from Mr Red's freeze lever (40-freeze.sh) to his code-fix
# lever (30-codefix.sh). Every case makes its payload with the real hub tick and
# works it with the real pool side, in the scratch harness of
# tests/lib/mr-red-fix.bh-9541.sh (its header says what is real, what is a fake
# and why no case reaches a non-local host).
#
#   handoff-row, handoff-fields   one tick: 1 codefix row, 1 lane row, the payload
#   main-red-e2e, issue-target    1 paid call, 1 own PR, 0 pushes to main, 0 reads
#                    of pulls/<the hotfix issue>
#   twice, twice-reopened   the same payload again: still 1 paid call
#   no-issue         a payload with target main: the PR body has no issue line
#   head-moved, logs-unread, no-run-id, bad-payload   0 paid calls, the row says why
#   retry-kept, retry-table, retry-stale   what the next tick does
#   jobs-unread, row-unposted, dispatch-failed   the hub cannot hand over
#   queued, big-payload   the payload rides in the row
#   route-table      which work function a payload goes to
#   exit-paths, net-budget   suite_end
#
# Run from anywhere: tests/staff-mr-red-main-red.bh-12004-test.sh (exit 0 = pass)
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

# --- the world of one case ------------------------------------------------------------
# tests/fxmain.sh is red on the fixture origin's main, so its tip is the red sha.
RED=$(otip main); RED12=${RED:0:12}
GREEN12=e3ca369f8e3a; FREEZE=main-red-example-org-cromford
SINCE=2026-11-28T10:00:00Z; ISSUES_KEY="repos/$SLUG/issues?labels=hotfix&state=all&since=$SINCE&per_page=100&page=1"
JOBS_KEY="repos/$SLUG/actions/runs/600001/jobs?filter=latest&per_page=100"
LOG_KEY="repos/$SLUG/actions/jobs/97001/logs"
MAINFIX='printf "#!/bin/bash\necho ok\n" > bin/fxm.sh; printf "\`\`\`mr-red-report\n{\"kind\":\"product\",\"diagnosis\":\"bin/fxm.sh prints the wrong word.\"}\n\`\`\`\n" > "$1"'
MLOG='--- tests/fxmain.sh rc=1 1s'
# mlog <text> — the failed job's log in both forms that the fake serves: gh_rest
# (the freeze lever) and gh api (the code-fix lever).
mlog() { joblog 97001 "$1"; cp "$GH_FX/$(fxkey "$LOG_KEY").txt" "$GH_FX/$(fxkey "$LOG_KEY").json"; }
# main_red <case> — a live freeze at $RED with the hotfix issue #9516, a compare
# with one real merge (#9499) and one failed job. The red job is named after the
# case: it is in the fingerprint, so each case has its own mr-red/main-* branch.
main_red() {
  RESET "$1"; CHECK="shard $1"
  FPM=$(printf '%s' "main-red|$SLUG|main|$CHECK|$RED" | sha256sum | cut -d' ' -f1)
  jsql "DELETE FROM pause_flags WHERE name LIKE 'main-red-%'; DELETE FROM main_red;
        INSERT INTO pause_flags (name, active, actor, reason, updated_at) VALUES ('$FREEZE', 1, 'detector', 'red', '$SINCE');
        INSERT INTO main_red (name, slug, project, active, sha, workflow, job, run_url, since, updated_at)
          VALUES ('$FREEZE', '$SLUG', 'cromford', 1, '$RED', 'Harness CI', '$CHECK', 'https://github.com/$SLUG/actions/runs/600001', '$SINCE', '$SINCE')"
  fxw "$ISSUES_KEY" "$(jq -nc --arg m "<!-- main-red-breaker: $SLUG@$SINCE -->" --arg g "$GREEN12" \
    '[{number: 9516, state: "open", body: "Merges since the last green `\($g)` of this workflow, oldest first:\n- #9499\n\n\($m)"}]')"
  fxw "repos/$SLUG/compare/$GREEN12...$RED" "$(jq -nc --arg r "$RED" '{status: "ahead", total_commits: 1, commits: [{sha: $r, parents: [{sha: "a"}, {sha: "b"}],
    commit: {message: "Merge pull request #9499 from example-org/x", committer: {name: "GitHub"}}, committer: {login: "web-flow"}}]}')"
  fxw "$JOBS_KEY" "$(jq -nc --arg s "$SLUG" --arg n "$CHECK" '{total_count: 2, jobs: [
    {id: 97001, name: $n, status: "completed", conclusion: "failure", html_url: "https://github.com/\($s)/actions/runs/600001/job/97001"},
    {id: 97002, name: "shard ok", status: "completed", conclusion: "success", html_url: "https://github.com/\($s)/actions/runs/600001/job/97002"}]}')"
  mlog "$MLOG"
  fxw "repos/$SLUG/commits/main" "$(jq -nc --arg s "$RED" '{sha: $s}')"
  agent "main-$1" "$MAINFIX"
}
nlane() { jget 'SELECT count(*) AS n FROM lane_runs' | jq -r '.[0].n'; }
last_pay() { jget "SELECT args_json FROM lane_runs WHERE lane='mr-red' ORDER BY id DESC LIMIT 1" | jq -r '.[0].args_json | fromjson | .[2]'; }
nprs() { grep -c "^POST repos/$SLUG/pulls	" "$GH_WRITES"; }
pr_field() { grep "^POST repos/$SLUG/pulls	" "$GH_WRITES" | tail -1 | cut -f2 | jq -r "$1"; }
main_pushes() { grep -c ' refs/heads/main$' "$T/pushes.log"; }
work_again() { "$H/bin/staff/mr-red.sh" work "$1" >> "$T/work.out" 2>&1; }
cfend() { row codefix | jq -r '"\(.state) \(.evidence.why)"'; }

# seedm <approach> <state> <evidence> — a codefix row of this red main with its real key.
seedm() {
  jsql "INSERT INTO mr_red_actions (action_key, fingerprint, project, repo, target_kind, target, lever, approach, dry_run, red_check, state, evidence_json, created_at, updated_at)
        VALUES ('$(keyof codefix main "$FPM" "$1")', '$FPM', 'cromford', '$SLUG', 'main', 'main', 'codefix', '$1', 0, '$CHECK', '$2', '$3', '$(iso "$RNOW")', '$(iso "$RNOW")')"
}

# --- handoff-row / handoff-fields -----------------------------------------------------
main_red e2e
# The bisect lane's row for this red and its one failing test (the key of _mrf_bisect).
"$H/bin/jobs-client.sh" ledger-put main_red_bisect "$SLUG@$RED@$(printf 'tests/fxmain.sh\n' | sha256sum | cut -c1-12)" done '{}' >/dev/null 2>&1 || bad "setup: ledger-put"
tick
R=$(row codefix); KEY=$(keyof codefix main "$FPM" codefix)
eq "handoff-row: 1 codefix row on main, dispatched" "$(lrows codefix) / $(rows | jq -r '[.[] | select(.lever == "codefix")] | map("\(.target) \(.red_check)") | join(",")')" "codefix dispatched - / main $CHECK"
eq "handoff-row: its target kind is main" "$(jget "SELECT target_kind FROM mr_red_actions WHERE lever='codefix'" | jq -r '.[0].target_kind')" main
eq "handoff-row: it names the freeze row, the head and the issue" "$(jq -r '"\(.evidence.freeze) \(.evidence.head) \(.evidence.issue)"' <<<"$R")" \
  "$(row freeze "lift:$RED12" | jq -r '.action_key[0:12]') $RED #9516"
eq "handoff-row: the freeze row is dispatched, never done" "$(row freeze "lift:$RED12" | jq -r .state)" dispatched
eq "handoff-row: 1 lane row" "$(nlane)" 1
PAY=$(last_pay)
eq "handoff-fields: what the ticket lists" "$(jq -r '[.lever, .project, .repo, .target, .kind, .red, .green, (.merges | tostring), (.tests | tostring), (.bisect.status)] | join(" ")' <<<"$PAY")" \
  "codefix cromford $SLUG #9516 fix-main-red $RED $GREEN12 [9499] [\"tests/fxmain.sh\"] done"
eq "handoff-fields: what the code-fix lever reads" "$(jq -r '[.target_kind, .fingerprint, .head, .approach, (.checks | tostring), (.failed_runs | map(.id) | tostring)] | join(" ")' <<<"$PAY")" \
  "main $FPM $RED codefix [\"$CHECK\"] [97001]"
eq "handoff-fields: action_key is the codefix row's" "$(jq -r .action_key <<<"$PAY") $(jq -r .action_key <<<"$R")" "$KEY $KEY"
tick
eq "handoff-row: a second tick adds 0 codefix rows and 0 lane rows" "$(lrows codefix) $(nlane)" "codefix dispatched - 1"

# --- main-red-e2e / issue-target --------------------------------------------------------
work_all
R=$(row codefix codefix); FP12=${FPM:0:12}
eq "main-red-e2e: 1 paid call, 1 claim" "$(nagent) $(claims)" "1 spend:${KEY:0:12} observed answered 0"
eq "main-red-e2e: 1 PR, to main from mr-red/main-<fp12>" "$(nprs) $(pr_field '"\(.base) \(.head)"')" "1 main mr-red/main-$FP12"
eq "main-red-e2e: 1 push, 0 to main, and main did not move" "$(pushes) $(main_pushes) $(otip main)" "1 0 $RED"
eq "main-red-e2e: the branch holds the fix" "$(git --git-dir="$GITO" show "refs/heads/mr-red/main-$FP12:bin/fxm.sh" | tail -1)" "echo ok"
eq "main-red-e2e: the codefix row is done with the PR and both check times" \
  "$(jq -r '"\(.state) \(.evidence.pr) \(.verified_red_at != null) \(.verified_green_at != null)"' <<<"$R")" "done https://github.com/$SLUG/pull/7001 true true"
eq "main-red-e2e: the freeze row still says dispatched" "$(row freeze "lift:$RED12" | jq -r .state)" dispatched
eq "main-red-e2e: the PR body starts with the hotfix issue, with no closing keyword" "$(pr_field .body | head -1)" "Red main: #9516"
eq "main-red-e2e: the agent sees the suspect merge and the failing test" "$(sed -n '/^## Item$/{n;p;}' "$AGENT_PROMPT_COPY" | jq -r '"\(.merges[0]) \(.tests[0])"')" "9499 tests/fxmain.sh"
eq "issue-target: 0 reads of pulls/9516" "$(grep -c 'pulls/9516' "$GH_CALLS")" 0

# --- twice / twice-reopened ---------------------------------------------------------------
work_again "$PAY"
eq "twice: the same payload again: still 1 paid call, 1 PR" "$(nagent) $(nprs) $(cfend)" "1 1 done null"
jsql "UPDATE mr_red_actions SET state='dispatched' WHERE action_key='$KEY'"
work_again "$PAY"
eq "twice-reopened: the claim holds: still 1 paid call, 1 PR" "$(nagent) $(nprs)" "1 1"

# --- no-issue -------------------------------------------------------------------------------
main_red noissue; tick
work_again "$(last_pay | jq -c '.target = "main"')"
eq "no-issue: done, 1 PR whose body has no issue line" "$(row codefix codefix | jq -r .state) $(nprs) $(pr_field .body | grep -c 'Red main:')" "done 1 0"

# --- head-moved, logs-unread, no-run-id, bad-payload: 0 paid calls ----------------------------
main_red moved; tick
fxw "repos/$SLUG/commits/main" "$(jq -nc '{sha: ("c" * 40)}')"
work_all
eq "head-moved: declined head-moved, 0 paid calls, 0 pushes" "$(cfend) $(nagent) $(pushes)" "declined head-moved 0 0"
tick
eq "head-moved: the next tick does not hand it over again" "$(lrows codefix) $(nlane)" "codefix declined head-moved 1"

main_red nologs; tick
mv "$GH_FX/$(fxkey "$LOG_KEY").txt" "$GH_FX/log.away"
work_all
eq "logs-unread: failed logs-unread, 0 paid calls" "$(cfend) $(nagent) $(pushes)" "failed logs-unread 0 0"
mv "$GH_FX/log.away" "$GH_FX/$(fxkey "$LOG_KEY").txt"; tick; work_all
eq "logs-unread: it is transient: :r1 fixes main when the log is there" "$(lrows codefix) $(nagent) $(nprs)" "codefix failed logs-unread, codefix:r1 done - 1 1"

main_red norun
jsql "UPDATE main_red SET run_url='https://ci.example.invalid/9'"
tick; work_all
eq "no-run-id: a freeze with no Actions run: no failed runs, declined no-repro-command, 0 paid calls" \
  "$(last_pay | jq -c .failed_runs) $(cfend) $(nagent)" "[] declined no-repro-command 0"

for e in '.red = "abc123"' '.red = null' '.fingerprint = "abc123"'; do
  main_red bad; tick
  work_again "$(last_pay | jq -c "$e")"
  eq "bad-payload: $e: failed bad-payload, 0 paid calls, 0 pushes" "$(cfend) $(nagent) $(pushes)" "failed bad-payload 0 0"
done

# --- retry-kept ---------------------------------------------------------------------------------
OURL=$(git -C "$REPOS_ROOT/cromford" remote get-url origin)
main_red kept; agent broken "$MAINFIX
git -C '$REPOS_ROOT/cromford' remote set-url origin '$T/nowhere.git'"
tick; work_all
git -C "$REPOS_ROOT/cromford" remote set-url origin "$OURL"
eq "retry-kept: the push fails: the row holds the fix" "$(cfend) $(row codefix | jq -r '.evidence.kept | type')" "failed push-failed object"
tick
eq "retry-kept: the next tick makes lift:<red12>:r1 and codefix:r1" "$(lrows codefix) / $(row freeze "lift:$RED12:r1" | jq -r .state)" \
  "codefix failed push-failed, codefix:r1 dispatched - / dispatched"
work_all
eq "retry-kept: :r1 opens the PR with no second call" "$(lrows codefix) $(nagent) $(claims | grep -c .) $(nprs) $(main_pushes)" \
  "codefix failed push-failed, codefix:r1 done - 1 1 1 0"

# --- retry-table ----------------------------------------------------------------------------------
# <name>;<state>;<evidence>;<claim outcome or ->;<lane rows> <the freeze row: approach, state, evidence.codefix>
while IFS=';' read -r name st ev claim want; do
  main_red "try-$name"; seedm codefix "$st" "$ev"
  [ "$claim" = - ] || seedm "spend:$(keyof codefix main "$FPM" codefix | cut -c1-12)" observed "{\"outcome\":\"$claim\"}"
  tick
  eq "retry-table: $name" "$(nlane) $(rows | jq -r '[.[] | select(.lever == "freeze" and (.approach | endswith(":declined") | not))] | map("\(.approach) \(.state) \(.evidence_json | fromjson | .codefix // "-")") | join(",")')" \
    "${want//RED/$RED12}"
done <<'TABLE'
transient;failed;{"why":"no-clone"};-;1 lift:RED:r1 dispatched -
started;started;{};-;1 lift:RED dispatched -
final;failed;{"why":"still-red"};-;0 lift:RED done spent
declined;declined;{"why":"not-red-here"};-;0 lift:RED done spent
done;done;{"pr":"x"};-;0 lift:RED done -
dispatched;dispatched;{};-;0 lift:RED dispatched -
billed;failed;{"why":"push-failed"};answered;0 lift:RED done spent
billed-kept;failed;{"why":"push-failed","kept":{"sha":"x"}};answered;1 lift:RED:r1 dispatched -
TABLE
main_red try-unread; FX_HISTGET_FAIL=1 tick
eq "retry-table: the history is unread: no codefix row, 0 lane rows, the freeze row failed" \
  "$(lrows codefix) $(nlane) $(row freeze "lift:$RED12" | jq -r .state)" " 0 failed"

# --- retry-stale -----------------------------------------------------------------------------------
# age — the machine is gone: the lane run died and nobody touched the row for 5 hours.
age() { jsql "UPDATE lane_runs SET status='died'; UPDATE mr_red_actions SET updated_at='$(iso $((RNOW - 18000)))' WHERE lever='codefix'"; }
main_red stale; tick; age; tick
eq "retry-stale: no claim: stale, then codefix:r1 in the same tick" "$(lrows codefix) $(nlane)" "codefix failed stale, codefix:r1 dispatched - 2"
main_red interrupted; tick; seedm "spend:$(keyof codefix main "$FPM" codefix | cut -c1-12)" started '{}'; age; tick
eq "retry-stale: a claim: agent-interrupted, no second hand-off" "$(lrows codefix) $(nlane)" "codefix failed agent-interrupted 1"

# --- the hub cannot hand over ------------------------------------------------------------------------
main_red nojobs; echo 502 > "$GH_FX/$(fxkey "$JOBS_KEY").status"; tick
eq "jobs-unread: no codefix row, 0 lane rows, the freeze row failed" "$(lrows codefix) $(nlane) $(row freeze "lift:$RED12" | jq -r .state)" " 0 failed"
mv "$GH_FX/$(fxkey "$JOBS_KEY").status" "$GH_FX/status.away"; tick
eq "jobs-unread: the next try hands it over" "$(lrows codefix) $(row freeze "lift:$RED12:t2" | jq -r .state)" "codefix dispatched - dispatched"
main_red norow
jsql "CREATE TRIGGER fx_norow BEFORE INSERT ON mr_red_actions WHEN NEW.lever='codefix' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END"
tick; jsql "DROP TRIGGER fx_norow"
eq "row-unposted: 0 lane rows, the freeze row failed" "$(nlane) $(row freeze "lift:$RED12" | jq -r .state)" "0 failed"
main_red noenq
jsql "CREATE TRIGGER fx_noenq BEFORE INSERT ON lane_runs BEGIN SELECT RAISE(ABORT, 'fixture failure'); END"
tick; jsql "DROP TRIGGER fx_noenq"
eq "dispatch-failed: the codefix row says so, the freeze row failed" "$(lrows codefix) $(nlane) $(row freeze "lift:$RED12" | jq -r .state)" "codefix dispatch-failed - 0 failed"
tick
eq "dispatch-failed: the next tick dispatches codefix:r1" "$(lrows codefix) $(nlane)" "codefix dispatch-failed -, codefix:r1 dispatched - 1"

# --- queued -----------------------------------------------------------------------------------------------
# A red PR of the same project takes the one live lane run; the red main's payload waits in its row.
main_red queued
RK=$((RK + 1)); B="ticket/bh-9970-r$RK"; S=$(branch "$B" bug_setup)
pr 9970 "$B" "$S"; runs "$S" "$(run 99701 "$CHK")"; joblog 99701 "$L_CF"
agent both "if [ \"\$(bash bin/fx.sh)\" != hello ]; then $FIXER
else $MAINFIX
fi"
tick
MR=$(rows | jq -c '[.[] | select(.lever == "codefix" and .target == "main")][0].evidence_json | fromjson')
eq "queued: 1 lane run; the row of main holds its payload" "$(nlane) $(jq -r '"\(.queued) \(.payload.kind) \(.payload.target)"' <<<"$MR")" "1 true fix-main-red #9516"
work_all
eq "queued: the run of the PR drains it: 2 rows done, 1 PR for main, 0 pushes to main" \
  "$(rows | jq -r '[.[] | select(.lever == "codefix" and .state == "done") | .target] | sort | join(",")') $(nprs) $(pr_field .head) $(main_pushes)" "#9970,main 1 mr-red/main-${FPM:0:12} 0"

# --- big-payload --------------------------------------------------------------------------------------------
main_red big
mlog "$MLOG
$(for i in $(seq 101 180); do printf -- '--- tests/%s-%s.bh-0-test.sh rc=1 1s\n' "$(printf 'long-fixture-name-%.0s' 1 2 3 4)" "$i"; done)"
tick
eq "big-payload: the argument is slim, with target main" "$(last_pay | jq -r '"\(.payload_in_row) \(.target) \(.fingerprint)"')" "true main $FPM"
eq "big-payload: the row has it; tests are cut to payload_runs_max and the total is kept" \
  "$(row codefix | jq -r '.evidence.payload | "\(.target) \(.tests | length) \(.tests_total)"')" "#9516 60 81"
work_all
eq "big-payload: the work reads it back: done, 1 paid call, 1 PR" "$(cfend) $(nagent) $(nprs)" "done null 1 1"

# --- route-table -----------------------------------------------------------------------------------------------
# route <kind or -> <target> <target kind or -> — the work function that takes this payload, then the drain.
route() { (
  . "$H/bin/jobs-client.sh"; . "$H/bin/lib/staff-contract.sh"; . "$H/bin/lib/mr-red.sh"; . "$H/bin/lib/mr-red-loop.sh"; . "$H/bin/staff/mr-red.d/30-codefix.sh"
  mrr_codefix_main_red() { echo "main-red $(jq -r .target <<<"$1")"; }; _mrr_cf_work1() { echo "work1 $(jq -r .target <<<"$1")"; }; mrf_drain() { echo drain; }
  mrr_codefix_work "$(jq -nc --arg k "$1" --arg t "$2" --arg tk "$3" '{kind: $k, target: $t, target_kind: $tk} | with_entries(select(.value != "-"))')" | paste -sd' ' ) 2>/dev/null; }
eq "route-table: kind fix-main-red" "$(route fix-main-red '#9516' main)" "main-red #9516 drain"
eq "route-table: a PR payload has no kind" "$(route - '#9907' pr)" "work1 #9907 drain"
eq "route-table: main with no kind" "$(route - main main)" "work1 main drain"
eq "route-table: another kind" "$(route fix-main main -)" "work1 main drain"

suite_end 'declined done failed'
