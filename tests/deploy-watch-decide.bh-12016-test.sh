#!/bin/bash
# tests/deploy-watch-decide.bh-12016-test.sh — what the live check watch does with
# a deploy that is live and fails its check (BH-12016).
#
# WHAT IS UNDER TEST. The real bin/deploy-watch.sh, bin/lib/deploy-revert.sh,
# bin/lib/deploy-rollback-guard.sh and bin/deploy-rollback-board.sh in the
# scratch world of bin/lib/deploy-drill-fixture.sh.
#   T1  the sign-in failed and the QA file blames 1 of 3 merges: that one goes
#       back, and its ticket opens again
#   T2  no clear culprit: the batch; a second failed sha opens no second PR
#   T5  observe: one row, one alert, nothing changed
#   P*  the qa-fail rule of dr_pick
#   D*  every other decision, and each state that a stopped run leaves
# Run from anywhere: bash tests/deploy-watch-decide.bh-12016-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
. "$SRC/bin/lib/deploy-drill-fixture.sh" || { echo "FAIL: no fixture"; exit 1; }
PASS=0; FAIL=0
is() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) PASS=$((PASS+1)) ;; *) FAIL=$((FAIL+1)); echo "FAIL: $1 ('$3' not in: ${2:0:400})" ;; esac; }
W="$T/w"; T0=$DDF_T0; T1=$((T0+3600)); N=0; export DDF_AT=$((T0+3000))
ddf_make "$W" "$SRC/bin" p0 || { echo "FAIL: the scratch world did not build"; exit 1; }
prs() { ddf_count "$W/calls/gh" '^pr create'; }
branches() { git -C "$W/origins/$P.git" for-each-ref --format='%(refname)' refs/heads/rollback; }
quiet() { echo "$(prs) $(branches | grep -c .) $(ddf_count "$W/calls/labels") $(ddf_count "$W/calls/ticket") $(ddf_count "$W/calls/pauses") $(awk -F'\t' '$1=="deploy_stop"' "$W/fake/ledger.tsv" 2>/dev/null | grep -c .) $(ddf_count "$W/calls/lead")"; }
NOTHING="0 0 0 0 0 0 0"
dec() { ddf_row "$W" deploy_watch "$P" | cut -f2- | jq -r .decision 2>/dev/null; }
rrow() { ddf_row "$W" deploy_revert "$P@$C"; }
rdet() { rrow | cut -f2- | jq -r "$1" 2>/dev/null; }
alerts() { echo "$(ddf_count "$W/calls/alerts" '^warn') $(ddf_count "$W/calls/alerts" '^critical')"; }
reverted() { sed -n 's/^Reverted: *//p' "$W/calls/body-901" 2>/dev/null | tr ' ' '\n' | grep . | paste -sd,; }
comments() { grep '^comment ' "$W/calls/ticket" 2>/dev/null | cut -d' ' -f3 | sort -n | paste -sd,; }
# three [mode] [files]: a good sha, then 3 merges that are live and fail
three() {
  N=$((N+1)); P="d$N"; ddf_reset "$W"; ddf_project "$W" "$P" || { echo "FAIL: project $P"; exit 1; }
  G=$(git -C "$W/origins/$P.git" rev-parse main)
  A=$(ddf_commit "$W" "$P" "${2:-src/a.ts}" a 11); B=$(ddf_commit "$W" "$P" "${3:-src/b.ts}" b 12 merge); C=$(ddf_commit "$W" "$P" src/c.ts c 13)
  ddf_good "$W" "$P" "$G"; ddf_serve "$W" "$P" "$C"; ddf_drill_row "$W" green "$T0"
  [ -z "${1:-}" ] || ddf_set "$W" deploy_watch.mode "$1"
}
bad_page() { echo 500 > "$W/fake/page-$P"; }
bad_signin() { echo bounce > "$W/fake/signin-$P"; }
qa() { printf '2026-12-22 05:00:00Z %s-X-%s %s %s\n' "$P" "$1" "${1:0:8}" "$2" >> "$W/state/postmerge-qa-done.txt"; }
tick() { ddf_tick "$W" "$P" "${1:-$T1}"; }

