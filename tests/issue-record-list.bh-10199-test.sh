#!/bin/bash
# tests/issue-record-list.bh-10199-test.sh — BH-10199 (slice 2a): the comment
# list read through the issue record (bin/lib/issue-record-list.sh,
# irr_list_comments, a drop-in for gh_rest_issue_comments) and its first
# reader, pipeline-health's stale-HOLD check (13f).
#
#   L1  record, a ready record: 0 GitHub calls, the REST-shaped array
#   L2  record, no backfill stamp: a miss, 1 GitHub read, GitHub's array, 1 PUT
#       with the base rev the record read saw, 1 PRR_MISS line
#   L3  shadow, the record differs: the same GitHub calls, stdout and rc as
#       off, 1 PRR_SHADOW line, 1 PUT; L3b equal: no line, no PUT
#   L4  off, and no IRR_LANE: 0 jobs calls, gh_rest_issue_comments' output
#   L5  shadow and record, the jobs read fails (unknown): 0 PUT, GitHub's answer
#   L6  record miss, GitHub fails: rc 75, empty stdout, 0 PUT
#   L7  the cap: a GitHub answer at max is not written back; a record of 3
#       comments with max 2 gives the 2 oldest
#   L8  the pipeline-health issue-record lines (PH_IRR_STEP= through the end
#       of ph_issue_comments), extracted from bin/pipeline-health.sh: the knob picks the step; the lane's
#       GH_SOURCE off turns it off; the stall block reads through it
#   L9  the knob file
#   L10 the fixture tick: 10 stale-HOLD threads, GitHub calls per step
#
# No vendor is called (BH-7563): gh_rest_issue_comments and gh_rest are local
# stubs that answer fixture JSON and log each call; the jobs worker is a stub
# _jobs_req; gh is a stub that fails. Fixture times only; no sleep.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/issue-record-list.bh-10199-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

H="$T/h"; mkdir -p "$H/logs" "$H/bin" "$T/fakebin" "$T/tmp"
export HARNESS="$H" TMPDIR="$T/tmp"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/ghcli.txt"\nexit 1\n' "$T" > "$T/fakebin/gh"
chmod +x "$T/fakebin/gh"; export PATH="$T/fakebin:$PATH"

LIB="$DIR/bin/lib/issue-record-list.sh"
[ -r "$LIB" ] || { echo "FAIL: setup: $LIB is missing"; echo "issue-record-list.bh-10199: 0 passed, 1 failed"; exit 1; }
# shellcheck source=bin/lib/prr-shadow.sh
. "$DIR/bin/lib/prr-shadow.sh" || exit 1
# shellcheck source=bin/lib/issue-record-list.sh
. "$LIB" || exit 1

# THE GITHUB STUBS. $T/gh-fail = every read fails (rc 75, status 502).
gh_rest_issue_comments() {
  printf 'LIST %s %s %s\n' "$1" "$2" "${3:-200}" >> "$T/gh.txt"
  [ -f "$T/gh-fail" ] && { GH_REST_STATUS=502; return 75; }
  GH_REST_STATUS=200
  jq -c --argjson m "${3:-200}" '.[:$m]' "$T/gh-comments.json"
}
gh_rest() {
  printf '%s %s\n' "$1" "$2" >> "$T/gh.txt"
  [ -f "$T/gh-fail" ] && { GH_REST_STATUS=502; return 75; }
  GH_REST_STATUS=200
  case "$2" in
    repos/o/r/issues/[0-9]*) jq -nc --argjson n "${2##*/}" '{number: $n, state: "open", title: "T", body: "b", labels: []}' ;;
    *) GH_REST_STATUS=404; return 44 ;;
  esac
}
# THE JOBS STUB. $T/rec.json answers the GET (absent = a failed read).
_jobs_req() {
  printf '%s %s\n' "$1" "$2" >> "$T/jobs.txt"
  case "$1 $2" in
    "GET /api/issue-records?"*) [ -f "$T/rec.json" ] && { cat "$T/rec.json"; return 0; }; return 1 ;;
    "PUT /api/issue-records") printf '%s\n' "$3" >> "$T/put.json"; echo '{"applied":true,"rev":9}'; return 0 ;;
    "POST /api/issue-record-syncs/claim") echo '{"due":false}'; return 0 ;;
  esac
  return 1
}

