#!/bin/bash
# hub-load: installs the real bin/staff/mr-red*.sh into a scratch harness and runs it end to end there, as the staff runner ships
# tests/staff-mr-red-fix-guards.bh-9541-test.sh — BH-9541 (BH-9532.2): Mr Red's fix levers on red
# approved PRs: the stale rule, late pushes, holds, the prompt, what a push may
# hold, unread repos and the settings rows.
# Every case runs bin/staff/mr-red.sh tick, and its lane row through the real
# bin/project-lane-run.sh, in the scratch harness of tests/lib/mr-red-fix.bh-9541.sh
# (its header says what is real, what is a fake and why no case reaches a
# non-local host).
#
# TEST-CHANGE (BH-9541): these cases moved here, unchanged, from
# the first file of the suite, staff-mr-red-fix (one file was too slow for the merge queue).
#
#   stale            a row nobody touched for dispatch_stale_min minutes
#   late-push        a row closed or unread before the push: 0 pushes
#   loop-ignores-transient   a network fault is not a fix that looped
#   held-no-spend    a hold on the ticket, or a hold nobody can read, before the
#                    spend: declined, 0 agent calls, 0 claims, 0 pushes
#   prompt-window    the prompt has the log lines around the first failure
#   commit-index-only   what a check writes into the tree is not in the push
#   test-path-table  which paths the test-edit gate reads, a quoted path too
#   secret-token     the credential re-seat runs with the repo's App token
#   one-repo-down    an unread repo is named; the other repos give their items
#   knob-fallbacks   every staff.mr-red.* row of the fragment equals the default its
#                    reader passes; fix_rounds_read_limit over 500 reads 500
#   exit-paths       every work outcome that these cases reach, and no other
#   net-budget       0 non-local URLs
#
# Run from anywhere: tests/staff-mr-red-fix-guards.bh-9541-test.sh (exit 0 = pass)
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

# --- stale (BH-9541 T6) --------------------------------------------------------------------------------------------------------------------------------
# aged <case> <n> <minutes> <state> <evidence> — one codefix row last touched that long ago.
aged() { red_pr "$1" "$2"; RNOW=$(date -u +%s); seedr codefix codefix "$4" "$5" "$2" "$FP" "$CHK" $((RNOW - $3 * 60)); KA=$(keyof codefix "#$2" "$FP" codefix); }
aged stale-241 9721 241 dispatched '{}'; tick
eq "stale: 241 min, no claim: failed stale, and the same tick tries again" "$(lrows codefix)" "codefix failed stale, codefix:r1 dispatched -"
has "stale: the tick logs the count" "stale rows: read=1 stale=1 agent-interrupted=0" "$(cat "$H/logs/staff-mr-red.log")"
aged stale-claim 9722 241 dispatched '{}'
seedr codefix "spend:${KA:0:12}" started "{\"for\":\"$KA\"}" 9722 "$FP" "$CHK" $((RNOW - 240 * 60 + 600)); tick
eq "stale: 241 min with a claim: agent-interrupted, no second call: the main ticket" "$(lrows codefix) $(issues)" "codefix failed agent-interrupted, main-ticket done - 1"
eq "stale: its claim row is observed" "$(claims)" "spend:${KA:0:12} observed interrupted -"
has "stale: the issue names the interrupted call" "one fix attempt ended agent-interrupted" "$(issue_body)"
aged stale-239 9723 239 dispatched '{}'; tick
eq "stale: 239 min stays" "$(lrows codefix)" "codefix dispatched -"
aged stale-queued 9724 241 dispatched '{"queued":true}'; tick
eq "stale: a queued row stays" "$(lrows codefix)" "codefix dispatched -"
aged stale-started 9725 241 started '{}'; tick
eq "stale: a row that no dispatch followed (started) is closed too" "$(lrows codefix)" "codefix failed stale, codefix:r1 dispatched -"
aged stale-orphan 9726 241 done '{"pushed_sha":"x"}'
seedr codefix "spend:${KA:0:12}" started "{\"for\":\"$KA\"}" 9726 "$FP" "$CHK" $((RNOW - 241 * 60)); tick
eq "stale: a claim whose fix row is closed goes to observed" "$(claims) $(lrows codefix)" "spend:${KA:0:12} observed interrupted - codefix done -"
aged stale-unread 9727 241 dispatched '{}'; FX_STALEGET_FAIL=1 tick
eq "stale: an unread list closes nothing" "$(lrows codefix)" "codefix dispatched -"
has "stale: and the log says so" "stale rows not read" "$(cat "$H/logs/staff-mr-red.log")"
aged stale-claim-unread 9728 241 dispatched '{}'; FX_HISTGET_FAIL=1 tick
eq "stale: an unread claim lookup closes nothing" "$(lrows codefix)" "codefix dispatched -"
aged stale-other 9729 241 dispatched '{}'; jsql "UPDATE mr_red_actions SET lever='culprit' WHERE target='#9729'"; tick
eq "stale: another lever's row is not touched" "$(row culprit | jq -r .state)" dispatched
aged stale-observe 9730 241 dispatched '{}'; setk staff.mr-red.level observe; tick
eq "stale: level observe closes nothing" "$(lrows codefix)" "codefix dispatched -"

