#!/bin/bash
# hub-load: installs the real bin/staff/mr-red*.sh into a scratch harness and runs it end to end there, as the staff runner ships
# tests/staff-mr-red-fix-pool.bh-9541-test.sh — BH-9541 (BH-9532.2): Mr Red's fix levers on red
# approved PRs: the PR's base branch, and what a lane machine needs before a
# fix can run (clone, token, tree, publisher).
# Every case runs bin/staff/mr-red.sh tick, and its lane row through the real
# bin/project-lane-run.sh, in the scratch harness of tests/lib/mr-red-fix.bh-9541.sh
# (its header says what is real, what is a fake and why no case reaches a
# non-local host).
#
# TEST-CHANGE (BH-9541): these cases moved here, unchanged, from
# the first file of the suite, staff-mr-red-fix (one file was too slow for the merge queue).
#
#   base-branch      a PR on `release` and a stacked PR: the merge, the
#                    conflict, plan-diff-bind and the headings read that base;
#                    a base gone from origin, or no usable base: 0 pushes
#   pool-path        no clone on the machine (cloned, hydrated, fixed, pushed);
#                    no clone to be had; the appended project; the token is in
#                    the git env of a push and nowhere else; a check that cannot
#                    run is no red proof; the catalogs and npm ci of a fresh
#                    tree; the publisher line; the snapshot's allow-list
#   exit-paths       every work outcome that these cases reach, and no other
#   net-budget       0 non-local URLs
#
# Run from anywhere: tests/staff-mr-red-fix-pool.bh-9541-test.sh (exit 0 = pass)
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

# --- base-branch (BH-9541 T3) ----------------------------------------------------------------------------------------------------------------------------
rel_setup() { put bin/rel-only.sh '#!/bin/bash\necho rel\n'; put rules/topics/98-rel.md '# Rel\n\n## Rel heading\n'; }
pr_file() { put pr-own.txt 'pr\n'; }
n=9975
for BASE in release ticket/bh-1-parent; do
  # (a) release, (b) a stacked PR on its parent's branch.
  on_branch "$BASE" rel_setup
  RESET "base-$n"
  B=ticket/bh-$n-base; S=$(FX_FROM=$BASE branch "$B" pr_file)
  on_branch "$BASE" put base-new.txt 'new\n'; on_branch main put "main-only-$n.txt" 'main\n'
  pr "$n" "$B" "$S" ".mergeable_state = \"dirty\" | .base.ref = \"$BASE\""; runs "$S" "$(run "${n}1" "$CHK" success)"
  tick; work_all; NT=$(otip "$B")
  eq "base-branch $BASE: merge-main done, evidence base, 1 push" "$(row mechanical | jq -r '"\(.approach) \(.state) \(.evidence.base)"') $(pushes)" "mech:merge-main done $BASE 1"
  eq "base-branch $BASE: the head merges the base's new tip" "$(git --git-dir="$GITO" rev-parse "$NT^1" "$NT^2" 2>/dev/null | tr '\n' ' ')$(git --git-dir="$GITO" log -1 --format=%s "$NT")" \
    "$S $(otip "$BASE") Merge origin/$BASE (Mr Red)"
  eq "base-branch $BASE: the PR's diff against its base is its own file only" "$(git --git-dir="$GITO" diff --name-only "$BASE...$NT")" pr-own.txt
  eq "base-branch $BASE: no file that only main has" "$(git --git-dir="$GITO" ls-tree -r --name-only "$NT" | grep -cxF "main-only-$n.txt")" 0
  n=$((n + 1))
