#!/bin/bash
# tests/issue-record-readers.bh-11177-test.sh — BH-11177 (rest of BH-10199 /
# BH-11117): the last three PR comment readers on the issue record, and the
# shadow compare line of irr_list_comments.
#
#   C1  irr_list_comments, step shadow: 1 `IRR_COMPARE ... same=1` line when
#       the record equals GitHub, `same=0` when it differs; steps off and
#       record write no such line
#   L1-L6 lp_evidence (bin/lib/live-probes.sh) through lr_issue_comments
#       (bin/lib/lead-review/libs.d/202612010130-bh-11177-issue-record.sh):
#       off = the old answer and 1 GitHub read; shadow = the same GitHub reads
#       and answer, 1 compare line; record with a READY record = 0 GitHub
#       reads and the App's comment; record with no backfill = 1 GitHub read
#       and 1 PUT; a person's copy of the marker, an App report for another
#       head and the marker on line 2 are never evidence; no seam = the old
#       5-page loop; a failed GitHub read = the "could not be read" line
#   Q1-Q7 cqg_head_verdict / cqg_comments (bin/lib/console-qa-gate.sh): off,
#       shadow and record give the same PASS (the record has no
#       author_association, so the console QA gate stays at step shadow);
#       no backfill writes back; 1000 items through the seam fall back to the
#       old loop; 2000 items are not a whole read (rc 75); GitHub rc 75 = rc 75
#   U1-U5 the unblock review collector (bin/lib/unblock/collectors/review.sh):
#       _ucr_cm_gh off / shadow / record (calls.rest counts GitHub answers;
#       read only: no sync claim, no PUT), GitHub rc 75, the lane's GH_SOURCE
#       off; and the real unblock_collect_review: the findings-comment test
#       (fc) is the same in off and record, and record reads 0 comment pages
#   K1  the knob files: GH_SOURCE_ISSUES default shadow (unblock, lead-review)
#
# No vendor is called (BH-7563): gh_rest is a local stub that answers fixture
# JSON and logs each call; the jobs worker is a stub _jobs_req; gh is a stub
# that fails. Fixture times only; no sleep.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/issue-record-readers.bh-11177-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

S="$T/h"; mkdir -p "$S/logs" "$S/state" "$T/fakebin" "$T/tmp"
# H is the code root the lead-review libs.d fragment sources from (bin/lead-review.sh's
# H); HARNESS is the state root every log line goes to.
export H="$REPO" HARNESS="$S" TMPDIR="$T/tmp"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/ghcli.txt"\nexit 1\n' "$T" > "$T/fakebin/gh"
chmod +x "$T/fakebin/gh"; export PATH="$T/fakebin:$PATH"
unset GH_SOURCE GH_SOURCE_LANE GH_SOURCE_ISSUES IRR_LANE IRR_STEP

FRAG="$REPO/bin/lib/lead-review/libs.d/202612010130-bh-11177-issue-record.sh"
HD=$(printf '%040x' 11177); OTHER=$(printf '%040x' 10199)