# --- late-push (BH-9541 T6) ----------------------------------------------------------------------------------------------------------------------------
# The row is closed while the green check runs: the late machine does not push.
CLOSE="curl -sS -X POST \"\$JOBS_URL/__sql\" --data-binary \"UPDATE mr_red_actions SET state='failed' WHERE approach NOT LIKE 'spend:%'\" >/dev/null"
lp_setup() { bug_setup; put tests/fx.sh "#!/bin/bash\n[ \"\$(bash bin/fx.sh)\" = hello ] || exit 1\n$CLOSE\n"; }
cf_case late-push 9731 lp_setup; agent fixer "$FIXER"; tick; work_all
eq "late-push: codefix: 0 pushes, the row stays closed, 0 PR writes" "$(pushes) $(row codefix | jq -r .state) $(writes pulls)" "0 failed 0"
has "late-push: the log says why" "row closed before the push" "$(cat "$H/logs/staff-mr-red.log")"
lpm_setup() { sp_setup; put "$SPN" "#!/bin/bash\nls catalog/state-paths.d/*mr-red* >/dev/null 2>&1 || exit 1\n$CLOSE\n"; }
mech_case late 9732 lpm_setup "UNCLASSIFIED state/fx-cache (bin/fxc.sh)" mech:catalog
eq "late-push: mechanical: 0 pushes, the row stays closed" "$(pushes) $(jq -r .state <<<"$M")" "0 failed"
lpg_setup() { put tests/fx.sh "#!/bin/bash\n$CLOSE\n"; }
cf_case late-merge 9733 lpg_setup '.mergeable_state = "dirty"'; on_branch main put late-main.txt 'x\n'; tick; work_all
eq "late-push: merge-main: 0 pushes, the row stays closed" "$(pushes) $(row mechanical | jq -r '"\(.approach) \(.state)"')" "0 mech:merge-main failed"
# The row cannot be read before the push: no push.
lpu_setup() { bug_setup; put tests/fx.sh "#!/bin/bash\n[ \"\$(bash bin/fx.sh)\" = hello ] || exit 1\ntouch '$T/hist-fail'\n"; }
cf_case late-unread 9734 lpu_setup; agent fixer "$FIXER"; tick; work_all; rm -f "$T/hist-fail"
eq "late-push: an unread row: failed unread, 0 pushes" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(pushes)" "failed unread 0"
# A merge-conflict row that is already closed is not opened again by lever 20.
RESET mc-closed
RK=$((RK + 1)); B="ticket/bh-9735-r$RK"; S=$(branch "$B" mr_setup); main_adds docs-r2.txt
pr 9735 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 97351 "$CHK" success)"; agent fixer "$FIXER"
tick; seedr codefix merge-conflict failed '{"why":"conflict-unresolved"}' 9735 "$(fpof 9735 mergeable:dirty "$S")" mergeable:dirty; work_all
eq "late-push: a closed merge-conflict row stays closed, 0 agent calls" "$(lrows mechanical) / $(lrows codefix) $(nagent)" "mech:merge-main failed merge-conflict / merge-conflict failed conflict-unresolved 0"

