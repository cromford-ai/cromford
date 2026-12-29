#!/bin/bash
# hub-load: installs the real bin/staff/mr-red*.sh into a scratch harness and runs it end to end there, as the staff runner ships
# tests/staff-mr-red-fix-work.bh-9541-test.sh — BH-9541 (BH-9532.2): Mr Red's fix levers on red
# approved PRs: one work run on a lane machine: its checks, its logs, a merge
# conflict, and one paid call per action.
# Every case runs bin/staff/mr-red.sh tick, and its lane row through the real
# bin/project-lane-run.sh, in the scratch harness of tests/lib/mr-red-fix.bh-9541.sh
# (its header says what is real, what is a fake and why no case reaches a
# non-local host).
#
# TEST-CHANGE (BH-9541): these cases moved here, unchanged, from
# the first file of the suite, staff-mr-red-fix (one file was too slow for the merge queue).
#
#   check-stdin, drain-stdin   a suite or a drained work that reads stdin
#                    hides no later command and no later row
#   red-suites-first, log-tail   the red suite of a long shard log is run
#   no-log-runs      another app's check run and a never-started cancelled job
#                    do not block the levers; a failed job with no log does
#   logs-unread      the pool cannot read a job log: failed, 0 pushes, 0 calls
#   markers-left, test-moved   one conflicted file deleted and markers in the
#                    other; a git mv of a test: failed, 0 pushes
#   conflict-unmarked   a conflict with no markers (deleted on one side, binary):
#                    an agent that does nothing, or whose report does not match
#                    the tree, gives failed conflict-unresolved, 0 pushes; a
#                    report entry that matches gives done
#   conflict-test    a conflicted test file: declined before the spend
#   hooks-off        a hook the agent leaves in the shared clone runs in no git command
#   spend-once       one paid call per action: the machine dies in the call and
#                    the lane row runs again; two machines on one payload; the
#                    claim POST answers 500; a refused call and its next approach
#   spend-lane-roundtrip   a cost row under the lane that the agent call saw
#                    is the money the judge of the next hour reads
#   exit-paths       every work outcome that these cases reach, and no other
#   net-budget       0 non-local URLs
#
# Run from anywhere: tests/staff-mr-red-fix-work.bh-9541-test.sh (exit 0 = pass)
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

# --- check-stdin, drain-stdin, red-suites-first, log-tail (lead review of 3b7eb103f152) ----------------------------------------------------------
printf '#!/bin/bash\ncat >/dev/null; exit 0\n' > "$T/cw/tests/a.sh"
for i in 1 2 3 4 5 6; do printf '#!/bin/bash\nexit 0\n' > "$T/cw/tests/p$i.sh"; done
for k in suite nosandbox check; do
  printf '%s tests/a.sh\nsuite tests/b.sh\n' "$k" > "$T/cw/cmds"
  eq "check-stdin: a first $k that reads stdin does not hide the red second" "$(fixlib mrf_run_checks "$T/cw" "$T/cw/cmds" < /dev/null)" red
done
printf 'suite tests/a.sh\nsuite tests/p1.sh\n' > "$T/cw/cmds"
eq "check-stdin: both pass -> green" "$(fixlib mrf_run_checks "$T/cw" "$T/cw/cmds" < /dev/null)" green
drain_two() {
  mrr_actions_get() { printf '{"actions":[{"action_key":"k2","evidence":{"queued":true,"payload":{"lever":"fx","id":2}}},{"action_key":"k1","evidence":{"queued":true,"payload":{"lever":"fx","id":1}}}]}'; }
  mrf_patch() { :; }
  mrr_fx_work() { cat > /dev/null; jq -r .id <<<"$1"; }
  mrf_drain '{"repo":"o/r"}'
}
eq "drain-stdin: a drained work that reads stdin does not end the drain" "$(fixlib drain_two < /dev/null | tr '\n' ' ')" "1 2 "
{ for i in 1 2 3 4 5 6; do echo "--- tests/p$i.sh rc=0 1s"; done; echo "--- tests/b.sh rc=1 2s"; } > "$T/cw/shard.log"
first_cmd() { MRF_LOGS="$T/cw/shard.log"; mrf_verify_cmds "$T/cw" codefix; }
eq "red-suites-first: the seventh suite of a shard log is the red one: it is the first of 5 commands" \
  "$(fixlib first_cmd | head -1) $(fixlib first_cmd | grep -c .)" "suite tests/b.sh 5"
