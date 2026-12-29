#!/bin/bash
# hub-load: installs the real bin/staff/mr-red*.sh into a scratch harness and runs it end to end there, as the staff runner ships
# tests/staff-mr-red-fix-push.bh-9541-test.sh — BH-9541 (BH-9532.2): Mr Red's fix levers on red
# approved PRs: where a fix goes and where it must not go (the PR branch, an own
# PR, no push), when the levers stop, and a tick with many PRs.
# Every case runs bin/staff/mr-red.sh tick, and its lane row through the real
# bin/project-lane-run.sh, in the scratch harness of tests/lib/mr-red-fix.bh-9541.sh
# (its header says what is real, what is a fake and why no case reaches a
# non-local host).
#
# TEST-CHANGE (BH-9541): these cases moved here, unchanged, from
# the first file of the suite, staff-mr-red-fix (one file was too slow for the merge queue).
#
#   own-pr-queued / codefix-dispatched-main, replacement-pr, own-pr-trailers, secret-dry (+ on),
#   fork-head / head-ref-protected   0 agent calls, 0 pushes
#   head-moved-at-push   the head moves during the fix: failed, the newer
#                    commit kept, 0 own PRs, 0 comments, 0 closes
#   push-transient   the push fails with no refusal: failed push-failed, 0 closes
#   force-push-dry, no-push-without-red-green (a, b codefix; c mechanical), agent-empty, no-route
#   still-needed     head moved; resolver claim
#   no-push-cap      5 ticks, a new head and red check each: 5 pushes
#   AT9, loop-codefix-to-ticket, loop-unread
#   tracker-seam     0 direct issues calls; a TRK_DRY tick: 0 issue POSTs, 1 seam log line
#   first-tick       60 red PRs: 50 rows, deferred=10, 0 pushes, 0 tickets
#   exit-paths       every work outcome that these cases reach, and no other
#   net-budget       0 non-local URLs
#
# Run from anywhere: tests/staff-mr-red-fix-push.bh-9541-test.sh (exit 0 = pass)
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

# --- own-pr-queued / codefix-dispatched-main -------------------------------------------------------------------------
RESET ownpr
MAIN=$(otip main)
fxw "repos/$SLUG/commits/main" "$(jq -nc --arg s "$MAIN" '{sha: $s}')"
joblog 99501 "FAIL tests/fxmain.sh"
agent mainfix 'printf "#!/bin/bash\necho ok\n" > bin/fxm.sh; printf "\`\`\`mr-red-report\n{\"kind\":\"product\",\"diagnosis\":\"fxm\"}\n\`\`\`\n" > "$1"'
FPM=$(printf '%064x' 9950)
OUTP=$("$REAL_CURL" -sS -X POST -H "Authorization: Bearer $HARNESS_SECRET" -H 'content-type: application/json' "$JOBS_URL/api/mr-red/actions" \
  --data-binary "$(jq -nc --arg f "$FPM" --arg r "$SLUG" '{lever: "codefix", target: "main", fingerprint: $f, repo: $r, project: "cromford", target_kind: "main", approach: "codefix", state: "started", red_check: "harness-ci / main"}')")
KM=$(jq -r .action.action_key <<<"$OUTP")
jsql "UPDATE mr_red_actions SET state='dispatched' WHERE action_key='$KM'"
PAYM=$(jq -nc --arg k "$KM" --arg f "$FPM" --arg r "$SLUG" --arg h "$MAIN" '{lever: "codefix", action_key: $k, approach: "codefix", project: "cromford",
  repo: $r, target: "main", target_kind: "main", fingerprint: $f, head: $h, checks: ["harness-ci / main"], failed_runs: [{name: "harness-ci / main", id: 99501, conclusion: "failure"}]}')
