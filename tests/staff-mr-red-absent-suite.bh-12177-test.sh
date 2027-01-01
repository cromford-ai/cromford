#!/bin/bash
# tests/staff-mr-red-absent-suite.bh-12177-test.sh — BH-12177: a failing suite
# that is not on the batch's base tree is never `main-red`. Mr Red proves it on
# the members whose merged tree has the file.
#
# Each case builds a real git repo (main, PR #1, PR #2 and the batch draft
# that merges both), then drives the two functions bin/staff/mr-red.sh calls:
# mrr_culprit_work (stage B) and mrr_culprit_verdict_act (stage C), on the
# evidence stage B wrote. GitHub, the tracker, the jobs worker and the merge
# conductor are stubs that record every write: 0 network calls. The proof runs
# for real (mrm_proof_run: a snapshot, and as root the user nobody).
#
#   C1 #1 adds a red suite            culprit #1, 0 issues, 1 true comment
#   C2 #1 adds a suite green alone    flaky, 0 issues
#   C3 only #2 has a map signal       culprit #1 (the tree decides, not the map)
#   C4 #1 pushed after the batch      unproven, 0 writes
#   C5 on main, rc 1                  main-side, 1 issue
#   C6 on main, rc 127 (near miss)    main-side
#   C7 on main, rc 124                main-slow, main-side
#   C8 on main, green; red with #1    culprit #1, the comment as before
#   C9 C1 and C5 in one batch         mixed, the issue names the main suite only
#   C10 on main, green; #1 removes it  culprit #1 (127 there is a red)
#   H1 mrm_has_suite and mrm_proof_run agree on "missing"
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/staff-mr-red-absent-suite.bh-12177-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2' want '$3'"; fi; }
has() { if grep -qF -- "$2" <<<"$3"; then ok "$1"; else bad "$1: no '$2' in: $3"; fi; }
hasnt() { if grep -qF -- "$2" <<<"$3"; then bad "$1: '$2' is in: $3"; else ok "$1"; fi; }
command -v jq >/dev/null 2>&1 && command -v git >/dev/null 2>&1 || { echo "SKIP: jq or git missing"; exit 0; }

unset HARNESS LIBD MRM_PROOF_ENV GH_TOKEN GITHUB_TOKEN
export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
       GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
       GIT_CONFIG_NOSYSTEM=1 HOME="$T/home" TMPDIR="$T/tmp" MRM_PROOF_TMP="$T/proof"
mkdir -p "$HOME" "$TMPDIR" "$MRM_PROOF_TMP"; chmod 711 "$T" "$MRM_PROOF_TMP"
SLUG=acme/fixt
NEW=tests/new.sh
OLD=tests/old.sh

# The lever, with only the map lib beside it. H has no other lib, so the
# tracker, REST and budget names below are the stubs.
H="$T/h"; mkdir -p "$H/bin/lib"
cat > "$H/bin/lib/merge-conductor-lib.sh" <<'STUB'
# fixture stub of the merge conductor lib (as in the BH-9532 culprit suite)
mc_requeued_mark() { :; }
mc_requeued_record() { :; }
mc_requeue_mergify() { echo "requeue ${2##*/}" >> "$CASE/writes"; }
STUB
# shellcheck source=bin/lib/mr-red-map.sh
. "$REPO/bin/lib/mr-red-map.sh" || exit 1
# shellcheck source=bin/staff/mr-red.d/10-culprit.sh
. "$REPO/bin/staff/mr-red.d/10-culprit.sh"
declare -F mrr_culprit_work mrr_culprit_verdict_act >/dev/null || { echo "FAIL: the lever does not load"; exit 1; }

