#!/bin/bash
# hub-load: installs the real bin/staff/mr-red*.sh into a scratch harness and runs it end to end there, as the staff runner ships
# tests/staff-mr-red-fix-next.bh-9541-test.sh — BH-9541 (BH-9532.2): Mr Red's fix levers on red
# approved PRs: what the next tick does after each end of a fix, and the merge
# queue label.
# Every case runs bin/staff/mr-red.sh tick, and its lane row through the real
# bin/project-lane-run.sh, in the scratch harness of tests/lib/mr-red-fix.bh-9541.sh
# (its header says what is real, what is a fake and why no case reaches a
# non-local host).
#
# TEST-CHANGE (BH-9541): these cases moved here, unchanged, from
# the first file of the suite, staff-mr-red-fix (one file was too slow for the merge queue).
#
#   next-lever       a fix that did not work: mechanical, codefix, then 1 issue
#   next-try-table   what one tick does after each kind of newest row
#   next-rerun       a rerun whose new jobs fail too is spent
#   transient-retry  :r1, :r2, then an observe row; each lever keeps its mode
#   billed-once      an answered call is never bought again: the push does not
#                    land, a check cannot run after the fix, own PR refused or
#                    not answered
#   queued-no-spend  a PR in the merge queue: no lever, no call
#   exit-paths       every work outcome that these cases reach, and no other
#   net-budget       0 non-local URLs
#
# Run from anywhere: tests/staff-mr-red-fix-next.bh-9541-test.sh (exit 0 = pass)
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

# --- next-lever (BH-9541 T6) ---------------------------------------------------------------------------------------------------------------------------
nl_setup() { bug_setup; sp_setup; }
RESET next-lever
RK=$((RK + 1)); B="ticket/bh-9701-r$RK"; S=$(branch "$B" nl_setup)
pr 9701 "$B" "$S"; runs "$S" "$(run 97011 "$CHK")"; joblog 97011 "UNCLASSIFIED state/fx-cache (bin/fxc.sh)
FAIL tests/fx.sh: got helo"
agent nofix "$NOFIX"
tick; work_all
eq "next-lever: mechanical runs first and ends still-red" "$(lrows mechanical) / $(lrows codefix)" "mech:catalog failed still-red / "
eq "next-lever: the work stamped work_started_at" "$(row mechanical | jq -r '.evidence.work_started_at | test("^[0-9-]+T[0-9:]+Z$")')" true
tick
eq "next-lever: the next tick goes on to codefix, and why names the spent lever" "$(lrows mechanical) / $(lrows codefix)" "mech:catalog failed still-red / codefix dispatched spent:mechanical"
work_all
eq "next-lever: codefix ends still-red, 0 issues so far" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(issues)" "failed still-red 1 0"
tick
R=$(row codefix main-ticket)
eq "next-lever: the next tick files 1 issue" "$(issues) $(jq -r '"\(.state) \(.evidence.issue) \(.evidence.why)"' <<<"$R")" "1 done 7002 spent:mechanical"
has "next-lever: the issue says what happened" "one fix attempt ended still-red" "$(issue_body)"
tick
eq "next-lever: the tick after files 0 more and calls no agent" "$(issues) $(nagent) $(pushes)" "1 1 0"