# ── T1 the QA file blames one of three ──────────────────────────────────────
three act; bad_signin; qa "$A" PASS; qa "$B" FAIL; M0=$(git -C "$W/origins/$P.git" rev-parse main); tick
is "T1 one PR, for the blamed merge only" "$(prs) $(reverted)" "1 $B"
is "T1 the row: by, check, rule, migration" "$(rrow | cut -f1) $(rdet '"\(.by) \(.check) \(.rule) \(.migration) \(.shas|join(","))"')" "opened watch signin qa-fail none $B"
is "T1 the row has the PR, its head and the sent request" "$(rdet '"\(.pr) \(.head) \(.review)"')" "901 $(git -C "$W/origins/$P.git" rev-parse "$(branches)") sent"
is "T1 the watch row says opened" "$(dec)" opened
is "T1 main does not move" "$(git -C "$W/origins/$P.git" rev-parse main)" "$M0"
is "T1 the merge-queue row and the hotfix labels" "$(grep -c "^put $P 901 org/$P " "$W/calls/mq") $(head -1 "$W/calls/labels")" "1 org/$P 901 fix-main-red,hotfix"
is "T1 only that ticket: comment, then reopen" "$(paste -sd, "$W/calls/ticket" 2>/dev/null)" "comment org/$P 12,reopen org/$P 12"
CM=$(cat "$W/calls/comments" 2>/dev/null)
has "T1 the comment says that the change went live" "$CM" "went live"
has "T1 the comment has the evidence" "$CM" "bounced back to /sign-in"
is "T1 the comment does not say that production never served it" "$(grep -c 'never started serving' <<<"$CM")" 0
has "T1 the guard and the trailer know the PR as an automatic rollback of this lane" "$(cat "$W/calls/body-901")" "Automatic rollback (deploy train"
has "T1 the trailer names the lane" "$(cat "$W/calls/body-901")" "Harness-Job: lane:deploy-watch"
is "T1 one critical alert, from this lane" "$(alerts) $(ddf_count "$W/calls/alerts" "^critical	deploy-revert-$P-${C:0:8}	deploy-watch ")" "0 1 1"
tick $((T1+300)); is "T1 the next tick does nothing more" "$(prs) $(comments) $(alerts)" "1 12 0 1"
# The revert merges, goes live and passes: the alert that was sent is closed.
R=$(ddf_merge_pr "$W" "$P" 901); ddf_serve "$W" "$P" "$R"; rm -f "$W/fake/signin-$P"; tick $((T1+600))
is "T1 the revert is live and good: that alert ends" "$(cut -d' ' -f1-3 "$W/calls/resolved" 2>/dev/null)" "--resolve --id deploy-revert-$P-${C:0:8}"
is "T1 the revert's own base is the last good sha" "$(ddf_row "$W" deploy_watch "$P" | cut -f2- | jq -r .checks.signin.base)" "$G"

# ── T2 no clear culprit ─────────────────────────────────────────────────────
three act; bad_page; tick
is "T2 the batch goes back" "$(prs) $(reverted) $(rdet .rule)" "1 $A,$B,$C batch"
is "T2 the three tickets open again" "$(comments)" "11,12,13"
E=$(ddf_commit "$W" "$P" src/e.ts e 14); ddf_serve "$W" "$P" "$E"; tick $((T1+600))
is "T2 a second failed sha: no second PR" "$(prs) $(dec) $(ddf_row "$W" deploy_revert "$P@$E" | cut -f1)" "1 cap cap"
has "D cap: the guard's alert has this lane's words" "$(cat "$W/calls/beats")" "DEPLOY WATCH: $P failed the smoke check at ${E:0:8} and 1 open >= max 1"