# --- loop-ignores-transient (BH-9541 T6) ---------------------------------------------------------------------------------------------------------------
# heads <n> <approach> <state> <evidence> <count> — that row on so many earlier heads of PR <n>.
heads() { local k; for k in $(seq 1 "$5"); do seedr codefix "$2" "$3" "$4" "$1" "$(printf '%064x' $((k + 50)))"; done; }
red_pr loop-transient 9741; heads 9741 codefix failed '{"why":"push-failed"}' 3; heads 9741 codefix:r1 failed '{"why":"stale"}' 3; tick
eq "loop-ignores-transient: 6 transient rows are no loop: codefix acts" "$(rows | jq -r --arg f "$FP" '[.[] | select(.fingerprint == $f) | "\(.approach) \(.state)"] | join(",")')" "codefix dispatched"
red_pr loop-retries 9742; heads 9742 codefix:r1 failed '{"why":"still-red"}' 3; tick
eq "loop-ignores-transient: codefix:r1 counts as codefix: the main ticket" "$(issues) $(row codefix | jq -r '"\(.approach) \(.state)"')" "1 main-ticket done"
has "loop-ignores-transient: the issue says looped 3 times" "looped 3 times" "$(issue_body)"
# A done row whose outcome was measured is still an earlier try.
red_pr loop-measured 9744; heads 9744 codefix cleared '{"pushed_sha":"x"}' 2; seedr codefix codefix returned '{"pushed_sha":"x"}' 9744 "$(printf '%064x' 60)"; tick
eq "loop-ignores-transient: cleared and returned rows count: the main ticket" "$(issues) $(row codefix | jq -r '"\(.approach) \(.state)"')" "1 main-ticket done"
# The row of the head in work is no earlier try: the third fix is waited for.
red_pr loop-current 9743; heads 9743 codefix done '{"pushed_sha":"x"}' 2; tick; tick
eq "loop-ignores-transient: two earlier rows and one in work: the next tick waits" "$(issues) $(rows | jq -r --arg f "$FP" '[.[] | select(.fingerprint == $f) | "\(.lever) \(.state)"] | join(",")') $(last | grep -o 'replay=1')" "0 codefix dispatched replay=1"

# --- held-no-spend (BH-9541 T7) ------------------------------------------------------------------------------------------------------------------------
# The hold is read from the ticket's GitHub issue, so the project is on an issues
# board (board_prefix "-") for these cases.
cp "$H/fleet.conf" "$T/fleet.keep"
printf 'cromford %s https://board.example - 2 hub\n' "$SLUG" > "$H/fleet.conf"
# issue <n> <comments-json> — the issue and its thread as hold.sh reads them.
issue() {
  jq -nc --argjson n "$1" '{number: $n, state: "open", title: "Fixture", body: "Fix the greeting.", labels: [{name: "ai-build"}]}' > "$GH_FX/$(fxkey "repos/$SLUG/issues/$1").txt"
  printf '%s' "$2" > "$GH_FX/$(fxkey "repos/$SLUG/issues/$1/comments?per_page=100").txt"
}
HOLDC='[{"id":1,"body":"HOLD: a person fixes this one.","created_at":"2026-11-28T10:00:00Z","author_association":"OWNER","user":{"login":"fixture-lead","type":"User"}}]'
cf_case held 9751 bug_setup; agent fixer "$FIXER"; issue 9751 "$HOLDC"; tick; work_all
eq "held-no-spend: codefix: declined held, 0 agent calls, 0 claims, 0 pushes" \
  "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(claims | grep -c .) $(pushes)" "declined held 0 0 0"
has "held-no-spend: the row names the hold" "hold:comment" "$(row codefix | jq -r .evidence.hold)"
eq "held-no-spend: no check ran before the hold was read" "$(row codefix | jq -r .verified_red_at)" null
cf_case held-unread 9752 bug_setup; agent fixer "$FIXER"; tick; work_all
eq "held-no-spend: the hold cannot be read: declined unread, 0 agent calls, 0 claims, 0 pushes" \
  "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(claims | grep -c .) $(pushes)" "declined unread 0 0 0"
cf_case held-clear 9753 bug_setup; agent fixer "$FIXER"; issue 9753 '[]'; tick; work_all
eq "held-no-spend: no hold: 1 agent call, 1 push, done" "$(row codefix | jq -r .state) $(nagent) $(pushes)" "done 1 1"
RESET held-mech
RK=$((RK + 1)); B="ticket/bh-9754-r$RK"; S=$(branch "$B" sp_setup)
pr 9754 "$B" "$S"; runs "$S" "$(run 97541 "$CHK")"; joblog 97541 "UNCLASSIFIED state/fx-cache (bin/fxc.sh)"; issue 9754 "$HOLDC"; tick; work_all
eq "held-no-spend: mechanical: declined held, 0 pushes" "$(row mechanical | jq -r '"\(.state) \(.evidence.why)"') $(pushes)" "declined held 0"
cp "$T/fleet.keep" "$H/fleet.conf"

