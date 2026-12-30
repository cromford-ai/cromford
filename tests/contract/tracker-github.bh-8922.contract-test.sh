#!/bin/bash
# contract-test
# tests/contract/tracker-github.bh-8922.contract-test.sh — BH-8922: the
# real-vendor contract suite for the GitHub Issues seam
# (bin/lib/tracker/github-issues.sh). Five cases against the live GitHub REST
# API, one worker, read-only plus one TRK_DRY=1 write that sends nothing:
#   G1 tracker_list answers rc 0 and a JSON array of normalized rows
#   G2 tracker_read of a listed issue has the normalized keys, and each comment
#      has an id (the hosted board stores comments by it)
#   G3 TRK_DRY=1 tracker_comment prints one DRYRUN line and sends nothing: the
#      comment is not on the issue after it
#   G4 a bad token answers rc 1
#   G5 an issue that does not exist answers rc 1 with no ticket
#
# It is NOT in the PR suite: tests/*.sh and tests/mc/*.sh are the CI glob, and
# this file is under tests/contract/. .github/workflows/vendor-contract.yml
# runs it on main, nightly, and on a PR that changes the adapter.
#
# CREDENTIALS. GH_TOKEN with read access to the issues of GH_CONTRACT_SLUG
# (default GITHUB_REPOSITORY, then example-org/cromford). In Actions it is
# the run's own read-only token. No token: `SKIP: no contract credentials`, rc 0.
# A VENDOR FAILURE (rc 75: a rate limit, 5xx, no answer) is not a code failure:
# `SKIP: vendor failure <case>`, one bin/alert-line.sh --id tracker-contract
# line, rc 0. A wrong shape is rc 1.
#   HARNESS_TEST_SANDBOX=1 bash tests/contract/tracker-github.bh-8922.contract-test.sh
set -uo pipefail
DIR=$(cd "$(dirname "$0")/../.." && pwd)
command -v jq >/dev/null 2>&1 && command -v gh >/dev/null 2>&1 || { echo "SKIP: jq or gh missing"; exit 0; }
[ -n "${GH_TOKEN:-}" ] || { echo "SKIP: no contract credentials (GH_TOKEN)"; exit 0; }
# The scratch tree only after the credential check: a skip writes nothing.
. "$(dirname "$0")/../lib/scratch.sh" || exit 1
# Its own root: no cached answer, and no line in the logs of a live harness.
export HARNESS="$T/h"; mkdir -p "$HARNESS/logs" "$HARNESS/state"
. "$DIR/bin/lib/tracker.sh" || exit 1
tracker_load github-issues || { echo "FAIL: tracker_load github-issues"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok: $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
# Every adapter call below runs as `> file`, never in `$( )`, so that GitHub's
# status is still in this shell when a skip says why.
vendor_skip() { # vendor_skip <case> — rule 7: a vendor error is a vendor failure
  local why="HTTP ${GH_REST_STATUS:-000}${GH_REST_REASON:+ $GH_REST_REASON}"
  echo "SKIP: vendor failure $1 ($why)"
  "$DIR/bin/alert-line.sh" --id tracker-contract "tracker-contract: github vendor failure at $1, $why (skipped, not a code failure)" >/dev/null 2>&1 || true
  [ -n "${GITHUB_ACTIONS:-}" ] && echo "::warning::tracker-contract github: vendor failure at $1 ($why)"
  echo "tracker-github contract: $PASS passed, $FAIL failed, stopped at $1 (vendor)"
  exit "$([ "$FAIL" = 0 ] && echo 0 || echo 1)"
}
export TRK_SLUG="${GH_CONTRACT_SLUG:-${GITHUB_REPOSITORY:-example-org/cromford}}" TRK_ERR="$T/err"

# G1. Every state, so that a quiet board still has rows.
rc=0; TRK_LIST_MAX=100 tracker_list --state all > "$T/list" || rc=$?
[ "$rc" = 75 ] && vendor_skip G1
if [ "$rc" = 0 ] && jq -e 'type == "array" and all(.[]; (.id|test("^[0-9]+$")) and (.state == "open" or .state == "closed") and (.updatedAt|type == "string") and (.commentCount|type == "number"))' "$T/list" >/dev/null 2>&1; then
  ok "G1 list is a JSON array of normalized rows ($(jq length "$T/list"))"
else bad "G1 list rc=$rc"; fi
# The listed issue with the shortest thread that is not empty: G2 needs a comment.
ONE_ID=$(jq -r '[.[] | select(.commentCount > 0)] | min_by(.commentCount) | .id // empty' "$T/list" 2>/dev/null)

if [ -z "$ONE_ID" ]; then
  echo "SKIP: G2 G3 need one issue with label ai-build and a comment in $TRK_SLUG"
else
  rc=0; tracker_read "$ONE_ID" > "$T/one" || rc=$?
  [ "$rc" = 75 ] && vendor_skip G2
  if [ "$rc" = 0 ] && jq -e 'has("id") and has("key") and has("title") and has("body") and has("status") and (.labels|type=="array") and has("waitingOn") and has("triageVerdict") and has("url") and (.comments|length) > 0 and all(.comments[]; (.id|type) == "string" and (.id|test("^[0-9]+$")))' "$T/one" >/dev/null 2>&1; then
    ok "G2 read has the normalized keys and $(jq '.comments|length' "$T/one") comment ids"
  else bad "G2 read rc=$rc"; fi

  printf 'contract dry run %s, never sent\n' "$$" > "$T/body"
  rc=0; TRK_DRY=1 tracker_comment "$ONE_ID" "$T/body" > "$T/dry" || rc=$?
  arc=0; tracker_read "$ONE_ID" > "$T/after" || arc=$?
  [ "$rc" = 75 ] || [ "$arc" = 75 ] && vendor_skip G3
  if [ "$rc" = 0 ] && [ "$(grep -c '^DRYRUN ' "$T/dry")" = 1 ] && [ "$arc" = 0 ] \
    && jq -e --arg b "contract dry run $$, never sent" 'all(.comments[]; .body | contains($b) | not)' "$T/after" >/dev/null 2>&1; then
    ok "G3 one DRYRUN line, and the comment is not on the issue"
  else bad "G3 dry comment rc=$rc, read rc=$arc"; fi
fi

# G4
rc=0; GH_TOKEN=ghx-fixture-not-a-token tracker_list >/dev/null 2>&1 || rc=$?
[ "$rc" = 75 ] && vendor_skip G4
[ "$rc" = 1 ] && ok "G4 a bad token is rc 1" || bad "G4 a bad token rc=$rc"

# G5
rc=0; tracker_read 999999999 > "$T/none" 2>/dev/null || rc=$?
[ "$rc" = 75 ] && vendor_skip G5
[ "$rc" = 1 ] && [ ! -s "$T/none" ] && ok "G5 an absent issue is rc 1 with no ticket" || bad "G5 an absent issue rc=$rc"

echo "tracker-github contract: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
