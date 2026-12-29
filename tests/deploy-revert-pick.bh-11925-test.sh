#!/bin/bash
# tests/deploy-revert-pick.bh-11925-test.sh — which merges the revert of a failed
# deploy takes back, and which tickets open again (BH-11925).
#
# WHAT IS UNDER TEST. dr_pick and dr_open_pr of bin/lib/deploy-revert.sh and
# bin/deploy-rollback-board.sh, driven through the real bin/deploy-train.sh in
# the scratch world of bin/lib/deploy-drill-fixture.sh.
#   T1  3 merges, one changes runtime code: only that one goes back
#   T2  no clear culprit: the whole batch; no second PR while that one is open
#   P*  the pick table
#   L*  the ticket of a merge with no build dir
# Run from anywhere: bash tests/deploy-revert-pick.bh-11925-test.sh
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
main_sha() { git -C "$W/origins/$P.git" rev-parse main; }
reverted() { sed -n 's/^Reverted: *//p' "$W/calls/body-901" 2>/dev/null | tr ' ' '\n' | grep . | paste -sd,; }
rb_files() { git -C "$W/origins/$P.git" ls-tree -r --name-only "$(jq -r .head.ref "$W/fake/prs.jsonl" 2>/dev/null)" 2>/dev/null | paste -sd,; }
comments() { grep '^comment ' "$W/calls/ticket" 2>/dev/null | cut -d' ' -f3 | sort -n | paste -sd,; }
# three <file> <file> <file>: three merges, the second a true merge commit.
three() {
  N=$((N+1)); P="k$N"; ddf_reset "$W"; ddf_project "$W" "$P" || { echo "FAIL: project $P"; exit 1; }
  A=$(ddf_commit "$W" "$P" "$1" a 11); B=$(ddf_commit "$W" "$P" "$2" b 12 merge); C=$(ddf_commit "$W" "$P" "$3" c 13)
}
act() { ddf_set "$W" deploy_watch.mode act; ddf_ready "$W" "$P" green "$T0"; ddf_queue "$W" "$P" "$A" "$B" "$C"; }

# ── T1 one runtime merge of three ───────────────────────────────────────────
three docs/a.md src/b.ts tests/c.test.ts; act; M0=$(main_sha); ddf_train "$W" "$P" "$T1"
is "T1 one PR" "$(prs)" 1
is "T1 the PR reverts the culprit only" "$(reverted)" "$B"
has "T1 the PR names its target" "$(cat "$W/calls/body-901" 2>/dev/null)" "Rollback-Target: $C"
is "T1 the files of the other two stay, the bad one is gone" "$(rb_files)" "docs/a.md,src/base.ts,tests/c.test.ts"
is "T1 main does not move" "$(main_sha)" "$M0"
is "T1 the hotfix labels" "$(head -1 "$W/calls/labels" 2>/dev/null)" "org/$P 901 fix-main-red,hotfix"
is "T1 one review request, on the PR head" "$(cat "$W/calls/lead" 2>/dev/null)" "request org/$P 901 $(git -C "$W/origins/$P.git" rev-parse "$(jq -r .head.ref "$W/fake/prs.jsonl")" 2>/dev/null)"
is "T1 the merge-queue marker" "$([ -e "$W/state/merge-queue/$P/901" ] && echo yes)" yes
is "T1 the opened row has the rule and the sha" "$(ddf_row "$W" deploy_revert "$P@$C" | cut -f2- | jq -r '"\(.rule) \(.shas|join(","))"')" "only-runtime $B"
is "T1 only the culprit's ticket: comment, then reopen" "$(paste -sd, "$W/calls/ticket" 2>/dev/null)" "comment org/$P 12,reopen org/$P 12"
is "T1 only that ticket gets ai-build" "$(grep -c "^org/$P [0-9]* ai-build\$" "$W/calls/labels") $(grep -c "^org/$P 12 ai-build\$" "$W/calls/labels")" "1 1"
CM=$(cat "$W/calls/comments" 2>/dev/null)
has "T1 the comment has the evidence" "$CM" "production still not serving ${C:0:8}"
has "T1 the comment names the revert PR" "$CM" "https://github.com/org/$P/pull/901"
has "T1 the comment names the merge PR" "$CM" "https://github.com/org/$P/pull/12"
ddf_train "$W" "$P" $((T1+900))
is "T1 the next departure: no second PR, no more ticket calls" "$(prs) $(comments)" "1 12"
# The sweep closes the PR after its age limit. Its row then lists the batch, and
# the other two tickets must not be told that they were rolled back.
# (901 is the closing comment on the PR itself.)
ddf_train "$W" "$P" $((T1+7500))
is "T1 a swept revert PR: the other two tickets stay silent" "$(ddf_count "$W/calls/ticket" "^closepr org/$P 901") $(prs) $(comments)" "1 1 12,901"