# --- next-try-table (BH-9541 T6) -----------------------------------------------------------------------------------------------------------------------
# One row: <log> ; <seeded rows of this head, oldest first, `|` between lever,
# approach, state and evidence, ` ~ ` between rows> ; <what one tick adds:
# `<lever> <approach> <state> <why>`, or `replay`>. The seeded rows have their real keys.
CF1='codefix codefix:r1 dispatched null'; OBS='observe none observed spent:codefix'; TKT='codefix main-ticket done null'; M2C='codefix codefix dispatched spent:mechanical'
TRY=(
  "$L_CF;;codefix codefix dispatched null"
  "$L_CF;codefix|codefix|started|{};replay"
  "$L_CF;codefix|codefix|dispatched|{\"act_rc\":3};replay"
  "$L_CF;codefix|codefix|failed|{\"why\":\"push-failed\"} ~ codefix|codefix:r1|dispatched|{};replay"
  "$L_CF;codefix|codefix|failed|{\"act_rc\":1};$CF1"
  "$L_CF;codefix|codefix|dispatch-failed|{\"from\":\"mechanical\"};$CF1"
  "$L_CF;codefix|codefix|failed|{\"act_rc\":1,\"why\":\"loop:mechanical\",\"skipped\":\"loop:mechanical\"};$CF1"
  "$L_CF;codefix|codefix|failed|{\"act_rc\":1,\"why\":\"still-red\",\"skipped\":\"spent:mechanical\"};$TKT"
  "$L_CF;codefix|codefix|failed|{\"why\":\"push-failed\"} ~ codefix|codefix:r1|failed|{\"why\":\"no-clone\"};codefix codefix:r2 dispatched null"
  "$L_CF;codefix|codefix|failed|{\"why\":\"push-failed\"} ~ codefix|codefix:r1|failed|{\"why\":\"no-clone\"} ~ codefix|codefix:r2|failed|{\"why\":\"stale\"};$OBS"
  "$L_CF;codefix|codefix|failed|{\"why\":\"push-failed\"} ~ codefix|codefix:r1|failed|{\"why\":\"still-red\"};$TKT"
  "$L_CF;codefix|codefix|failed|{};$TKT"
  "$L_CF;codefix|codefix|failed|{\"why\":\"no-act\",\"act_rc\":1};$TKT"
  "$L_CF;codefix|codefix|not-configured|{\"why\":\"no-route stage.mr-red-fix\"};$OBS"
  "$L_CF;codefix|codefix|declined|{\"why\":\"not-red-here\"};$OBS"
  "$L_CF;codefix|codefix|done|{\"pushed_sha\":\"$(printf '%040x' 5)\"};replay"
  "$L_CF;codefix|codefix|done|{\"recovered\":true};replay"
  "$L_CF;codefix|codefix|cleared|{\"pushed_sha\":\"$(printf '%040x' 5)\"};replay"
  "$L_CF;codefix|codefix|started|{} ~ codefix|spend:0123456789ab|started|{};replay"
  "$L_PB;;mechanical mech:plan-bind dispatched null"
  "$L_PB;mechanical|mech:plan-bind|dispatched|{};replay"
  "$L_PB;mechanical|mech:plan-bind|failed|{\"why\":\"no-worktree\"};mechanical mech:plan-bind:r1 dispatched null"
  "$L_PB;mechanical|mech:plan-bind|failed|{\"why\":\"still-red\"};$M2C"
  "$L_PB;mechanical|mech:plan-bind|declined|{\"why\":\"no-repro-command\"};$M2C"
  "$L_PB;mechanical|mech:plan-bind|done|{\"pushed_sha\":\"$(printf '%040x' 5)\"};replay"
  "$L_PB;mechanical|mech:plan-bind|failed|{\"why\":\"still-red\"} ~ codefix|codefix|failed|{\"why\":\"agent-empty\"};codefix main-ticket done spent:mechanical"
  "$L_PB;mechanical|mech:plan-bind|failed|{\"why\":\"merge-conflict\"};codefix merge-conflict dispatched spent:mechanical"
  "$L_PB;mechanical|mech:plan-bind|failed|{\"why\":\"merge-conflict\"} ~ codefix|merge-conflict|dispatched|{};replay"
  "$L_PB;mechanical|mech:plan-bind|failed|{\"why\":\"merge-conflict\"} ~ codefix|merge-conflict|dispatch-failed|{};codefix merge-conflict:r1 dispatched spent:mechanical"
  "$L_RR;mechanical|mech:rerun|done|{\"fix_class\":\"rerun\",\"job_ids\":[JOB]};replay"
  "$L_RR;mechanical|mech:rerun|done|{\"fix_class\":\"rerun\",\"job_ids\":[42]};$M2C"
)
for w in agent-refused:74 agent-refused:79 push-failed pr-unread-at-push no-worktree no-clone logs-unread unread index-unread head-unread check-could-not-run stale; do
  TRY+=("$L_CF;codefix|codefix|failed|{\"why\":\"$w\"};$CF1"); done