staff_knob() { echo "$3"; }
mrr_killed() { return 1; }
gh_budget_low() { return 1; }
lw_warm_ensure() { return 0; }
_lw_warm_git() { shift; git "$@"; }
_jobs_req() { echo '{"rows":[]}'; }
vd_standing() { printf 'MERGE\tfixture\n'; }
vd_box_word() { return 1; }
mrr_action_patch() { printf '%s' "$2" > "$CASE/patch.$1"; }
trk_gh_comment_raw() { echo "comment $1" >> "$CASE/writes"; cat "$2" > "$CASE/comment.$1"; }
trk_gh_create() { echo "create" >> "$CASE/writes"; cat "$1" > "$CASE/issue.json"; echo '{"number":9901}' > "$2"; }
gh_rest() { # the reads only; a write here is recorded and refused
  [ "$1" = GET ] || { echo "rest $*" >> "$CASE/writes"; return 1; }
  case "$2" in
    "repos/$SLUG/pulls/9")           cat "$CASE/draft.json" ;;
    "repos/$SLUG/pulls/"[12]"/files?"*) local p=${2%%/files*}; cat "$CASE/files.${p##*/}" ;;
    "repos/$SLUG/pulls/"[12])        cat "$CASE/pull.${2##*/}" ;;
    "repos/$SLUG/commits/"*)         echo '{"check_runs":[{"id":501,"name":"shard 1","conclusion":"failure","app":{"slug":"github-actions"}}]}' ;;
    "repos/$SLUG/actions/jobs/501/logs") cat "$CASE/job.log" ;;
    "repos/$SLUG/issues"*)           echo '[]' ;;
    *) return 44 ;;
  esac
}

suite() { mkdir -p "$(dirname "$1")"; printf '#!/bin/bash\n%s\n' "$2" > "$1"; }
commit() { git -C "$CASE/src" add -A && git -C "$CASE/src" commit -qm "$1"; }

# world — the repo of $CASE: on_main (main's files), pr1 and pr2 (each PR's
# change) are functions the case defines; they run in the checkout. FAILED is
# the list of suites the batch's shard log reports red.
world() {
  local n s
  mkdir -p "$CASE/src/bin" "$CASE/src/rows" "$CASE/repos"; : > "$CASE/writes"
  git init -q -b main "$CASE/src"
  ( cd "$CASE/src" || exit 1
    # the selector: the `--why` rows of each changed file that has some
    printf '%s\n' '#!/bin/bash' 'while read -r f; do cat "rows/$f" 2>/dev/null; done < "$3"' 'exit 0' > bin/test-impact.sh
    chmod +x bin/test-impact.sh; echo base > base.txt; on_main ) || return 1
  commit base; BASE=$(git -C "$CASE/src" rev-parse HEAD)
  for n in 1 2; do
    git -C "$CASE/src" checkout -q --detach "$BASE"
    ( cd "$CASE/src" && echo "$n" > "f$n.txt" && "pr$n" ); commit "pr $n"
    git -C "$CASE/src" update-ref "refs/pull/$n/head" HEAD
    git -C "$CASE/src" diff --name-only "$BASE" HEAD | jq -Rn '[inputs | {filename: .}]' > "$CASE/files.$n"
  done
  git -C "$CASE/src" checkout -q --detach "$BASE"
  git -C "$CASE/src" merge -q --no-ff --no-edit refs/pull/1/head
  git -C "$CASE/src" merge -q --no-ff --no-edit refs/pull/2/head
  git -C "$CASE/src" update-ref refs/pull/9/head HEAD; DRAFT=$(git -C "$CASE/src" rev-parse HEAD)
  git -C "$CASE/src" checkout -q main
  if [ -n "${MOVED:-}" ]; then
    git -C "$CASE/src" checkout -q --detach refs/pull/1/head; echo later > "$CASE/src/later.txt"; commit later
    git -C "$CASE/src" update-ref refs/pull/1/head HEAD; git -C "$CASE/src" checkout -q main
  fi
  for n in 1 2; do
    jq -nc --arg h "$(git -C "$CASE/src" rev-parse "refs/pull/$n/head")" --arg u "https://github.com/$SLUG/pull/$n" \
      '{state: "open", merged_at: null, html_url: $u, head: {sha: $h}}' > "$CASE/pull.$n"
  done
  git clone -q "$CASE/src" "$CASE/repos/fixt"
  jq -nc --arg b "$BASE" '{title: "merge queue: checking #1 + #2 together",
    body: "checking_base_sha: \($b)\npull_requests:\n  - number: 1\n  - number: 2\n"}' > "$CASE/draft.json"
  for s in $FAILED; do echo "--- $s rc=1 1s"; done > "$CASE/job.log"
}