AT1='2026-11-27T04:00:00Z'; AT2='2026-11-27T05:00:00Z'; AT3='2026-11-27T06:00:00Z'
gh_comments() { # <body> — one comment by a person
  jq -nc --arg b "$1" --arg a "$AT1" '[{id: 11, body: $b, created_at: $a, updated_at: $a, html_url: "u", user: {login: "operator", type: "User"}}]' > "$T/gh-comments.json"
}
rec() { # <why|null> <comment body> [rev]
  jq -nc --arg w "$1" --arg b "$2" --argjson rv "${3:-3}" --arg a1 "$AT1" --arg a2 "$AT2" '{
    row: {rev: $rv, state: "open", title: "T", body: "b", labels: ["ai-build"], gh_updated_at: $a2},
    comments: [{comment_id: 11, author: "operator", author_type: "User", gh_created_at: $a1, gh_updated_at: $a1, body: $b, truncated: 0}],
    why: (if $w == "null" then null else $w end), sync: {synced_at: $a2, mark: $a2, age_s: 10}}' > "$T/rec.json"
}
reset() { rm -f "$T"/gh.txt "$T"/jobs.txt "$T"/put.json "$T"/gh-fail "$T"/ghcli.txt "$H/logs/prr-shadow.log"
  scratch_rm "$H/state/issue-record-claim"; gh_comments HOLD; rec null HOLD; }
cnt()    { if [ -f "$2" ]; then grep -cF -- "$1" "$2"; else echo 0; fi; }
n_gh()   { cnt '' "$T/gh.txt"; }
n_jobs() { cnt "${1:-}" "$T/jobs.txt"; }
n_put()  { cnt '' "$T/put.json"; }
n_log()  { cnt "$1" "$H/logs/prr-shadow.log"; }
shape()  { jq -c '[.[] | [.id, .body, .created_at, .user.login, .user.type]]' <<<"$1" 2>/dev/null; }

# ── L1 record hit ──────────────────────────────────────────────────────────
reset
out=$(IRR_LANE=pipeline-health IRR_STEP=record irr_list_comments o/r 5 200); rc=$?
eq "L1 rc" "$rc" 0
eq "L1 GitHub calls" "$(n_gh)" 0
eq "L1 jobs GET" "$(n_jobs 'GET /api/issue-records')" 1
eq "L1 REST shape" "$(shape "$out")" "[[11,\"HOLD\",\"$AT1\",\"operator\",\"User\"]]"
eq "L1 no PUT" "$(n_put)" 0

# ── L2 record miss: no backfill ────────────────────────────────────────────
reset; rec no-backfill RESUME 3
out=$(IRR_LANE=pipeline-health IRR_STEP=record irr_list_comments o/r 5 200); rc=$?
eq "L2 rc" "$rc" 0
eq "L2 GitHub calls" "$(n_gh)" 1
eq "L2 GitHub's answer" "$(shape "$out")" "[[11,\"HOLD\",\"$AT1\",\"operator\",\"User\"]]"
eq "L2 PRR_MISS" "$(n_log 'PRR_MISS lane=pipeline-health key=o/r#5@comments:200 why=no-backfill fallback=github')" 1
eq "L2 PUT count" "$(n_put)" 1
eq "L2 PUT" "$(jq -c '[.base_rev, .issue, (.comments | length)]' "$T/put.json" 2>/dev/null)" '[3,null,1]'

# ── L3 shadow, the record differs ──────────────────────────────────────────
reset; off_out=$(IRR_LANE=pipeline-health IRR_STEP=off irr_list_comments o/r 5 200); off_rc=$?; off_gh=$(n_gh)
reset; rec null "all good"
out=$(IRR_LANE=pipeline-health IRR_STEP=shadow irr_list_comments o/r 5 200); rc=$?
eq "L3 stdout and rc = off" "$out|$rc" "$off_out|$off_rc"
eq "L3 GitHub calls = off" "$(n_gh)" "$off_gh"
eq "L3 PRR_SHADOW" "$(n_log 'PRR_SHADOW lane=pipeline-health key=o/r#5@comments:200')" 1
eq "L3 write-back" "$(n_put)" 1