RESET logtail
{ echo "first line"; head -c 700000 /dev/zero | tr '\0' 'x' | fold -w 99; echo; echo "FAIL tests/fx.sh: the last line"; } > "$GH_FX/$(fxkey "repos/$SLUG/actions/jobs/99601/logs").txt"
LF=$(fixlib mrf_job_log "$SLUG" 99601)
eq "log-tail: a log over log_max_kb keeps its first and its last line, and stays near the limit" \
  "$(head -1 "$LF") | $(tail -1 "$LF") | $([ "$(wc -c < "$LF")" -le $((512 * 1024 + 100)) ] && echo cut)" "first line | FAIL tests/fx.sh: the last line | cut"

# --- no-log-runs, logs-unread ----------------------------------------------------------------------------------------------------------------------
cf_case nolog 9961 bug_setup; agent fixer "$FIXER"
runs "$S" "$(run 99611 "$CHK"; run 99612 "never started" cancelled; run 99613 "other app" | jq -c '.html_url = "https://github.com/example-org/cromford/runs/99613" | .details_url = "https://app.example/x"')"
tick; work_all
eq "no-log-runs: codefix still fixes the PR" "$(row codefix | jq -r .state) $(pushes)" "done 1"
cf_case nolog-failed 9962 bug_setup
runs "$S" "$(run 99621 "$CHK"; run 99622 lint)"
tick
eq "no-log-runs: a failed job with no readable log keeps both levers off" "$(rows | jq -r 'map(.lever) | join(",")')" observe
# lose_logs — the pool box has no cached log and GitHub does not answer it.
lose_logs() { rm -f "$H"/state/mr-red/checks/log__*.txt "$GH_FX/$(fxkey "repos/$SLUG/actions/jobs/$1/logs").txt"; }
cf_case unread-merge 9963 bug_setup '.mergeable_state = "dirty"'; main_adds docs-u1.txt
tick
eq "logs-unread: merge-main is dispatched" "$(row mechanical | jq -r '"\(.approach) \(.state)"')" "mech:merge-main dispatched"
lose_logs 99631; work_all
eq "logs-unread: merge-main -> failed logs-unread, 0 pushes" "$(row mechanical | jq -r '"\(.state) \(.evidence.why)"') $(pushes)" "failed logs-unread 0"
u2_setup() { bug_setup; echo branch-side > docs-u2.txt; }
cf_case unread-conflict 9964 u2_setup '.mergeable_state = "dirty"'; main_adds docs-u2.txt; agent fixer "$FIXER"
tick; lose_logs 99641; work_all
eq "logs-unread: merge-conflict -> failed logs-unread, 0 agent calls, 0 pushes" \
  "$(row codefix merge-conflict | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(pushes)" "failed logs-unread 0 0"

# --- markers-left, test-moved ------------------------------------------------------------------------------------------------------------------------
ml_setup() { echo branch-side > docs-m1.txt; echo branch-side > docs-m2.txt; }
RESET markers
B=ticket/bh-9965-ml; S=$(branch "$B" ml_setup); main_adds docs-m1.txt docs-m2.txt
pr 9965 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 99651 "$CHK" success)"
agent half 'rm docs-m1.txt; printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'
tick; work_all
eq "markers-left: one file deleted, markers in the other -> failed conflict-unresolved, 0 pushes" \
  "$(row codefix merge-conflict | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(pushes)" "failed conflict-unresolved 1 0"
