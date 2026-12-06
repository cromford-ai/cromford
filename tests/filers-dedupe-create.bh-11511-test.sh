#!/bin/bash
# tests/filers-dedupe-create.bh-11511-test.sh — BH-11511 (slice C0 of the
# "nightly CI filers" ticket of #7923): bin/ci-nightly-full.sh (file_red) and
# bin/flaky-tier.sh (ft_file_ticket) file through the filer seam
# (bin/lib/trk-file.sh, trk_file_once). Each searches its project's tracker
# FIRST and creates ONCE, and a second run creates nothing. The tracker is the
# stateful Linear stub (tests/lib/linear-stub.bh-7923.sh): acme/harness-lin
# maps to cromford, whose settings row tracker_adapter.cromford is
# `linear`.
#
#   F-CNF  file_red, its production body: run 1 searches then creates the
#          marked `Daily full CI run is red on main` (ai-build) once and prints
#          its url; run 2 comments on it (tracker_comment) and creates
#          nothing; run 3, the same title with NO marker, is a create; run 4,
#          a rate-limited search, files and comments nothing (rc 1)
#   F-FT   ft_file_ticket, its production body: run 1 creates once and sets
#          FT_T to the key; run 2 reuses it; run 3 (DRY=1) searches and sends
#          no create (FT_T=new); run 4, a CLOSED marked ticket, is a create;
#          run 5, an open ticket whose title holds the query but carries
#          another suite's marker, is a create
#   X      the Linear world's gh CLI saw 0 calls, nothing left the stubs, and
#          the Linear key is in no output, log or state file
#   HARNESS_TEST_SANDBOX=1 bash tests/filers-dedupe-create.bh-11511-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "filers-dedupe-create.bh-11511: jq is required"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }

LKEY=lin-api-fixture-sentinel-11511
export TRK_LINEAR_API=https://linear.example/graphql LS_KEY_EXPECT="$LKEY" GH_ETAG=0
unset HARNESS_ENV_DIR REGISTRY_SOURCE TRK_DRY GH_TOKEN _TRK_SEARCH_MAX_CACHE _TRK_KIND_CACHE 2>/dev/null || true
# columns: project repo prod board_prefix offset box
printf 'cromford acme/harness-lin - - 0 box-a\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
mkdir -p "$T/fix" "$T/tmp"
cp "$DIR/tests/fixtures/linear-stub.bh-7923/"*.json "$T/fix/"
l7923_setup "$T" "$T/fix" || { echo "stub setup failed"; exit 1; }
l7923_set tracker_adapter.cromford linear