# ── T5 observe ──────────────────────────────────────────────────────────────
three observe; bad_page; tick; tick $((T1+300))
is "T5 nothing changed" "$(quiet)" "$NOTHING"
is "T5 one observed row by the watch" "$(rrow | cut -f1) $(rdet '"\(.by) \(.check) \(.shas|length)"') $(awk -F'\t' '$1=="deploy_revert"' "$W/fake/ledger.tsv" | grep -c .)" "observed watch smoke 3 1"
is "T5 one warn alert" "$(alerts) $(ddf_count "$W/calls/alerts" "deploy-revert-$P-${C:0:8}	deploy-watch ")" "1 0 1"
is "T5 the watch row says observed" "$(dec)" observed

# ── P the qa-fail rule ──────────────────────────────────────────────────────
pick() { # pick <name> <check> <want>
  is "P $1" "$(env -i PATH="$PATH" HARNESS="$W" bash -c '. "$0/bin/lib/deploy-revert.sh"; PROJECT=$1; REPO_DIR=$2; LOG=/dev/null; SHAS=$3; DR_CHECK=$4; dr_pick' \
    "$SRC" "$P" "$W/repos/$P" "$A
$B
$C" "$2")" "$3"
}
QF="$W/state/postmerge-qa-done.txt"; git -C "$W/repos/$P" fetch -q
qf() { : > "$QF"; while [ $# -gt 0 ]; do qa "$1" "$2"; shift 2; done; }
ALL="batch $A $B $C"
rm -f "$QF"; pick "no QA file" signin "$ALL"
qf "$B" FAIL; pick "FAIL for 1 of 3" signin "qa-fail $B"; pick "the smoke check failed: the QA file says nothing about it" smoke "$ALL"; pick "the train sets no check" "" "$ALL"
qf "$A" FAIL "$C" FAIL; pick "FAIL for 2 of 3, in batch order" signin "qa-fail $A $C"
qf "$A" FAIL "$B" FAIL "$C" FAIL; pick "FAIL for all 3" signin "$ALL"
qf "$G" FAIL; pick "FAIL outside the batch" signin "$ALL"
qf "$A" BLOCKED "$B" NOT_COVERED_NO_QA_ENV; pick "BLOCKED and NOT_COVERED" signin "$ALL"
qf "$B" FAIL "$B" PASS; pick "the last line of a merge counts" signin "$ALL"

# ── D the decisions that open no PR ─────────────────────────────────────────
none() { is "D $1: $2, nothing changed" "$(dec) $(quiet)" "$2 $NOTHING"; }
three act; bad_page; : > "$W/fake/ledger.tsv"; ddf_drill_row "$W" green "$T0"; tick; none "no last good sha" no-baseline
is "D no last good sha: one warn alert" "$(alerts)" "1 0"; tick $((T1+300)); is "D the next tick sends nothing more" "$(alerts)" "1 0"
three off; bad_page; tick; none "mode off" off; is "D off: no row and no alert" "$(rrow)$(alerts)" "0 0"
three ""; bad_page; tick; none "no mode row: the watch observes" observed
three act; bad_page; ddf_set "$W" "deploy_watch.batch_max" 2; tick; none "more merges than batch_max" too-many
three act; bad_page; echo x > "$W/dev/$P/src/r.ts"; ddf_git -C "$W/dev/$P" add -A; ddf_git -C "$W/dev/$P" commit -qm 'Revert "change 12"'; ddf_git -C "$W/dev/$P" push -q origin main
ddf_serve "$W" "$P" "$(git -C "$W/origins/$P.git" rev-parse main)"; tick; none "a revert is in the batch" revert-in-batch
three act; bad_page; ddf_serve "$W" "$P" "$G"; : > "$W/fake/ledger.tsv"; ddf_good "$W" "$P" "$C"; tick; none "the last good sha is not before the target" not-ancestor
three act scripts/migrations/2026-12-22-x.sql; printf 'x' >/dev/null; tick; is "D a good deploy with a migration" "$(ddf_row "$W" deploy_watch "$P" | cut -f1)" watching
three act; F=$(ddf_commit "$W" "$P" scripts/migrations/2026-12-22-y.sql 'ALTER TABLE a DROP COLUMN b;' 14); C=$F; ddf_serve "$W" "$P" "$F"; bad_page; tick
is "D a migration that is not additive: a stop, no PR" "$(dec) $(prs) $(rrow | cut -f1) $(ddf_row "$W" deploy_stop "$P" | cut -f1) $(alerts)" "stopped 0 stopped stopped 0 1"
three act; echo later >> "$W/dev/$P/src/c.ts"; ddf_git -C "$W/dev/$P" commit -qam later; ddf_git -C "$W/dev/$P" push -q origin main; bad_page; tick; tick $((T1+300))
is "D a conflict: one critical alert, no PR" "$(dec) $(prs) $(rrow | cut -f1) $(alerts)" "conflict 0 conflict 0 1"
three act; bad_page; tick $((T1+7200)); is "D an old batch: stale" "$(dec) $(prs) $(rrow | cut -f1)" "stale 0 stale"

# ── D cannot decide now: pending, and the next tick decides again ───────────
later() { is "D $1: pending, nothing opened" "$(dec) $(prs)" "pending 0"; tick $((T1+${2:-300})); is "D $1: a later tick opens it" "$(dec) $(prs) $(rrow | cut -f1)" "opened 1 opened"; }
three act; bad_page; touch "$W/list-down"; tick; rm -f "$W/list-down"; later "the PR list did not answer"
three act; bad_page; touch "$W/claim-down"; tick; rm -f "$W/claim-down"; later "the claim did not answer"
three act; bad_page; touch "$W/settings-down"; tick; rm -f "$W/settings-down"; later "the mode did not answer"
three act; bad_page; printf 'deploy_revert\t%s@%s\topening\t{}\t%s\n' "$P" "$C" "$T1" >> "$W/fake/ledger.tsv"; tick; later "a run that died inside the claim" 2100
three act; bad_page; touch "$W/pr-create-down"; tick; rm -f "$W/pr-create-down"
is "D no PR number: waiting" "$(dec) $(rrow | cut -f1)" "pending waiting"
for r in $(branches); do git -C "$W/origins/$P.git" update-ref -d "$r"; done; tick $((T1+300)); is "D no PR number: the next tick opens it" "$(dec) $(rrow | cut -f1)" "opened opened"
three act; bad_page; touch "$W/list-down"; tick; rm -f "$W/list-down" "$W/fake/page-$P"; tick $((T1+300))
is "D the check passes before a decision: no revert" "$(ddf_row "$W" deploy_watch "$P" | cut -f1) $(prs)" "watching 0"
# The PR was opened and the run died before its row: the row is made from the PR.
three act; bad_page; tick; awk -F'\t' '$1!="deploy_revert" && $1!="deploy_train_rollback" && $1!="deploy_watch"' "$W/fake/ledger.tsv" > "$W/l"; cp "$W/l" "$W/fake/ledger.tsv"; ddf_good "$W" "$P" "$G"; tick $((T1+300))
is "D the PR is there and its row is not: one PR, and the hub gets the request" "$(prs) $(dec) $(rrow | cut -f1) $(rdet '"\(.pr) \(.review)"')" "1 opened opened 901 hub"
is "0 vendor calls" "$(cat "$W/calls/vendor")" ""

# The scratch world must run the shipped script, not a copy or a stub.
is "the world runs the real deploy-watch.sh" "$(readlink -f "$W/bin/deploy-watch.sh")" "$(readlink -f "$SRC/bin/deploy-watch.sh")"
echo "deploy-watch-decide: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