done
# (d) plan-diff-bind and the headings of a PR on release. release has a file
# under bin/ and a heading that main does not have, and neither is the PR's.
RESET base-pdb
B=ticket/bh-9977-base; S=$(FX_FROM=release branch "$B" at4_setup)
pr 9977 "$B" "$S" '.base.ref = "release"'; runs "$S" "$(run 99771 lint)"
joblog 99771 "plan-diff-bind: changed-not-planned bin/x.sh .harness/specs/BH-9901/plan.md — x"
tick; work_all; NT=$(otip "$B")
eq "base-branch (d): plan-bind on release: done, 1 push" "$(row mechanical | jq -r '"\(.approach) \(.state) \(.evidence.why)"') $(pushes)" "mech:plan-bind done null 1"
eq "base-branch (d): the plan gained bin/x.sh and nothing else" "$(git --git-dir="$GITO" diff "$S" "$NT" | grep '^[-+]' | grep -vE '^(\+\+\+|---) ')" '+- `bin/x.sh` (edit)'
RESET base-headings
pmr_setup() { put rules/topics/99-fx.md '# Fx\n\n## Fx heading (BH-9541)\n'; }
B=ticket/bh-9978-base; S=$(FX_FROM=release branch "$B" pmr_setup)
pr 9978 "$B" "$S" '.base.ref = "release"'; runs "$S" "$(run 99781 "$CHK")"
joblog 99781 "  FAIL R1: catalog/prompt-markers.json does not pin the new heading"
tick; work_all
eq "base-branch (d): prompt-markers pins the PR's heading, not release's" \
  "$(row mechanical | jq -r .state) $(git --git-dir="$GITO" show "$(otip "$B"):catalog/prompt-markers.json" | jq -c '.rules[2:]')" 'done ["## Fx heading (BH-9541)"]'
# (c) A conflict with release only (main merges clean) goes to codefix.
RESET base-conflict
B=ticket/bh-9979-base; S=$(FX_FROM=release branch "$B" put bin/fx.sh '#!/bin/bash\necho branch-side\n')
on_branch release put bin/fx.sh '#!/bin/bash\necho release-side\n'
pr 9979 "$B" "$S" '.mergeable_state = "dirty" | .base.ref = "release"'; runs "$S" "$(run 99791 "$CHK" success)"
agent resolver 'grep -q release-side bin/fx.sh && touch "'"$T"'/saw-release"; printf "#!/bin/bash\necho resolved\n" > bin/fx.sh; printf "\`\`\`mr-red-report\n{\"kind\":\"product\"}\n\`\`\`\n" > "$1"'
rm -f "$T/saw-release"
tick; work_all; NT=$(otip "$B")
eq "base-branch (c): mechanical failed merge-conflict with base release" "$(row mechanical | jq -r '"\(.state) \(.evidence.why) \(.evidence.base)"')" "failed merge-conflict release"
eq "base-branch (c): codefix merge-conflict done; the merged side is release" \
  "$(row codefix merge-conflict | jq -r .state) $(git --git-dir="$GITO" rev-parse "$NT^2" 2>/dev/null) $(git --git-dir="$GITO" show "$NT:bin/fx.sh" | tail -1)" "done $(otip release) echo resolved"
[ -e "$T/saw-release" ] && ok "base-branch (c): the agent saw release's side" || bad "base-branch (c): no release side in the conflict"
# (f) The base is gone from origin; the clone still has its old ref.
on_branch gone-base put gone.txt 'x\n'
git -C "$REPOS_ROOT/cromford" fetch -q origin 2>/dev/null
( cd "$T/wb" && FX_FIXTURE_PUSH=1 git push -q origin --delete gone-base ) >/dev/null 2>&1
RESET base-gone
B=ticket/bh-9980-base; S=$(branch "$B" pr_file)
pr 9980 "$B" "$S" '.mergeable_state = "dirty" | .base.ref = "gone-base"'; runs "$S" "$(run 99801 "$CHK" success)"
eq "base-branch (f): setup: the clone has the old ref, origin does not" \
  "$(git -C "$REPOS_ROOT/cromford" rev-parse -q --verify refs/remotes/origin/gone-base >/dev/null && echo old) $(git --git-dir="$GITO" for-each-ref refs/heads/gone-base | grep -c .)" "old 0"