fresh() {
  printf '[]' > "$LS_STATE/issues.json"
  rm -f "$LS_STATE/reqs" "$LS_STATE/issue-seq" "$LS_STATE"/arm-*
}
# searched_then_created — the first TrkSearch comes before the first TrkCreate.
searched_then_created() {
  local s c
  s=$(awk '$2 == "TrkSearch" {print $1; exit}' "$LS_STATE/reqs" 2>/dev/null)
  c=$(awk '$2 == "TrkCreate" {print $1; exit}' "$LS_STATE/reqs" 2>/dev/null)
  [ -n "$s" ] && [ -n "$c" ] && [ "$s" -lt "$c" ]
}
# env_for <root> — a Linear key and team for cromford under <root>/env.
env_for() { mkdir -p "$1/env" "$1/logs"; printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$1/env/cromford.env"; }
fn_of() { awk -v f="$2" '$0 ~ "^"f"\\(\\) \\{" {p=1} p {print} p && /^}/ {exit}' "$1"; }

# ── F-CNF: bin/ci-nightly-full.sh file_red ─────────────────────────────────────
FR=$(fn_of "$DIR/bin/ci-nightly-full.sh" file_red)
check "F-CNF: file_red() is in bin/ci-nightly-full.sh" '[ -n "$FR" ]'
CH="$T/cnf"; env_for "$CH"
CMARK="<!-- harness-full-red -->"
CTITLE="Daily full CI run is red on main"
printf '%s\nThe daily full CI run on main (2026-12-06) failed.\n' "$CMARK" > "$T/cnf-body"
# cnf_run — one collect's file_red in a fresh shell; prints `rc=<rc> out=<stdout>`.
cnf_run() {
  ( export HARNESS="$CH" TMPDIR="$T/tmp"
    . "$DIR/bin/lib/trk-file.sh" || exit 9
    R=acme/harness-lin MARK="$CMARK" TITLE="$CTITLE"
    eval "$FR"
    rc=0; o=$(file_red 2026-12-06 "$T/cnf-body") || rc=$?
    printf 'rc=%s out=%s\n' "$rc" "$o" ) 2>>"$T/cnf.err"
}
fresh
# An open ticket on another subject is not the red's ticket.
l7923_seed CRO-60 "Flaky suite quarantined: tests/a-test.sh" "x" unstarted "" ai-build
S=$(cnf_run)
check "F-CNF run 1: rc 0 and the new ticket's Linear url ($S)" \
  '[ "$S" = "rc=0 out=https://linear.app/cro/issue/CRO-1" ]'
check "F-CNF run 1: one TrkSearch before one TrkCreate, one new ai-build issue with the marker" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue_count)" = 2 ] && [ "$(l7923_issue CRO-1 | jq -r .title)" = "$CTITLE" ] && l7923_issue CRO-1 | jq -e --arg m "$CMARK" ".description | contains(\$m)" >/dev/null && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"ai-build\"]" ]'
check "F-CNF run 1: no comment" '[ "$(l7923_count TrkComment)" = 0 ]'
S=$(cnf_run)
check "F-CNF run 2: rc 0 and the same url ($S)" '[ "$S" = "rc=0 out=https://linear.app/cro/issue/CRO-1" ]'
check "F-CNF run 2: a second TrkSearch, no new TrkCreate, one comment on CRO-1" \
  '[ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_count TrkComment)" = 1 ] && [ "$(l7923_issue CRO-1 | jq ".comments | length")" = 1 ] && [ "$(l7923_issue_count)" = 2 ]'
check "F-CNF run 2: the comment is the red body" \
  'l7923_issue CRO-1 | jq -e ".comments[0].body | contains(\"failed.\")" >/dev/null'
# Run 3: the same title with no marker is not the red's ticket.
fresh
l7923_seed CRO-70 "$CTITLE" "a ticket a person opened by hand" unstarted "" ai-build
S=$(cnf_run)
check "F-CNF run 3: the same title with no marker: a create, not a comment ($S)" \
  '[ "$S" = "rc=0 out=https://linear.app/cro/issue/CRO-1" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_count TrkComment)" = 0 ] && [ "$(l7923_issue_count)" = 2 ]'
# Run 4: a rate-limited search files nothing.
fresh
l7923_arm ratelimit TrkSearch
S=$(cnf_run)
l7923_disarm
check "F-CNF run 4: a rate-limited search: rc 1 with the reason, no create, no comment ($S)" \
  '[[ $S == "rc=1 out=the ticket search or create was rate-limited; nothing filed" ]] && [ "$(l7923_count TrkCreate)" = 0 ] && [ "$(l7923_count TrkComment)" = 0 ] && [ "$(l7923_issue_count)" = 0 ]'

# ── F-FT: bin/flaky-tier.sh ft_file_ticket ─────────────────────────────────────
FT=$(fn_of "$DIR/bin/flaky-tier.sh" ft_file_ticket)
check "F-FT: ft_file_ticket() is in bin/flaky-tier.sh" '[ -n "$FT" ]'
FH="$T/ft"; env_for "$FH"; mkdir -p "$FH/tmpd"
# ft_run <suite> <dry> — one tick's ft_file_ticket in a fresh shell. Prints
# `rc=<rc> t=<FT_T> why=<FT_WHY>`; the lane's say lines go to $T/ft.say.
ft_run() {
  ( export HARNESS="$FH" TMPDIR="$T/tmp"
    . "$DIR/bin/lib/trk-file.sh" || exit 9
    SLUG=acme/harness-lin DRY="$2" TMPD="$FH/tmpd"
    say() { printf '%s\n' "$*" >> "$T/ft.say"; }
    eval "$FT"
    printf '<!-- harness-flaky-quarantine: %s -->\n\nWe quarantined `%s`.\n' "$1" "$1" > "$FH/tmpd/body"
    rc=0; ft_file_ticket "$1" "$FH/tmpd/body" || rc=$?
    printf 'rc=%s t=%s why=%s\n' "$rc" "${FT_T:-}" "${FT_WHY:-}" ) 2>>"$T/ft.err"
}
FMARK="<!-- harness-flaky-quarantine: tests/a-test.sh -->"
fresh
S=$(ft_run tests/a-test.sh 0)
check "F-FT run 1: rc 0 and FT_T is the new key CRO-1 ($S)" '[ "$S" = "rc=0 t=CRO-1 why=" ]'
check "F-FT run 1: one TrkSearch before one TrkCreate, one ai-build issue with the marker" \
  '[ "$(l7923_count TrkSearch)" = 1 ] && [ "$(l7923_count TrkCreate)" = 1 ] && searched_then_created && [ "$(l7923_issue CRO-1 | jq -r .title)" = "Flaky suite quarantined: tests/a-test.sh" ] && l7923_issue CRO-1 | jq -e --arg m "$FMARK" ".description | contains(\$m)" >/dev/null && [ "$(l7923_issue CRO-1 | jq -c .labels)" = "[\"ai-build\"]" ]'