"$H/bin/staff/mr-red.sh" work "$PAYM" >> "$T/work.out" 2>&1
R=$(row codefix)
eq "own-pr-queued: done" "$(jq -r .state <<<"$R")" done
eq "own-pr-queued: 1 PR POST to base main from mr-red/main-<fp12>" "$(grep -c "^POST repos/$SLUG/pulls	" "$GH_WRITES") $(grep "^POST repos/$SLUG/pulls	" "$GH_WRITES" | cut -f2 | jq -r '"\(.base) \(.head)"')" "1 main mr-red/main-${FPM:0:12}"
# The labels go through the tracker seam (trk_gh_label_add): one form POST per label.
eq "own-pr-queued: labels = own_pr_labels" "$(grep "^POST repos/$SLUG/issues/7001/labels" "$GH_WRITES" | cut -f2 | sed 's/ *$//' | paste -sd,)" 'labels[]=mr-red'
eq "own-pr-trailers: the main PR (no ticket) ends with ticket none" "$(TB=$(grep "^POST repos/$SLUG/pulls	" "$GH_WRITES" | cut -f2 | jq -r '.body'); tail -n 2 <<<"$TB" | paste -sd'|')" "Harness-Job: lane:staff-mr-red|Harness-Ticket: none"
eq "own-pr-queued: 0 merges, 0 queue labels" "$(grep -cE '/merge|pr merge|merge-queue|"queue"' "$GH_WRITES" "$GH_CALLS" | awk -F: '{s += $2} END {print s}')" 0
eq "own-pr-queued: main itself is not pushed" "$(otip main)" "$MAIN"
eq "own-pr-queued: the branch holds the fix" "$(git --git-dir="$GITO" show "refs/heads/mr-red/main-${FPM:0:12}:bin/fxm.sh" | tail -1)" "echo ok"

# --- replacement-pr ------------------------------------------------------------------------------------------------------
cf_case replacement 9907 bug_setup; agent fixer "$FIXER"
printf 'refs/heads/%s\n' "$B" > "$T/reject-refs"
tick; work_all
R=$(row codefix); FP12=$(jq -r '.fingerprint[0:12]' <<<"$R")
eq "replacement-pr: done, pr set" "$(jq -r '"\(.state) \(.evidence.pr)"' <<<"$R")" "done https://github.com/$SLUG/pull/7001"
eq "replacement-pr: branch mr-red/9907-<fp12> pushed, PR head unchanged" "$(git --git-dir="$GITO" show "refs/heads/mr-red/9907-$FP12:bin/fx.sh" | tail -1) $(otip "$B")" "echo hello $S"
has "replacement-pr: 1 PR POST that supersedes #9907" "Supersedes #9907" "$(grep "^POST repos/$SLUG/pulls	" "$GH_WRITES")"
eq "replacement-pr: 1 comment with the marker" "$(grep "^POST repos/$SLUG/issues/9907/comments" "$GH_WRITES" | grep -c "mr-red:replacement $FP12")" 1
eq "replacement-pr: #9907 closed" "$(grep -c "^PATCH repos/$SLUG/pulls/9907	state=closed" "$GH_WRITES")" 1
# --- own-pr-trailers (BH-9541 T9) -----------------------------------------------------------------------------------------
# Mr Red's own PR carries the BH-3987 trailer block last, so main's census reads it as lane work for the PR's ticket.
TB=$(grep "^POST repos/$SLUG/pulls	" "$GH_WRITES" | cut -f2 | jq -r '.body')
eq "own-pr-trailers: the replacement PR body ends with the lane job and the ticket" "$(tail -n 2 <<<"$TB" | paste -sd'|')" "Harness-Job: lane:staff-mr-red|Harness-Ticket: BH-9907"
has "own-pr-trailers: the body above the block is kept" "Supersedes #9907" "$TB"
W1=$(grep -c . "$GH_WRITES")
# The lane run again (a lease retry): the row is done, so the work writes nothing.
"$H/bin/staff/mr-red.sh" work "$(jget "SELECT args_json FROM lane_runs WHERE lane='mr-red' ORDER BY id LIMIT 1" | jq -r '.[0].args_json | fromjson | .[2]')" >> "$T/work.out" 2>&1
eq "replacement-pr: a second run makes 0 new writes" "$(grep -c . "$GH_WRITES")" "$W1"
eq "replacement-pr: and leaves the row done" "$(row codefix | jq -r .state)" done

eq "replacement-pr: the row says the old PR is closed" "$(row codefix | jq -r .evidence.old_pr_closed)" true
cf_case replacement-open 9907 bug_setup; agent fixer "$FIXER"
printf 'refs/heads/%s\n' "$B" > "$T/reject-refs"; echo 422 > "$GH_FX/$(fxkey "PATCH_repos/$SLUG/pulls/9907").status"
tick; work_all
eq "replacement-pr: the close of the old PR fails: done, old_pr_closed false" "$(row codefix | jq -r '"\(.state) \(.evidence.old_pr_closed)"')" "done false"