tick; work_all
eq "base-branch (f): a base gone from origin: failed no-worktree, 0 pushes" "$(row mechanical | jq -r '"\(.state) \(.evidence.why)"') $(pushes)" "failed no-worktree 0"
# No base, or a base no ref can hold: declined, never main.
for e in 'del(.base)' '.base.ref = "../x"'; do
  cf_case "base-unknown-${#e}" 9981 bug_setup "$e"; agent fixer "$FIXER"
  tick; work_all
  eq "base-branch: $e: declined base-unknown, 0 agent calls, 0 pushes" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent) $(pushes)" "declined base-unknown 0 0"
done

# --- pool-path-clone (BH-9541 T5) -------------------------------------------------------------------------------------------------------------------------------
# (a) No clone on the machine: a partial clone, the blobs of both diffs fetched
# before the agent runs (the origin is away while the agent reads them), a push.
# The base is not main: the clone checks out main, so main's blobs are there anyway.
on_branch hyd-base put hyd0.txt 'x\n'
FX_FROM=hyd-base cf_case pool-clone 9983 bug_setup '.base.ref = "hyd-base"'; on_branch hyd-base put hydrate.txt 'base side\n'
scratch_rm "$REPOS_ROOT/cromford"
agent hydr "mv '$T/gh/$SLUG.git' '$T/gh/away'
git diff origin/hyd-base...HEAD > '$T/hyd1' 2>/dev/null; echo \$? > '$T/hyd.rc'; git diff HEAD origin/hyd-base > '$T/hyd2' 2>/dev/null; echo \$? >> '$T/hyd.rc'
mv '$T/gh/away' '$T/gh/$SLUG.git'
$FIXER"
tick; work_all
eq "pool-path (a): no clone on disk: a partial clone is made" "$(git -C "$REPOS_ROOT/cromford" config remote.origin.partialclonefilter)" blob:none
eq "pool-path (a): lane run rc 0, codefix done, 1 push" "$WRC $(row codefix | jq -r .state) $(pushes)" "0 done 1"
eq "pool-path (a): both diffs read with the origin away" "$(tr '\n' ' ' < "$T/hyd.rc")$(grep -c 'base side' "$T/hyd2")" "0 0 1"
# No clone to be had: the row says so and why.
cf_case pool-noclone 9984 bug_setup; agent fixer "$FIXER"
tick
REPOS_ROOT="$T/repos-none" LANE_RUN_WARM_URL_BASE="file://$T/no-such-remote" work_all
eq "pool-path (a): the clone fails: failed no-clone with the reason, 0 agent calls, 0 pushes" \
  "$(row codefix | jq -r '"\(.state) \(.evidence.why) \((.evidence.clone_why // "") | length > 0)"') $(nagent) $(pushes)" "failed no-clone true 0 0"
# (b) The third argument is another project, or there is a fourth.
cf_case pool-arg 9985 bug_setup; agent fixer "$FIXER"
tick; PAY=$(lane_pay); R0=$(rows); W0=$(grep -c . "$GH_WRITES")
"$H/bin/staff/mr-red.sh" work "$PAY" other-project >> "$T/work.out" 2>&1; R1=$?
"$H/bin/staff/mr-red.sh" work "$PAY" cromford extra >> "$T/work.out" 2>&1; R2=$?
eq "pool-path (b): another project, or a fourth argument: rc 2, 0 agent calls, 0 pushes, 0 GitHub writes" \
  "$R1 $R2 $(nagent) $(pushes) $(grep -c . "$GH_WRITES")" "2 2 0 0 $W0"
eq "pool-path (b): no row changed" "$(rows)" "$R0"
eq "pool-path (b): one log line names both projects" "$(grep -c "project 'other-project'.*'cromford'" "$H/logs/staff-mr-red.log")" 1
# --- pool-path-token (BH-9541 T5) ----------------------------------------------------------------------------------------------------------------------
# (c) The token. A real run arms GH_TOKEN for the whole lane run (pl_token) and
# the git wrapper reads gh-token.sh. A git wrapper, the agent and the check
# each write down whether they can see it.
MARK=tok-fixture-marker-9541; MARK64=$(printf 'x-access-token:%s' "$MARK" | base64 -w 0)
mkdir -p "$T/gitbin"; REAL_GIT=$(command -v git)
cat > "$T/gitbin/git" <<STUB
#!/bin/bash
v=no; [ "\${GIT_CONFIG_VALUE_0:-}" = "Authorization: Basic $MARK64" ] && v=yes
case " \$* " in *" push "*) echo "push \$v \${GIT_CONFIG_KEY_0:-}" ;; *" worktree add "*) echo "worktree \$v" ;; *" merge -q "*) echo "merge \$v" ;; *" commit "*) echo "commit \$v" ;; esac >> "$T/git-env.txt"
printf '%s\n' "\$*" >> "$T/git-argv.txt"
exec "$REAL_GIT" "\$@"
STUB
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/token-args.txt"\necho %s\n' "$T" "$MARK" > "$H/bin/gh-token.sh"
printf 'GH_APP_ID=fixture\n' > "$H/env/github-app.env"
chmod +x "$T/gitbin/git" "$H/bin/gh-token.sh"
tok_setup() { bug_setup; printf '#!/bin/bash\nenv > "%s/check-env.txt"\n[ "$(bash bin/fx.sh)" = hello ] || { echo "FAIL tests/tokfx.sh"; exit 1; }\n' "$T" > tests/tokfx.sh; }
cf_case pool-token 9986 tok_setup; joblog 99861 "FAIL tests/tokfx.sh: got helo"
agent tokfix "env > '$T/agent-env.txt'
$FIXER"
: > "$T/git-env.txt"; : > "$T/git-argv.txt"; : > "$T/token-args.txt"; : > "$T/work.out"
tick
( unset LANE_RUN_WARM_URL_BASE; export PATH="$T/gitbin:$PATH"; work_all )
eq "pool-path (c): done, 1 push" "$(row codefix | jq -r .state) $(pushes)" "done 1"
eq "pool-path (c): git push has the token, for github.com only" "$(grep '^push' "$T/git-env.txt")" "push yes http.https://github.com/.extraHeader"
eq "pool-path (c): so has the worktree; the commit has not" "$(grep '^worktree' "$T/git-env.txt") $(grep '^commit' "$T/git-env.txt")" "worktree yes commit no"
has "pool-path (c): the token is asked for with 600 s of life" "--min-life 600 $SLUG" "$(cat "$T/token-args.txt")"
[ -s "$T/agent-env.txt" ] && [ -s "$T/check-env.txt" ] && ok "pool-path (c): the agent and the check wrote their environment" || bad "pool-path (c): no environment dump"
eq "pool-path (c): the token is in no agent env, check env, row, log or git argv" \
  "$(cat "$T/agent-env.txt" "$T/check-env.txt" "$T/git-argv.txt" "$T/work.out" "$H"/logs/*.log <(rows) <(jget 'SELECT * FROM lane_runs') | grep -cE "$MARK|$MARK64")" 0