# ── T2 no clear culprit ─────────────────────────────────────────────────────
three src/a.ts docs/b.md src/c.ts; act; ddf_train "$W" "$P" "$T1"
is "T2 all three are reverted" "$(reverted) $(rb_files)" "$A,$B,$C src/base.ts"
is "T2 the three tickets open again" "$(comments)" "11,12,13"
ddf_train "$W" "$P" $((T1+300)); is "T2 the same target again: one PR" "$(prs)" 1
E=$(ddf_commit "$W" "$P" src/e.ts e 14); ddf_queue "$W" "$P" "$E"; ddf_train "$W" "$P" $((T1+600))
is "T2 a new failed target with that PR open: still one PR" "$(prs)" 1
# A picked merge that leaves nothing to revert is tried as the whole batch.
SQL=scripts/migrations/2026-12-22-x.sql; N=$((N+1)); P="k$N"; ddf_reset "$W"; ddf_project "$W" "$P"
A=$(ddf_commit "$W" "$P" docs/a.md a 11); B=$(ddf_commit "$W" "$P" "$SQL" "ALTER TABLE a ADD COLUMN b text;" 12); C=$(ddf_commit "$W" "$P" docs/c.md c 13)
act; ddf_train "$W" "$P" "$T1"
is "T2 a picked revert that changes nothing is tried as the batch, once" "$(prs) $(reverted) $(rb_files)" "1 $A,$B,$C $SQL,src/base.ts"

# ── P the pick table ────────────────────────────────────────────────────────
pick() { # pick <name> <want> [<shas>] ; the batch is A B C
  git -C "$W/repos/$P" fetch -q
  is "P $1" "$(env -i PATH="$PATH" HARNESS="$W" bash -c '. "$0/bin/lib/deploy-revert.sh"; PROJECT=$1; REPO_DIR=$2; LOG=/dev/null; SHAS=$3; dr_pick' \
    "$SRC" "$P" "$W/repos/$P" "${3:-$A
$B
$C}")" "$2"
}
three docs/a.md src/b.ts docs/c.md; pick "1 runtime merge of 3" "only-runtime $B"
pick "one merge" "single $A" "$A"
pick "a diff that cannot be read" "batch $B 0123456789012345678901234567890123456789" "$B
0123456789012345678901234567890123456789"
three docs/a.md src/b.ts src/c.ts; pick "2 runtime merges" "batch $A $B $C"
three docs/a.md src/b.ts package-lock.json; pick "a lock file can break production" "batch $A $B $C"
three docs/a.md docs/b.md docs/c.md; pick "no runtime merge" "batch $A $B $C"

# ── L the ticket of a merge with no build dir ───────────────────────────────
three docs/a.md src/b.ts docs/c.md; act; touch "$W/commits-down"; ddf_train "$W" "$P" "$T1"; rm -f "$W/commits-down"
is "L1 GitHub does not say which PR: no ticket call, no final row, one alert" \
  "$(comments)|$(awk -F'\t' '$1=="deploy_rollback"' "$W/fake/ledger.tsv" | grep -c .)|$(ddf_count "$W/calls/alertlines" "${B:0:8}")" "|0|1"
ddf_train "$W" "$P" $((T1+300)); is "L1 the next departure opens the ticket again" "$(comments)" 12
three docs/a.md src/b.ts docs/c.md; act; sed -i "s#ticket/df-12	change 12#fix/no-key	a change with no key#" "$W/fake/merged.tsv"; ddf_train "$W" "$P" "$T1"
is "L2 a PR with no ticket is flagged" "$(comments)|$(ddf_row "$W" deploy_rollback "$P ${B:0:8}" | cut -f1)" "|flagged"
is "0 vendor calls" "$(cat "$W/calls/vendor")" ""

echo "deploy-revert-pick: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