# The real transport lib first (lead-review and unblock load it before these
# readers); its gh_rest is then replaced by the stub below.
# shellcheck source=bin/lib/gh-rest.sh
. "$REPO/bin/lib/gh-rest.sh" || exit 1
# THE GITHUB STUB. Pages of 100 from $T/gh-comments.json, for the old loops'
# `?per_page=100&page=P` and for _gh_rest_list's `-F page=P`. $T/gh-fail = rc 75.
gh_rest() {
  local p="${2:-}" pg=1 a
  printf '%s\n' "$*" >> "$T/gh.txt"
  [ -f "$T/gh-fail" ] && { GH_REST_STATUS=502; return 75; }
  for a in "$@"; do case "$a" in page=*) pg=${a#page=} ;; esac; done
  case "$p" in *\&page=*) pg=${p##*&page=}; pg=${pg%%&*} ;; esac
  GH_REST_STATUS=200
  case "$p" in
    repos/o/r/issues/5/comments*) jq -c --argjson p "$pg" '.[(($p - 1) * 100):($p * 100)]' "$T/gh-comments.json" ;;
    repos/o/r/issues/5) echo '{"number":5,"state":"open","title":"T","body":"b","labels":[],"updated_at":"2026-11-27T05:00:00Z","pull_request":{}}' ;;
    repos/o/r/pulls\?state=open*) jq -nc --arg h "$HD" '[{number: 5, state: "open", draft: false, head: {sha: $h, ref: "ticket/bh-77"}, labels: []}]' ;;
    search/issues*) echo '{"total_count":0,"incomplete_results":false,"items":[]}' ;;
    repos/o/r/pulls/5/reviews*) echo '[]' ;;
    *) GH_REST_STATUS=404; return 44 ;;
  esac
}
# THE JOBS STUB. $T/rec.json answers the issue-record GET (absent = a failed read).
_jobs_req() {
  printf '%s %s\n' "$1" "$2" >> "$T/jobs.txt"
  case "$1 $2" in
    "GET /api/issue-records?"*) [ -f "$T/rec.json" ] && { cat "$T/rec.json"; return 0; }; return 1 ;;
    "PUT /api/issue-records") printf '%s\n' "$3" >> "$T/put.json"; echo '{"applied":true,"rev":9}'; return 0 ;;
    "POST /api/issue-record-syncs/claim") echo '{"due":false}'; return 0 ;;
    "GET /api/lead-reviews?"*) echo '{"requests":[],"truncated":false}'; return 0 ;;
    "GET /api/verdicts?"*head=*)
      jq -nc '{standing: {verdict: "BLOCK", source: "lead", note: "lead-job:job-5", id: 105, created_at: "2026-11-25T10:00:00Z"}}'; return 0 ;;
    "GET /api/jobs/job-5/artifacts")
      jq -nc '{artifacts: [{artifact_kind: "lead_review_report", detail: ({body: "## Review\n- [BLOCK wrong-data] a value is wrong\n", truncated: false} | tojson)}]}'; return 0 ;;
  esac
  return 1
}

AT='2026-11-27T04:00:00Z'
# cm <id> <login> <type> <association> <body> — one REST comment (GitHub's shape).
cm() { jq -nc --argjson i "$1" --arg l "$2" --arg t "$3" --arg as "$4" --arg b "$5" --arg a "$AT" \
  '{id: $i, body: $b, created_at: $a, updated_at: $a, html_url: "https://github.com/o/r/pull/5#issuecomment-\($i)",
    author_association: $as, user: {login: $l, type: $t}}'; }
# thread <comment-json>... — GitHub's comment list.
thread() { printf '%s\n' "$@" | jq -sc . > "$T/gh-comments.json"; }
# rec <why|null> — the worker's GET answer for the same thread, in the shape
# src/routes/issue-records.js answers (row, comments of COMMENTS_SQL, why, sync).
rec() {
  jq -c --arg w "$1" --arg a "$AT" '{
    row: {rev: 3, state: "open", title: "T", body: "b", labels: [], gh_updated_at: $a},
    comments: [.[] | {comment_id: .id, author: .user.login, author_type: .user.type, gh_created_at: .created_at,
                      gh_updated_at: .updated_at, body, truncated: 0}],
    why: (if $w == "null" then null else $w end), sync: {synced_at: $a, mark: $a, age_s: 10}}' "$T/gh-comments.json" > "$T/rec.json"
}
reset() { rm -f "$T"/gh.txt "$T"/jobs.txt "$T"/put.json "$T"/gh-fail "$T"/ghcli.txt "$S/logs/prr-shadow.log"
  scratch_rm "$S/state/issue-record-claim"; }
cnt()     { if [ -f "$2" ]; then grep -cF -- "$1" "$2"; else echo 0; fi; }
n_ghc()   { cnt 'issues/5/comments' "$T/gh.txt"; }
n_put()   { cnt '' "$T/put.json"; }
n_cmp()   { cnt "${1:-IRR_COMPARE}" "$S/logs/prr-shadow.log"; }

# shellcheck source=bin/lib/live-probes.sh
. "$REPO/bin/lib/live-probes.sh" || exit 1
# shellcheck source=bin/lib/console-qa-gate.sh
. "$REPO/bin/lib/console-qa-gate.sh" || exit 1
if [ -r "$FRAG" ]; then
  # shellcheck source=bin/lib/lead-review/libs.d/202612010130-bh-11177-issue-record.sh
  . "$FRAG"; ok
else
  bad "setup: the lead-review seam fragment $FRAG is missing"