# --- prompt-window (BH-9541 T7) ------------------------------------------------------------------------------------------------------------------------
# biglog <line 5000> — 6,000 log lines.
biglog() { awk -v f="$1" 'BEGIN { for (i = 1; i <= 6000; i++) print (i == 5000 && f != "" ? f : "line " i " of the log") }'; }
plog() { sed -n '/^## Failing log/,/^## Ticket body/p' "$AGENT_PROMPT_COPY" | sed '1d;$d' | sed '/^$/d'; }
cf_case window 9755 bug_setup; agent fixer "$FIXER"; joblog 97551 "$(biglog 'FAIL tests/fx.sh: got helo')"; tick; work_all
has "prompt-window: line 5000 of 6000 is in the prompt" "FAIL tests/fx.sh: got helo" "$(plog)"
eq "prompt-window: 200 lines, some before the failure and some after it" \
  "$(plog | grep -c .) $(plog | grep -c '^line 4999 of the log$') $(plog | grep -c '^line 5001 of the log$')" "200 1 1"
has "prompt-window: the heading says which lines" "of 6000)" "$(grep '^## Failing log' "$AGENT_PROMPT_COPY")"
win() { MRF_LOGS="$T/cw/win.log"; mrf_log_window 10 | sed 1d | sed -n '1p;$p' | tr '\n' '|'; }
for t in 'FAIL x' 'not ok 3 - x' '--- tests/b.sh rc=1 2s' 'TIMEOUT tests/b.sh' '##[error]Process completed with exit code 1.'; do
  biglog "$t" > "$T/cw/win.log"
  eq "prompt-window: '$t': a window of 10 around line 5000" "$(fixlib win)" "line 4995 of the log|line 5004 of the log|"
done
for t in 'ok 3 - handles failures' '--- tests/a.sh rc=0 1s' 'PASS: 12 FAIL: 0' 'RB_TIMEOUT=5'; do
  biglog "$t" > "$T/cw/win.log"
  eq "prompt-window: '$t' is no failure line: the last 10 lines" "$(fixlib win)" "line 5991 of the log|line 6000 of the log|"
done
{ echo 'FAIL at the top'; biglog ''; } > "$T/cw/win.log"
eq "prompt-window: a failure on line 1: the first 10 lines" "$(fixlib win)" "FAIL at the top|line 9 of the log|"
{ biglog ''; echo 'FAIL at the end'; } > "$T/cw/win.log"
eq "prompt-window: a failure on the last line: the last 10 lines" "$(fixlib win)" "line 5992 of the log|FAIL at the end|"
printf 'one\nFAIL two\nthree\n' > "$T/cw/win.log"
eq "prompt-window: a log shorter than the window is complete" "$(fixlib win)" "one|three|"

# --- commit-index-only (BH-9541 T7) --------------------------------------------------------------------------------------------------------------------
# The check writes a new file and changes a tracked one each time it runs: in the
# red run, when the agent runs it, and in the green run.
ju_setup() {
  bug_setup; echo base > tracked.log
  put tests/fx.sh '#!/bin/bash\necho x > junk.txt; echo dirty > tracked.log\n[ "$(bash bin/fx.sh)" = hello ] || { echo "FAIL tests/fx.sh"; exit 1; }\n'
}
pushed() { local nt; nt=$(otip "$B"); git --git-dir="$GITO" diff --name-only "$S" "$nt" | paste -sd' '; }
cf_case junk 9756 ju_setup; agent fixer "$FIXER"; tick; work_all
eq "commit-index-only: codefix: done, the push holds the fix only" "$(row codefix | jq -r .state) $(pushed)" "done bin/fx.sh"
cf_case junk-agent 9757 ju_setup; agent runner "$FIXER
echo new > bin/helper.sh; echo sp > 'docs a.txt'; bash tests/fx.sh; git add -A"
tick; work_all
eq "commit-index-only: the agent ran the check and staged everything: its own files only" "$(row codefix | jq -r .state) $(pushed)" "done bin/fx.sh bin/helper.sh docs a.txt"
cf_case junk-only 9758 ju_setup; agent idle 'bash tests/fx.sh; printf "nothing\n" > "$1"'; tick; work_all
eq "commit-index-only: only the check changed the tree: failed agent-empty, 0 pushes" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(pushes)" "failed agent-empty 0"
rm_setup() { ju_setup; echo old > gone.txt; }
cf_case junk-rm 9759 rm_setup; agent remover "$FIXER
git rm -q gone.txt"
tick; work_all
eq "commit-index-only: a file the agent removed with git rm is removed" "$(row codefix | jq -r .state) $(pushed)" "done bin/fx.sh gone.txt"
# The green run tests the tree that is pushed: a fix that needs a left-out file is red.
need_setup() { bug_setup; put tests/fx.sh '#!/bin/bash\n[ -e junk.txt ] && [ -e bin/ok ] && exit 0\necho x > junk.txt; echo "FAIL tests/fx.sh"; exit 1\n'; }
cf_case junk-need 9760 need_setup; agent needer 'touch bin/ok; echo x > junk.txt; printf "x\n" > "$1"'; tick; work_all
eq "commit-index-only: green needs a file that is left out: still-red, 0 pushes" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(pushes)" "failed still-red 0"
jm_setup() { sp_setup; echo base > tracked.log; put "$SPN" '#!/bin/bash\necho x > junk.txt; echo dirty > tracked.log\ngrep -qs fx-cache catalog/state-paths.d/*mr-red*.json || exit 1\n'; }
mech_case junk 9761 jm_setup "UNCLASSIFIED state/fx-cache (bin/fxc.sh)" mech:catalog
eq "commit-index-only: mechanical: done, the push and the row hold the new row only" "$(jq -r '"\(.state) \(.evidence.files | join(" "))"' <<<"$M") $(pushed)" \
  "done catalog/state-paths.d/9761-mr-red-fx-cache.json catalog/state-paths.d/9761-mr-red-fx-cache.json"