# ── L3b shadow, the record is equal ────────────────────────────────────────
reset
out=$(IRR_LANE=pipeline-health IRR_STEP=shadow irr_list_comments o/r 5 200)
eq "L3b PRR_SHADOW" "$(n_log PRR_SHADOW)" 0
eq "L3b no PUT" "$(n_put)" 0
eq "L3b GitHub calls" "$(n_gh)" 1

# ── L4 off, and no IRR_LANE ────────────────────────────────────────────────
reset; direct=$(gh_rest_issue_comments o/r 5 200); rm -f "$T/gh.txt"
out=$(IRR_LANE=pipeline-health IRR_STEP=off irr_list_comments o/r 5 200)
eq "L4 off jobs calls" "$(n_jobs)" 0; eq "L4 off output" "$out" "$direct"; eq "L4 off GitHub calls" "$(n_gh)" 1
reset
out=$(IRR_LANE='' IRR_STEP=record irr_list_comments o/r 5 200)
eq "L4 no lane jobs calls" "$(n_jobs)" 0; eq "L4 no lane output" "$out" "$direct"

# ── L5 the jobs read fails: unknown, no write ──────────────────────────────
for step in shadow record; do
  reset; rm -f "$T/rec.json"
  out=$(IRR_LANE=pipeline-health IRR_STEP=$step irr_list_comments o/r 5 200)
  eq "L5 $step GitHub's answer" "$out" "$direct"
  eq "L5 $step no PUT" "$(n_put)" 0
  eq "L5 $step GitHub calls" "$(n_gh)" 1
  eq "L5 $step PRR_MISS unreadable" "$(n_log 'why=unreadable')" 1
done

# ── L6 record miss, GitHub fails ───────────────────────────────────────────
reset; rec no-backfill HOLD; : > "$T/gh-fail"
out=$(IRR_LANE=pipeline-health IRR_STEP=record irr_list_comments o/r 5 200); rc=$?
eq "L6 rc" "$rc" 75; eq "L6 stdout" "$out" ""; eq "L6 no PUT" "$(n_put)" 0

# ── L7 the cap ─────────────────────────────────────────────────────────────
reset; rec stale HOLD
jq -nc --arg a "$AT1" --arg b "$AT2" '[{id: 11, body: "x", created_at: $a, user: {login: "a", type: "User"}},
                                        {id: 12, body: "y", created_at: $b, user: {login: "a", type: "User"}}]' > "$T/gh-comments.json"
out=$(IRR_LANE=pipeline-health IRR_STEP=record irr_list_comments o/r 5 2)
eq "L7 a cut GitHub answer" "$(jq length <<<"$out")" 2
eq "L7 a cut GitHub answer is not written back" "$(n_put)" 0
reset
jq -nc --arg a1 "$AT1" --arg a2 "$AT2" --arg a3 "$AT3" '{
    row: {rev: 3, state: "open", title: "T", body: "b", labels: [], gh_updated_at: $a3},
    comments: [{comment_id: 11, author: "a", author_type: "User", gh_created_at: $a1, gh_updated_at: $a1, body: "one"},
               {comment_id: 12, author: "a", author_type: "User", gh_created_at: $a2, gh_updated_at: $a2, body: "two"},
               {comment_id: 13, author: "a", author_type: "User", gh_created_at: $a3, gh_updated_at: $a3, body: "three"}],
    why: null}' > "$T/rec.json"
out=$(IRR_LANE=pipeline-health IRR_STEP=record irr_list_comments o/r 5 2)
eq "L7 a record over max gives the oldest max" "$(jq -c '[.[].id]' <<<"$out")" '[11,12]'
eq "L7 record hit GitHub calls" "$(n_gh)" 0