fi
declare -F lr_issue_comments >/dev/null && ok || bad "setup: lr_issue_comments is not defined after the fragment loads"
declare -F irr_list_comments >/dev/null || { . "$REPO/bin/lib/prr-shadow.sh"; . "$REPO/bin/lib/issue-record-list.sh"; } || exit 1

# ── C1 the compare line of irr_list_comments ───────────────────────────────
thread "$(cm 11 operator User MEMBER hello)"
reset; rec null
IRR_LANE=lead-review IRR_STEP=shadow irr_list_comments o/r 5 200 >/dev/null
eq "C1 shadow equal: 1 compare line" "$(n_cmp 'IRR_COMPARE lane=lead-review key=o/r#5@comments:200 same=1')" 1
eq "C1 shadow equal: the line has the documented form" \
  "$(grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z IRR_COMPARE lane=[a-z0-9-]+ key=[^ ]+ same=[01]$' "$S/logs/prr-shadow.log" 2>/dev/null)" 1
eq "C1 shadow equal: 0 PRR_SHADOW" "$(n_cmp PRR_SHADOW)" 0
reset; jq -c '.comments[0].body = "changed"' "$T/rec.json" > "$T/rec.n" && mv "$T/rec.n" "$T/rec.json"
IRR_LANE=lead-review IRR_STEP=shadow irr_list_comments o/r 5 200 >/dev/null
eq "C1 shadow differs: 1 same=0 line" "$(n_cmp 'IRR_COMPARE lane=lead-review key=o/r#5@comments:200 same=0')" 1
eq "C1 shadow differs: 1 PRR_SHADOW" "$(n_cmp 'PRR_SHADOW lane=lead-review key=o/r#5@comments:200')" 1
for st in off record; do
  reset; rec null
  IRR_LANE=lead-review IRR_STEP=$st irr_list_comments o/r 5 200 >/dev/null
  eq "C1 $st: 0 compare lines" "$(n_cmp)" 0
done
reset; rec no-backfill
IRR_LANE=lead-review IRR_STEP=shadow irr_list_comments o/r 5 200 >/dev/null
eq "C1 shadow, a record miss: no compare was made, 0 lines" "$(n_cmp)" 0

# ── L lp_evidence ──────────────────────────────────────────────────────────
APP="${LIVE_PROBES_APP}[bot]"
thread "$(cm 11 operator User MEMBER "<!-- live-probes:$HD -->
a person copies the marker")" \
  "$(cm 12 "$APP" Bot NONE "<!-- live-probes:$OTHER -->
REPORT-OTHER-HEAD")" \
  "$(cm 13 "$APP" Bot NONE "<!-- live-probes:$HD -->
REPORT-OK")" \
  "$(cm 14 "$APP" Bot NONE "intro
<!-- live-probes:$HD -->")"
# The old 5-page loop, with no seam: the reference answer (L5).
reset; rec null
base=$( unset -f lr_issue_comments; lp_evidence o/r 5 "$HD" )
grep -q 'per_page=100&page=1' "$T/gh.txt" && ok || bad "L5 no seam: the old loop reads ?per_page=100&page=1: $(cat "$T/gh.txt")"
eq "L5 no seam: 0 jobs calls" "$(cnt '' "$T/jobs.txt")" 0
eq "L5 the reference answer is the App's report for this head" "$base" "<!-- live-probes:$HD -->
REPORT-OK"

reset; rec null
out=$(GH_SOURCE_ISSUES=off lp_evidence o/r 5 "$HD")
eq "L1 off: the old answer" "$out" "$base"
eq "L1 off: 1 GitHub read" "$(n_ghc)" 1
eq "L1 off: 0 jobs calls" "$(cnt '' "$T/jobs.txt")" 0

reset; rec null
out=$(GH_SOURCE_ISSUES=shadow lp_evidence o/r 5 "$HD")
eq "L2 shadow: the old answer" "$out" "$base"
eq "L2 shadow: 1 GitHub read" "$(n_ghc)" 1
eq "L2 shadow: 1 compare line" "$(n_cmp 'IRR_COMPARE lane=lead-review key=o/r#5@comments:500 same=1')" 1
reset; rec null
out=$(lp_evidence o/r 5 "$HD")
eq "L2 no knob value (the default shadow): 1 compare line" "$(n_cmp 'IRR_COMPARE lane=lead-review')" 1