jc_setup() { echo branch-side > docs-j1.txt; put tests/jc.sh '#!/bin/bash\necho x > junk-green.txt\n'; }
RESET junk-conflict
RK=$((RK + 1)); B="ticket/bh-9762-r$RK"; S=$(branch "$B" jc_setup); main_adds docs-j1.txt
pr 9762 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 97621 "$CHK")"; joblog 97621 "FAIL tests/jc.sh"
agent resolver 'echo resolved > docs-j1.txt; printf "x\n" > "$1"'; tick; work_all
eq "commit-index-only: merge-conflict: done, the resolution is pushed, the green run's file is not" \
  "$(row codefix merge-conflict | jq -r .state) $(git --git-dir="$GITO" show "$(otip "$B"):docs-j1.txt") $(git --git-dir="$GITO" ls-tree --name-only "$(otip "$B")" | grep -c junk)" "done resolved 0"

# The agent resolves a conflict with git rm: the path is in neither the index nor the tree.
jr_setup() { echo branch-side > docs-j2.txt; }
RESET conflict-rm
RK=$((RK + 1)); B="ticket/bh-9765-r$RK"; S=$(branch "$B" jr_setup); main_adds docs-j2.txt
pr 9765 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 97651 "$CHK" success)"
agent rmer 'for f in $(git ls-files -u | cut -f2 | sort -u); do git rm -q "$f"; done; printf "x\n" > "$1"'; tick; work_all
eq "commit-index-only: merge-conflict: a file resolved with git rm: done, the file is gone" \
  "$(row codefix merge-conflict | jq -r .state) $(pushes) $(git --git-dir="$GITO" ls-tree --name-only "$(otip "$B")" | grep -c '^docs-j2')" "done 1 0"

# --- test-path-table (BH-9541 T7) ----------------------------------------------------------------------------------------------------------------------
istest() { ( . "$H/bin/lib/mr-red.sh"; . "$H/bin/staff/mr-red.d/30-codefix.sh"; _mrr_cf_is_test "$1" ) >/dev/null 2>&1 && echo test || echo product; }
for t in tests/x.sh=test src/x.test.ts=test src/x.spec.ts=test e2e/login.ts=test apps/web/e2e/login.ts=test src/__tests__/x.ts=test __tests__/x.ts=test \
         src/x.spec-helper.ts=test src/x_test.go=test .github/workflows/ci.yml=test \
         src/spectrum.ts=product src/config-e2e.ts=product src/spec.ts=product src/e2e.ts=product bin/fx.sh=product src/latest/x.ts=product; do
  eq "test-path-table: ${t%=*}" "$(istest "${t%=*}")" "${t#*=}"
done
# Through the tick: a changed spec file, and a test whose name git quotes.
sp2_setup() { bug_setup; mkdir -p src; echo 'expect(1)' > src/x.spec.ts; echo '# assert' > 'tests/a b.sh'; }
for f in src/x.spec.ts 'tests/a b.sh'; do
  cf_case "tpt-${f//[^a-z]/}" 9763 sp2_setup; agent editor "$FIXER