AK=$(printf 'a%.0s' {1..64}); VK=$(printf 'b%.0s' {1..64}); FP=$(printf 'c%.0s' {1..64})
# drive — stage B, then stage C on the evidence stage B wrote. EV is that
# evidence; `writes` and the bodies are in $CASE.
drive() {
  local pay it act
  export CASE
  REPOS_ROOT="$CASE/repos"
  pay=$(jq -nc --arg k "$AK" --arg h "$DRAFT" --arg r "$SLUG" --arg f "$FP" \
    '{lever: "culprit", action_key: $k, project: "fixt", repo: $r, target: "#9", head: $h, checks: ["shard 1"], fingerprint: $f}')
  mrr_culprit_work "$pay"; eq "$NAME: stage B is rc 0" "$?" 0
  EV=$(jq -c '.evidence_json' "$CASE/patch.$AK")
  eq "$NAME: stage B writes nothing to GitHub" "$(grep -c . "$CASE/writes")" 0
  MRR_CULPRIT_ROWS=$(jq -nc --argjson e "$EV" '{actions: [{approach: "proof:1", state: "done", created_at: "2027-01-01T00:00:00Z", evidence: $e}]}')
  it=$(jq -c '. + {class: "failed-batch"}' <<<"$pay")
  act=$(jq -nc --arg k "$VK" --arg a "$(mrr_culprit_approach "$it")" '{action_key: $k, approach: $a}')
  APPR=$(jq -r .approach <<<"$act")
  # the tick acts on a verdict:* approach only; proof:* is a new proof row
  case "$APPR" in verdict:*) mrr_culprit_act "$it" "$act"; eq "$NAME: stage C is rc 0" "$?" 0 ;; esac
}
sum() { jq -r '"\(.verdict) \(.culprit) main_red=\(.main_red | join(",")) requeue=\(.requeue | join(","))"' <<<"$EV"; }
mainrow() { jq -r --arg s "$1" '.proofs[] | select(.suite == $s and .pr == "main") | "\(.result) \(.runs | join(","))"' <<<"$EV"; }
rowsof() { jq -r --argjson p "$1" '[.proofs[] | select(.pr == $p)] | length' <<<"$EV"; }
creates() { grep -c '^create' "$CASE/writes"; }
wrote() { sort "$CASE/writes" | tr '\n' ';'; }
on_main() { suite "$OLD" 'exit 0'; }
pr1() { :; }
pr2() { :; }