for w in unread resolver-claim held queued base-moved; do TRY+=("$L_CF;codefix|codefix|declined|{\"why\":\"$w\"};$CF1"); done
# A row whose claim is not refused was paid for: no retry, and no ticket for a transient end.
for w in push-failed pr-unread-at-push check-could-not-run unread; do
  TRY+=("$L_CF;codefix|codefix|failed|{\"why\":\"$w\"} ~ codefix|spend:KEY|observed|{\"outcome\":\"answered\"};$OBS"); done
# ... but a row that holds its fix is tried again: that try makes no call.
TRY+=("$L_CF;codefix|codefix|failed|{\"why\":\"push-failed\",\"kept\":{\"sha\":\"x\"}} ~ codefix|spend:KEY|observed|{\"outcome\":\"answered\"};$CF1"
  "$L_CF;codefix|codefix|failed|{\"why\":\"push-failed\",\"kept\":null} ~ codefix|spend:KEY|observed|{\"outcome\":\"answered\"};$OBS"
  "$L_CF;codefix|codefix|failed|{\"why\":\"still-red\",\"kept\":{\"sha\":\"x\"}} ~ codefix|spend:KEY|observed|{\"outcome\":\"answered\"};$TKT")
TRY+=("$L_CF;codefix|codefix|failed|{\"why\":\"push-failed\"} ~ codefix|spend:KEY|started|{};$OBS"
  "$L_CF;codefix|codefix|failed|{\"why\":\"agent-refused:75\"} ~ codefix|spend:KEY|observed|{\"outcome\":\"refused\"};$CF1"
  "$L_CF;codefix|codefix|failed|{\"why\":\"agent-refused:75\"} ~ codefix|spend:KEY|started|{};$CF1"
  "$L_CF;codefix|codefix|failed|{\"why\":\"push-failed\"} ~ codefix|spend:0123456789ab|observed|{\"outcome\":\"answered\"};$CF1")