eq "pool-path (c): nor the lane secret in the check env" "$(grep -c fixture-harness-secret "$T/check-env.txt")" 0
# A merge of the base has it too.
RESET pool-token-merge
B=ticket/bh-9987-r1; S=$(branch "$B" pr_file); on_branch main put tok-main.txt 'x\n'
pr 9987 "$B" "$S" '.mergeable_state = "dirty"'; runs "$S" "$(run 99871 "$CHK" success)"
: > "$T/git-env.txt"
tick
( unset LANE_RUN_WARM_URL_BASE; export PATH="$T/gitbin:$PATH"; work_all )
eq "pool-path (c): merge-main: the merge has the token; done" "$(grep '^merge' "$T/git-env.txt" | sort -u) $(row mechanical | jq -r .state)" "merge yes done"
rm -f "$H/bin/gh-token.sh" "$H/env/github-app.env"
# --- pool-path-norun (BH-9541 T5) ----------------------------------------------------------------------------------------------------------------------
# (d) A check that did not finish is no red proof, for each such rc.
for rc in 124 125 126 127 137; do printf '#!/bin/bash\nexit %s\n' "$rc" > "$T/cw/tests/n$rc.sh"; done
got=""; for rc in 124 125 126 127 137; do printf 'suite tests/n%s.sh\n' "$rc" > "$T/cw/cmds"; got+="$(fixlib mrf_run_checks "$T/cw" "$T/cw/cmds" < /dev/null) "; done
eq "pool-path (d): rc 124 125 126 127 137 -> norun" "$got" "norun norun norun norun norun "
printf '#!/bin/bash\nexit 2\n' > "$T/cw/tests/r2.sh"
printf 'suite tests/r2.sh\n' > "$T/cw/cmds"; eq "pool-path (d): rc 2 stays red" "$(fixlib mrf_run_checks "$T/cw" "$T/cw/cmds" < /dev/null)" red
for o in "b n127" "n127 b"; do printf 'suite tests/%s.sh\n' $o > "$T/cw/cmds"; eq "pool-path (d): norun wins over red ($o)" "$(fixlib mrf_run_checks "$T/cw" "$T/cw/cmds" < /dev/null)" norun; done
printf '#!/bin/bash\nfor i in $(seq 1 90); do echo "line $i"; done\necho the-reason\nexit 127\n' > "$T/cw/tests/long.sh"; printf 'suite tests/long.sh\n' > "$T/cw/cmds"
got=$(export MRF_CHECK_OUT="$T/cw/long.out"; fixlib mrf_run_checks "$T/cw" "$T/cw/cmds" < /dev/null)
eq "pool-path (d): a long output of a check that could not run keeps its end" "$got $(grep -c the-reason "$T/cw/long.out") $(grep -c 'could not run (rc 127)' "$T/cw/long.out") $(grep -c . "$T/cw/long.out")" "norun 1 1 40"
cf_case pool-norun 9988 nr_setup; agent fixer "$FIXER"; tick; work_all
eq "pool-path (d): codefix, before the fix: failed check-could-not-run, no red time, 0 agent calls, 0 pushes" \
  "$(row codefix | jq -r '"\(.state) \(.evidence.why) \(.verified_red_at)"') $(nagent) $(pushes)" "failed check-could-not-run null 0 0"