# --- fork-head / head-ref-protected ---------------------------------------------------------------------------------------
MAIN0=$(otip main)
cf_case fork 9960 bug_setup '.head.ref = "main" | .head.repo.full_name = "someone/cromford"'; agent fixer "$FIXER"
tick; work_all
eq "fork-head: declined fork-head" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"')" "declined fork-head"
eq "fork-head: 0 agent calls, 0 pushes, 0 PR writes, main not moved" "$(nagent) $(pushes) $(writes "pulls") $(otip main)" "0 0 0 $MAIN0"
cf_case forknull 9962 bug_setup '.head.repo = null'; agent fixer "$FIXER"
tick; work_all
eq "fork-head: an unknown head repo -> declined fork-head, 0 pushes" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(pushes)" "declined fork-head 0"
cf_case headmain 9961 bug_setup '.head.ref = "main"'; agent fixer "$FIXER"
tick; work_all
eq "head-ref-protected: a same-repo head named main -> declined" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"')" "declined head-ref-protected"
eq "head-ref-protected: 0 agent calls, 0 pushes, main not moved" "$(nagent) $(pushes) $(otip main)" "0 0 $MAIN0"
# A develop -> main PR: its head is a long-lived branch.
cf_case headdev 9963 bug_setup '.head.ref = "develop"'; agent fixer "$FIXER"
tick; work_all
eq "head-ref-protected: a head named develop -> declined, 0 agent calls, 0 pushes" \
  "$(row codefix | jq -r '"\(.state) \(.evidence.why) \(.evidence.head_ref)"') $(nagent) $(pushes)" "declined head-ref-protected develop 0 0"
prot() { ( . "$H/bin/lib/mr-red-fix.sh"; mrr_setting() { printf '%s\n' "${FXPH-$2}"; }; MRF_BASE=main; for r in "$@"; do _mrf_ref_protected "$r" && echo yes || echo no; done | tr '\n' ' ' ); }
eq "head-ref-protected: the fallback list" "$(prot develop staging production release develop-2 ticket/bh-1-r1)" "yes yes yes yes no no "
eq "head-ref-protected: the row replaces it; main stays" "$(FXPH='qa, live' prot qa live develop main)" "yes yes no yes "

# The mechanical lever too: its own check command pushes commit C mid-run.
lvm_setup() { lv_setup; printf 'bash "%s/moves.sh"\n' "$T" >> tests/fxlint.sh; }
printf 'cd "%s/w3" && FX_FIXTURE_PUSH=1 git push -q origin HEAD:refs/heads/ticket/bh-9934-lv >/dev/null 2>&1; exit 0\n' "$T" > "$T/moves.sh"
RESET mech-moved
setk staff.mr-red.lint_exempt_markers '{"reads an unset variable":"# lint-ok: var"}'
B=ticket/bh-9934-lv; S=$(branch "$B" lvm_setup)
scratch_rm "$T/w3"; git clone -q "$GITO" "$T/w3" 2>/dev/null
( cd "$T/w3" && git checkout -q "$B" && printf 'x\n' > other.txt && git add -A && git commit -q -m "someone else" ) >/dev/null 2>&1
C=$(git -C "$T/w3" rev-parse HEAD); no_children "$B"
pr 9934 "$B" "$S"; runs "$S" "$(run 99341 "$CHK")"
joblog 99341 'FAIL tests/fxlint.sh: bin/fxv.sh:2: $FX_VAR reads an unset variable'
tick; work_all
eq "head-moved-at-push mechanical: failed push-rejected, the newer commit kept" \
  "$(row mechanical | jq -r '"\(.state) \(.evidence.why)"') $(otip "$B")" "failed push-rejected $C"

# --- head-moved-at-push ---------------------------------------------------------------------------------------------------
# Someone pushes commit C to the PR branch while the fix agent runs. Mr Red's
# push is rejected; the PR is not closed and no replacement PR drops C.
cf_case movedpush 9908 bug_setup; no_children "$B"
scratch_rm "$T/w2"; git clone -q "$GITO" "$T/w2" 2>/dev/null
( cd "$T/w2" && git checkout -q "$B" && printf 'x\n' > other.txt && git add -A && git commit -q -m "someone else" ) >/dev/null 2>&1
C=$(git -C "$T/w2" rev-parse HEAD); PRF="$GH_FX/$(fxkey "repos/$SLUG/pulls/9908").json"
agent movedpush "$FIXER
( cd '$T/w2' && FX_FIXTURE_PUSH=1 git push -q origin 'HEAD:refs/heads/$B' ) >/dev/null 2>&1
jq -c '.head.sha = \"$C\"' '$PRF' > '$PRF.t' && mv -f '$PRF.t' '$PRF'"
tick; work_all
eq "head-moved-at-push: 1 agent call, failed head-moved-at-push" "$(nagent) $(row codefix | jq -r '"\(.state) \(.evidence.why)"')" "1 failed head-moved-at-push"
eq "head-moved-at-push: the PR branch keeps the newer commit" "$(otip "$B")" "$C"
eq "head-moved-at-push: 0 own PRs, 0 comments, 0 closes" "$(grep -c "^POST repos/$SLUG/pulls	" "$GH_WRITES") $(writes "issues/9908/comments") $(writes "pulls/9908	state=closed")" "0 0 0"
eq "head-moved-at-push: no mr-red/9908 branch" "$(git --git-dir="$GITO" for-each-ref --format=x 'refs/heads/mr-red/9908-*' | grep -c .)" 0

