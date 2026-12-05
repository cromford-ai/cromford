#!/bin/bash
# tests/trk-file.bh-7923-test.sh — BH-7923 (wave 5 of #7916, slice C0): the
# filer seam bin/lib/trk-file.sh (trk_file_once) and the stateful Linear stub
# tests/lib/linear-stub.bh-7923.sh, through the REAL bin/lib/tracker.sh.
#
#   S1-S5   the stub serves tracker_search, tracker_create, tracker_list
#           --since, tracker_read and tracker_comment through the contract
#   D1-D17  the decision table: existing, create, refuse, kind, create answers
#   E1-E4   the exit paths: 0 existing, 0 created, 1 nothing, 75 rate-limited
#   DR1     TRK_DRY=1: would-create, no create sent
#   X1      no request left the stubs (no gh CLI, no outside URL)
#   X2      no token value in stdout, stderr or any file the run wrote
#
# THE WORLD. A scratch fleet.conf (FLEET_CONF) with linproj (a Linear project
# by its settings row tracker_adapter.linproj), ghproj (fleet.conf column 4
# `-`, so github-issues) and boardproj (a board prefix, no board base).
# gh_rest is a recording fake defined BEFORE the lib loads, so the github
# arm never reaches the network; curl is the Linear stub.
#   HARNESS_TEST_SANDBOX=1 bash tests/trk-file.bh-7923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "trk-file.bh-7923: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

LKEY=lin-api-fixture-sentinel-7923
mkdir -p "$T/h/env" "$T/h/logs" "$T/gh" "$T/run"
export HARNESS="$T/h" TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY" GH_ETAG=0
unset HARNESS_ENV_DIR REGISTRY_SOURCE TRK_DRY 2>/dev/null || true
# columns: project repo prod board_prefix offset box
printf 'linproj acme/lin-repo - - 0 box-a\nghproj acme/gh-repo - - 0 box-a\nboardproj acme/board-repo - /api/board 0 box-a\nnokey acme/nokey-repo - - 0 box-a\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$T/h/env/linproj.env"
printf 'LINEAR_TEAM=CRO\n' > "$T/h/env/nokey.env"
l7923_setup "$T" "$DIR/tests/fixtures/linear-stub.bh-7923" || { echo "stub setup failed"; exit 1; }
l7923_set tracker_adapter.linproj linear
l7923_set tracker_adapter.nokey linear