echo changed > '$f'"
  tick; work_all
  eq "test-path-table: the agent edits '$f' with no reason: test-edit-unjustified, 0 pushes" \
    "$(row codefix | jq -r '"\(.state) \(.evidence.why) \(.evidence.test_changes[0].file)"') $(pushes)" "failed test-edit-unjustified $f 0"
done

# --- secret-token (BH-9541 T7) -------------------------------------------------------------------------------------------------------------------------
printf '#!/bin/bash\necho tok-fixture-app-9541\n' > "$H/bin/gh-token.sh"; chmod +x "$H/bin/gh-token.sh"
printf 'GH_APP_ID=fixture\n' > "$H/env/github-app.env"
RESET secret-token
setk staff.mr-red.authority.secrets on; setk staff.mr-red.secret_sources '{"FX_TOKEN":"fx.env:FX_TOKEN"}'
sectok() {
  . "$H/bin/jobs-client.sh"; . "$H/bin/lib/staff-contract.sh"; . "$H/bin/lib/gh-rest.sh"; . "$H/bin/lib/mr-red.sh"; . "$H/bin/staff/mr-red.d/30-codefix.sh"
  _mrr_cf_secret "$(jq -nc --arg r "$SLUG" --arg f "$(printf '%064x' 9764)" '{repo: $r, project: "cromford", target: "#9764", fingerprint: $f, checks: ["x"]}')" FX_TOKEN
  printf '%s' "$GH_TOKEN"
}
AFTER=$( ( sectok ) 2>/dev/null )
eq "secret-token: gh secret set runs with the repo's App token" "$(cat "$GH_SECRET_TOK")" tok-fixture-app-9541
eq "secret-token: the lane's own token is back after it; the row is done" "$AFTER $(row codefix secret-reseat | jq -r .state)" "tok-fixture-secret-token done"
eq "secret-token: neither value is in a row, a log or argv" "$( { rows; cat "$H"/logs/* "$GH_CALLS" "$GH_WRITES" "$GH_SECRET_ARGV"; } | grep -cE 'fixture-secret-value-9541|tok-fixture-app-9541')" 0
rm -f "$H/bin/gh-token.sh" "$H/env/github-app.env"

# --- one-repo-down (BH-9541 T7) ------------------------------------------------------------------------------------------------------------------------
# Three repos; the second one fails: at the search, or at one PR after it gave an item.
cp "$H/fleet.conf" "$T/fleet.keep"
red_pr one-down 9771; setk staff.mr-red.level observe
DOWN=example-org/fx-down
printf 'cromford %s https://board.example /api/board 2 hub\nfx-down %s https://board.example /api/board 2 hub\nfx-up example-org/fx-up https://board.example /api/board 2 hub\n' "$SLUG" "$DOWN" > "$H/fleet.conf"
gh_down() { echo 502 > "$GH_FX/$(fxkey "$1").status"; }
gh_back() { scratch_rm "$GH_FX/$(fxkey "$1").status"; }
srch() { printf 'search/issues?q=repo:%s+is:pr+is:open+review:approved&per_page=100&page=1' "$1"; }
fresh_rows() { jsql "DELETE FROM mr_red_actions; DELETE FROM staff_findings WHERE agent='mr-red'; DELETE FROM staff_finding_seen WHERE agent='mr-red'"; }
# other <slug> <n>... — red PRs of another repo.
other() {
  local r=$1 n s; shift
  fxw "$(srch "$r")" "$(printf '%s\n' "$@" | jq -sc '{total_count: length, items: map({number: ., pull_request: {}})}')"
  for n in "$@"; do
    s=$(printf '%040x' "$n"); ( SLUG=$r; runs "$s" "$(run "${n}1" "$CHK")" )
    fxw "repos/$r/pulls/$n" "$(jq -c --argjson n "$n" --arg s "$s" '.number = $n | .head.sha = $s | .head.ref = "ticket/bh-1-r1"' "$FX0/pull.json")"
  done
}
inc() { last | grep -o 'incomplete=[^ ]*'; }
targets() { rows | jq -r 'map("\(.repo | split("/")[1])\(.target)") | sort | join(",")'; }
other example-org/fx-up 9773 9774; gh_down "$(srch "$DOWN")"
tick
eq "one-repo-down: the search fails: the other two repos give their items" "$(targets)" "cromford#9771,fx-up#9773,fx-up#9774"
has "one-repo-down: incomplete names the repo" "20-pr-red:$DOWN" "$(inc)"
hasnt "one-repo-down: and no other repo" "fx-up" "$(inc)"
eq "one-repo-down: the judge's slot is unread" "$(cat "$H"/state/mr-red/red-minutes/*.tsv | grep -c "unread.*$DOWN")" 1
gh_back "$(srch "$DOWN")"; fresh_rows
other "$DOWN" 9775 9776; gh_down "repos/$DOWN/pulls/9776"
tick
eq "one-repo-down: a half-read repo gives no item, the others do" "$(targets) $(inc | grep -c "20-pr-red:$DOWN")" "cromford#9771,fx-up#9773,fx-up#9774 1"
# The items of a half-read repo do not use up the limit, and its rest is not deferred.
OUT=$(cd "$T" && MRR_TICK=1 MRR_MAX_ITEMS=3 MRR_NOW=$NOW0 bash "$H/bin/staff/mr-red-collect.d/20-pr-red.sh"); RC=$?
eq "one-repo-down: a limit of 3: the 3 items of the good repos, nothing deferred, rc 0" "$RC $(grep -c '"item"' <<<"$OUT") $(grep -c '^deferred=' <<<"$OUT") $(grep '^incomplete=' <<<"$OUT")" "0 3 0 incomplete=$DOWN"
gh_back "repos/$DOWN/pulls/9776"; fresh_rows
tick
eq "one-repo-down: every repo reads: nothing of this source is incomplete" "$(targets) $(inc | grep -c 20-pr-red)" "cromford#9771,fx-down#9775,fx-down#9776,fx-up#9773,fx-up#9774 0"
cp "$T/fleet.keep" "$H/fleet.conf"