check "F-FT run 1: the lane log says filed CRO-1" 'grep -q "tests/a-test.sh: filed CRO-1" "$T/ft.say"'
S=$(ft_run tests/a-test.sh 0)
check "F-FT run 2: rc 0 and the same FT_T ($S)" '[ "$S" = "rc=0 t=CRO-1 why=" ]'
check "F-FT run 2: a second TrkSearch, no new TrkCreate, still one issue" \
  '[ "$(l7923_count TrkSearch)" = 2 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
check "F-FT run 2: the lane log says it reused CRO-1" 'grep -q "tests/a-test.sh: reusing open ticket CRO-1" "$T/ft.say"'
# Run 3: a dry run searches and sends no create.
S=$(ft_run tests/b-test.sh 1)
check "F-FT run 3: DRY=1, no open ticket: rc 0, FT_T=new, a search and no create ($S)" \
  '[ "$S" = "rc=0 t=new why=" ] && [ "$(l7923_count TrkSearch)" = 3 ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 1 ]'
check "F-FT run 3: the dry run says what it would file" \
  'grep -qF "would: issue '"'"'Flaky suite quarantined: tests/b-test.sh'"'"' (ai-build)" "$T/ft.say"'
# Run 4: a closed ticket with the marker is not an open ticket.
fresh
l7923_seed CRO-80 "Flaky suite quarantined: tests/a-test.sh" "$FMARK" completed "" ai-build
S=$(ft_run tests/a-test.sh 0)
check "F-FT run 4: the marked ticket is closed: a create ($S)" \
  '[ "$S" = "rc=0 t=CRO-1 why=" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 2 ]'
# Run 5: the title holds the query, the marker is another suite's.
fresh
l7923_seed CRO-81 "Flaky suite quarantined: tests/a-test.sh-other" "<!-- harness-flaky-quarantine: tests/a-test.sh-other -->" unstarted "" ai-build
S=$(ft_run tests/a-test.sh 0)
check "F-FT run 5: another suite's marker under a title that holds the query: a create ($S)" \
  '[ "$S" = "rc=0 t=CRO-1 why=" ] && [ "$(l7923_count TrkCreate)" = 1 ] && [ "$(l7923_issue_count)" = 2 ]'
# Run 6: a rate-limited search files nothing and says why.
fresh
l7923_arm ratelimit TrkSearch
S=$(ft_run tests/a-test.sh 0)
l7923_disarm
check "F-FT run 6: a rate-limited search: rc 75, no create ($S)" \
  '[ "$S" = "rc=75 t= why=issue search unknown (rate-limited)" ] && [ "$(l7923_count TrkCreate)" = 0 ]'

# ── across both filers ───────────────────────────────────────────────────────────
check "X the Linear world's gh CLI was never called, and no request left the stubs" \
  '[ "$(l7923_gh_calls)" = 0 ] && [ ! -s "$LS_STATE/outside.log" ] && [ ! -s "$LS_STATE/authbad" ]'
leak=$(grep -rlF -- "$LKEY" "$T" 2>/dev/null | grep -v '/env/[a-z-]*\.env$')
check "X the Linear key is in no output, log or state file (found: $leak)" '[ -z "$leak" ]'

echo "filers-dedupe-create.bh-11511: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