for w in still-red agent-rc:124 agent-interrupted push-rejected conflict-unresolved spend-claim-unread; do TRY+=("$L_CF;codefix|codefix|failed|{\"why\":\"$w\"};$TKT"); done
for w in head-moved closed base-unknown; do TRY+=("$L_CF;codefix|codefix|declined|{\"why\":\"$w\"};$OBS"); done
# All of them in one tick: each is a PR of its own with a red check of its own.
RESET try; setk staff.mr-red.max_items_tick 100; setk staff.mr-red.tick_timeout_s 900; setk staff.mr-red.file_max_day 100
i=0
for t in "${TRY[@]}"; do
  i=$((i + 1)); log=${t%%;*}; rest=${t#*;}; seed=${rest%%;*}; n=$((9800 + i)); seed=${seed//JOB/${n}1}
  S=$(printf '%040x' "$n"); FP=$(fpof "$n" "check-$n" "$S")
  K=$(keyof codefix "#$n" "$FP" codefix); seed=${seed//KEY/${K:0:12}}
  pr "$n" "ticket/bh-$n-r1" "$S"; runs "$S" "$(run "${n}1" "check-$n")"; joblog "${n}1" "$log"
  while IFS='|' read -r l a s e; do [ -z "$l" ] || seedr "$l" "$a" "$s" "$e" "$n" "$FP" "check-$n"; done <<<"${seed// ~ /$'\n'}"
done
N0=$(nrows); tick; R=$(rows)
setk staff.mr-red.file_max_day 10
eq "next-try-table: every case was an item of the tick" "$(last | grep -oE ' items=[0-9]+| timed_out=[01]' | tr -d '\n')" " items=${#TRY[@]} timed_out=0"
i=0
for t in "${TRY[@]}"; do
  i=$((i + 1)); rest=${t#*;}
  got=$(jq -r --argjson k "$N0" --arg t "#$((9800 + i))" '.[$k:] | map(select(.target == $t) | "\(.lever) \(.approach) \(.state) \(.evidence_json | fromjson | .why)") | join(", ")' <<<"$R")
  eq "next-try-table $i: ${rest%%;*}" "${got:-replay}" "${rest#*;}"
done
# The history cannot be read: no act.
red_pr try-unread 9870
FX_HISTGET_FAIL=1 tick
eq "next-try-table: an unread history: the lever is skipped, no act" "$(rows | jq -r 'map("\(.lever) \(.evidence_json | fromjson | .why)") | join(",")') $(jget 'SELECT count(*) AS n FROM lane_runs' | jq -r '.[0].n')" "observe loop:codefix 0"
red_pr try-once 9871
tick
eq "next-try-table: the history of an item is read once" "$(grep -cE 'actions\?fingerprint=[0-9a-f]+&target=%239871&limit=100$' "$CURL_LOG")" 1
# transient_retry_max 0: no retry.
red_pr try-zero 9872; seedr codefix codefix failed '{"why":"push-failed"}' 9872 "$FP"; setk staff.mr-red.transient_retry_max 0
tick; setk staff.mr-red.transient_retry_max 2
eq "next-try-table: transient_retry_max 0: spent at once" "$(row observe | jq -r .evidence.why)" spent:codefix

# --- next-rerun (BH-9541 T6) ---------------------------------------------------------------------------------------------------------------------------
# A rerun keeps its run id and gets new job ids. The real writer's row, read back by the next ticks.
red_pr next-rerun 9702 "$L_RR"
tick; tick
eq "next-rerun: the same failed job: 1 rerun POST, the job ids are in the row" "$(writes rerun-failed-jobs) $(row mechanical | jq -c '[.approach, .state, .evidence.job_ids]')" '1 ["mech:rerun","done",[97021]]'
runs "$S" "$(run 97029 "$CHK" | jq -c '.html_url = "https://github.com/example-org/cromford/actions/runs/597021/job/97029" | .details_url = .html_url')"; joblog 97029 "$L_RR"
tick
eq "next-rerun: the rerun failed too (a new job id): codefix, no second rerun" "$(writes rerun-failed-jobs) $(lrows codefix)" "1 codefix dispatched spent:mechanical"

# --- transient-retry (BH-9541 T6) ----------------------------------------------------------------------------------------------------------------------
OURL=$(git -C "$REPOS_ROOT/cromford" remote get-url origin)
# broken <PR> — an agent that fixes the bug and leaves the remote unreachable, so
# the push after the paid call fails; one tick, then the remote is back.
BROKEN="$FIXER
git -C '$REPOS_ROOT/cromford' remote set-url origin '$T/nowhere.git'"
broken_tick() { tick; work_all; git -C "$REPOS_ROOT/cromford" remote set-url origin "$OURL"; }
# TEST-CHANGE (BH-9541): this case expected one paid call and a fix that nobody
# pushed. The lead review of 2026-12-28 asked for the fix to be kept.
cf_case kept-fix 9703 bug_setup; agent transient "$BROKEN"
broken_tick
eq "kept-fix: the push fails: the row holds the fix" "$(lrows codefix) $(row codefix | jq -r '.evidence.kept | "\(.mode) \(.kind) \(.pack | length > 100) \(.cmds | length > 0)"')" "codefix failed push-failed codefix product true true"
tick; work_all; tick; work_all
eq "kept-fix: :r1 pushes it: 1 paid call and 1 claim over 3 ticks, 1 push" "$(lrows codefix) $(nagent) $(claims | grep -c .) $(pushes)" "codefix failed push-failed, codefix:r1 done - 1 1 1"
KR=$(rows | jq -c '[.[] | select(.approach == "codefix:r1") | .evidence = (.evidence_json | fromjson)][0]')
eq "kept-fix: the done row names its source and the pushed tip, with both check times" \
  "$(jq -r '[(.evidence.kept_from | length), .evidence.pushed_sha, (.verified_red_at != null), (.verified_green_at != null)] | join(" ")' <<<"$KR")" "12 $(otip "$B") true true"
eq "kept-fix: the pushed commit is on the head and has the trailer of the retry" \
  "$(git --git-dir="$GITO" rev-parse "$(otip "$B")^1") $(git --git-dir="$GITO" log -1 --format=%B "$(otip "$B")" | grep -c "^Mr-Red-Action: $(jq -r .action_key <<<"$KR")$")" "$S 1"
eq "kept-fix: both rows dropped the pack" "$(rows | jq -r '[.[] | select((.evidence_json | fromjson | .kept | type) == "object")] | length')" 0
# A merge that the agent resolved is kept as a merge.
RESET kept-mc
RK=$((RK + 1)); B="ticket/bh-9709-r$RK"; S=$(branch "$B" mr_setup); main_adds docs-r2.txt
pr 9709 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 97091 "$CHK" success)"
RESOLVE='echo resolved > docs-r2.txt; printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'
agent resolver "$RESOLVE
git -C '$REPOS_ROOT/cromford' remote set-url origin '$T/nowhere.git'"
broken_tick; tick; work_all
eq "kept-fix: merge-conflict: :r1 pushes the kept merge, 1 paid call" \
  "$(lrows codefix) $(nagent) $(git --git-dir="$GITO" rev-list --parents -1 "$(otip "$B")" | wc -w | tr -d ' ') $(git --git-dir="$GITO" show "$(otip "$B"):docs-r2.txt")" \
  "merge-conflict failed push-failed, merge-conflict:r1 done spent:mechanical 1 3 resolved"
# A pack that cannot be restored is final: no second call.
cf_case kept-bad 9710 bug_setup; agent transient "$BROKEN"; broken_tick
jsql "UPDATE mr_red_actions SET evidence_json = json_set(evidence_json, '$.kept.pack', 'AAAA') WHERE json_type(evidence_json, '$.kept') = 'object'"
tick; work_all
eq "kept-fix: a damaged pack: kept-fix-unreadable, 1 paid call, 0 pushes" "$(lrows codefix) $(nagent) $(pushes)" "codefix failed push-failed, codefix:r1 failed kept-fix-unreadable 1 0"
# A fix over the limit is not kept: then a retry would pay again, so there is none.
cf_case billed-big 9711 bug_setup; agent transient "$BROKEN"; setk staff.mr-red.kept_fix_max_chars 10
broken_tick; tick; work_all; tick; work_all; setk staff.mr-red.kept_fix_max_chars 9000
eq "billed-once: a fix too large to keep: push-failed, 1 paid call over 3 ticks" "$(lrows codefix) $(nagent) $(claims | grep -c .)" "codefix failed push-failed 1 1"
eq "billed-once: then an observe row spent:codefix, 0 issues" "$(row observe | jq -r .evidence.why) $(issues)" "spent:codefix 0"
has "billed-once: the log says that the fix is not kept" "fix not kept" "$(cat "$H/logs/staff-mr-red.log")"
# TEST-CHANGE (BH-12020): this case expected no retry, because the row held no fix. The
# fix is now kept before the check runs again, so :r1 and :r2 run the check on it.
cf_case billed-norun 9790 nr2_setup; agent fixer "$FIXER"
for _ in 1 2 3 4; do tick; work_all; done
eq "billed-once: a check that cannot run after the fix: :r1 and :r2 try it again, 1 paid call, 0 pushes, 0 issues" "$(lrows codefix) $(nagent) $(claims | grep -c .) $(pushes) $(issues)" \
  "codefix failed check-could-not-run, codefix:r1 failed check-could-not-run, codefix:r2 failed check-could-not-run 1 1 0 0"
eq "billed-once: then an observe row spent:codefix" "$(row observe | jq -r .evidence.why)" "spent:codefix"
# The PR enters the queue while the agent works: hold_push refuses the push.
cf_case billed-queued 9791 bug_setup
jq -nc '[{number: 9791, labels: [{name: "queued"}]}]' > "$T/bq.json"
agent queuer "$FIXER
cp '$T/bq.json' '$GH_FX/$(fxkey "repos/$SLUG/pulls?head=${SLUG%/*}:$(jq -rn --arg b "$B" '$b|@uri')&state=open&per_page=10").json'"
for _ in 1 2 3; do tick; work_all; done
eq "billed-once: queued during the call: 1 paid call, 0 pushes, 0 own PRs" "$(lrows codefix) $(nagent) $(pushes) $(grep -c "^POST repos/$SLUG/pulls	" "$GH_WRITES")" "codefix failed push-failed, codefix:r1 failed push-failed, codefix:r2 failed push-failed 1 0 0"
# A call that nobody billed is tried again: :r1, :r2, then no more.
cf_case transient-refused 9792 bug_setup; agent fixer "$FIXER"; export FXAGENT_RC=75
for _ in 1 2 3 4; do tick; work_all; done; unset FXAGENT_RC
eq "transient-retry: refused, then :r1 and :r2, then no more" "$(lrows codefix)" "codefix failed agent-refused:75, codefix:r1 failed agent-refused:75, codefix:r2 failed agent-refused:75"
eq "transient-retry: then an observe row spent:codefix, 0 issues, 1 call per row" "$(row observe | jq -r .evidence.why) $(issues) $(nagent) $(claims | grep -c .)" "spent:codefix 0 3 3"
# The second try works: the work side takes codefix:r1 as codefix.
cf_case transient-ok 9704 bug_setup; agent fixer "$FIXER"; export FXAGENT_RC=75
tick; work_all; unset FXAGENT_RC; tick; work_all
eq "transient-retry: a refused call, then a fix by :r1" "$(lrows codefix) $(pushes)" "codefix failed agent-refused:75, codefix:r1 done - 1"
# The merge-conflict mode of lever 30 is kept on a retry.
RESET transient-mc
RK=$((RK + 1)); B="ticket/bh-9705-r$RK"; S=$(branch "$B" mr_setup); main_adds docs-r1.txt
pr 9705 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 97051 "$CHK" success)"
agent resolver 'echo resolved > docs-r1.txt; printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'; export FXAGENT_RC=75
tick; work_all; unset FXAGENT_RC; tick; work_all
eq "transient-retry: merge-conflict:r1 still merges the base" \
  "$(lrows codefix) $(git --git-dir="$GITO" rev-list --parents -1 "$(otip "$B")" | wc -w)" "merge-conflict failed agent-refused:75, merge-conflict:r1 done spent:mechanical 3"
# Lever 20: a push that no remote refused is transient, and :r1 keeps its fix class.
mt_setup() { sp_setup; put "$SPN" "#!/bin/bash\nls catalog/state-paths.d/*mr-red* >/dev/null 2>&1 || exit 1\n[ -e '$T/mt.flag' ] || git -C '$REPOS_ROOT/cromford' remote set-url origin '$T/nowhere.git'\n"; }
rm -f "$T/mt.flag"
mech_case transient 9706 mt_setup "UNCLASSIFIED state/fx-cache (bin/fxc.sh)" mech:catalog
git -C "$REPOS_ROOT/cromford" remote set-url origin "$OURL"; touch "$T/mt.flag"
tick; work_all
eq "transient-retry: mechanical: push-failed, then :r1 pushes" "$(lrows mechanical) $(pushes)" "mech:catalog failed push-failed, mech:catalog:r1 done - 1"
# A replacement PR that GitHub refused to open.
# own_prs <n> — the answer file for the read of the PRs of Mr Red's branch for PR <n>.
own_prs() { printf '%s' "$GH_FX/$(fxkey "repos/$SLUG/pulls?head=${SLUG%/*}:$(jq -rn --arg b "mr-red/$1-$(row codefix codefix | jq -r '.fingerprint[0:12]')" '$b|@uri')&state=all&per_page=10")"; }
nposts() { grep -c "^POST repos/$SLUG/pulls	" "$GH_WRITES"; }
# TEST-CHANGE (BH-12020): this case expected the fix to stay on its branch with no PR.
# :r1 now opens the PR from that branch, with no second paid call, and closes the old PR.
cf_case own-retry 9707 bug_setup; agent fixer "$FIXER"; printf 'refs/heads/%s\n' "$B" > "$T/reject-refs"
PRK="$GH_FX/$(fxkey "POST_repos/$SLUG/pulls").status"
echo 422 > "$PRK"; tick; work_all; rm -f "$PRK"; echo '[]' > "$(own_prs 9707).json"
eq "billed-once: own PR refused: 1 PR POST, #9707 stays open" "$(lrows codefix) $(nposts) $(writes state=closed)" "codefix failed push-failed 1 0"
tick; work_all; tick; work_all
FP12=$(row codefix codefix | jq -r '.fingerprint[0:12]')
eq "billed-once: then :r1 opens it from the branch: 1 paid call, 1 claim, 1 branch, 1 more POST, #9707 closes once" \
  "$(lrows codefix) $(nagent) $(claims | grep -c .) $(nposts) $(git --git-dir="$GITO" for-each-ref --format='%(refname:short)' "refs/heads/mr-red/9707-*" | paste -sd' ') $(writes state=closed)" \
  "codefix failed push-failed, codefix:r1 done - 1 1 2 mr-red/9707-$FP12 1"
# No answer to the PR POST: it may be open, so there is no second one.
# TEST-CHANGE (BH-12020): this case expected own-pr-unread to be final, with a main ticket.
# The retry now reads the PRs of the branch first. That read fails here, so no POST is sent.
cf_case own-unread 9708 bug_setup; agent fixer "$FIXER"; printf 'refs/heads/%s\n' "$B" > "$T/reject-refs"
echo none > "$GH_FX/$(fxkey "POST_repos/$SLUG/pulls").status"; tick; work_all; echo 502 > "$(own_prs 9708).status"
for _ in 1 2 3; do tick; work_all; done
eq "transient-retry: an unread own-PR answer and an unread lookup: 1 PR POST over 4 ticks, 1 paid call, 0 issues" "$(lrows codefix) $(nposts) $(nagent) $(issues)" \
  "codefix failed own-pr-unread, codefix:r1 failed own-pr-unread, codefix:r2 failed own-pr-unread 1 1 0"

# --- queued-no-spend (BH-9541 review) ------------------------------------------------------------------------------------------------------------------
# relabel <n> <label or empty> — the labels of PR <n>, as the next read sees them.
relabel() { local f; f="$GH_FX/$(fxkey "repos/$SLUG/pulls/$1").json"; jq -c --arg l "$2" '.labels = (if $l == "" then [] else [{name: $l}] end)' "$f" > "$f.n" && mv -f "$f.n" "$f"; }
for l in queued checking; do
  cf_case "queued-hub-$l" 9793 bug_setup ".labels = [{\"name\":\"$l\"}]"; tick
  eq "queued-no-spend: label $l: no fix lever, 0 lane runs" "$(rows | jq -r 'map(.lever) | join(",")') $(jget 'SELECT count(*) AS n FROM lane_runs' | jq -r '.[0].n')" "observe 0"
done
relabel 9793 ""; agent fixer "$FIXER"; tick; work_all
eq "queued-no-spend: the label is gone: the same head is fixed" "$(row codefix | jq -r .state) $(nagent) $(pushes)" "done 1 1"
cf_case queued-near 9794 bug_setup '.labels = [{"name":"dequeue-watch"},{"name":"queued-solo"}]'; tick
eq "queued-no-spend: another label is no queue" "$(row codefix | jq -r .state)" dispatched
cf_case queued-pool 9795 bug_setup; agent fixer "$FIXER"; tick; relabel 9795 queued; work_all
eq "queued-no-spend: queued after the tick: declined queued, no check ran, 0 calls" "$(row codefix | jq -r '"\(.state) \(.evidence.why) \(.verified_red_at)"') $(nagent)" "declined queued null 0"
# The label comes while the red check runs: the gates are read again before the claim.
QLF="$T/fx/queued-late/$(fxkey "repos/$SLUG/pulls/9796").json"
ql_setup() { bug_setup; put tests/fx.sh "#!/bin/bash\n[ \"\$(bash bin/fx.sh)\" = hello ] && exit 0\n[ -e '$T/ql.flag' ] || cp '$T/ql.json' '$QLF'\nexit 1\n"; }
cf_case queued-late 9796 ql_setup; agent fixer "$FIXER"
jq -c '.labels = [{name: "queued"}]' "$QLF" > "$T/ql.json"
tick; work_all
eq "queued-no-spend: queued during the red run: declined queued, 0 calls, 0 claims" "$(row codefix | jq -r '"\(.state) \(.evidence.why) \(.verified_red_at != null)"') $(nagent) $(claims | grep -c .)" "declined queued true 0 0"
touch "$T/ql.flag"; relabel 9796 ""; tick; work_all
eq "queued-no-spend: and :r1 fixes it when the label is gone" "$(lrows codefix) $(nagent)" "codefix declined queued, codefix:r1 done - 1"

suite_end 'declined dispatched done failed'