C1() {
  FAILED=$NEW; pr1() { suite "$NEW" 'exit 1'; }; world; drive
  eq "C1 the verdict names #1, and #2 is requeued" "$(sum)" "culprit #1 main_red= requeue=2"
  eq "C1 the main row is absent, with no run" "$(mainrow "$NEW")" "absent "
  eq "C1 #2 does not carry the suite: no proof row" "$(rowsof 2)" 0
  eq "C1 the writes: 1 comment on #1, 1 requeue of #2, 0 issues" "$(wrote)" "comment 1;requeue 2;"
  local c; c=$(cat "$CASE/comment.1" 2>/dev/null)
  has "C1 the comment names the suite as one this PR adds" "- \`$NEW\` (not on plain main: this PR adds it)" "$c"
  hasnt "C1 the comment does not say the suite is green on main" "and green on plain" "$c"
}
C2() {
  FAILED=$NEW; pr1() { suite "$NEW" 'exit 0'; }; world; drive
  eq "C2 green on its own tree: flaky, no culprit" "$(sum)" "flaky null main_red= requeue=1,2"
  eq "C2 0 issues, 0 comments" "$(wrote)" "requeue 1;requeue 2;"
}
C3() {
  FAILED=$NEW; on_main() { suite "$OLD" 'exit 0'; printf '%s\tnamed\tf2.txt\n' "$NEW" > rows/f2.txt; }
  pr1() { suite "$NEW" 'exit 1'; }; world; drive
  eq "C3 the map does signal #2" "$(jq -r --arg s "$NEW" '.map[$s].signal | join(",")' <<<"$EV")" 2
  eq "C3 the culprit is the carrier #1 only" "$(sum)" "culprit #1 main_red= requeue=2"
  eq "C3 #2 has no proof row" "$(rowsof 2)" 0
}
C4() {
  FAILED=$NEW; MOVED=1; pr1() { suite "$NEW" 'exit 1'; }; world; drive
  eq "C4 no bound member carries the suite: unproven, no requeue" "$(sum)" "unproven null main_red= requeue="
  eq "C4 #1 is head_moved" "$(jq -r '.head_moved | join(",")' <<<"$EV")" 1
  eq "C4 the next step is a second proof, 0 writes" "$APPR $(wrote)" "proof:2 "
}
C5() {
  FAILED=$OLD; on_main() { suite "$OLD" 'exit 1'; }; world; drive
  eq "C5 red on main stays main-side" "$(sum)" "main-side null main_red=$OLD requeue=1,2"
  eq "C5 the main row" "$(mainrow "$OLD")" "main-red 1"
  eq "C5 1 issue, both members requeued" "$(wrote)" "create;requeue 1;requeue 2;"
  has "C5 the issue names the suite" "$OLD" "$(jq -r .title "$CASE/issue.json" 2>/dev/null)"
}
C6() {
  FAILED=$OLD; on_main() { suite "$OLD" 'exit 127'; }; world; drive
  eq "C6 a suite on main that exits 127 is main-side" "$(sum)" "main-side null main_red=$OLD requeue=1,2"
  eq "C6 the main row and the issue" "$(mainrow "$OLD") $(creates)" "main-red 127 1"
}
C7() {
  FAILED=$OLD; on_main() { suite "$OLD" 'exit 124'; }; world; drive
  eq "C7 a suite on main that times out is main-side" "$(sum)" "main-side null main_red=$OLD requeue=1,2"
  eq "C7 the main row and the issue" "$(mainrow "$OLD") $(creates)" "main-slow 124 1"
}
C8() {
  FAILED=$OLD; on_main() { suite "$OLD" '[ ! -e "$(dirname "$0")/../broken" ]'; }; pr1() { : > broken; }; world; drive
  eq "C8 green on main, red with #1: culprit #1" "$(sum)" "culprit #1 main_red= requeue=2"
  eq "C8 main ran green twice, #2 was proved" "$(mainrow "$OLD") $(rowsof 2)" "green 0,0 1"
  local h; h=$(git -C "$CASE/src" rev-parse refs/pull/1/head)
  eq "C8 the comment keeps its sentences" "$(sed -n '3,7p' "$CASE/comment.1" 2>/dev/null)" "Failing suites:
- \`$OLD\`

Proof: each suite is red on \`main ${BASE:0:12} + #1 ${h:0:12}\` in every run, and green on plain \`main ${BASE:0:12}\`.
The other members of the batch are requeued. Fix the suite on this branch, then queue it again."
}
C9() {
  FAILED="$NEW $OLD"; on_main() { suite "$OLD" 'exit 1'; }; pr1() { suite "$NEW" 'exit 1'; }; world; drive
  eq "C9 mixed: #1 for its own suite, main for the other" "$(sum)" "mixed #1 main_red=$OLD requeue=2"
  eq "C9 the writes" "$(wrote)" "comment 1;create;requeue 2;"
  local i; i=$(cat "$CASE/issue.json" 2>/dev/null)
  has "C9 the issue names the suite that is on main" "$OLD" "$i"
  hasnt "C9 the issue does not name the absent suite" "$NEW" "$i"
}
C10() {
  FAILED=$OLD; pr1() { rm "$OLD"; }; world; drive
  eq "C10 a PR that removes a suite main has is still the culprit" "$(sum)" "culprit #1 main_red= requeue=2"
}
H1() {
  local p; mkdir -p "$CASE/tree/tests/dir"; suite "$CASE/tree/tests/a.sh" 'exit 0'; suite "$CASE/out.sh" 'exit 0'
  mrm_has_suite "$CASE/tree" tests/a.sh; eq "H1 a file: rc 0" "$?" 0
  for p in tests/none.sh tests/dir ../out.sh; do
    mrm_has_suite "$CASE/tree" "$p"; eq "H1 $p: rc 1" "$?" 1
    eq "H1 $p: mrm_proof_run still prints 127" "$(mrm_proof_run "$CASE/tree" "$p" 5 /dev/null)" 127
  done
}

# Each case has its own repo, so they run side by side, 4 at a time; a case
# that stops before its end writes no count line and is a failure.
one() { ( NAME=$1; CASE="$T/$1"; mkdir -p "$CASE"; "$1"; echo "$PASS $FAIL" > "$T/$1.count" ) > "$T/$1.out" 2>&1; }
batch() { local n; for n in "$@"; do one "$n" & done; wait; }
batch C1 C2 C3 C4
batch C5 C6 C7 C8
batch C9 C10 H1
for n in C1 C2 C3 C4 C5 C6 C7 C8 C9 C10 H1; do
  # a root with no CAP_DAC_OVERRIDE cannot delete the snapshots of nobody: noise
  grep -v '^rm: cannot remove .*/mr-red-proof\.' "$T/$n.out"
  if read -r p f < "$T/$n.count"; then PASS=$((PASS + p)); FAIL=$((FAIL + f)); else bad "$n did not finish"; fi
done 2>/dev/null
echo "staff-mr-red-absent-suite.bh-12177: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