# --- exit-paths ----------------------------------------------------------------------------------------------------------------------------------
# Every work outcome was reached above, each by its own case: done (AT4,
# codefix), declined (no-push-without-red-green a, still-needed), failed
# (still-red, agent-empty, test-edit-unjustified), not-configured (no-route),
# dispatched (merge-conflict-to-codefix). The tick summary counts a lever row:
RESET exitpaths
cf_case exitpaths 9944 bug_setup; agent fixer "$FIXER"
tick
has "exit-paths: a dispatch is counted dispatched=1" "dispatched=1" "$(last)"
work_all
eq "exit-paths: the work's own PATCH is the outcome" "$(row codefix | jq -r .state)" done

# --- knob-fallbacks ---------------------------------------------------------------------------------------------------------------------------------
# Every staff.mr-red.* row of the fragment, read from the fragment: each call
# in the code that reads the row passes the seed as its default, and each
# `fallback <v>; row <key>` comment says the same value. A row that nothing
# reads is red. Then rows are changed or deleted and read back through the code.
KNOBS=$(sed -nE "s/^  \('staff\.mr-red\.([a-z_.]+)','.*/\1/p" "$FRAG")
nk=$(grep -c . <<<"$KNOBS")
[ "$nk" -gt 0 ] && [ "$nk" = "$(grep -oF "('staff.mr-red." "$FRAG" | grep -c .)" ] && ok "knob-fallbacks: every staff.mr-red row of the fragment is compared ($nk)" \
  || bad "knob-fallbacks: $nk rows parsed of $(grep -oF "('staff.mr-red." "$FRAG" | grep -c .)"
RERUN=$(bash -c '. "$1"; printf "%s" "$MRR_RERUN_FALLBACK"' _ "$H/bin/staff/mr-red.d/20-mechanical.sh")
KSRC=("$H"/bin/staff/mr-red.sh "$H"/bin/staff/mr-red.d/*.sh "$H"/bin/staff/mr-red-collect.d/*.sh "$H/bin/lib/mr-red-fix.sh" "$H/bin/lib/mr-red-loop.sh")
for k in $KNOBS; do
  seed=$(sed -nE "s/^  \('staff\.mr-red\.$k','([^']*)'.*/\1/p" "$FRAG")
  code=$(grep -vhE '^[[:space:]]*#' "${KSRC[@]}" | grep -oE "(staff_knob mr-red|_mrf_knob|mrr_setting) $k ('[^']*'|\"[^\"]*\"|[^] ;)\"]+)" \
    | sed -E "s/.* $k //; s/^['\"]//; s/['\"]$//" | sort -u)
  [ "$code" = '$MRR_RERUN_FALLBACK' ] && code=$RERUN
  # The seed names a repo, and bin/deployment-lint.sh allows no repo name in code.
  if [ "$k" = required_checks ]; then
    eq "knob-fallbacks: required_checks falls back to no list" "$code" '{}'
    jq -e 'length > 0' <<<"$seed" >/dev/null 2>&1 && ok "knob-fallbacks: required_checks is seeded" || bad "knob-fallbacks: required_checks seed is no map: $seed"
    code=$seed
  fi
  [ -n "$seed" ] && [ "$code" = "$seed" ] && ok "knob-fallbacks: $k seed = code fallback (${seed:0:40})" || bad "knob-fallbacks: $k: seed '$seed' code '$code'"
  said=$(grep -hoE "fallback [^;]*; row staff\.mr-red\.$k\b" "${KSRC[@]}" | sed -E 's/^fallback ([^;]*);.*/\1/' | sort -u)
  [ -z "$said" ] || eq "knob-fallbacks: $k comment = seed" "$said" "$seed"
  grep -qE "row staff\.mr-red\.$k\b" "${KSRC[@]}" && ok "knob-fallbacks: $k is named by its reader" || bad "knob-fallbacks: no reader names row staff.mr-red.$k"
done
# The three knobs of the loop lib and the lane's placement: the seeded row, a
# changed row, no row, a value that is no number.
eq "knob-fallbacks: lane_placement.mr-red is seeded fly" "$(jget "SELECT value FROM settings WHERE key='lane_placement.mr-red'" | jq -r '.[0].value')" fly
looplib() { ( . "$H/bin/jobs-client.sh"; . "$H/bin/lib/staff-contract.sh"; . "$H/bin/lib/mr-red.sh"; . "$H/bin/lib/mr-red-loop.sh"; "$1" ) 2>/dev/null; }
for kv in transient_retry_max:2:0 dispatch_stale_min:240:17 main_ticket_dedupe_h:24:5; do
  IFS=: read -r k def other <<<"$kv"
  got="$(jget "SELECT value FROM settings WHERE key='staff.mr-red.$k'" | jq -r '.[0].value') $(looplib "mrr_$k")"
  setk "staff.mr-red.$k" "$other"; got="$got $(looplib "mrr_$k")"
  setk "staff.mr-red.$k" x1; got="$got $(looplib "mrr_$k")"
  jsql "DELETE FROM settings WHERE key='staff.mr-red.$k'"; got="$got $(looplib "mrr_$k")"
  eq "knob-fallbacks: $k seed, read, changed to $other, not a number, no row" "$got" "$def $def $other $def $def"
done
jsql "$(cat "$FRAG")"
# The fix-rounds route answers 400 over 500, so a larger row must read 500: the
# collector still sees a claim (9947), and so does the pool (9948, claimed after the tick).
claim() { jsql "INSERT INTO fix_round_jobs (project, cap_key, box, args, status, enqueued_at, updated_at) VALUES ('cromford','$1','fx-box','[]','claimed','2026-11-28T00:00:00Z','2026-11-28T00:00:00Z')"; }
setk staff.mr-red.fix_rounds_read_limit 900
cf_case limithub 9947 bug_setup; claim BH-9947; tick
eq "knob-fallbacks: fix_rounds_read_limit 900 reads 500: the collector sees the claim" "$(rows | jq -r 'map(.lever) | join(",")')" observe
cf_case limitpool 9948 bug_setup; agent fixer "$FIXER"; tick; claim BH-9948; work_all
eq "knob-fallbacks: fix_rounds_read_limit 900 reads 500: the pool sees the claim" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent)" "declined resolver-claim 0"
setk staff.mr-red.fix_rounds_read_limit 500
RESET knobs
jsql "DELETE FROM settings WHERE key IN ('staff.mr-red.stuck_job_min','staff.mr-red.main_ticket_labels','staff.mr-red.rerun_patterns')"
sha=$(printf '%040x' 9945); pr 9945 ticket/bh-9945-k "$sha"; runs "$sha" "$(run 99451 "$CHK" x in_progress "$(iso $((NOW0 - 95 * 60)))")"
sha=$(printf '%040x' 9946); pr 9946 ticket/bh-9946-k "$sha"; runs "$sha" "$(run 99461 "$CHK" x in_progress "$(iso $((NOW0 - 85 * 60)))")"
tick
eq "knob-fallbacks: stuck_job_min row gone -> 90: 95 min is stuck, 85 is not" "$(rows | jq -r 'map(.target) | join(",")')" "#9945"
jsql "$(cat "$FRAG")"

suite_end 'declined dispatched done failed'
