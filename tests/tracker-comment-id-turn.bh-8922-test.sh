#!/bin/bash
# tests/tracker-comment-id-turn.bh-8922-test.sh — BH-8922 T1: the comment `id`
# of tracker_read, the list cap signal and the turn verb, through the REAL
# bin/lib/tracker.sh and the adapters bin/lib/tracker/{github-issues,jira,linear}.sh.
#
#   C1 C2 C3  GitHub, Jira, Linear: .comments[].id is the vendor's id, a
#             string. One comment with no id is rc 1 with nothing printed
#   C4        tracker_turn: Jira sends ONE PUT with the option value (or the
#             word on a string field). No field, no matching option, GitHub and
#             Linear are rc 3 with 0 writes. A dry run sends no write
#   C5        TRK_LIST_MAX caps the GitHub list; TRK_LIST_CAPPED says so, at the
#             row cap and at the ten-page stop, and it reaches the caller
#
# No network: a `gh` fake (tests/lib/gh-rest-stub.bh-10688.sh), the Jira gateway
# stub and the stateful Linear stub.
#   HARNESS_TEST_SANDBOX=1 bash tests/tracker-comment-id-turn.bh-8922-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
. "$(dirname "$0")/lib/tracker-jira-stub.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
ROOTDIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "tracker-comment-id-turn.bh-8922: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
is()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got [$2] want [$3]"; fi; }

mkdir -p "$T/run" "$T/ghbin"
export GH_ETAG=0
unset TRK_DRY TRK_LIST_MAX TRK_LIST_CAPPED REGISTRY_SOURCE 2>/dev/null || true
. "$ROOTDIR/bin/lib/tracker.sh" || exit 1
TRK_ERR="$T/run/curl.err"; TRK_LOG="$T/run/trk.log"; TRK_DRY=0; TRK_REQ_FILE=""

# ---- C1 GitHub ---------------------------------------------------------------
GHF="$T/ghbin/gh"
PATH_BASE="$PATH"; export PATH="$T/ghbin:$PATH" GH_TOKEN=tok-fixture-8922
issue='{"number":12,"title":"Ledger export","body":"b","state":"open","labels":[],"html_url":"https://github.com/o/r/issues/12"}'
gh_world() { # gh_world <comments json>
  ghfake_install "$GHF" --log "$T/run/gh.log"
  ghfake_api "$GHF" GET repos/o/r/issues/12 --status 200 --json "$issue"
  ghfake_api "$GHF" GET repos/o/r/issues/12/comments --status 200 --json "$1"
}
tracker_load github-issues || { echo "FAIL: tracker_load github-issues"; exit 1; }
TRK_SLUG=o/r
gh_world '[{"id":9007001,"user":{"login":"client"},"body":"first","created_at":"2026-10-01T01:00:00Z"},{"id":9007002,"user":{"login":"dev"},"body":"second","created_at":"2026-10-01T02:00:00Z"}]'
out=$(tracker_read 12); rc=$?
is "C1 rc" "$rc" 0
is "C1 the comment ids are GitHub's, as strings" "$(jq -c '[.comments[].id]' <<<"$out")" '["9007001","9007002"]'
is "C1 the other comment fields stay" "$(jq -c '.comments[0] | [.author, .body, .createdAt, .internal]' <<<"$out")" '["client","first","2026-10-01T01:00:00Z",false]'
gh_world '[{"id":9007001,"user":{"login":"client"},"body":"first","created_at":"2026-10-01T01:00:00Z"},{"user":{"login":"dev"},"body":"second","created_at":"2026-10-01T02:00:00Z"}]'
out=$(tracker_read 12 2>"$T/run/c1.err"); rc=$?
is "C1 a comment with no id: rc and output" "$rc|$out" "1|"
grep -q '#12 has a comment with no id' "$T/run/c1.err" && ok || bad "C1 stderr says why: $(cat "$T/run/c1.err")"