# ── L8 the pipeline-health block ───────────────────────────────────────────
PH="$DIR/bin/pipeline-health.sh"
awk '/^PH_IRR_STEP=/{f=1} f{print} f && /^}$/{exit}' "$PH" > "$T/irblock.sh"
grep -q '^ph_issue_comments() {' "$T/irblock.sh" && ok || bad "L8 no 'PH_IRR_STEP=' .. ph_issue_comments block in bin/pipeline-health.sh"
mkdir -p "$H/bin/lib"
for L in bin/lib/issue-record-list.sh bin/lib/issue-record.sh bin/lib/prr-shadow.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null || bad "L8 setup: could not install $L"
done
ph() { # <env…> — run the block, then one ph_issue_comments read; prints the step
  env "$@" H="$H" T="$T" bash -c '
    gh_rest_issue_comments() { printf "LIST %s\n" "$2" >> "$T/gh.txt"; cat "$T/gh-comments.json"; }
    gh_rest() { printf "%s %s\n" "$1" "$2" >> "$T/gh.txt"; return 75; }
    _jobs_req() { printf "%s %s\n" "$1" "$2" >> "$T/jobs.txt"
      case "$1 $2" in "GET /api/issue-records?"*) cat "$T/rec.json" ;; "POST /api/issue-record-syncs/claim") echo "{\"due\":false}" ;; *) return 1 ;; esac; }
    . "$H/bin/lib/prr-shadow.sh"
    . "$T/irblock.sh"
    ph_issue_comments o/r 5 200 >/dev/null
    printf "%s" "$PH_IRR_STEP"' _ "$T/irblock.sh"
}
reset; got=$(ph GH_SOURCE_ISSUES=record)
eq "L8 record step" "$got" record; eq "L8 record GitHub calls" "$(n_gh)" 0; eq "L8 record jobs GET" "$(n_jobs 'GET /api/issue-records')" 1
reset; got=$(ph GH_SOURCE_ISSUES=off)
eq "L8 off step" "$got" off; eq "L8 off jobs calls" "$(n_jobs)" 0; eq "L8 off GitHub calls" "$(n_gh)" 1
reset; got=$(ph GH_SOURCE=off GH_SOURCE_LANE=pipeline-health GH_SOURCE_ISSUES=record)
eq "L8 lane GH_SOURCE off" "$got" off; eq "L8 lane off jobs calls" "$(n_jobs)" 0
reset; got=$(ph -u GH_SOURCE_ISSUES)
eq "L8 default" "$got" ""; eq "L8 default reads the record (shadow)" "$(n_jobs 'GET /api/issue-records')" 1; eq "L8 default GitHub calls" "$(n_gh)" 1
awk '/^# >>> stall alerts/{f=1;next} /^# <<< stall alerts/{exit} f' "$PH" > "$T/stall.sh"
eq "L8 the stall read goes through ph_issue_comments" "$(grep -c 'ph_issue_comments "\$SLUG" "\$N" 200' "$T/stall.sh")" 1
eq "L8 the stall block keeps its fallback" "$(grep -c 'command -v ph_issue_comments >/dev/null 2>&1 || ph_issue_comments()' "$T/stall.sh")" 1
eq "L8 no direct comment read left in the stall block" "$(grep -c 'gh_rest_issue_comments "\$SLUG"' "$T/stall.sh")" 0

# ── L9 the knob ────────────────────────────────────────────────────────────
K="$DIR/catalog/lanes.d/pipeline-health.knobs.d/GH_SOURCE_ISSUES.json"
eq "L9 knob" "$(jq -c '[.env, .default, .read_in]' "$K" 2>/dev/null)" '["GH_SOURCE_ISSUES","shadow","bin/pipeline-health.sh"]'

# ── L10 the fixture tick: 10 stale-HOLD threads ────────────────────────────
tick() { # <step> <why>
  reset; rec "$2" HOLD
  local i; for i in 1 2 3 4 5 6 7 8 9 10; do
    IRR_LANE=pipeline-health IRR_STEP=$1 irr_list_comments o/r "$i" 200 >/dev/null
  done
  n_gh
}
OFF=$(tick off null); SH=$(tick shadow null); RH=$(tick record null); RM=$(tick record no-backfill)
eq "L10 off" "$OFF" 10; eq "L10 shadow" "$SH" 10; eq "L10 record, all hits" "$RH" 0; eq "L10 record, all misses" "$RM" 10
echo "L10 fixture tick, 10 stale-HOLD threads: GitHub calls off=$OFF shadow=$SH record-hit=$RH record-miss=$RM"

echo "issue-record-list.bh-10199: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