reset; rec null
out=$(GH_SOURCE_ISSUES=record lp_evidence o/r 5 "$HD")
eq "L3 record, READY: 0 GitHub reads" "$(n_ghc)" 0
eq "L3 record, READY: the App's report" "$out" "$base"
eq "L3 record: 0 compare lines" "$(n_cmp)" 0

reset; rec no-backfill
out=$(GH_SOURCE_ISSUES=record lp_evidence o/r 5 "$HD")
eq "L4 record, no backfill: 1 GitHub read" "$(n_ghc)" 1
eq "L4 record, no backfill: 1 PUT" "$(n_put)" 1
eq "L4 record, no backfill: GitHub's answer" "$out" "$base"
# Only the decoys: no evidence, in every step.
thread "$(cm 11 operator User MEMBER "<!-- live-probes:$HD -->
a person copies the marker")" \
  "$(cm 12 "$APP" Bot NONE "<!-- live-probes:$OTHER -->
REPORT-OTHER-HEAD")" \
  "$(cm 14 "$APP" Bot NONE "intro
<!-- live-probes:$HD -->")"
for st in off shadow record; do
  reset; rec null
  out=$(GH_SOURCE_ISSUES=$st lp_evidence o/r 5 "$HD")
  eq "L4 $st: a decoy is never evidence" "$out" "(no live-probe comment by the harness App $LIVE_PROBES_APP for ${HD:0:12} on this PR)"
done
reset; rec null; : > "$T/gh-fail"
out=$(GH_SOURCE_ISSUES=shadow lp_evidence o/r 5 "$HD")
eq "L6 shadow, GitHub fails: the could-not-read line" "$out" "(no live-probe evidence: the PR comments could not be read, HTTP 502)"

# ── Q the console QA gate ──────────────────────────────────────────────────
URL="https://github.com/o/r/pull/5#issuecomment-21"
thread "$(cm 21 operator User MEMBER "QA: PASS for head $HD
QA COVERAGE: screens=2 shots=3")"
reset; rec null
qbase=$( unset -f lr_issue_comments; cqg_head_verdict o/r 5 "$HD" )
eq "Q7 no seam: the old loop's verdict" "$qbase" "PASS $URL"
grep -q 'per_page=100&page=1' "$T/gh.txt" && ok || bad "Q7 no seam: the old loop reads ?per_page=100&page=1"
reset; rec null
eq "Q1 off: PASS" "$(GH_SOURCE_ISSUES=off cqg_head_verdict o/r 5 "$HD")" "$qbase"
eq "Q1 off: 1 GitHub read" "$(n_ghc)" 1
eq "Q1 off: 0 jobs calls" "$(cnt '' "$T/jobs.txt")" 0
reset; rec null
eq "Q2 shadow: PASS" "$(GH_SOURCE_ISSUES=shadow cqg_head_verdict o/r 5 "$HD")" "$qbase"
eq "Q2 shadow: 1 GitHub read" "$(n_ghc)" 1
eq "Q2 shadow: 1 compare line" "$(n_cmp 'IRR_COMPARE lane=lead-review key=o/r#5@comments:1000 same=1')" 1
# The record holds no author_association: a record answer would turn a
# person's PASS into MISSING. Step record stays shadow for this reader.
reset; rec null
eq "Q3 record: still the person's PASS" "$(GH_SOURCE_ISSUES=record cqg_head_verdict o/r 5 "$HD")" "$qbase"
eq "Q3 record: GitHub decides (1 read)" "$(n_ghc)" 1
eq "Q3 record: 1 compare line (step shadow)" "$(n_cmp 'IRR_COMPARE lane=lead-review key=o/r#5@comments:1000')" 1
reset; rec no-backfill
eq "Q4 no backfill: PASS" "$(GH_SOURCE_ISSUES=shadow cqg_head_verdict o/r 5 "$HD")" "$qbase"
eq "Q4 no backfill: 1 write-back PUT" "$(n_put)" 1
reset; rec null; : > "$T/gh-fail"
rc=0; GH_SOURCE_ISSUES=shadow cqg_comments o/r 5 "$T/q6.json" || rc=$?
eq "Q6 GitHub rc 75: rc 75" "$rc" 75
case "$(GH_SOURCE_ISSUES=shadow cqg_head_verdict o/r 5 "$HD")" in "COULD NOT READ: "*) ok ;; *) bad "Q6 GitHub rc 75: a COULD NOT READ verdict" ;; esac
# The 10-page pager stop (1000 rows): an answer at it falls back to the old loop.
jq -nc --arg a "$AT" '[range(1; 1001) | {id: ., body: "c", created_at: $a, updated_at: $a, author_association: "NONE", user: {login: "x", type: "User"}}]' > "$T/gh-comments.json"
reset; rm -f "$T/rec.json"
rc=0; GH_SOURCE_ISSUES=shadow cqg_comments o/r 5 "$T/q5.json" || rc=$?
eq "Q5 1000 items: a whole read" "$rc|$(jq length "$T/q5.json")" "0|1000"
grep -q 'per_page=100&page=11' "$T/gh.txt" && ok || bad "Q5 1000 items: the old loop reads page 11 to prove the end"
jq -nc --arg a "$AT" '[range(1; 2001) | {id: ., body: "c", created_at: $a, updated_at: $a, author_association: "NONE", user: {login: "x", type: "User"}}]' > "$T/gh-comments.json"
reset
rc=0; GH_SOURCE_ISSUES=shadow cqg_comments o/r 5 "$T/q5.json" || rc=$?
eq "Q5 2000 items: not a whole read" "$rc" 75
jq -nc --arg a "$AT" '[range(1; 1000) | {id: ., body: "c", created_at: $a, updated_at: $a, author_association: "NONE", user: {login: "x", type: "User"}}]' > "$T/gh-comments.json"
reset
rc=0; GH_SOURCE_ISSUES=shadow cqg_comments o/r 5 "$T/q5.json" || rc=$?
eq "Q5 999 items: a whole read in the seam's one list read" "$rc|$(jq length "$T/q5.json")|$(cnt 'per_page=100&page=' "$T/gh.txt")" "0|999|0"