# ---- C5 the GitHub list cap ----------------------------------------------------
row() { printf '{"number":%s,"title":"t%s","state":"open","labels":[{"name":"ai-build"}],"comments":0,"updated_at":"2026-10-01T01:00:00Z"}' "$1" "$1"; }
ghfake_install "$GHF" --log "$T/run/gh.log"
ghfake_api "$GHF" GET repos/o/r/issues --status 200 --json "[$(row 1),$(row 2),$(row 3)]"
TRK_LIST_CAPPED=stale
tracker_list > "$T/run/l.json"; rc=$?
is "C5 no TRK_LIST_MAX: every row, not capped" "$rc|$(jq length "$T/run/l.json")|$TRK_LIST_CAPPED" "0|3|0"
TRK_LIST_MAX=2; tracker_list > "$T/run/l.json"; rc=$?
is "C5 TRK_LIST_MAX=2: two rows, and the caller sees the cap" "$rc|$(jq -c '[.[].id]' "$T/run/l.json")|$TRK_LIST_CAPPED" '0|["1","2"]|1'
TRK_LIST_MAX="2; rm"; tracker_list > "$T/run/l.json"; rc=$?
is "C5 a TRK_LIST_MAX that is not a number is the fallback" "$rc|$(jq length "$T/run/l.json")|$TRK_LIST_CAPPED" "0|3|0"
# Ten full pages of mostly pull requests: under the row cap, and still not read
# to the end (gh-rest-list.sh stops at ten pages).
jq -nc '[range(100) | {number: (. + 1), title: "p", state: "open", labels: [], comments: 0, updated_at: "2026-10-01T01:00:00Z"} + (if . == 0 then {} else {pull_request: {url: "x"}} end)]' > "$T/run/full.json"
ghfake_install "$GHF" --log "$T/run/gh.log"
ghfake_api "$GHF" GET repos/o/r/issues --status 200 --cat "$T/run/full.json"
TRK_LIST_MAX=1000; tracker_list > "$T/run/l.json"; rc=$?
is "C5 the ten-page stop is capped too" "$rc|$(jq length "$T/run/l.json")|$TRK_LIST_CAPPED" "0|10|1"
unset TRK_LIST_MAX

# ---- C4 on GitHub --------------------------------------------------------------
: > "$T/run/gh.log"
tracker_turn 12 client >/dev/null 2>&1; rc=$?
is "C4 GitHub has no turn: rc and calls" "$rc|$(grep -c . "$T/run/gh.log")" "3|0"

# ---- C2 Jira ---------------------------------------------------------------------
export PATH="$PATH_BASE"
jira_stub_setup "$T" || { echo "FAIL: jira stub setup"; exit 1; }
S="$JIRA_STUB_STATE"
tracker_load jira && trk_jira_context jproj || { echo "FAIL: jira context"; exit 1; }
fresh() { rm -f "$S/requests" "$S/writes" "$S/arm" "$S"/put-*.json; }
fresh
out=$(tracker_read CROM-1); rc=$?
is "C2 rc" "$rc" 0
is "C2 the comment ids are the fixture's" "$(jq -c '[.comments[].id]' <<<"$out")" "$(jq -c '[.comments[].id]' "$JIRA_STUB_FIX/comments-CROM-1.json")"
is "C2 there are three" "$(jq '.comments | length' <<<"$out")" 3
jq 'del(.comments[1].id)' "$JIRA_STUB_FIX/comments-CROM-1.json" > "$S/comments-CROM-1.json"
out=$(tracker_read CROM-1 2>"$T/run/c2.err"); rc=$?
is "C2 a comment with no id: rc and output" "$rc|$out" "1|"
grep -q 'CROM-1 has a comment with no id' "$T/run/c2.err" && ok || bad "C2 stderr says why: $(cat "$T/run/c2.err")"
rm -f "$S/comments-CROM-1.json"

