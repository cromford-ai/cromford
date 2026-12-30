#!/bin/bash
# hub-load: installs the real bin/staff/mr-red*.sh into a scratch harness and runs it end to end there, as the staff runner ships
# tests/staff-mr-red-fix-notes.bh-12020-test.sh — BH-12020: Mr Red's fix levers keep a
# fix that is paid for, and a push stays in its limits.
# Every case runs bin/staff/mr-red.sh tick, and its lane row through the real
# bin/project-lane-run.sh, in the scratch harness of tests/lib/mr-red-fix.bh-9541.sh
# (its header says what is real, what is a fake and why no case reaches a
# non-local host). A `<calls> <claims> <pushes>` line of a case is its agent
# calls, its spend claim rows and the pushes that origin took.
#
#   sweep-kept       a lost machine whose row holds the fix: stale, and :r1 pushes it
#   post-422         GitHub refuses the own PR: :r1 opens it from the branch
#   post-none        no answer to the POST: :r1 reads the PRs of the branch first
#   post-died        the machine dies after the POST; the branch moved; a bad name
#   keep-early       a check that cannot run after the fix does not drop the fix
#   restore-parent   a kept fix that replaces the tip needs force_push=on at the retry
#   merge-head       the agent ends or changes the merge: failed, no push
#   merge-junk       a new file that a check wrote is not in the merge commit
#   clone-config     no diff, textconv, filter or transport command of the clone runs
#   clone-config-merge   no merge driver of the clone runs
#   held-waits       a held ticket gets no new row until the hold is gone
#   held-budget      a held row does not use up transient_retry_max
#   search-partial   incomplete_results: true is an unread repo
#   exit-paths       every work outcome that these cases reach, and no other
#   net-budget       0 non-local URLs
#
# Run from anywhere: tests/staff-mr-red-fix-notes.bh-12020-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO_DIR=$(cd "$(dirname "$0")/.." && pwd)
# The files under test, which the setup installs with their libs, and its fixtures. The
# impact map reads a suite's own text to find the changes that must run it, so they are
# named here and not in the setup.
LANE_FILES=("$REPO_DIR/bin/jobs-client.sh" "$REPO_DIR"/bin/staff/mr-red*.sh "$REPO_DIR"/bin/staff/mr-red-collect.d/*.sh \
  "$REPO_DIR"/bin/staff/mr-red.d/*.sh "$REPO_DIR/bin/lib/mr-red-fix.sh" "$REPO_DIR/bin/lib/plan-diff-bind.sh" \
  "$REPO_DIR/bin/lib/mr-red-loop.sh" "$REPO_DIR/bin/project-lane-run.sh" "$REPO_DIR/bin/fleet-conf.sh")
FIX_PROMPT="$REPO_DIR/prompts/staff/mr-red-fix.md"
FX0="$REPO_DIR/tests/fixtures/mr-red/pr-red"
PDBFX="$REPO_DIR/tests/fixtures/mr-red/plan-diff-bind"
FRAG="$REPO_DIR/worker/jobs/schema.d/202612282341-bh-9541-mr-red-fix-route.sql"
# shellcheck source=tests/lib/mr-red-fix.bh-9541.sh
. "$(dirname "$0")/lib/mr-red-fix.bh-9541.sh" || exit 1

# --- helpers of this file -------------------------------------------------------------
CLONE="$REPOS_ROOT/cromford"
OURL=$(git -C "$CLONE" remote get-url origin)
RPT='printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'
# An agent that fixes the bug and leaves the remote unreachable: the push after the
# paid call fails. broken_tick runs one tick with it, then the remote is back.
BROKEN="$FIXER
git -C '$CLONE' remote set-url origin '$T/nowhere.git'"
broken_tick() { tick; work_all; git -C "$CLONE" remote set-url origin "$OURL"; }
counts() { echo "$(nagent) $(claims | grep -c .) $(pushes)"; }
posts() { grep -c "^POST repos/$SLUG/pulls	" "$GH_WRITES"; }
lruns() { jget "SELECT count(*) AS n FROM lane_runs" | jq -r '.[0].n'; }
AGO() { iso $(($(date -u +%s) - $1 * 60)); }   # determinism: ok — the sweep compares row ages with the worker's real clock
# lost [<sql>] — the fix row as a machine leaves it that was lost 241 minutes ago.
lost() { jsql "UPDATE mr_red_actions SET state='dispatched', evidence_json=json_remove(evidence_json, '\$.why'), updated_at='$(AGO 241)'${1:-} WHERE approach='codefix'"; }
# reject — origin refuses the PR's own branch, so the fix goes to a replacement PR.
reject() { printf 'refs/heads/%s\n' "$B" > "$T/reject-refs"; }
PRPOST() { printf '%s' "$GH_FX/$(fxkey "POST_repos/$SLUG/pulls").status"; }
# own — the branch of the replacement PR of this case.
own() { git --git-dir="$GITO" for-each-ref --format='%(refname:short)' "refs/heads/mr-red/$N-*" | paste -sd' '; }
# lookup <json or status> — what GitHub answers to the read of the PRs of that branch.
lookup() {
  local b k; b=$(own)
  for k in "$b" "$(jq -rn --arg b "$b" '$b|@uri')"; do
    k="$GH_FX/$(fxkey "repos/$SLUG/pulls?head=${SLUG%/*}:$k&state=all&per_page=10")"
    rm -f "$k.json" "$k.status"
    case "$1" in '['*) printf '%s' "$1" > "$k.json" ;; *) printf '%s\n' "$1" > "$k.status" ;; esac
  done
}
# opr <n> <state> — one PR of that branch in a list answer.
opr() { jq -nc --argjson n "$1" --arg s "$2" --arg r "$SLUG" --arg b "$(own)" --arg h "$(otip "$(own)")" \
  '{number: $n, state: $s, html_url: "https://github.com/\($r)/pull/\($n)", head: {ref: $b, sha: $h, repo: {full_name: $r}}}'; }
# The fake gh runs $T/on-post.sh right before it answers the POST of a PR.
mv "$T/bin/gh" "$T/bin/gh.fx"
cat > "$T/bin/gh" <<STUB
#!/bin/bash
case "\$*" in *"-X POST"*"repos/$SLUG/pulls"*) [ ! -e "$T/on-post.sh" ] || bash "$T/on-post.sh" ;; esac
exec "$T/bin/gh.fx" "\$@"
STUB
chmod +x "$T/bin/gh"
# mc_case <case> <n> <agent> — a PR whose base conflicts with it in docs-<n>.txt ($MF).
mc_setup() { echo branch-side > "$MF"; }
mc_case() {
  RESET "$1"; N=$2; MF="docs-$2.txt"
  RK=$((RK + 1)); B="ticket/bh-$2-r$RK"; S=$(branch "$B" "${MC_SETUP:-mc_setup}"); main_adds "$MF" ${MC_MAIN:-}
  pr "$2" "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run "${2}1" "$CHK" "${MC_CHECK:-success}")"
  agent "$1" "$3"
}
# own_tip — the tip of the PR is Mr Red's own earlier fix.
own_tip() { bug_setup; git add -A && git commit -q -m x && printf '#!/bin/bash\necho helo # again\n' > bin/fx.sh && git add -A && git commit -q -m "mr-red: earlier fix" -m "Mr-Red-Action: $(printf '%064x' 2)"; }
parents() { git --git-dir="$GITO" rev-list --parents -1 "$1" | wc -w | tr -d ' '; }
oshow() { git --git-dir="$GITO" show "$1" 2>/dev/null; }

# --- sweep-kept ----------------------------------------------------------------------------
N=12101; cf_case sweep-kept "$N" bug_setup; agent broken "$BROKEN"; broken_tick
eq "sweep-kept: setup: the row holds the fix" "$(lrows codefix) $(row codefix | jq -r '.evidence.kept | type')" "codefix failed push-failed object"
lost; tick
eq "sweep-kept: 241 min: the row that holds its fix ends stale, and :r1 is dispatched" "$(lrows codefix)" "codefix failed stale, codefix:r1 dispatched -"
work_all
eq "sweep-kept: :r1 pushes the kept fix" "$(lrows codefix) $(otip "$B" | grep -cv "^$S$")" "codefix failed stale, codefix:r1 done - 1"
eq "sweep-kept: 1 call, 1 claim, 1 push, 0 issues" "$(counts) $(issues)" "1 1 1 0"
N=12102; cf_case sweep-lost "$N" bug_setup; agent broken "$BROKEN"; broken_tick
lost ", evidence_json=json_set(json_remove(evidence_json, '\$.why'), '\$.kept', json('null'))"; tick
eq "sweep-kept: the same row with no kept fix: agent-interrupted, then the main ticket" "$(lrows codefix) $(issues)" "codefix failed agent-interrupted, main-ticket done - 1"
eq "sweep-kept: and 1 call, 1 claim, 0 pushes" "$(counts)" "1 1 0"
# What counts as a row that holds its fix. Each row has a started claim.
SW=('{"kept":{"sha":"x"}};stale' '{"kept":null,"branch":"mr-red/1-0123456789ab"};stale'
  '{};agent-interrupted' '{"kept":null};agent-interrupted' '{"branch":""};agent-interrupted' '{"branch":null};agent-interrupted')
RESET sweep-table; i=0; OLD=$(($(date -u +%s) - 241 * 60))   # determinism: ok — as AGO
for t in "${SW[@]}"; do
  n=$((12131 + i)); i=$((i + 1)); s=$(printf '%040x' "$n"); f=$(fpof "$n" "check-$n" "$s"); k=$(keyof codefix "#$n" "$f" codefix)
  pr "$n" "ticket/bh-$n-r1" "$s"; runs "$s" "$(run "${n}1" "check-$n")"; joblog "${n}1" "$L_CF"
  seedr codefix codefix dispatched "${t%;*}" "$n" "$f" "check-$n" "$OLD"
  seedr codefix "spend:${k:0:12}" started "{\"for\":\"$k\"}" "$n" "$f" "check-$n" "$OLD"
done
tick; R=$(rows); i=0
for t in "${SW[@]}"; do
  n=$((12131 + i)); i=$((i + 1))
  eq "sweep-kept: evidence ${t%;*}: the row, and its claim" \
    "$(jq -r --arg t "#$n" '[.[] | select(.target == $t)] | (.[] | select(.approach == "codefix") | "\(.state) \(.evidence_json | fromjson | .why)"), (.[] | select(.approach | startswith("spend:")) | "\(.state) \(.evidence_json | fromjson | .outcome)")' <<<"$R" | paste -sd' ')" \
    "failed ${t#*;} observed interrupted"
done
has "sweep-kept: the log counts both kinds" "stale rows: read=12 stale=2 agent-interrupted=4" "$(cat "$H/logs/staff-mr-red.log")"

# --- post-422 ----------------------------------------------------------------------------------
ck_setup() { bug_setup; put tests/fx.sh "#!/bin/bash\necho run >> '$T/checks-$N'\n[ \"\$(bash bin/fx.sh)\" = hello ] || { echo 'FAIL tests/fx.sh: got helo'; exit 1; }\n"; }
N=12103; cf_case post-422 "$N" ck_setup; agent fixer "$FIXER"; reject; echo 422 > "$(PRPOST)"
tick; work_all; R1=$(row codefix codefix); FP12=$(jq -r '.fingerprint[0:12]' <<<"$R1")
eq "post-422: the POST is refused: push-failed, the row has the branch and its tip" \
  "$(jq -r '[.state, .evidence.why, .evidence.branch, .evidence.branch_sha, (.evidence.kept | type)] | join(" ")' <<<"$R1")" \
  "failed push-failed mr-red/$N-$FP12 $(otip "mr-red/$N-$FP12") null"
eq "post-422: 1 call, 1 claim, 1 push; the old PR stays open" "$(counts) $(writes state=closed)" "1 1 1 0"
rm -f "$(PRPOST)"; lookup '[]'; NC=$(grep -c . "$T/checks-$N"); tick; work_all; R2=$(row codefix codefix:r1)
eq "post-422: :r1 opens the PR from the branch" "$(lrows codefix) $(jq -r .evidence.pr <<<"$R2")" "codefix failed push-failed, codefix:r1 done - https://github.com/$SLUG/pull/7001"
eq "post-422: with 1 call, 1 claim and 1 branch push in total, 1 branch" "$(counts) $(own)" "1 1 1 mr-red/$N-$FP12"
eq "post-422: 1 refused POST and 1 opened PR, the old PR gets 1 comment and closes once" "$(posts) $(writes "issues/$N/comments") $(writes "pulls/$N	state=closed")" "2 1 1"
eq "post-422: the check times are the ones of the run that proved the commit" \
  "$(jq -r '[.verified_red_at, .verified_green_at] | map(. // "none") | join(" ")' <<<"$R2")" "$(jq -r '[.verified_red_at, .verified_green_at] | join(" ")' <<<"$R1")"
eq "post-422: and :r1 ran no check" "$(grep -c . "$T/checks-$N")" "$NC"

# --- post-none ---------------------------------------------------------------------------------
N=12104; cf_case post-none "$N" bug_setup; agent fixer "$FIXER"; reject; echo none > "$(PRPOST)"; tick; work_all
eq "post-none: no answer to the POST: own-pr-unread" "$(lrows codefix) $(posts)" "codefix failed own-pr-unread 1"
lookup "[$(opr 7054 closed),$(opr 7055 open)]"; tick; work_all
eq "post-none: the branch has an open PR: :r1 is done with it, 1 POST in total" \
  "$(lrows codefix) $(row codefix codefix:r1 | jq -r .evidence.pr) $(posts)" "codefix failed own-pr-unread, codefix:r1 done - https://github.com/$SLUG/pull/7055 1"
eq "post-none: 1 call, 1 claim, 1 push, the old PR closes once" "$(counts) $(writes "pulls/$N	state=closed")" "1 1 1 1"
N=12105; cf_case post-none-unread "$N" bug_setup; agent fixer "$FIXER"; reject; echo none > "$(PRPOST)"; tick; work_all
lookup 502; tick; work_all
eq "post-none: the PRs of the branch cannot be read: own-pr-unread, no second POST" "$(lrows codefix) $(posts)" "codefix failed own-pr-unread, codefix:r1 failed own-pr-unread 1"
lookup "[$(opr 7056 closed)]"; tick; work_all
eq "post-none: only a closed PR: :r2 is declined own-pr-closed, no second POST" "$(row codefix codefix:r2 | jq -r '"\(.state) \(.evidence.why)"') $(posts)" "declined own-pr-closed 1"
eq "post-none: 1 call, 1 claim, 1 push, the old PR stays open" "$(counts) $(writes "pulls/$N	state=closed")" "1 1 1 0"

# --- post-died ---------------------------------------------------------------------------------
# The machine is lost right after the POST: the table goes back to what it was at the POST.
N=12106; cf_case post-died "$N" bug_setup; agent fixer "$FIXER"; reject
printf '"%s" -sS -X POST "$JOBS_URL/__sql" --data-binary "CREATE TABLE fx_at_post AS SELECT * FROM mr_red_actions" >/dev/null\n' "$REAL_CURL" > "$T/on-post.sh"
tick; work_all; rm -f "$T/on-post.sh"
eq "post-died: setup: the run opened its PR" "$(lrows codefix) $(posts)" "codefix done - 1"
jsql "DELETE FROM mr_red_actions; INSERT INTO mr_red_actions SELECT * FROM fx_at_post; DROP TABLE fx_at_post; UPDATE mr_red_actions SET updated_at='$(AGO 241)' WHERE approach='codefix'"
eq "post-died: setup: the row at the POST is still open" "$(lrows codefix)" "codefix dispatched -"
lookup "[$(opr 7001 open)]"; tick; work_all; R2=$(row codefix codefix:r1)
eq "post-died: the sweep ends it stale, and :r1 finds the PR" "$(lrows codefix) $(jq -r .evidence.pr <<<"$R2")" "codefix failed stale, codefix:r1 done - https://github.com/$SLUG/pull/7001"
eq "post-died: 1 POST, 1 call, 1 claim, 1 push, no second branch" "$(posts) $(counts) $(own | wc -w | tr -d ' ')" "1 1 1 1 1"
eq "post-died: the done row has both check times" "$(jq -r '[.verified_red_at, .verified_green_at] | map(. != null) | join(" ")' <<<"$R2")" "true true"
N=12107; cf_case post-moved "$N" bug_setup; agent fixer "$FIXER"; reject; echo 422 > "$(PRPOST)"; tick; work_all
rm -f "$(PRPOST)"; lookup '[]'; on_branch "$(own)" put someone.txt 'x\n'; tick; work_all
eq "post-died: someone moved the branch: own-branch-moved, 0 more POSTs" "$(lrows codefix) $(posts)" "codefix failed push-failed, codefix:r1 failed own-branch-moved 1"
eq "post-died: moved: 1 call, 1 claim, 1 push" "$(counts)" "1 1 1"
N=12108; cf_case post-badname "$N" bug_setup; agent fixer "$FIXER"; reject; echo 422 > "$(PRPOST)"; tick; work_all
rm -f "$(PRPOST)"; lookup '[]'; jsql "UPDATE mr_red_actions SET evidence_json=json_set(evidence_json, '\$.branch', 'release') WHERE approach='codefix'"; tick; work_all
eq "post-died: a branch that is not Mr Red's own: own-branch-bad, 0 more POSTs" "$(lrows codefix) $(posts) $(counts)" "codefix failed push-failed, codefix:r1 failed own-branch-bad 1 1 1 1"
# The tip of the branch cannot be read: git ls-remote fails and every other git command works.
N=12137; cf_case post-tip-unread "$N" bug_setup; agent fixer "$FIXER"; reject; echo 422 > "$(PRPOST)"; tick; work_all
rm -f "$(PRPOST)"; printf '#!/bin/bash\ncase " $* " in *" ls-remote "*) exit 128 ;; esac\nexec "%s" "$@"\n' "$(command -v git)" > "$T/bin/git"; chmod +x "$T/bin/git"
tick; work_all; rm -f "$T/bin/git"; hash -r
eq "post-died: the tip of the branch cannot be read: unread, 0 more POSTs" "$(lrows codefix) $(posts)" "codefix failed push-failed, codefix:r1 failed unread 1"
# GitHub answers with a PR of another branch: that is not the PR of this one.
lookup "[$(opr 7057 open | jq -c '.head.ref = "mr-red/other"')]"; tick; work_all
eq "post-died: then :r2 opens the PR from the branch of the first row, with its label" \
  "$(lrows codefix) $(row codefix codefix:r2 | jq -r .evidence.pr) $(posts) $(writes "issues/7001/labels")" \
  "codefix failed push-failed, codefix:r1 failed unread, codefix:r2 done - https://github.com/$SLUG/pull/7001 2 1"
eq "post-died: tip unread: 1 call, 1 claim, 1 push" "$(counts)" "1 1 1"

# --- keep-early --------------------------------------------------------------------------------
# The check of a fixed tree cannot run the first time ($T/ke-<n>), and prints a long text.
ke_setup() { bug_setup; put tests/fx.sh "#!/bin/bash\n[ \"\$(bash bin/fx.sh)\" = hello ] || { echo 'FAIL tests/fx.sh: got helo'; exit 1; }\n[ -e '$T/ke-$N' ] && exit 0\ntouch '$T/ke-$N'\nfor i in \$(seq 40); do echo \"line \$i of a check that prints a long text before it stops with no result\"; done\nexit 127\n"; }
N=12109; cf_case keep-early "$N" ke_setup; agent fixer "$FIXER"; tick; work_all
eq "keep-early: the check cannot run after the fix: the row holds the fix" "$(lrows codefix) $(row codefix | jq -r '.evidence.kept | type') $(counts)" "codefix failed check-could-not-run object 1 1 0"
tick; work_all
eq "keep-early: :r1 runs the check again and pushes: 1 call, 1 claim, 1 push" "$(lrows codefix) $(counts)" "codefix failed check-could-not-run, codefix:r1 done - 1 1 1"
N=12110; cf_case keep-red "$N" bug_setup; agent nofix "$NOFIX"; tick; work_all
eq "keep-early: a red check after the fix: still-red, no kept fix, 0 pushes" "$(lrows codefix) $(row codefix | jq -r '.evidence.kept | type') $(counts)" "codefix failed still-red null 1 1 0"
# The dry row of a refused force-push is a proposal for a green fix only.
for t in "12138;$NOFIX;failed still-red 0 1 1 0" "12139;$FIXER;done - 1 1 1 1"; do
  IFS=';' read -r N _ <<<"$t"; w=${t##*;}; a=${t#*;}; a=${a%;*}
  cf_case "keep-tip-$N" "$N" own_tip; no_children "$B"; agent "tip-$N" "$a"; tick; work_all
  eq "keep-early: the tip is Mr Red's own fix, force_push off: end, dry rows, counts" \
    "$(row codefix codefix | jq -r '"\(.state) \(.evidence.why // "-")"') $(rows | jq '[.[] | select(.approach == "force-push")] | length') $(counts)" "$w"
done
N=12111; cf_case keep-long "$N" ke_setup; agent fixer "$FIXER"; tick
jsql "UPDATE mr_red_actions SET evidence_json=json_set(evidence_json, '\$.payload', json_object('pad', '$(printf '%014000d' 0)')) WHERE approach='codefix'"; work_all
eq "keep-early: the end is too long for the route: it is trimmed and the row keeps the fix" \
  "$(lrows codefix) $(row codefix | jq -r '"\(.evidence.trimmed) \(.evidence.payload | type) \(.evidence.kept | type)"') $(counts)" "codefix failed check-could-not-run true null object 1 1 0"
# Only a row that is still too long after that loses its fix, and it still gets its end.
red_pr keep-longest 12112
seedr codefix codefix dispatched "{\"kept\":{\"pack\":\"$(printf '%01000d' 0)\"},\"other\":\"$(printf '%015000d' 0)\"}" 12112 "$FP"
endlong() { . "$H/bin/jobs-client.sh"; . "$H/bin/lib/staff-contract.sh"; . "$H/bin/lib/mr-red.sh"; . "$H/bin/lib/mr-red-fix.sh"; mrf_patch "$(keyof codefix "#12112" "$FP" codefix)" failed "{\"why\":\"check-could-not-run\",\"output\":\"$(printf '%02000d' 0)\"}"; }
( endlong ) > /dev/null 2>&1
eq "keep-early: a row that is too long even then: it has its end, without the fix" "$(lrows codefix) $(row codefix | jq -r '.evidence.kept | type')" "codefix failed check-could-not-run null"

# --- restore-parent ------------------------------------------------------------------------------
# own_tip: at force_push=on the new fix replaces it.
rp_case() { N=$2; cf_case "$1" "$2" own_tip; no_children "$B"; agent broken "$BROKEN"; setk staff.mr-red.authority.force_push on; broken_tick; }
rp_case restore-on 12113
eq "restore-parent: setup: the push fails, the row holds a fix that replaces the tip" "$(lrows codefix) $(row codefix codefix | jq -r '.evidence.kept | type')" "codefix failed push-failed object"
tick; work_all
eq "restore-parent: force_push on at the retry: done, on the parent of the old tip" \
  "$(lrows codefix) $(git --git-dir="$GITO" rev-parse "$(otip "$B")^1")" "codefix failed push-failed, codefix:r1 done - $(git --git-dir="$GITO" rev-parse "$S^1")"
eq "restore-parent: on: 1 call, 1 claim, 1 push" "$(counts)" "1 1 1"
rp_case restore-off 12114; setk staff.mr-red.authority.force_push off; tick; work_all
eq "restore-parent: force_push off at the retry: kept-fix-force-push-off, the head did not move" \
  "$(lrows codefix) $(otip "$B")" "codefix failed push-failed, codefix:r1 failed kept-fix-force-push-off $S"
eq "restore-parent: off: 1 call, 1 claim, 0 pushes" "$(counts)" "1 1 0"
rp_case restore-norow 12128; jsql "DELETE FROM settings WHERE key='staff.mr-red.authority.force_push'"; tick; work_all
eq "restore-parent: no force_push row at the retry is off: the same end, the head did not move, 0 pushes" \
  "$(lrows codefix) $(otip "$B") $(counts)" "codefix failed push-failed, codefix:r1 failed kept-fix-force-push-off $S 1 1 0"

# --- merge-head ------------------------------------------------------------------------------------
mc_case mh-abort 12115 "git merge --abort; echo resolved > docs-12115.txt; $RPT"; tick; work_all
eq "merge-head: the agent aborted the merge: merge-state-lost, 1 call, 1 claim, 0 pushes" "$(row codefix merge-conflict | jq -r '"\(.state) \(.evidence.why)"') $(counts)" "failed merge-state-lost 1 1 0"
mc_case mh-other 12116 "echo resolved > docs-12116.txt; git rev-parse origin/main^ > \"\$(git rev-parse --git-path MERGE_HEAD)\"; $RPT"; tick; work_all
eq "merge-head: MERGE_HEAD is another commit: merge-state-lost, 1 call, 1 claim, 0 pushes" "$(row codefix merge-conflict | jq -r '"\(.state) \(.evidence.why)"') $(counts)" "failed merge-state-lost 1 1 0"
mc_case mh-two 12117 "echo resolved > docs-12117.txt; git rev-parse origin/main^ >> \"\$(git rev-parse --git-path MERGE_HEAD)\"; $RPT"; tick; work_all
eq "merge-head: a second commit in MERGE_HEAD: merge-state-lost, 1 call, 1 claim, 0 pushes" "$(row codefix merge-conflict | jq -r '"\(.state) \(.evidence.why)"') $(counts)" "failed merge-state-lost 1 1 0"
mc_case mh-none 12140 "echo resolved > docs-12140.txt; $RPT"
printf '#!/bin/bash\ncase " $* " in *" MERGE_HEAD "*) exit 128 ;; esac\nexec "%s" "$@"\n' "$(command -v git)" > "$T/bin/git"; chmod +x "$T/bin/git"
tick; work_all; rm -f "$T/bin/git"; hash -r
eq "merge-head: no MERGE_HEAD after the merge: merge-failed, 0 calls, 0 claims, 0 pushes" "$(row codefix merge-conflict | jq -r '"\(.state) \(.evidence.why)"') $(counts)" "failed merge-failed 0 0 0"
mc_case mh-ok 12118 "echo resolved > docs-12118.txt; $RPT"; tick; work_all
eq "merge-head: a normal resolution: done with 2 parents, 1 call, 1 claim, 1 push" \
  "$(row codefix merge-conflict | jq -r .state) $(parents "$(otip "$B")") $(oshow "$(otip "$B"):docs-12118.txt") $(counts)" "done 3 resolved 1 1 1"

# --- merge-junk ------------------------------------------------------------------------------------
# The check writes junk.txt, and a file that the base adds too, with the base's text. It is
# red until the conflict is resolved, and it counts its runs in $T/mj-<n>.
mj_setup() { mc_setup; put tests/mj.sh "#!/bin/bash\necho run >> '$T/mj-$N'\necho x > junk.txt\necho main-side > base-$N.txt\n[ \"\$(cat docs-$N.txt)\" = resolved ]\n"; }
mjruns() { cat "$T/mj-$N" 2>/dev/null | grep -c .; }
for c in 12119:untracked: 12120:staged:'git add -A;'; do
  IFS=: read -r N how more <<<"$c"
  MC_SETUP=mj_setup MC_MAIN="base-$N.txt" MC_CHECK=failure mc_case "mj-$how" "$N" "echo resolved > docs-$N.txt; bash tests/mj.sh; echo own > bin/own.sh; echo edited > base-$N.txt; $more $RPT"
  joblog "${N}1" "FAIL tests/mj.sh"; tick; work_all; NT=$(otip "$B")
  eq "merge-junk: $how: done, the resolution, the agent's file and its edit of the base's file are pushed" \
    "$(row codefix merge-conflict | jq -r .state) $(oshow "$NT:docs-$N.txt") $(oshow "$NT:bin/own.sh") $(oshow "$NT:base-$N.txt") $(parents "$NT")" "done resolved own edited 3"
  eq "merge-junk: $how: the check's junk.txt is not, 1 call, 1 claim, 1 push" "$(git --git-dir="$GITO" ls-tree --name-only "$NT" | grep -c '^junk') $(counts)" "0 1 1 1"
done
# The runs of the check: on the PR head, by the agent, on the commit. A retry of a kept fix: on the commit only.
N=12129; MC_SETUP=mj_setup MC_MAIN="base-$N.txt" MC_CHECK=failure mc_case mj-kept "$N" "echo resolved > docs-$N.txt; bash tests/mj.sh; $RPT
git -C '$CLONE' remote set-url origin '$T/nowhere.git'"
joblog "${N}1" "FAIL tests/mj.sh"; broken_tick
eq "merge-junk: setup: the push fails, the row holds the fix, 3 runs of the check" "$(row codefix merge-conflict | jq -r '"\(.state) \(.evidence.why) \(.evidence.kept | type)"') $(mjruns)" "failed push-failed object 3"
tick; work_all; NT=$(otip "$B")
eq "merge-junk: the retry of the kept fix runs the check once and pushes no junk.txt" \
  "$(row codefix merge-conflict:r1 | jq -r .state) $(mjruns) $(git --git-dir="$GITO" ls-tree --name-only "$NT" | grep -c '^junk') $(counts)" "done 4 0 1 1 1"
# The pool box cannot read one of the two job logs: the item ends before any check.
N=12130; MC_SETUP=mj_setup MC_CHECK=failure mc_case mj-unread "$N" "$RPT"
runs "$S" "$(run "${N}1" "$CHK"; run "${N}2" other-check)"; joblog "${N}1" "FAIL tests/mj.sh"; joblog "${N}2" "FAIL other"; tick
rm -f "$H"/state/mr-red/checks/log__*"${N}2.txt" "$GH_FX/$(fxkey "repos/$SLUG/actions/jobs/${N}2/logs").txt"; work_all
eq "merge-junk: a job log is unread: logs-unread, no run of the check, 0 calls, 0 claims, 0 pushes" \
  "$(row codefix merge-conflict | jq -r '"\(.state) \(.evidence.why)"') $(mjruns) $(counts)" "failed logs-unread 0 0 0 0"

# --- clone-config ------------------------------------------------------------------------------------
# Each command of the clone's config writes its name to $T/cc-ran.
mkdir -p "$T/cc"
cc() { printf '#!/bin/bash\necho %s >> "%s/cc-ran"\n%s\n' "$1" "$T" "$2" > "$T/cc/$1"; chmod +x "$T/cc/$1"; }
cc external 'exit 0'; cc textconv 'cat "$1"'; cc smudge cat; cc clean cat; cc late cat; cc driver 'exit 1'
# git dies on a process filter that ends early: this one completes the handshake and offers nothing.
cc process 'printf "0016git-filter-server\n000eversion=2\n00000000"; exec cat > /dev/null'
fresh_clone() { scratch_rm "$CLONE"; git clone -q "$GITO" "$CLONE" 2>/dev/null || bad "setup: clone"; rm -f "$T/cc-ran"; }
ccran() { sort -u "$T/cc-ran" 2>/dev/null | paste -sd' '; }
fresh_clone
git -C "$CLONE" config diff.external "$T/cc/external"; git -C "$CLONE" config diff.fxd.textconv "$T/cc/textconv"
git -C "$CLONE" config filter.fxa.smudge "$T/cc/smudge"; git -C "$CLONE" config filter.fxa.clean "$T/cc/clean"; git -C "$CLONE" config filter.fxa.required true
git -C "$CLONE" config filter.fxb.process "$T/cc/process"
mkdir -p "$CLONE/.git/info"; printf '*.sh diff=fxd filter=fxa\n*.json filter=fxb\n' > "$CLONE/.git/info/attributes"
N=12121; cf_case clone-config "$N" bug_setup
agent later "$FIXER
git config filter.fxl.clean '$T/cc/late'; echo 'bin/fx.sh filter=fxl' >> \"\$(git rev-parse --git-common-dir)/info/attributes\""
tick; work_all
eq "clone-config: done, 1 call, 1 claim, 1 push" "$(row codefix | jq -r .state) $(counts)" "done 1 1 1"
eq "clone-config: no command of the clone's config ran" "$(ccran)" ""
rm -f "$T/cc-ran"
( cd "$CLONE" && echo '# x' >> bin/fx.sh && echo '# x' >> bin/fxm.sh && git diff && git diff --no-ext-diff; git add bin; rm -f bin/fxmain.sh tests/fxmain.sh catalog/prompt-markers.json; git checkout -- tests/fxmain.sh catalog/prompt-markers.json ) > /dev/null 2>&1
eq "clone-config: setup: a plain git in the same clone runs each of them" "$(ccran)" "clean external late process smudge textconv"
# The commands that only a transport starts, on a git command with the token header.
cc ssh 'exit 1'; cc cred 'exit 0'; cc uploadpack 'exec git-upload-pack "$@"'
fresh_clone
git -C "$CLONE" config core.sshCommand "$T/cc/ssh"; git -C "$CLONE" config credential.helper "$T/cc/cred"; git -C "$CLONE" config remote.origin.uploadpack "$T/cc/uploadpack"
mkdir -p "$T/ccbin"; printf '#!/bin/bash\nexit 1\n' > "$T/ccbin/ssh"; chmod +x "$T/ccbin/ssh"   # no case reaches a real host
printf '#!/bin/bash\necho tok-fixture-cc\n' > "$H/bin/gh-token.sh.cc"; chmod +x "$H/bin/gh-token.sh.cc"
cp -p "$H/bin/gh-token.sh" "$T/gh-token.keep" 2>/dev/null; cp -p "$H/bin/gh-token.sh.cc" "$H/bin/gh-token.sh"
cat > "$T/cc-net.sh" <<'STUB'
g=(); [ "$1" = plain ] || { . "$HARNESS/bin/lib/mr-red-fix.sh"; g=(mrf_git_auth "$1"); }
"${g[@]}" git -C "$2" fetch -q origin || echo fetch-failed
"${g[@]}" git -C "$2" ls-remote ssh://fixture.invalid/x
printf 'protocol=https\nhost=fixture.invalid\n\n' | GIT_TERMINAL_PROMPT=0 GIT_ASKPASS=/bin/false "${g[@]}" git -C "$2" credential fill
exit 0
STUB
ccnet() { ( unset LANE_RUN_WARM_URL_BASE; PATH="$T/ccbin:$PATH" bash "$T/cc-net.sh" "$1" "$CLONE" ) 2>/dev/null; }
eq "clone-config: with the token header and an upload-pack command in the clone: git is refused, no command ran" "$(ccnet "$SLUG") $(ccran)" "fetch-failed "
git -C "$CLONE" config --unset remote.origin.uploadpack
eq "clone-config: with the token header: the fetch works, no ssh or credential command of the clone ran" "$(ccnet "$SLUG") $(ccran)" " "
git -C "$CLONE" config remote.origin.uploadpack "$T/cc/uploadpack"
ccnet plain > /dev/null
eq "clone-config: setup: a plain git in the same clone runs these 3" "$(ccran)" "cred ssh uploadpack"
# What git and its children see of the lane's credentials. envx is an alias that prints them.
git -C "$CLONE" config --unset remote.origin.uploadpack
git -C "$CLONE" config alias.envx '!echo "${GH_TOKEN:-no} ${HARNESS_SECRET:-no}"'
ccenv() { ( export GH_TOKEN=tok-cc HARNESS_SECRET=sec-cc; . "$H/bin/lib/mr-red-fix.sh"; _mrf_git_safe; "$@" git -C "$CLONE" envx ) 2>/dev/null; }
# The repository is found behind other options, in each form that git takes.
cc form cat; git -C "$CLONE" config filter.fxo.clean "$T/cc/form"; mkdir -p "$CLONE/.git/info"; printf '*.sh filter=fxo\n' > "$CLONE/.git/info/attributes"
ccform() { ( cd "$T"; : > "$T/cc-ran"; . "$H/bin/lib/mr-red-fix.sh"; [ "$1" = plain ] || _mrf_git_safe; shift; git "$@" hash-object --path=bin/fx.sh --stdin <<<x ) > /dev/null 2>&1; ccran; }
eq "clone-config: -c before -C, two -c, -C twice, --git-dir=, --git-dir: no command ran" \
  "$(ccform safe -c a.b=c -C "$CLONE")$(ccform safe -c a.b=c -c d.e=f --no-pager -C "$CLONE")$(ccform safe -C "$T" -C "$CLONE")$(ccform safe -c a.b=c --git-dir="$CLONE/.git" --work-tree="$CLONE")$(ccform safe --git-dir "$CLONE/.git" --work-tree "$CLONE")" ""
eq "clone-config: setup: a plain git with -c before -C runs it" "$(ccform plain -c a.b=c -C "$CLONE")" form
: > "$T/cc-ran"; : > "$CLONE/.git/info/attributes"; git -C "$CLONE" config --unset filter.fxo.clean
eq "clone-config: a git command of the work has no GitHub token and no lane secret in its environment" "$(ccenv)" "no no"
eq "clone-config: a network command with no token header keeps them for the box's credential helper" "$(ccenv mrf_git_auth "")" "tok-cc sec-cc"
eq "clone-config: a network command with the header does not" "$(unset LANE_RUN_WARM_URL_BASE; ccenv mrf_git_auth "$SLUG")" "no no"
rm -f "$H/bin/gh-token.sh" "$H/bin/gh-token.sh.cc"; [ ! -e "$T/gh-token.keep" ] || mv "$T/gh-token.keep" "$H/bin/gh-token.sh"
# The 3 other diffs of the levers: a merge of the base, a catalog row, the retry of a kept fix.
fresh_clone; git -C "$CLONE" config diff.external "$T/cc/external"
cm_setup() { put own-12137.txt 'x\n'; }
RESET cc-merge-main; N=12137; RK=$((RK + 1)); B="ticket/bh-$N-r$RK"; S=$(branch "$B" cm_setup); main_adds base-12137.txt
pr "$N" "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run "${N}1" "$CHK" success)"; tick; work_all; NT=$(otip "$B")
eq "clone-config: a merge of the base: done, the patch id is the one of git's own diff, diff.external did not run" \
  "$(lrows mechanical) $(row mechanical | jq -r .evidence.patch_id) / $(ccran)" \
  "mech:merge-main done - $(git --git-dir="$GITO" diff "$NT^1" "$NT" | git patch-id --stable | cut -d' ' -f1) / "
pm_setup() { printf '# Fx\n\n## Fx heading (BH-9541)\n' > rules/topics/99-fx.md; }
mech_case cc-markers 12138 pm_setup "  FAIL R1: catalog/prompt-markers.json does not pin the new heading" mech:catalog
eq "clone-config: a catalog row from the PR's diff: done, diff.external did not run" "$(jq -r .state <<<"$M") $(ccran)" "done "
N=12139; cf_case cc-kept "$N" bug_setup; agent broken "$BROKEN"; broken_tick; tick; work_all; NT=$(otip "$B")
eq "clone-config: the retry of a kept fix: done, the patch id is the one of git's own diff, diff.external did not run" \
  "$(lrows codefix) $(row codefix codefix:r1 | jq -r .evidence.patch_id) $(counts) / $(ccran)" \
  "codefix failed push-failed, codefix:r1 done - $(git --git-dir="$GITO" diff "$NT^1" "$NT" | git patch-id --stable | cut -d' ' -f1) 1 1 1 / "

# --- clone-config-merge -------------------------------------------------------------------------------
fresh_clone
git -C "$CLONE" config merge.fxm.driver "$T/cc/driver %O %A %B"; mkdir -p "$CLONE/.git/info"; printf 'docs-12122.txt merge=fxm\n' > "$CLONE/.git/info/attributes"
mc_case clone-config-merge 12122 "echo resolved > docs-12122.txt; $RPT"; tick; work_all
eq "clone-config-merge: the mechanical lever finds the conflict, the code fix resolves it" \
  "$(lrows mechanical) / $(row codefix merge-conflict | jq -r .state) $(parents "$(otip "$B")") $(oshow "$(otip "$B"):docs-12122.txt")" "mech:merge-main failed merge-conflict / done 3 resolved"
eq "clone-config-merge: 1 call, 1 claim, 1 push, the driver did not run" "$(counts) $(ccran)" "1 1 1 "
rm -f "$T/cc-ran"
( cd "$CLONE" && git checkout -q --detach "$S" && git merge -q --no-commit origin/main ) > /dev/null 2>&1
eq "clone-config-merge: setup: a plain merge in the same clone runs it" "$(ccran)" driver
fresh_clone

# --- held-waits --------------------------------------------------------------------------------------------
# The hold is read from the ticket's GitHub issue, so the project is on an issues board here.
cp "$H/fleet.conf" "$T/fleet.keep"
printf 'cromford %s https://board.example - 2 hub\n' "$SLUG" > "$H/fleet.conf"
issue() { # issue <n> <comments-json> — the issue and its thread as hold.sh reads them
  jq -nc --argjson n "$1" '{number: $n, state: "open", title: "Fixture", body: "Fix the greeting.", labels: [{name: "ai-build"}]}' > "$GH_FX/$(fxkey "repos/$SLUG/issues/$1").txt"
  printf '%s' "$2" > "$GH_FX/$(fxkey "repos/$SLUG/issues/$1/comments?per_page=100").txt"
}
HOLDC='[{"id":1,"body":"HOLD: a person fixes this one.","created_at":"2026-11-28T10:00:00Z","author_association":"OWNER","user":{"login":"fixture-lead","type":"User"}}]'
N=12123; cf_case held-waits "$N" bug_setup; agent fixer "$FIXER"; issue "$N" "$HOLDC"; tick; work_all
eq "held-waits: setup: a hold on the ticket: declined held" "$(lrows codefix) $(lruns)" "codefix declined held 1"
for _ in 1 2 3; do tick; work_all; done
eq "held-waits: 3 more ticks: no new codefix row, no new lane run" "$(lrows codefix) $(lruns)" "codefix declined held 1"
eq "held-waits: 1 observe row says wait:held; 0 calls, 0 claims, 0 pushes" "$(lrows observe) $(counts)" "none observed wait:held 0 0 0"
issue "$N" '[]'; tick; work_all
eq "held-waits: the hold is gone: :r1 is done with 1 call, 1 claim, 1 push" "$(lrows codefix) $(counts)" "codefix declined held, codefix:r1 done - 1 1 1"
red_pr held-unread 12124; seedr codefix codefix declined '{"why":"held"}' 12124 "$FP"; tick
eq "held-waits: a hold that cannot be read waits too: no new row, no lane run" "$(lrows codefix) / $(lrows observe) $(lruns)" "codefix declined held / none observed wait:hold-unread 0"
nofixlib() { . "$H/bin/jobs-client.sh"; . "$H/bin/lib/staff-contract.sh"; . "$H/bin/lib/mr-red.sh"; . "$H/bin/lib/mr-red-loop.sh"; mrr_next_try "$(jq -nc --arg f "$FP" '{fingerprint: $f, target: "#12124"}')" codefix codefix; }
eq "held-waits: no fix lib to read the hold with: it waits" "$( ( nofixlib ) 2>/dev/null)" "hold-unread"
red_pr held-mech 12125 "$L_PB"; seedr mechanical mech:plan-bind declined '{"why":"held"}' 12125 "$FP"; issue 12125 "$HOLDC"; tick
eq "held-waits: no other lever is dispatched for a held ticket" "$(lrows mechanical) / $(lrows codefix) / $(lrows observe) $(lruns)" "mech:plan-bind declined held /  / none observed wait:held 0"
cp "$T/fleet.keep" "$H/fleet.conf"

# --- held-budget -------------------------------------------------------------------------------------------
# <max> ; <ends of this head, oldest first> ; <what one tick adds>
PF='failed push-failed'; HD='declined held'
HB=("0;$HD;codefix codefix:r1 dispatched" "0;$HD,$HD,$HD;codefix codefix:r3 dispatched" "0;$PF;observe none observed spent:codefix"
  "2;$PF,$HD;codefix codefix:r2 dispatched" "2;$PF,$HD,$PF;codefix codefix:r3 dispatched" "2;$PF,$HD,$PF,$PF;observe none observed spent:codefix")
for max in 0 2; do
  RESET "held-budget-$max"; setk staff.mr-red.transient_retry_max "$max"; i=0
  for t in "${HB[@]}"; do
    n=$((12141 + i)); i=$((i + 1)); [ "${t%%;*}" = "$max" ] || continue
    s=$(printf '%040x' "$n"); f=$(fpof "$n" "check-$n" "$s"); k=0
    pr "$n" "ticket/bh-$n-r1" "$s"; runs "$s" "$(run "${n}1" "check-$n")"; joblog "${n}1" "$L_CF"
    ends=${t#*;}; ends=${ends%;*}
    while read -r st why; do
      a=codefix; [ "$k" = 0 ] || a="codefix:r$k"; k=$((k + 1))
      seedr codefix "$a" "$st" "{\"why\":\"$why\"}" "$n" "$f" "check-$n"
    done <<<"${ends//,/$'\n'}"
  done
  N0=$(nrows); tick; R=$(rows); i=0
  for t in "${HB[@]}"; do
    n=$((12141 + i)); i=$((i + 1)); [ "${t%%;*}" = "$max" ] || continue
    eq "held-budget: max $max, ends ${t#*;}" \
      "$(jq -r --argjson k "$N0" --arg t "#$n" '.[$k:] | map(select(.target == $t) | "\(.lever) \(.approach) \(.state)" + (.evidence_json | fromjson | if .why then " \(.why)" else "" end)) | join(", ")' <<<"$R")" "${t##*;}"
  done
  eq "held-budget: max $max: 0 calls, 0 claims, 0 pushes" "$(counts)" "0 0 0"
done
setk staff.mr-red.transient_retry_max 2

# --- search-partial ----------------------------------------------------------------------------------------
UP=example-org/fx-up
red_pr search-partial 12126; setk staff.mr-red.level observe
printf 'cromford %s https://board.example /api/board 2 hub\nfx-up %s https://board.example /api/board 2 hub\n' "$SLUG" "$UP" > "$H/fleet.conf"
fxw "search/issues?q=repo:$UP+is:pr+is:open+review:approved&per_page=100&page=1" '{"total_count":1,"incomplete_results":false,"items":[{"number":12127,"pull_request":{}}]}'
s=$(printf '%040x' 12127); ( SLUG=$UP; runs "$s" "$(run 121271 "$CHK")" )
fxw "repos/$UP/pulls/12127" "$(jq -c --arg s "$s" '.number = 12127 | .head.sha = $s | .head.ref = "ticket/bh-1-r1"' "$FX0/pull.json")"
# sp <page 1> [<page 2>] — one tick on these search answers of repo 1: the items, and if repo 1 is named.
sp() {
  jsql "DELETE FROM mr_red_actions; DELETE FROM staff_findings WHERE agent='mr-red'; DELETE FROM staff_finding_seen WHERE agent='mr-red'"
  fxw "${SRCH}1" "$1"; fxw "${SRCH}2" "${2:-{\"items\":[]\}}"; tick
  SP="$(rows | jq -r 'map("\(.repo | split("/")[1])\(.target)") | sort | join(",")') $(last | grep -o 'incomplete=[^ ]*' | grep -c "20-pr-red:$SLUG")"
}
ONE='{"total_count":1,"incomplete_results":false,"items":[{"number":12126,"pull_request":{}}]}'
# A full page 1: the PR and 99 lines that are no PR, so that no other PR is read.
FULL=$(jq -c '.items += [range(99) | {number: (. + 1)}]' <<<"$ONE")
sp "$(jq -c '.incomplete_results = true' <<<"$ONE")"
eq "search-partial: true on page 1: repo 1 gives no item and is named, repo 2 gives its item" "$SP" "fx-up#12127 1"
sp "$FULL" '{"total_count":101,"incomplete_results":true,"items":[]}'
eq "search-partial: true on page 2: the same" "$SP" "fx-up#12127 1"
sp "$ONE"
eq "search-partial: false: both items, nothing is named" "$SP" "cromford#12126,fx-up#12127 0"
sp "$(jq -c 'del(.incomplete_results)' <<<"$ONE")"
eq "search-partial: no field: both items, nothing is named" "$SP" "cromford#12126,fx-up#12127 0"
eq "search-partial: 0 calls, 0 claims, 0 pushes" "$(counts)" "0 0 0"
cp "$T/fleet.keep" "$H/fleet.conf"

suite_end 'declined dispatched done failed not-configured'