# ── U the unblock review collector ─────────────────────────────────────────
# shellcheck source=bin/lib/unblock/collectors/review.sh
. "$REPO/bin/lib/unblock/collectors/review.sh" || exit 1
declare -F _ucr_cm_gh >/dev/null && ok || bad "U setup: _ucr_cm_gh is not defined by the review collector"
UT="$T/u"; mkdir -p "$UT"
thread "$(cm 31 operator User MEMBER "a note")" "$(cm 32 lead Bot NONE "plain")"
_ucr_irr_load
ucm() { # <GH_SOURCE> <GH_SOURCE_ISSUES> — one _ucr_cm_gh read into $UT/cm.json; prints rc
  local rc=0; : > "$UT/calls.rest"; : > "$UT/calls.worker"; rm -f "$UT/cm.json"
  GH_SOURCE="$1" GH_SOURCE_ISSUES="$2" _ucr_cm_gh "$UT" "$UT/cm.json" o/r 5 || rc=$?
  echo "$rc"
}
reset; rec null
eq "U1 off: rc 0" "$(ucm shadow off)" 0
U1=$(jq -c '[.[].body]' "$UT/cm.json"); eq "U1 off: the bodies" "$U1" '["a note","plain"]'
eq "U1 off: calls.rest r, calls.worker none" "$(tr -d '\n' < "$UT/calls.rest")|$(tr -d '\n' < "$UT/calls.worker")" "r|"
eq "U1 off: 1 GitHub read, the same request as shadow" "$(cnt 'issues/5/comments -F per_page=100 -F page=1' "$T/gh.txt")" 1
eq "U1 off: 0 jobs calls" "$(cnt '' "$T/jobs.txt")" 0
reset; rec null
eq "U2 shadow: rc 0" "$(ucm shadow shadow)" 0
eq "U2 shadow: the same bodies" "$(jq -c '[.[].body]' "$UT/cm.json")" "$U1"
eq "U2 shadow: calls.rest r, calls.worker none" "$(tr -d '\n' < "$UT/calls.rest")|$(tr -d '\n' < "$UT/calls.worker")" "r|"
eq "U2 shadow: read only, no sync claim and no PUT" "$(cnt 'issue-record-syncs' "$T/jobs.txt")|$(n_put)" "0|0"
eq "U2 shadow: 1 GitHub read, the request off makes" "$(cnt 'issues/5/comments -F per_page=100 -F page=1' "$T/gh.txt")|$(n_ghc)" "1|1"
eq "U2 shadow: 1 compare line" "$(n_cmp 'IRR_COMPARE lane=unblock key=o/r#5@comments:100 same=1')" 1
reset; rec null
eq "U3 record: rc 0" "$(ucm shadow record)" 0
eq "U3 record: the same bodies" "$(jq -c '[.[].body]' "$UT/cm.json")" "$U1"
eq "U3 record: calls.rest none, calls.worker none" "$(tr -d '\n' < "$UT/calls.rest")|$(tr -d '\n' < "$UT/calls.worker")" "|"
eq "U3 record: 0 GitHub reads" "$(n_ghc)" 0
reset; rec no-backfill
eq "U3 record miss: rc 0" "$(ucm shadow record)" 0
eq "U3 record miss: 1 GitHub read, calls.rest r, no PUT and no sync claim" "$(n_ghc)|$(tr -d '\n' < "$UT/calls.rest")|$(n_put)|$(cnt 'issue-record-syncs' "$T/jobs.txt")" "1|r|0|0"
reset; rec null
eq "U3 the lane's GH_SOURCE off: rc 0" "$(ucm off record)" 0
eq "U3 the lane's GH_SOURCE off: GitHub only, 0 jobs calls" "$(n_ghc)|$(cnt '' "$T/jobs.txt")" "1|0"
reset; rec null
U3NL=$( unset -f irr_list_comments; ucm shadow record )
eq "U3 no issue-record lib: the old one-page read" "$U3NL|$(cnt 'issues/5/comments?per_page=100' "$T/gh.txt")|$(cnt '' "$T/jobs.txt")" "0|1|0"
reset; rec null; : > "$T/gh-fail"
[ "$(ucm shadow shadow)" != 0 ] && ok || bad "U4 shadow, GitHub rc 75: rc not 0"
reset; rec null; : > "$T/gh-fail"
[ "$(ucm shadow off)" != 0 ] && ok || bad "U4 off, GitHub rc 75: rc not 0"