# ---- C4 on Jira -------------------------------------------------------------------
turn() { fresh; tracker_turn "$@" >"$T/run/turn.out" 2>"$T/run/turn.err"; rc=$?; }
turn CROM-1 client
is "C4 an option field: rc and PUTs" "$rc|$(jira_req_count '^PUT ')" "0|1"
is "C4 the PUT carries the option as Jira spells it" "$(jq -c . "$S/put-1.json" 2>/dev/null)" '{"fields":{"customfield_10050":{"value":"Client"}}}'
is "C4 the next read shows the new turn" "$(tracker_read CROM-1 | jq -r .waitingOn)" Client
turn CROM-1 team
is "C4 team is the other option" "$rc|$(jq -r '.fields.customfield_10050.value' "$S/put-1.json" 2>/dev/null)" "0|Team"
TRK_DRY=1 turn CROM-1 client
is "C4 a dry run: rc, writes, DRYRUN lines" "$rc|$(jira_req_count '^(PUT|POST) ')|$(grep -c '^DRYRUN ' "$T/run/turn.out")" "0|0|1"
turn CROM-1 reviewer
is "C4 a word that is not a turn sends nothing" "$rc|$(jira_req_count .)" "1|0"
turn CMNT-3 client
is "C4 a comment-only project is refused before any request" "$rc|$(jira_req_count .)" "1|0"
em="$JIRA_STUB_FIX/editmeta-CROM-1.json"
jq '.fields.customfield_10050.allowedValues |= map(select(.value != "Client"))' "$em" > "$S/editmeta-CROM-1.json"
turn CROM-1 client
is "C4 no option equals client" "$rc|$(jira_req_count '^PUT ')" "3|0"
jq '.fields.customfield_10050.allowedValues += [{id: "10199", value: "CLIENT"}]' "$em" > "$S/editmeta-CROM-1.json"
turn CROM-1 client
is "C4 two options equal client: never pick one" "$rc|$(jira_req_count '^PUT ')" "1|0"
jq '.fields.customfield_10050 = {required: false, schema: {type: "string"}, name: "Waiting on", operations: ["set"]}' "$em" > "$S/editmeta-CROM-1.json"
turn CROM-1 client
is "C4 a string field gets the word" "$rc|$(jq -c . "$S/put-1.json" 2>/dev/null)" '0|{"fields":{"customfield_10050":"client"}}'
jq '.fields.customfield_10050.schema.type = "array"' "$em" > "$S/editmeta-CROM-1.json"
turn CROM-1 client
is "C4 a field type with no rule" "$rc|$(jira_req_count '^PUT ')" "3|0"
jq 'del(.fields.customfield_10050)' "$em" > "$S/editmeta-CROM-1.json"
turn CROM-1 client
is "C4 a field the issue cannot edit" "$rc|$(jira_req_count '^PUT ')" "3|0"
rm -f "$S/editmeta-CROM-1.json"
fresh; printf ratelimit > "$S/arm"
tracker_turn CROM-1 client >/dev/null 2>&1; rc=$?
is "C4 a rate limit is 75, no PUT" "$rc|$(jira_req_count '^PUT ')" "75|0"
jira_unset tracker_jira.jproj.waiting_on_field; trk_jira_context jproj
turn CROM-1 client
is "C4 no waiting_on_field row: rc and requests" "$rc|$(jira_req_count .)" "3|0"

# ---- C3 Linear ----------------------------------------------------------------------
LKEY=lin-api-fixture-8922
export TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY"
l7923_setup "$T" "$ROOTDIR/tests/fixtures/linear-stub.bh-7923" || { echo "FAIL: linear stub setup"; exit 1; }
tracker_load linear || { echo "FAIL: tracker_load linear"; exit 1; }
TRK_LINEAR_TOKEN="$LKEY"; TRK_LINEAR_TOKEN_VAR=LINEAR_API_KEY; TRK_LINEAR_TEAM=CRO
l7923_seed CRO-7 "Ledger export" "body"
jq -c 'map(.comments = [{id: "cm-fixture-1", body: "first", createdAt: "2026-10-01T01:00:00.000Z", author: "client"},
                        {id: "cm-fixture-2", body: "second", createdAt: "2026-10-01T02:00:00.000Z", author: "dev"}])' "$LS_STATE/issues.json" > "$T/run/i.json" \
  && cp "$T/run/i.json" "$LS_STATE/issues.json"
out=$(tracker_read CRO-7); rc=$?
is "C3 rc" "$rc" 0
is "C3 the comment ids are the fixture's" "$(jq -c '[.comments[].id]' <<<"$out")" '["cm-fixture-1","cm-fixture-2"]'
jq -c 'map(del(.comments[1].id))' "$T/run/i.json" > "$LS_STATE/issues.json"
out=$(tracker_read CRO-7 2>"$T/run/c3.err"); rc=$?
is "C3 a comment with no id: rc and output" "$rc|$out" "1|"
grep -q 'CRO-7 has a comment with no id' "$T/run/c3.err" && ok || bad "C3 stderr says why: $(cat "$T/run/c3.err")"
n=$(l7923_count)
tracker_turn CRO-7 client >/dev/null 2>&1; rc=$?
is "C4 Linear has no turn: rc and new requests" "$rc|$(( $(l7923_count) - n ))" "3|0"

echo "tracker-comment-id-turn.bh-8922: PASS $PASS FAIL $FAIL"
[ "$FAIL" -eq 0 ]