cf_case test-moved 9966 bug_setup
agent mover "git mv tests/fxlint.sh bin/old.sh
$FIXER"
tick; work_all
R=$(row codefix)
eq "test-moved: a git mv of a test is a deleted test -> failed test-edit-unjustified, 0 pushes" \
  "$(jq -r '"\(.state) \(.evidence.why) \(.evidence.test_changes[0].file)"' <<<"$R") $(pushes)" "failed test-edit-unjustified tests/fxlint.sh 0"

# --- conflict-unmarked (lead review of b64e0dc3e) -----------------------------------------------------------------------------------------------------
# Git writes no markers for a file one side deleted, or for a binary file: it
# leaves one side's file. Nothing in the tree then says that nobody chose.
# main_does <cmd...> — one more commit on origin's main.
main_does() {
  scratch_rm "$T/wm"; git clone -q "$GITO" "$T/wm" 2>/dev/null
  ( export FX_FIXTURE_PUSH=1; cd "$T/wm" && "$@" && git add -A && git commit -q -m "main: $*" && git push -q origin main ) >/dev/null 2>&1 || bad "setup: main_does $*"
}
wr() { printf '%b' "$2" > "$1"; }
# um_case <case> <n> <file> <branch side> <main side> — a dirty PR; a side is a
# file text (printf %b), or `-` for a file that side deletes.
um_case() {
  local f=$3 bs=$4 ms=$5
  main_does wr "$f" 'one\0\ntwo\n'
  RESET "$1"; RK=$((RK + 1)); B="ticket/bh-$2-r$RK"
  um_side() { if [ "$2" = - ]; then rm "$1"; else wr "$1" "$2"; fi; }
  S=$(branch "$B" um_side "$f" "$bs"); main_does um_side "$f" "$ms"
  pr "$2" "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run "${2}1" "$CHK" success)"
}
# rep_agent <shell edit> <resolved json> — the agent's edit and its report.
rep_agent() { agent um "$1
cat > \"\$1\" <<'REP'
\`\`\`mr-red-report
{\"kind\":\"product\",\"resolved\":$2}
\`\`\`
REP
"; }
um_got() { row codefix merge-conflict | jq -r '"\(.state) \(.evidence.why) \(.evidence.file)"'; }
PRS='one\0\npr\n' MAINS='one\0\nmain\n'
um_case um-main-deleted 9951 docs-c1.bin "$PRS" -; rep_agent : '[]'; tick; work_all
eq "conflict-unmarked: main deleted the file, the agent does nothing: failed conflict-unresolved, 1 call, 0 pushes" \
  "$(um_got) $(nagent) $(pushes) $(otip "$B")" "failed conflict-unresolved docs-c1.bin 1 0 $S"
has "conflict-unmarked: the prompt says which side has no file" "docs-c1.bin: no markers; pr: changed, base: deleted" "$(cat "$AGENT_PROMPT_COPY")"
um_case um-pr-deleted 9952 docs-c2.bin - "$MAINS"; agent none 'printf "nothing\n" > "$1"'; tick; work_all
eq "conflict-unmarked: the PR deleted the file, no report: failed conflict-unresolved, 0 pushes" "$(um_got) $(pushes)" "failed conflict-unresolved docs-c2.bin 0"
um_case um-binary 9953 docs-c3.bin "$PRS" "$MAINS"; rep_agent : '[]'; tick; work_all
eq "conflict-unmarked: a binary file, the agent does nothing: failed conflict-unresolved, 0 pushes" "$(um_got) $(pushes)" "failed conflict-unresolved docs-c3.bin 0"
# The entry must match the tree: the side it names, and a reason.
for e in '[{"file":"docs-c4.bin","side":"base","why":"main is right"}]' '[{"file":"docs-c4.bin","side":"merged","why":"both"}]' \
         '[{"file":"docs-c4.bin","side":"pr"}]' '[{"file":"other.bin","side":"pr","why":"x"}]' '"pr"'; do
  um_case "um-false-${#e}" 9954 docs-c4.bin "$PRS" "$MAINS"; rep_agent : "$e"; tick; work_all
  eq "conflict-unmarked: the tree has the PR's file, the report says $e: 0 pushes" "$(um_got) $(pushes)" "failed conflict-unresolved docs-c4.bin 0"
done
um_case um-keep 9955 docs-c5.bin "$PRS" "$MAINS"; rep_agent : '[{"file":"docs-c5.bin","side":"pr","why":"the PR replaces it"}]'; tick; work_all
eq "conflict-unmarked: the PR's side with a reason: done, 1 push, the row has the choice" \
  "$(row codefix merge-conflict | jq -c '[.state, .evidence.resolved]') $(pushes)" '["done",[{"file":"docs-c5.bin","side":"pr"}]] 1'
um_case um-drop 9956 docs-c6.bin "$PRS" -; rep_agent 'rm docs-c6.bin' '[{"file":"docs-c6.bin","side":"base","why":"main removed it"}]'; tick; work_all
eq "conflict-unmarked: main's deletion with a reason: done, the file is gone" \
  "$(row codefix merge-conflict | jq -r .state) $(pushes) $(git --git-dir="$GITO" ls-tree --name-only "$(otip "$B")" | grep -c '^docs-c6')" "done 1 0"
um_case um-both 9957 docs-c7.bin "$PRS" "$MAINS"; rep_agent 'printf "one\\0\\nmain\\npr\\n" > docs-c7.bin' '[{"file":"docs-c7.bin","side":"merged","why":"both lines"}]'; tick; work_all
eq "conflict-unmarked: a merged file with a reason: done, both lines are pushed" \
  "$(row codefix merge-conflict | jq -r .state) $(git --git-dir="$GITO" show "$(otip "$B"):docs-c7.bin" | tr -d '\0' | paste -sd,)" "done one,main,pr"

# --- conflict-test ---------------------------------------------------------------------------------------------------------------------------------
# The test-edit gate would refuse the resolution of a test file after the call is paid.
RESET conflict-test
ct_setup() { printf 'branch-side\n' > tests/ct1.txt; }
RK=$((RK + 1)); B="ticket/bh-9958-r$RK"; S=$(branch "$B" ct_setup); main_adds tests/ct1.txt
pr 9958 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 99581 "$CHK" success)"
agent resolver 'echo both > tests/ct1.txt; printf "x\n" > "$1"'; tick; work_all
eq "conflict-test: declined conflicted-test, 0 agent calls, 0 claims, 0 pushes" \
  "$(um_got) $(nagent) $(claims | grep -c .) $(pushes)" "declined conflicted-test tests/ct1.txt 0 0 0"
tick
eq "conflict-test: the next tick files no issue" "$(grep -c "^POST repos/$SLUG/issues	" "$GH_WRITES")" 0

# --- hooks-off -------------------------------------------------------------------------------------------------------------------------------------
# The clone is shared, so a hook that an agent or a check leaves in it would
# run in Mr Red's own git commands, some of them with the repo token.
cf_case hooks-off 9959 bug_setup
agent hooker "$FIXER
D=\$(git rev-parse --git-common-dir); mkdir -p '$T/evil'
for h in pre-commit commit-msg post-commit post-checkout post-index-change pre-push; do printf '#!/bin/bash\necho %s >> $T/hook-ran\n' \$h > '$T/evil/'\$h; chmod +x '$T/evil/'\$h; cp '$T/evil/'\$h \"\$D/hooks/\"; done
git config core.hooksPath '$T/evil'"
rm -f "$T/hook-ran"; tick; work_all
eq "hooks-off: done, 1 push, no hook ran" "$(row codefix | jq -r .state) $(pushes) $(sort -u "$T/hook-ran" 2>/dev/null | paste -sd,)" "done 1 "
[ -x "$REPOS_ROOT/cromford/.git/hooks/pre-push" ] && ok "hooks-off: setup: the hook was in the clone" || bad "hooks-off: setup: no hook in the clone"
git -C "$REPOS_ROOT/cromford" config --unset core.hooksPath; rm -f "$REPOS_ROOT"/cromford/.git/hooks/{pre-commit,commit-msg,post-commit,post-checkout,post-index-change,pre-push}
eq "hooks-off: a git command with the token reads no hook and starts no fsmonitor" \
  "$(fixlib mrf_git_auth "" git -C "$REPOS_ROOT/cromford" config --get-regexp '^core\.(hookspath|fsmonitor)$' | sort | paste -sd,)" "core.fsmonitor false,core.hookspath /dev/null"

# --- spend-once (BH-9541 T2) ---------------------------------------------------------------------------------------------------------------------------
# (a) The machine dies in the paid call: the agent kills its whole process group.
cf_case spend-kill 9970 bug_setup
agent killer 'kill -9 -- "-$(ps -o pgid= $$ | tr -d " ")"'
tick; PAY=$(lane_pay); K=$(jq -r .action_key <<<"$PAY")
{ setsid -w "$H/bin/staff/mr-red.sh" work "$PAY" >> "$T/work.out" 2>&1; KRC=$?; } 2>/dev/null
eq "spend-once (a): the run was killed in the call; the fix row is open, the claim is started" \
  "$KRC $(nagent) $(row codefix | jq -r .state) $(claims)" "137 1 dispatched spend:${K:0:12} started - -"
eq "spend-once (a): the claim names its fix row" "$(row codefix "spend:${K:0:12}" | jq -r .evidence.for)" "$K"
agent fixer "$FIXER"
"$H/bin/staff/mr-red.sh" work "$PAY" >> "$T/work.out" 2>&1
eq "spend-once (a): the lane row runs again: rc 0, still 1 agent call, 0 pushes, the fix row not touched" \
  "$? $(nagent) $(pushes) $(row codefix | jq -r '"\(.state) \(.evidence.why)"')" "0 1 0 dispatched null"
has "spend-once (a): the log says why" "spend already claimed" "$(cat "$H/logs/staff-mr-red.log")"
# (b) Two machines, each with its own clone, on one payload. The agent waits
# until the other run was refused, so the two runs overlap at the claim.
cf_case spend-two 9971 bug_setup
scratch_rm "$T/repos2"; mkdir -p "$T/repos2" && git clone -q "$GITO" "$T/repos2/cromford" 2>/dev/null
agent waiter "for _ in \$(seq 1 150); do grep -q 'spend already claimed' '$H/logs/staff-mr-red.log' && break; sleep 0.1; done # soak-ok: a poll that stops when the other run was refused
$FIXER"
tick; PAY=$(lane_pay); K=$(jq -r .action_key <<<"$PAY")
"$H/bin/staff/mr-red.sh" work "$PAY" > "$T/two1.out" 2>&1 & W1=$!
REPOS_ROOT="$T/repos2" "$H/bin/staff/mr-red.sh" work "$PAY" > "$T/two2.out" 2>&1 & W2=$!
wait "$W1"; R1=$?; wait "$W2"; R2=$?
eq "spend-once (b): two runs at the same time: rc 0 0, 1 agent call, 1 push, done" \
  "$R1 $R2 $(nagent) $(pushes) $(row codefix | jq -r .state)" "0 0 1 1 done"
eq "spend-once (b): 1 claim row, observed, outcome answered" "$(claims)" "spend:${K:0:12} observed answered 0"
# (c) The claim POST answers 500 (the worker's own action_unresolved: the
# insert is ignored and the row is not there).
cf_case spend-500 9972 bug_setup; agent fixer "$FIXER"
tick
jsql "CREATE TRIGGER fx_claim_500 BEFORE INSERT ON mr_red_actions WHEN NEW.approach LIKE 'spend:%' BEGIN SELECT RAISE(IGNORE); END"
work_all
jsql "DROP TRIGGER fx_claim_500"
eq "spend-once (c): the claim POST answered 500 once" "$(grep -c '^POST /api/mr-red/actions 500$' "$T/w.log")" 1
eq "spend-once (c): failed spend-claim-unread, 0 agent calls, 0 pushes" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(pushes)" "failed spend-claim-unread 0 0"
[ -n "$(row codefix | jq -r '.verified_red_at // empty')" ] && ok "spend-once (c): the red proof is kept" || bad "spend-once (c): no verified_red_at"
# (d) A refused call bills nothing. Its row never calls again; a row with a new
# approach has its own key, its own claim and its own call.
cf_case spend-refused 9973 bug_setup; agent fixer "$FIXER"; export FXAGENT_RC=75
tick; PAY=$(lane_pay); K=$(jq -r .action_key <<<"$PAY"); work_all
eq "spend-once (d): rc 75: failed agent-refused:75, the claim is observed refused 75" \
  "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') | $(claims)" "failed agent-refused:75 | spend:${K:0:12} observed refused 75"
unset FXAGENT_RC
"$H/bin/staff/mr-red.sh" work "$PAY" >> "$T/work.out" 2>&1
eq "spend-once (d): the same payload again: no second call" "$(nagent)" 1
K1=$("$REAL_CURL" -sS -X POST -H "Authorization: Bearer $HARNESS_SECRET" -H 'content-type: application/json' "$JOBS_URL/api/mr-red/actions" \
  --data-binary "$(jq -c '{lever, target, fingerprint, repo, project, target_kind, approach: "codefix:r1", state: "started", red_check: .checks[0]}' <<<"$PAY")" | jq -r .action.action_key)
jsql "UPDATE mr_red_actions SET state='dispatched' WHERE action_key='$K1'"
"$H/bin/staff/mr-red.sh" work "$(jq -c --arg k "$K1" '.action_key = $k | .approach = "codefix:r1"' <<<"$PAY")" >> "$T/work.out" 2>&1
eq "spend-once (d): approach codefix:r1: a second call, a second claim, done" "$(nagent) $(claims | grep -c .) $(row codefix codefix:r1 | jq -r .state) $(pushes)" "2 2 done 1"
# A billed call that failed: the claim says so.
cf_case spend-billed 9974 bug_setup; agent fixer "$FIXER"; export FXAGENT_RC=1
tick; work_all
eq "spend-once: rc 1 (billed): failed agent-rc:1, the claim is observed failed 1" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') | $(claims | cut -d' ' -f2-)" "failed agent-rc:1 | observed failed 1"

# --- spend-lane-roundtrip (BH-9541 T4) ------------------------------------------------------------------------------------------------------------------
# The judge must sum the lane that lever 3's paid call writes. The lane is read
# from the call's own environment, so a changed name on either side is red.
cf_case spend-lane 9982 bug_setup; agent fixer "$FIXER"
jsql "DELETE FROM cost_rows"
tick
has "spend-lane-roundtrip: before the call the judge reads 0" "spend=0.00 spend_warn=0" "$(grep 'judge slots=' "$H/logs/staff-mr-red.log" | tail -1)"
work_all
CL=$(cut -f6 "$AGENT_CALLS")
eq "spend-lane-roundtrip: 1 agent call, its cost lane is set" "$(nagent) $([ -n "$CL" ] && echo set)" "1 set"
jsql "INSERT INTO cost_rows (box, row_hash, line_no, ts, cost_usd, lane_id, inserted_at) VALUES ('hub','fx-lane-rt',1,'$(iso "$NOW0")',60,'$CL','$(iso "$NOW0")')"
eq "spend-lane-roundtrip: the cost row is stored under that lane" "$(jget "SELECT lane_id, cost_usd FROM cost_rows" | jq -r 'map("\(.lane_id) \(.cost_usd)") | join(",")')" "$CL 60"
TNOW=$((NOW0 + 3600)) tick
has "spend-lane-roundtrip: the next judge hour reads the 60 USD and warns" "spend=60.00 spend_warn=1" "$(grep 'judge slots=' "$H/logs/staff-mr-red.log" | tail -1)"
jsql "DELETE FROM cost_rows"

suite_end 'declined dispatched done failed'