cf_case pool-norun-after 9989 nr2_setup; agent fixer "$FIXER"; tick; work_all
eq "pool-path (d): codefix, after the fix: the same why, a red time, no green time, 0 pushes" \
  "$(row codefix | jq -r '"\(.state) \(.evidence.why) \(.verified_red_at != null) \(.verified_green_at)"') $(nagent) $(pushes)" "failed check-could-not-run true null 1 0"
mnr_setup() { sp_setup; put "$SPN" '#!/bin/bash\nexit 126\n'; }
mnr2_setup() { sp_setup; put "$SPN" '#!/bin/bash\nls catalog/state-paths.d/*mr-red* >/dev/null 2>&1 && exit 126\nexit 1\n'; }
mech_case norun 9990 mnr_setup "UNCLASSIFIED state/fx-cache (bin/fxc.sh)" mech:catalog
eq "pool-path (d): mechanical, before the fix" "$(jq -r '"\(.state) \(.evidence.why) \(.verified_red_at)"' <<<"$M") $(pushes)" "failed check-could-not-run null 0"
mech_case norun-after 9991 mnr2_setup "UNCLASSIFIED state/fx-cache (bin/fxc.sh)" mech:catalog
eq "pool-path (d): mechanical, after the fix" "$(jq -r '"\(.state) \(.evidence.why) \(.evidence.fix_class) \(.verified_green_at)"' <<<"$M") $(pushes)" "failed check-could-not-run catalog null 0"
cf_case norun-merge 9992 nr_setup '.mergeable_state = "dirty"'; on_branch main put norun-main.txt 'x\n'; tick; work_all
eq "pool-path (d): merge-main, after the merge" "$(row mechanical | jq -r '"\(.approach) \(.state) \(.evidence.why)"') $(pushes)" "mech:merge-main failed check-could-not-run 0"
# --- pool-path-tree (BH-9541 T5) -----------------------------------------------------------------------------------------------------------------------
# The fresh tree: the catalogs are composed before the check, npm ci runs in
# the package of a node test with no node_modules, and neither is in the commit.
cat > "$T/bin/npm" <<STUB
#!/bin/bash
printf '%s %s\n' "\${PWD##*/mr-red-wt.*/wt/}" "\$*" >> "$T/npm.txt"
[ -e "$T/npm-fails" ] && exit 1
mkdir -p node_modules/dep && echo 'module.exports = 1;' > node_modules/dep/index.js
STUB
chmod +x "$T/bin/npm"
ft_setup() {
  bug_setup; put .gitignore 'node_modules/\ncatalog/gen.txt\n'
  put bin/compose-test-catalogs.sh '#!/bin/bash\n[ -e fx-compose-fails ] && exit 1\ncat bin/fx.sh > catalog/gen.txt\n'
  put pkg/package.json '{"name":"fx","version":"1.0.0"}\n'; put pkg/package-lock.json '{"packages":{"":{"dependencies":{"dep":"1"}}}}\n'
  put pkg/test/fx.test.js 'const d = require("dep"); const g = require("fs").readFileSync(__dirname + "/../../catalog/gen.txt", "utf8");\nif (d !== 1 || !g.includes("hello")) process.exit(1);\n'
}
ftbad_setup() { ft_setup; touch fx-compose-fails; }
: > "$T/npm.txt"
cf_case fresh-tree 9993 ft_setup; joblog 99931 "not ok 1 - pkg/test/fx.test.js"; agent fixer "$FIXER"; tick; work_all; NT=$(otip "$B")
eq "pool-path: fresh tree: done, npm ci ran once in the package" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(cat "$T/npm.txt")" "done null pkg ci --ignore-scripts --no-audit --no-fund"
eq "pool-path: fresh tree: the push holds the fix only" "$(git --git-dir="$GITO" diff --name-only "$S" "$NT")" bin/fx.sh
cf_case fresh-compose 9994 ftbad_setup; joblog 99941 "not ok 1 - pkg/test/fx.test.js"; agent fixer "$FIXER"; tick; work_all
eq "pool-path: the catalogs do not compose: check-could-not-run, 0 agent calls" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent)" "failed check-could-not-run 0"
touch "$T/npm-fails"
cf_case fresh-npm 9995 ft_setup; joblog 99951 "not ok 1 - pkg/test/fx.test.js"; agent fixer "$FIXER"; tick; work_all
eq "pool-path: npm ci fails: check-could-not-run, 0 agent calls" "$(row codefix | jq -r '"\(.state) \(.evidence.why)"') $(nagent)" "failed check-could-not-run 0"
rm -f "$T/bin/npm" "$T/npm-fails"
# --- pool-path-publish (BH-9541 T5) --------------------------------------------------------------------------------------------------------------------
# (e) The hub publishes the lane's snapshot. (f) What a snapshot may carry.
HARNESS_TEST_SANDBOX=1 bash "$REPO_DIR/bin/render-cron.sh" --root "$REPO_DIR" hub > "$T/hub.cron" 2> "$T/hub.cron.err" || bad "pool-path (e): render-cron: $(cat "$T/hub.cron.err")"
eq "pool-path (e): one mr-red publisher line, behind the hub lease" "$(grep -v '^#' "$T/hub.cron" | grep -E -- '--lane mr-red( |$)')" \
  '4,14,24,34,44,54 * * * * /root/harness/bin/hub-lease.sh check && /root/harness/bin/lane-snapshot-publish.sh --lane mr-red >> /root/harness/logs/lane-snapshot-publish-cron.log 2>&1'
grep -qF "('lane_placement.mr-red','fly'," "$FRAG" && ok "pool-path (e): the fragment seeds lane_placement.mr-red fly" || bad "pool-path (e): no fly seed"
member() { ( export HARNESS="$REPO_DIR"; . "$REPO_DIR/bin/lib/lane-run-inputs.sh"; lri_member_ok cromford "$1" - ro mr-red ) >/dev/null 2>&1; echo $?; }
eq "pool-path (f): the snapshot takes the fix prompt and refuses env/global.env" "$(member prompts/staff/mr-red-fix.md) $(member env/global.env)" "0 1"

suite_end 'declined dispatched done failed'