# --- push-transient -------------------------------------------------------------------------------------------------------
# The push fails and the remote did not refuse it (origin unreachable): no replacement.
cf_case transient 9909 bug_setup
OURL=$(git -C "$REPOS_ROOT/cromford" remote get-url origin)
agent transient "$FIXER
git -C '$REPOS_ROOT/cromford' remote set-url origin '$T/nowhere.git'"
tick; work_all
git -C "$REPOS_ROOT/cromford" remote set-url origin "$OURL"
eq "push-transient: failed push-failed" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"')" "failed push-failed"
eq "push-transient: 0 own PRs, 0 comments, 0 closes" "$(grep -c "^POST repos/$SLUG/pulls	" "$GH_WRITES") $(writes "issues/9909/comments") $(writes "pulls/9909	state=closed")" "0 0 0"

# --- secret-dry --------------------------------------------------------------------------------------------------------------
CRED='printf "\`\`\`mr-red-report\n{\"kind\":\"credential\",\"secret_name\":\"FX_TOKEN\",\"diagnosis\":\"the token expired\"}\n\`\`\`\n" > "$1"'
cf_case secret 9908 bug_setup; agent cred "$CRED"
tick; work_all
D=$(row codefix secret-reseat)
eq "secret-dry: 1 dry row secret-reseat" "$(jq -r '"\(.dry_run) \(.state)"' <<<"$D")" "1 not-configured"
has "secret-dry: the command is recorded" "gh secret set FX_TOKEN -R $SLUG" "$(jq -r .evidence.command <<<"$D")"
eq "secret-dry: gh secret called 0 times" "$(grep -c . "$GH_SECRET_ARGV")" 0
eq "secret-dry: the main row declined credential" "$(row codefix codefix | jq -r '"\(.state) \(.evidence.why)"')" "declined credential"
cf_case secret-on 9909 bug_setup; agent cred "$CRED"
setk staff.mr-red.authority.secrets on; setk staff.mr-red.secret_sources '{"FX_TOKEN":"fx.env:FX_TOKEN"}'
tick; work_all
eq "secret-dry on: gh secret set FX_TOKEN once" "$(grep -c "^secret set FX_TOKEN -R $SLUG" "$GH_SECRET_ARGV")" 1
eq "secret-dry on: the value went on stdin" "$(head -1 "$GH_SECRET_STDIN")" fixture-secret-value-9541
eq "secret-dry on: the re-seat row is done" "$(row codefix secret-reseat | jq -r '"\(.dry_run) \(.state)"')" "0 done"
LEAK=$( { rows; cat "$H"/logs/* "$T/w.log" "$GH_CALLS" "$GH_WRITES" "$GH_SECRET_ARGV" "$CURL_LOG" "$T/work.out"; } | grep -c fixture-secret-value-9541)
eq "secret-dry: the fixture value is in 0 rows, 0 logs, 0 argv" "$LEAK" 0

# --- force-push-dry ------------------------------------------------------------------------------------------------------------
own_tip_setup() { bug_setup; git add -A && git commit -q -m "x" -m "Mr-Red-Action: $(printf '%064x' 1)" && printf '#!/bin/bash\necho helo # again\n' > bin/fx.sh && git add -A && git commit -q -m "mr-red: earlier fix" -m "Mr-Red-Action: $(printf '%064x' 2)"; }
cf_case forcepush 9911 own_tip_setup; agent fixer "$FIXER"
tick; work_all
D=$(row codefix force-push); NT=$(otip "$B")
eq "force-push-dry: a normal push on top" "$(row codefix codefix | jq -r .state) $(git --git-dir="$GITO" rev-parse "$NT^1")" "done $S"
eq "force-push-dry: 1 dry row force-push" "$(jq -r '"\(.dry_run) \(.state)"' <<<"$D")" "1 not-configured"
eq "force-push-dry: the exact command" "$(jq -r .evidence.command <<<"$D")" "git push --force-with-lease=refs/heads/$B:$S origin HEAD:refs/heads/$B"

# --- no-push-without-red-green -------------------------------------------------------------------------------------------------
cf_case nprg-a 9912 noop; agent fixer "$FIXER"
tick; work_all
eq "no-push-without-red-green (a): green tree -> declined not-red-here" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"')" "declined not-red-here"
eq "no-push-without-red-green (a): 0 agent calls, 0 pushes, 0 spend claims" "$(nagent) $(pushes) $(claims | grep -c .)" "0 0 0"
cf_case nprg-b 9913 bug_setup; agent noop 'printf "# a comment\n" >> bin/fx.sh; printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'
tick; work_all
R=$(row codefix)
eq "no-push-without-red-green (b): still red -> failed still-red" "$(jq -r '"\(.state) \(.evidence.why)"' <<<"$R")" "failed still-red"
eq "no-push-without-red-green (b): 0 pushes, no verified_green_at" "$(pushes) $(jq -r '.verified_green_at // "null"' <<<"$R")" "0 null"
# (c) lever 20: the log says changed-not-planned, but the plan on the head
# already names bin/x.sh, so plan-diff-bind is green here. No fix, no push.
nprgc_setup() { at4_setup; cp "$PDBFX/backtick-create.expected.md" .harness/specs/BH-9901/plan.md; }
RESET nprg-c
B=ticket/bh-9914-nprgc; S=$(branch "$B" nprgc_setup)
pr 9914 "$B" "$S"; runs "$S" "$(run 99141 'lint')"
joblog 99141 "plan-diff-bind: changed-not-planned bin/x.sh .harness/specs/BH-9901/plan.md — x"
P0=$(git --git-dir="$GITO" show "$S:.harness/specs/BH-9901/plan.md" | sha256sum)
tick
eq "no-push-without-red-green (c): mechanical row mech:plan-bind" "$(row mechanical | jq -r .approach)" mech:plan-bind
work_all
R=$(row mechanical)
eq "no-push-without-red-green (c): mechanical on a green tree -> declined not-red-here" "$(jq -r '"\(.state) \(.evidence.why)"' <<<"$R")" "declined not-red-here"
eq "no-push-without-red-green (c): 0 pushes, head unmoved, plan byte-identical, no verified_red_at" \
  "$(pushes) $(otip "$B") $(git --git-dir="$GITO" show "$(otip "$B"):.harness/specs/BH-9901/plan.md" | sha256sum | cut -c1-12) $(jq -r '.verified_red_at // "null"' <<<"$R")" \
  "0 $S $(cut -c1-12 <<<"$P0") null"

# --- agent-empty, agent-refused and no-route ---------------------------------------------------------------------------------------
cf_case empty 9914 bug_setup; agent none 'printf "nothing\n" > "$1"'
tick; work_all
eq "agent-empty: failed agent-empty, 1 call" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent)" "failed agent-empty 1"
cf_case refused 9915 bug_setup; agent fixer "$FIXER"; export FXAGENT_RC=76
tick; work_all
eq "agent-refused: rc 76 -> failed agent-refused:76, 0 pushes" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(pushes)" "failed agent-refused:76 0"
cf_case noroute 9916 bug_setup; agent fixer "$FIXER"
jsql "CREATE TABLE IF NOT EXISTS fx_routes_keep AS SELECT * FROM model_routes WHERE role='stage.mr-red-fix'; DELETE FROM model_routes WHERE role='stage.mr-red-fix'"
tick; work_all
eq "no-route: not-configured, 0 agent calls, 0 pushes, 0 spend claims" "$(row codefix | jq -r .state) $(nagent) $(pushes) $(claims | grep -c .)" "not-configured 0 0 0"
jsql "INSERT INTO model_routes SELECT * FROM fx_routes_keep; DROP TABLE fx_routes_keep"

# --- still-needed -------------------------------------------------------------------------------------------------------------------
cf_case moved 9917 bug_setup; agent fixer "$FIXER"
tick
fxw "repos/$SLUG/pulls/9917" "$(jq -c '.head.sha = "'"$(printf '%040x' 99170)"'"' "$GH_FX/$(fxkey "repos/$SLUG/pulls/9917").json")"
fxw "repos/$SLUG/commits/$(printf '%040x' 99170)" '{"commit":{"message":"someone else"}}'
work_all
eq "still-needed: head moved -> declined head-moved, 0 agent calls" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent)" "declined head-moved 0"
# The PR gets another base after the tick: no work on the old one, and the next tick tries again.
cf_case rebased 9964 bug_setup; agent fixer "$FIXER"
tick
on_branch next-base put next-base.txt 'x\n'
fxw "repos/$SLUG/pulls/9964" "$(jq -c '.base.ref = "next-base"' "$GH_FX/$(fxkey "repos/$SLUG/pulls/9964").json")"
work_all
eq "still-needed: the base moved -> declined base-moved, 0 agent calls, 0 pushes" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(pushes)" "declined base-moved 0 0"
tick
eq "still-needed: the next tick tries again on the new base" "$(lrows codefix) $(jget "SELECT args_json FROM lane_runs ORDER BY id DESC LIMIT 1" | jq -r '.[0].args_json | fromjson | .[2] | fromjson | .base')" \
  "codefix declined base-moved, codefix:r1 dispatched - next-base"
cf_case claimed 9918 bug_setup; agent fixer "$FIXER"
jsql "INSERT INTO fix_round_jobs (project, cap_key, box, args, status, enqueued_at, updated_at) VALUES ('cromford','BH-9918','fx-box','[]','claimed','2026-11-28T00:00:00Z','2026-11-28T00:00:00Z')"
tick
eq "still-needed: a resolver claim -> no fix lever" "$(rows | jq -r 'map(.lever) | join(",")')" observe

# --- no-push-cap -------------------------------------------------------------------------------------------------------------------
RESET nocap; agent fixer "$FIXER"
B=ticket/bh-9919-cap; S=$(branch "$B" bug_setup)
for i in 1 2 3 4 5; do
  if [ "$i" -gt 1 ]; then
    scratch_rm "$T/w"; git clone -q "$GITO" "$T/w" 2>/dev/null
    ( export FX_FIXTURE_PUSH=1; cd "$T/w" && git checkout -q "$B" && bug_setup && printf '%s\n' "$i" > "round.txt" && git add -A && git commit -q -m "breaks again $i" && git push -q origin "$B" ) >/dev/null 2>&1
    S=$(otip "$B")
  fi
  : > "$GH_FX/.nums"; pr 9919 "$B" "$S"; runs "$S" "$(run "9919$i" "check-$i")"; joblog "9919$i" "FAIL tests/fx.sh: got helo"
  tick; work_all
done
eq "no-push-cap: 5 pushes" "$(pushes)" 5
eq "no-push-cap: 5 done codefix rows" "$(rows | jq '[.[] | select(.lever == "codefix" and .state == "done")] | length')" 5
eq "no-push-cap: 0 change-approach" "$(rows | jq '[.[] | select((.evidence_json | fromjson | .why // "") | test("loop"))] | length')" 0

# --- AT9 -----------------------------------------------------------------------------------------------------------------------------
seed_rows() { # seed_rows <lever> <approach> <target> <red_check> <n> [patch_id]
  local i
  for i in $(seq 1 "$5"); do
    SEEDN=$((SEEDN + 1))
    jsql "INSERT INTO mr_red_actions (action_key, fingerprint, repo, target, lever, approach, red_check, state, evidence_json, created_at, updated_at)
          VALUES ('$(printf '%064x' "$SEEDN")', '$(printf '%064x' "$i")', '$SLUG', '$3', '$1', '$2', '$4', 'done',
                  '$(jq -nc --arg p "${6:-}" 'if $p == "" then {} else {patch_id: $p} end')', '2026-11-2${i}T00:00:00Z', '2026-11-2${i}T00:00:00Z')"
  done
}
SEEDN=700000
RESET at9
B=ticket/bh-9909-at9; S=$(branch "$B" at4_setup)
pr 9909 "$B" "$S"; runs "$S" "$(run 99091 C)"
joblog 99091 "plan-diff-bind: changed-not-planned bin/x.sh .harness/specs/BH-9901/plan.md — x
FAIL tests/fx.sh: got helo"
seed_rows mechanical mech:plan-bind '#9909' C 3
tick
R=$(rows | jq -c '[.[] | select(.lever != "mechanical")] | last')
eq "AT9: the new row is lever codefix, approach codefix" "$(jq -r '"\(.lever) \(.approach)"' <<<"$R")" "codefix codefix"
has "AT9: evidence.why names loop:mechanical" "loop:mechanical" "$(jq -r '.evidence_json | fromjson | .why' <<<"$R")"
RESET at9-two
B=ticket/bh-9939-at9; S=$(branch "$B" at4_setup)
pr 9939 "$B" "$S"; runs "$S" "$(run 99391 C)"
joblog 99391 "plan-diff-bind: changed-not-planned bin/x.sh .harness/specs/BH-9901/plan.md — x"
seed_rows mechanical mech:plan-bind '#9939' C 2; seed_rows mechanical mech:plan-bind '#9939' D 1; seed_rows mechanical mech:plan-bind '#1' C 3
tick
eq "AT9: 2 rows of C (plus one of D, three of another target) -> mechanical still acts" "$(rows | jq -r '[.[] | select(.target == "#9939" and .state != "done")] | map(.lever) | join(",")')" mechanical

# --- loop-codefix-to-ticket -------------------------------------------------------------------------------------------------------------
RESET loopticket
B=ticket/bh-9941-lt; S=$(branch "$B" bug_setup)
pr 9941 "$B" "$S"; runs "$S" "$(run 99411 C)"; joblog 99411 "FAIL tests/fx.sh: got helo"
seed_rows codefix codefix '#9941' C 3 "$(printf '%040x' 77)"
tick
R=$(row codefix main-ticket)
eq "loop-codefix-to-ticket: approach main-ticket, done" "$(jq -r .state <<<"$R")" done
eq "loop-codefix-to-ticket: 1 issue POST" "$(grep -c "^POST repos/$SLUG/issues	" "$GH_WRITES")" 1
eq "loop-codefix-to-ticket: labels ai-build,hotfix" "$(grep "^POST repos/$SLUG/issues	" "$GH_WRITES" | cut -f2 | jq -c .labels)" '["ai-build","hotfix"]'
has "loop-codefix-to-ticket: the marker" "<!-- mr-red:main-ticket $(jq -r '.action_key[0:12]' <<<"$R") -->" "$(grep "^POST repos/$SLUG/issues	" "$GH_WRITES" | cut -f2 | jq -r .body)"
tick
eq "loop-codefix-to-ticket: the next tick: 0 more issue POSTs" "$(grep -c "^POST repos/$SLUG/issues	" "$GH_WRITES")" 1
RESET loopnot
B=ticket/bh-9942-ln; S=$(branch "$B" bug_setup)
pr 9942 "$B" "$S"; runs "$S" "$(run 99421 C)"; joblog 99421 "FAIL tests/fx.sh: got helo"
seed_rows codefix codefix '#9942' C 1 "$(printf '%040x' 71)"; seed_rows codefix codefix '#9942' C 1 "$(printf '%040x' 72)"; seed_rows codefix codefix '#9942' C 1 "$(printf '%040x' 73)"
tick
eq "loop-codefix-to-ticket: 3 different patch ids -> codefix again" "$(rows | jq -r '[.[] | select(.state != "done")] | map(.approach) | join(",")')" codefix

# --- tracker-seam (BH-9541 T6) ------------------------------------------------------------------------------------------------------------
# No direct GitHub issues call in the collector or lever 30 (the BH-7919 ratchet's
# own scan); the main-side ticket goes through trk_gh_create, so a TRK_DRY tick
# logs the write and sends 0 issue POSTs, and the search read still finds the PR.
for f in bin/staff/mr-red-collect.d/20-pr-red.sh bin/staff/mr-red.d/30-codefix.sh; do
  eq "tracker-seam: 0 direct issues calls in $f" "$(awk '/^[[:space:]]*#/ { next } (/gh_rest|gh api|gh-rest-shim/ && /\/issues/) { n++ } END { print n + 0 }' "$REPO_DIR/$f")" 0
done
RESET trkdry
B=ticket/bh-9944-td; S=$(branch "$B" bug_setup)
pr 9944 "$B" "$S"; runs "$S" "$(run 99441 C)"; joblog 99441 "FAIL tests/fx.sh: got helo"
seed_rows codefix codefix '#9944' C 3 "$(printf '%040x' 78)"
: > "$T/trk.log"
TRK_DRY=1 TRK_LOG="$T/trk.log" tick
eq "tracker-seam: the search read went through (the PR is an item)" "$(row codefix main-ticket | jq -r .target)" "#9944"
eq "tracker-seam: TRK_DRY: 0 issue POSTs" "$(grep -c "^POST repos/$SLUG/issues" "$GH_WRITES")" 0
eq "tracker-seam: TRK_DRY: the seam logged 1 issue create" "$(grep -c "^gh api -X POST repos/$SLUG/issues --input " "$T/trk.log")" 1

# --- loop-unread ---------------------------------------------------------------------------------------------------------------------------
RESET loopunread
B=ticket/bh-9943-lu; S=$(branch "$B" at4_setup)
pr 9943 "$B" "$S"; runs "$S" "$(run 99431 C)"
joblog 99431 "plan-diff-bind: changed-not-planned bin/x.sh .harness/specs/BH-9901/plan.md — x
FAIL tests/fx.sh: got helo"
FX_LOOPGET_FAIL=1 tick
eq "loop-unread: an observe row with why loop:mechanical,loop:codefix" "$(rows | jq -r '.[0] | "\(.lever) \(.evidence_json | fromjson | .why)"')" "observe loop:mechanical,loop:codefix"
eq "loop-unread: 0 pushes, 0 lane runs" "$(pushes) $(jget 'SELECT count(*) AS n FROM lane_runs' | jq -r '.[0].n')" "0 0"

# --- first-tick ------------------------------------------------------------------------------------------------------------------------------
RESET firsttick
for n in $(seq 8101 8160); do
  sha=$(printf '%040x' "$n"); pr "$n" "ticket/bh-$n-ft" "$sha"; runs "$sha" "$(run "${n}1" "$CHK")"; joblog "${n}1" "FAIL tests/fx.sh: got helo"
done
tick
has "first-tick: 50 rows, 10 deferred" "items=50 new=50 repeat=0 deferred=10 rows=50" "$(last)"
eq "first-tick: 0 pushes, 0 issues, 0 agent calls during the tick" "$(pushes) $(grep -c "^POST repos/$SLUG/issues	" "$GH_WRITES") $(nagent)" "0 0 0"
eq "first-tick: 1 live lane run, 49 rows queued in the row, 50 dispatched" \
  "$(jget "SELECT count(*) AS n FROM lane_runs" | jq -r '.[0].n') $(rows | jq '[.[] | select((.evidence_json | fromjson | .queued) == true)] | length') $(rows | jq '[.[] | select(.state == "dispatched")] | length')" "1 49 50"

# --- drain and re-offer -------------------------------------------------------------------------------------------------------------------------
# Two red PRs of one project in one tick: one lane run; the second payload
# rides in its row. One work run fixes both (the drain). A queued row whose
# project has no live run is enqueued again by the next tick (the re-offer).
RESET drain; agent fixer "$FIXER"
B1=ticket/bh-9947-d1; S1=$(branch "$B1" bug_setup); B2=ticket/bh-9948-d2; S2=$(branch "$B2" bug_setup)
pr 9947 "$B1" "$S1"; runs "$S1" "$(run 99471 "$CHK")"; joblog 99471 "FAIL tests/fx.sh: got helo"
pr 9948 "$B2" "$S2"; runs "$S2" "$(run 99481 "$CHK")"; joblog 99481 "FAIL tests/fx.sh: got helo"
tick
eq "drain: 2 codefix rows dispatched, 1 lane run, 1 queued in its row" \
  "$(rows | jq '[.[] | select(.lever == "codefix" and .state == "dispatched")] | length') $(jget "SELECT count(*) AS n FROM lane_runs" | jq -r '.[0].n') $(rows | jq '[.[] | select((.evidence_json | fromjson | .queued) == true)] | length')" "2 1 1"
work_all
eq "drain: one work run fixed both: 2 done, 2 pushes, 2 agent calls" "$(rows | jq '[.[] | select(.lever == "codefix" and .state == "done")] | length') $(pushes) $(nagent)" "2 2 2"
RESET reoffer; agent fixer "$FIXER"
B1=ticket/bh-9949-r1; S1=$(branch "$B1" bug_setup); B2=ticket/bh-9950-r2; S2=$(branch "$B2" bug_setup)
pr 9949 "$B1" "$S1"; runs "$S1" "$(run 99491 "$CHK")"; joblog 99491 "FAIL tests/fx.sh: got helo"
pr 9950 "$B2" "$S2"; runs "$S2" "$(run 99501 "$CHK")"; joblog 99501 "FAIL tests/fx.sh: got helo"
tick
jsql "UPDATE lane_runs SET status='died'"
tick
eq "reoffer: the next tick enqueued the queued row again, un-queued" \
  "$(jget "SELECT count(*) AS n FROM lane_runs WHERE status='queued'" | jq -r '.[0].n') $(rows | jq '[.[] | select((.evidence_json | fromjson | .queued) == true)] | length') $(rows | jq '[.[] | select((.evidence_json | fromjson | .reoffered_at) != null)] | length')" "1 0 1"

suite_end 'declined done failed not-configured'