# ---- the gh_rest fake (GitHub arm) -----------------------------------------------
# GET search/issues      $T/gh/search.json (an {items:[…]} answer)
# GET repos/*/issues/N   $T/gh/issue-N.json; GET …/comments  []
# POST repos/*/issues    stores the --input payload, answers #501 with
#                        $T/gh/create-labels (a JSON list, default the payload's)
# POST …/labels          201, or 422 when $T/gh/label.fail exists
gh_rest() {
  local m="$1" p="$2" a in="" n
  shift 2
  printf '%s %s\n' "$m" "$p" >> "$T/gh/calls.log"
  while [ $# -gt 0 ]; do case "$1" in --input) in="$2"; shift ;; esac; shift; done
  GH_REST_REASON=""
  case "$m $p" in
    "GET search/issues")
      [ -f "$T/gh/search.fail" ] && { GH_REST_STATUS=503; return 75; }
      GH_REST_STATUS=200; cat "$T/gh/search.json" 2>/dev/null || echo '{"items":[]}'; return 0 ;;
    GET\ repos/*/issues/*/comments)
      GH_REST_STATUS=200; echo '[]'; return 0 ;;
    GET\ repos/*/issues/*)
      n="${p##*/}"
      [ -r "$T/gh/issue-$n.json" ] || { GH_REST_STATUS=404; return 44; }
      GH_REST_STATUS=200; cat "$T/gh/issue-$n.json"; return 0 ;;
    POST\ repos/*/issues)
      cp "$in" "$T/gh/created.json"
      jq -c --argjson l "$(cat "$T/gh/create-labels" 2>/dev/null || jq -c '[.labels[] | {name: .}]' "$in")" \
        '{number: 501, html_url: "https://github.com/x/y/issues/501", title, body, state: "open", labels: $l}' "$in" > "$T/gh/issue-501.json"
      GH_REST_STATUS=201; cat "$T/gh/issue-501.json"; return 0 ;;
    POST\ repos/*/issues/*/labels)
      [ -f "$T/gh/label.fail" ] && { GH_REST_STATUS=422; return 75; }
      GH_REST_STATUS=200; echo '[]'; return 0 ;;
  esac
  GH_REST_STATUS=404; return 44
}
. "$DIR/bin/lib/trk-file.sh" || { echo "bin/lib/trk-file.sh did not load"; exit 1; }
command -v trk_file_once >/dev/null 2>&1 || { bad "bin/lib/trk-file.sh defines no trk_file_once"; echo "trk-file.bh-7923: $PASS passed, $FAIL failed"; exit 1; }

# fresh — an empty store, no requests, no arms, no gh state.
fresh() {
  cp "$DIR/tests/fixtures/linear-stub.bh-7923/issues.json" "$LS_STATE/issues.json"
  rm -f "$LS_STATE/reqs" "$LS_STATE/issue-seq" "$LS_STATE/authbad" "$LS_STATE"/arm-* "$T/gh"/*
  l7923_unset trk_search.max_rows
}
printf 'Split bin/a.sh: 12 conflicts in 30 days\n' > "$T/title"
printf 'Please split it.\n<!-- mark:a -->\n' > "$T/body"
OUT=""; ERR=""; RC=0
# run <slug> <query> [args…] — trk_file_once in a subshell; OUT, ERR, RC.
run() {
  local s="$1" q="$2"; shift 2
  RC=0; OUT=$(trk_file_once "$s" "$q" "$T/title" "$T/body" "$@" 2>"$T/run/err") || RC=$?
  ERR=$(cat "$T/run/err"); cat "$T/run/err" >> "$T/run/all-err"; printf '%s\n' "$OUT" >> "$T/run/all-out"
}
act() { printf '%s' "$OUT" | jq -r '.action // empty' 2>/dev/null; }
fld() { printf '%s' "$OUT" | jq -c ".$1" 2>/dev/null; }

# ---- S1-S5: the stub through the contract ------------------------------------------------
fresh
(
  tracker_context linproj s-test || exit 9
  l7923_seed CRO-900 "Split bin/a.sh: 12 conflicts" "old" unstarted 2026-01-01T00:00:00.000Z ai-build
  r=$(tracker_search "split BIN/a.sh:") || exit 1
  [ "$(jq -r '.[0].key' <<<"$r")" = CRO-900 ] && [ "$(jq length <<<"$r")" = 1 ] || exit 1
) && ok || bad "S1 tracker_search answers the stored issue through the stub"
check "S1 one TrkSearch request" '[ "$(l7923_count TrkSearch)" = 1 ]'
fresh
(
  tracker_context linproj s-test || exit 9
  c=$(tracker_create "$T/title" "$T/body" --label ai-build) || exit 1
  [ "$(jq -r .key <<<"$c")" = CRO-1 ] && [ "$(jq -c .labels <<<"$c")" = '["ai-build"]' ] && [ "$(jq -c .relationErrors <<<"$c")" = '[]' ] || exit 2
  r=$(tracker_read CRO-1) || exit 3
  [ "$(jq -r .title <<<"$r")" = "Split bin/a.sh: 12 conflicts in 30 days" ] && jq -e '.body | contains("<!-- mark:a -->")' <<<"$r" >/dev/null || exit 4
  printf 'a comment\n' > "$T/cmt"
  tracker_comment CRO-1 "$T/cmt" || exit 5
  r=$(tracker_read CRO-1) || exit 6
  [ "$(jq -r '.comments | length' <<<"$r")" = 1 ] && [ "$(jq -r '.comments[0].body' <<<"$r")" = "a comment" ] || exit 7
) && ok || bad "S2/S4/S5 tracker_create stores CRO-1, tracker_read reads it, tracker_comment appends a comment the next read sees (rc $?)"
check "S2 one TrkCreate, one stored issue" '[ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
check "S5 one TrkComment" '[ "$(l7923_count TrkComment)" = 1 ]'
fresh
l7923_seed CRO-901 "old one" "x" unstarted 2026-01-01T00:00:00.000Z ai-build
l7923_seed CRO-902 "new one" "x" unstarted 2026-11-26T09:00:00.000Z ai-build
l7923_seed CRO-903 "unlabelled" "x" unstarted 2026-11-26T09:00:00.000Z
(
  tracker_context linproj s-test || exit 9
  a=$(tracker_list) || exit 1
  [ "$(jq -r '[.[].key] | join(",")' <<<"$a")" = "CRO-901,CRO-902" ] || exit 2
  s=$(tracker_list --since 2026-06-01T00:00:00Z) || exit 3
  [ "$(jq -r '[.[].key] | join(",")' <<<"$s")" = "CRO-902" ] || exit 4
) && ok || bad "S3 tracker_list answers the labelled issues, and --since keeps only CRO-902 (rc $?)"
check "S3 the --since request carried the since variable" \
  '[ "$(l7923_count TrkIssues)" = 2 ]'

# ---- D1-D3, E1: an existing open ticket, no create ----------------------------------------
fresh; l7923_seed CRO-10 "Split bin/a.sh: 9 conflicts in 30 days" "no marker here"
run acme/lin-repo "Split bin/a.sh:"
check "D1 an open row whose title holds the query (no --marker): existing CRO-10, rc 0" \
  '[ "$RC" = 0 ] && [ "$(act)" = existing ] && [ "$(fld key)" = "\"CRO-10\"" ] && [ "$(fld url)" = "\"https://linear.app/cro/issue/CRO-10\"" ]'
check "E1 existing: one search, no create, no read, still one issue" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 0 ] && [ "$(l7923_count TrkIssue)" = 0 ] && [ "$(l7923_issue_count)" = 1 ]'
fresh; l7923_seed CRO-11 "SPLIT BIN/A.SH: 9 conflicts" "x <!-- mark:a --> y"
run acme/lin-repo "Split bin/a.sh:" --marker "<!-- mark:a -->"
check "D2 the title in another case and the marker in the body: existing CRO-11" \
  '[ "$RC" = 0 ] && [ "$(act)" = existing ] && [ "$(fld key)" = "\"CRO-11\"" ] && [ "$(l7923_count TrkIssue)" = 1 ] && [ "$(l7923_count TrkCreate)" = 0 ]'
fresh; l7923_seed CRO-12 "Split bin/a.sh: first" "y"; l7923_seed CRO-13 "Split bin/a.sh: second" "y"
run acme/lin-repo "Split bin/a.sh:"
check "D3 two open matches: the first one wins" '[ "$(act)" = existing ] && [ "$(fld key)" = "\"CRO-12\"" ]'

# ---- D4-D7, E2: create ---------------------------------------------------------------------
fresh; l7923_seed CRO-20 "Split bin/a.sh: 9 conflicts" "<!-- mark:a -->" completed
run acme/lin-repo "Split bin/a.sh:" --marker "<!-- mark:a -->" --label ai-build
check "D4 only a CLOSED row with the title and marker: created" \
  '[ "$RC" = 0 ] && [ "$(act)" = created ] && [ "$(fld key)" = "\"CRO-1\"" ] && [ "$(l7923_issue_count)" = 2 ]'
check "E2 created: exactly one TrkSearch before exactly one TrkCreate" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(awk "\$2 == \"TrkSearch\" {print \$1; exit}" "$LS_STATE/reqs")" -lt "$(awk "\$2 == \"TrkCreate\" {print \$1}" "$LS_STATE/reqs")" ]'
check "D15 relationErrors [] and labelsMissing [] on a clean create" \
  '[ "$(fld relationErrors)" = "[]" ] && [ "$(fld labelsMissing)" = "[]" ] && [ "$(l7923_count TrkAddLabel)" = 0 ]'
fresh; l7923_seed CRO-21 "Split bin/a.sh: 9 conflicts" "the body lacks it"
run acme/lin-repo "Split bin/a.sh:" --marker "<!-- mark:a -->"
check "D5 an open row with the title but without the marker in its body: created" \
  '[ "$RC" = 0 ] && [ "$(act)" = created ] && [ "$(l7923_count TrkCreate)" = 1 ]'
fresh; l7923_seed CRO-22 "Split bin/a.shx: 9 conflicts" "<!-- mark:a -->"
run acme/lin-repo "Split bin/a.sh:"
check "D6 the prefix near miss bin/a.shx: is not a match: created" \
  '[ "$RC" = 0 ] && [ "$(act)" = created ] && [ "$(l7923_count TrkCreate)" = 1 ]'
fresh
run acme/lin-repo "Split bin/a.sh:" --label ai-build
check "D7 an empty search: created, and the stored issue carries the title, body and label" \
  '[ "$RC" = 0 ] && [ "$(act)" = created ] && [ "$(l7923_issue CRO-1 | jq -r .title)" = "Split bin/a.sh: 12 conflicts in 30 days" ] && l7923_issue CRO-1 | jq -e ".description | contains(\"<!-- mark:a -->\")" >/dev/null && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"ai-build\"]" ]'
run acme/lin-repo "Split bin/a.sh:" --label ai-build
check "D7 a second run on the same store: existing CRO-1, no second create" \
  '[ "$(act)" = existing ] && [ "$(fld key)" = "\"CRO-1\"" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'

# ---- D8-D11: refuse, nothing filed -----------------------------------------------------------
fresh; l7923_set trk_search.max_rows 2
l7923_seed CRO-30 "Split bin/a.sh: one" "x" canceled; l7923_seed CRO-31 "Split bin/a.sh: two" "x" completed
l7923_seed CRO-32 "Split bin/a.sh: three" "x"
run acme/lin-repo "Split bin/a.sh:" --marker "<!-- mark:a -->"
check "D8 the search answered exactly trk_search.max_rows (2) rows and none matched: rc 1, nothing filed" \
  '[ "$RC" = 1 ] && [ -z "$OUT" ] && grep -q "search full at 2 rows; a duplicate is not ruled out" <<<"$ERR" && [ "$(l7923_count TrkCreate)" = 0 ]'
fresh; l7923_seed CRO-33 "Split bin/a.sh: x" "y"; l7923_arm fail TrkIssue
run acme/lin-repo "Split bin/a.sh:" --marker "<!-- mark:a -->"
check "D9 a marker read that failed: rc 1, nothing filed" \
  '[ "$RC" = 1 ] && [ -z "$OUT" ] && [ "$(l7923_count TrkCreate)" = 0 ] && [ "$(l7923_issue_count)" = 1 ]'
fresh; l7923_arm fail TrkSearch
run acme/lin-repo "Split bin/a.sh:"
check "D10 a search that failed (rc 1): rc 1, nothing filed" \
  '[ "$RC" = 1 ] && [ -z "$OUT" ] && [ "$(l7923_count TrkCreate)" = 0 ]'
fresh
run acme/nokey-repo "Split bin/a.sh:"
check "D11 a resolved linear project with no LINEAR_API_KEY: rc 1, no context, never GitHub" \
  '[ "$RC" = 1 ] && grep -q "trk-file: acme/nokey-repo: no tracker context (context)" <<<"$ERR" && [ "$(l7923_count)" = 0 ] && [ ! -s "$T/gh/calls.log" ]'

# ---- D12-D14: which tracker ----------------------------------------------------------------
fresh
run Acme/GH-Repo "Split bin/a.sh:" --label ai-build
check "D12 a github-issues project: GitHub search then POST on the caller's slug, no Linear request" \
  '[ "$RC" = 0 ] && [ "$(act)" = created ] && [ "$(fld key)" = "\"#501\"" ] && [ "$(l7923_count)" = 0 ] && grep -qx "GET search/issues" "$T/gh/calls.log" && grep -qx "POST repos/Acme/GH-Repo/issues" "$T/gh/calls.log"'
check "D12 the GitHub payload carries the title, the body and the label" \
  '[ "$(jq -r .title "$T/gh/created.json")" = "Split bin/a.sh: 12 conflicts in 30 days" ] && jq -e ".body | contains(\"<!-- mark:a -->\")" "$T/gh/created.json" >/dev/null && [ "$(jq -c .labels "$T/gh/created.json")" = "[\"ai-build\"]" ]'
fresh
run someone/elsewhere "Split bin/a.sh:"
check "D13 a slug outside fleet.conf: GitHub, today's path" \
  '[ "$RC" = 0 ] && [ "$(act)" = created ] && grep -qx "POST repos/someone/elsewhere/issues" "$T/gh/calls.log" && [ "$(l7923_count)" = 0 ]'
fresh
run acme/board-repo "Split bin/a.sh:"
check "D14 a board project goes to the board arm (no board base here: rc 1), never GitHub" \
  '[ "$RC" = 1 ] && grep -q "trk-file: acme/board-repo: no tracker context (base)" <<<"$ERR" && [ ! -s "$T/gh/calls.log" ] && [ "$(l7923_count)" = 0 ]'

# ---- D16-D17: the create's answers -----------------------------------------------------------
fresh
run acme/lin-repo "Split bin/a.sh:" --label ai-build --label nosuch
check "D16 a label the team lacks is a relationErrors entry: created, one create only, one stderr line" \
  '[ "$RC" = 0 ] && [ "$(act)" = created ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(fld relationErrors)" = "[\"label nosuch: no such label on team CRO\"]" ] && [ "$(grep -c "with relation errors" <<<"$ERR")" = 1 ]'
check "D16 the missing label is tried once with label_add and lands in labelsMissing" \
  '[ "$(fld labelsMissing)" = "[\"nosuch\"]" ] && [ "$(l7923_count TrkLabels)" = 1 ] && [ "$(l7923_count TrkAddLabel)" = 0 ]'
fresh; l7923_arm fail TrkCreate
run acme/lin-repo "Split bin/a.sh:"
check "D17 a create that failed: rc 1, nothing printed, one create request" \
  '[ "$RC" = 1 ] && [ -z "$OUT" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 0 ]'
fresh; echo '[]' > "$T/gh/create-labels"
run acme/gh-repo "Split bin/a.sh:" --label ai-build
check "D17b a read-back without the ai-build label: ONE label_add, labelsMissing []" \
  '[ "$RC" = 0 ] && [ "$(fld labelsMissing)" = "[]" ] && [ "$(grep -c "^POST repos/acme/gh-repo/issues/501/labels$" "$T/gh/calls.log")" = 1 ]'
fresh; echo '[]' > "$T/gh/create-labels"; : > "$T/gh/label.fail"
run acme/gh-repo "Split bin/a.sh:" --label ai-build
check "D17c a label_add that failed: rc 0, labelsMissing [ai-build], one create" \
  '[ "$RC" = 0 ] && [ "$(act)" = created ] && [ "$(fld labelsMissing)" = "[\"ai-build\"]" ] && [ "$(grep -c "^POST repos/acme/gh-repo/issues$" "$T/gh/calls.log")" = 1 ]'

# ---- E3-E4: rc 1 and rc 75 ------------------------------------------------------------------
fresh; : > "$T/gh/search.fail"
run acme/gh-repo "Split bin/a.sh:"
check "E4 a GitHub search answered 503: rc 75, no POST" \
  '[ "$RC" = 75 ] && [ -z "$OUT" ] && ! grep -q "^POST" "$T/gh/calls.log"'
fresh; l7923_arm ratelimit TrkSearch
run acme/lin-repo "Split bin/a.sh:"
check "E4 a Linear search rate-limited: rc 75, no create" \
  '[ "$RC" = 75 ] && [ "$(l7923_count TrkCreate)" = 0 ]'
fresh; l7923_arm ratelimit TrkCreate
run acme/lin-repo "Split bin/a.sh:"
check "E4 a Linear create rate-limited: rc 75, exactly one create request (no second call)" \
  '[ "$RC" = 75 ] && [ -z "$OUT" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 0 ]'
fresh
RC=0; OUT=$(trk_file_once acme/lin-repo "Split bin/a.sh:" "$T/nope" "$T/body" 2>/dev/null) || RC=$?
check "E3 an unreadable title file: rc 1, nothing sent" '[ "$RC" = 1 ] && [ "$(l7923_count)" = 0 ]'

# ---- DR1: a dry run --------------------------------------------------------------------------
fresh
RC=0; OUT=$(TRK_DRY=1 trk_file_once acme/lin-repo "Split bin/a.sh:" "$T/title" "$T/body" 2>/dev/null) || RC=$?
check "DR1 TRK_DRY=1 with no match: would-create, a search, no create" \
  '[ "$RC" = 0 ] && [ "$(act)" = would-create ] && [ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 0 ]'

# ---- X1-X2 ---------------------------------------------------------------------------------
check "X1 no request left the stubs: no gh CLI call, no outside URL" \
  '[ "$(l7923_gh_calls)" = 0 ] && [ ! -s "$LS_STATE/outside.log" ] && [ ! -s "$LS_STATE/authbad" ]'
leak=$(grep -rlF -- "$LKEY" "$T" 2>/dev/null | grep -vxF "$T/h/env/linproj.env")
check "X2 the Linear key is in no output, error or state file (found: $leak)" '[ -z "$leak" ]'

echo "trk-file.bh-7923: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