# U5 the real collector: lead BLOCK on PR 5; the comments read gives fc.
coll() { # <GH_SOURCE_ISSUES> — the review collector's records for o/r
  GH_SOURCE=shadow GH_SOURCE_ISSUES="$1" UNBLOCK_NOW=1795000000 unblock_collect_review --project p --repo o/r 2>/dev/null
}
reset; rec null
O_OFF=$(coll off)
eq "U5 off: 1 comment read" "$(n_ghc)" 1
eq "U5 off: fc false" "$(jq -r 'select(.kind == "lead-block-unrouted") | .findings_comment_on_head' <<<"$O_OFF")" false
reset; rec null
O_REC=$(coll record)
eq "U5 record: 0 comment reads" "$(n_ghc)" 0
eq "U5 record: the same record" "$(jq -cS 'select(.kind == "lead-block-unrouted") | {pr, head, findings_comment_on_head, unknown}' <<<"$O_REC")" \
  "$(jq -cS 'select(.kind == "lead-block-unrouted") | {pr, head, findings_comment_on_head, unknown}' <<<"$O_OFF")"
# A findings comment on the head: fc true, so no record, in both steps.
thread "$(cm 31 operator User MEMBER "a note")" "$(cm 33 lead Bot NONE "<!-- review-verdict:block $HD -->")"
for st in off record; do
  reset; rec null
  eq "U5 $st: a findings comment on the head routes it (no record)" "$(coll "$st" | jq -c 'select(.kind == "lead-block-unrouted")' | wc -l | tr -d ' ')" 0
done

# ── K1 the knob files ──────────────────────────────────────────────────────
for l in unblock lead-review; do
  f="$REPO/catalog/lanes.d/$l.knobs.d/GH_SOURCE_ISSUES.json"
  eq "K1 $l GH_SOURCE_ISSUES default" "$(jq -r '.default' "$f" 2>/dev/null)" shadow
done

eq "B 0 gh CLI calls" "$(cnt '' "$T/ghcli.txt")" 0
echo "issue-record-readers.bh-11177: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
