#!/bin/bash
# tests/lead-authority-client-approval.bh-9900-test.sh — BH-9900 (BH-9887 slice
# C1): la_decide treats a client-approval MERGE row on the EXACT head like the
# human MERGE of BH-9625. It clears the client-mode hold for that head only, and
# a lead or human BLOCK on the head still holds it.
# Driven on the real bin/lib/lead-authority.sh, which loads the real
# bin/lib/client-approval-verdict.sh from beside it, and the real
# catalog/lead-protected-paths.seed.tsv. The seams are stubbed in this shell:
# _jobs_req (the jobs worker: protected-path rows and GET /api/client-approvals),
# setting_get, gh_rest, vd_standing. 0 network calls.
#   L1  conductor, protected hit, approval on the head, standing lead MERGE -> rc 0
#   L1b the same with MERGE-WITH-NOTES standing -> rc 0
#   L2  approval row for ANOTHER head -> rc 1   L3 no row -> rc 1
#   L4  standing lead BLOCK + approval -> rc 1  L5 standing human BLOCK + approval -> rc 1
#   L6  nothing standing + approval, conductor -> rc 1
#   L7  source lead + approval (no standing check) -> rc 0
#   L8  the GET answers 500 / fails / _jobs_req undefined -> rc 1 (3 cases)
#   L8b a row for the head with source lead or verdict BLOCK -> rc 1
#   L9  mode lane + protected hit -> rc 0 and NO /api/client-approvals request
#   L10 client mode, no protected hit -> rc 0, no request; the lib is Bash 3.2 safe
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/lead-authority-client-approval.bh-9900-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

REPO=example-org/project-3
KEY=example-org.project-3
HEAD=aaaaaaaa11111111111111111111111111111111
OTHER=bbbbbbbb22222222222222222222222222222222
mkdir -p "$T/catalog" "$T/set" "$T/tmp"
cp "$DIR/catalog/lead-protected-paths.seed.tsv" "$T/catalog/"
export TMPDIR="$T/tmp"

# The worker: protected-path rows (none: the seed floor is the glob set) and the
# client-approval row in $T/approval (a JSON object, or absent = null).
# $T/ca-fail: "500" = a non-2xx answer (rc 1), "transport" = rc 1 too.
_jobs_req() {
  case "$2" in
    /api/lead-protected-paths*) printf '{"rows":[]}' ;;
    /api/client-approvals*)
      printf '%s %s\n' "$1" "$2" >> "$T/ca-calls"
      if [ -e "$T/ca-fail" ]; then return 1; fi
      if [ -r "$T/approval" ]; then printf '{"approval":%s}' "$(cat "$T/approval")"; else printf '{"approval":null}'; fi ;;
    *) return 1 ;;
  esac
}
setting_get() { [ -f "$T/set/$1" ] || return 2; cat "$T/set/$1"; }
gh_rest() {
  case "$2" in
    *"/files?"*"page=1") cat "$T/files.json" ;;
    *"/files?"*) echo '[]' ;;
    *) printf '{"head":{"sha":"%s"}}' "$HEAD" ;;
  esac
}
# $T/standing: "<WORD>\t<source>" or absent (nothing stands).
vd_standing() { [ -f "$T/standing" ] || return 1; printf '%s\t9\t2026-11-28T00:00:00Z\t-\t-\n' "$(cat "$T/standing")"; }

HARNESS="$T"
# shellcheck source=bin/lib/lead-authority.sh
. "$DIR/bin/lib/lead-authority.sh" || { echo "FAIL: the lib did not load"; exit 1; }

files() { local a="" f; for f in "$@"; do a="${a:+$a,}{\"filename\":\"$f\"}"; done; printf '[%s]' "$a" > "$T/files.json"; }
mode() { if [ -n "${1:-}" ]; then printf '%s' "$1" > "$T/set/lead_authority_mode.$KEY"; else rm -f "$T/set/lead_authority_mode.$KEY"; fi; }
approve() { # approve <head> [source] [verdict]
  jq -nc --arg h "$1" --arg s "${2:-client-approval}" --arg v "${3:-MERGE}" \
    '{id:41, repo:"example-org/project-3", pr:7, head_sha:$h, verdict:$v, source:$s, reviewer:"Dana",
      note:"approved by Dana: https://board.example/approvals/1", auth:"board-confirmed"}' > "$T/approval"
}
stand() { if [ -n "${1:-}" ]; then printf '%s\t%s' "$1" "$2" > "$T/standing"; else rm -f "$T/standing"; fi; }
reset() { rm -f "$T/approval" "$T/standing" "$T/ca-calls" "$T/ca-fail"; mode client; files src/app/member/x.tsx; }
calls() { if [ -r "$T/ca-calls" ]; then wc -l < "$T/ca-calls" | tr -d ' '; else echo 0; fi; }
# decide <source> — in THIS shell (no subshell), so the call log is real.
decide() { local rc=0; la_memo_reset; la_decide "$REPO" 7 "$HEAD" "${1:-conductor}" || rc=$?; R="rc=$rc hit=${LA_PROTECTED_HIT:-} reason=$LA_REASON"; }

# L1
reset; approve "$HEAD"; stand MERGE lead
decide conductor
case "$R" in "rc=0 hit=1 reason=the client approved ${HEAD:0:12} on the board (Dana); touches member-facing paths: src/app/member/x.tsx") ok ;;
  *) bad "L1 a client-approval MERGE on the head with a lead MERGE standing clears the hold: $R" ;; esac
[ "$(calls)" = 1 ] && ok || bad "L1 one GET /api/client-approvals (got $(calls))"
grep -q "^GET /api/client-approvals?repo=$REPO&pr=7&head=$HEAD\$" "$T/ca-calls" 2>/dev/null && ok || bad "L1 the GET names repo, pr and head ($(cat "$T/ca-calls" 2>/dev/null))"
[ "$LA_PROTECTED_PATHS" = src/app/member/x.tsx ] && ok || bad "L1 LA_PROTECTED_PATHS kept ($LA_PROTECTED_PATHS)"
# L1b
reset; approve "$HEAD"; stand MERGE-WITH-NOTES lead
decide conductor; case "$R" in rc=0\ hit=1*) ok ;; *) bad "L1b MERGE-WITH-NOTES standing clears: $R" ;; esac

# L2
reset; approve "$OTHER"; stand MERGE lead
decide conductor; case "$R" in rc=1\ hit=1*withheld*) ok ;; *) bad "L2 an approval of another head must not clear: $R" ;; esac
# L3
reset; stand MERGE lead
decide conductor; case "$R" in rc=1\ hit=1*withheld*) ok ;; *) bad "L3 no approval row holds: $R" ;; esac
# L4
reset; approve "$HEAD"; stand BLOCK lead
decide conductor; case "$R" in rc=1*) ok ;; *) bad "L4 a standing lead BLOCK still holds: $R" ;; esac
# L5
reset; approve "$HEAD"; stand BLOCK human
decide conductor; case "$R" in rc=1*) ok ;; *) bad "L5 a standing human BLOCK still holds: $R" ;; esac
# L6
reset; approve "$HEAD"
decide conductor; case "$R" in rc=1*) ok ;; *) bad "L6 nothing standing holds for the conductor: $R" ;; esac

# L7
reset; approve "$HEAD"
decide lead; case "$R" in "rc=0 hit=1 reason=the client approved ${HEAD:0:12} on the board (Dana);"*) ok ;; *) bad "L7 source lead with the approval clears: $R" ;; esac
reset
decide lead; case "$R" in rc=1\ hit=1*) ok ;; *) bad "L7b source lead with no approval holds: $R" ;; esac

# L8
reset; approve "$HEAD"; stand MERGE lead; : > "$T/ca-fail"
decide conductor; case "$R" in rc=1*) ok ;; *) bad "L8a a failed GET holds (fail closed): $R" ;; esac
reset; approve "$HEAD"; stand MERGE lead
_jobs_req_saved=$(declare -f _jobs_req)
_jobs_req() {
  case "$2" in
    /api/lead-protected-paths*) printf '{"rows":[]}' ;;
    /api/client-approvals*) printf '%s %s\n' "$1" "$2" >> "$T/ca-calls"; printf 'not json' ;;
  esac
}
decide conductor; case "$R" in rc=1*) ok ;; *) bad "L8b an answer that is not JSON holds: $R" ;; esac
eval "$_jobs_req_saved"
# L8c: no jobs client at all. The protected-path rows come from the cache the
# earlier decisions wrote, so la_decide still reaches the client-mode branch.
reset; approve "$HEAD"; stand MERGE lead
_jobs_req_saved=$(declare -f _jobs_req); unset -f _jobs_req
decide conductor; case "$R" in rc=1\ hit=1*) ok ;; *) bad "L8c no _jobs_req holds: $R" ;; esac
eval "$_jobs_req_saved"
# L8d: a row on the head that is not a client-approval MERGE.
reset; approve "$HEAD" lead MERGE; stand MERGE lead
decide conductor; case "$R" in rc=1*) ok ;; *) bad "L8d a source=lead row from the client-approvals answer does not clear: $R" ;; esac
reset; approve "$HEAD" client-approval BLOCK; stand MERGE lead
decide conductor; case "$R" in rc=1*) ok ;; *) bad "L8e a client-approval BLOCK row does not clear: $R" ;; esac

# L9
reset; mode ""; approve "$HEAD"; stand MERGE lead
decide conductor; case "$R" in "rc=0 hit=1 reason=touches protected paths: src/app/member/x.tsx; cleared to merge on the lead verdict (lead_authority_mode=lane)") ok ;; *) bad "L9 lane reports as before: $R" ;; esac
[ "$(calls)" = 0 ] && ok || bad "L9 lane mode asks no client approval (calls $(calls))"
# L10
reset; approve "$HEAD"; files src/app/backstage/x.tsx
decide conductor; [ "$R" = "rc=0 hit= reason=no protected path" ] && ok || bad "L10 no protected hit: $R"
[ "$(calls)" = 0 ] && ok || bad "L10 no protected hit asks no client approval (calls $(calls))"
# source human returns before any read (unchanged).
reset
decide human; [ "$R" = "rc=0 hit= reason=a human verdict" ] && ok || bad "L10b source human unchanged: $R"
[ "$(calls)" = 0 ] && ok || bad "L10b source human makes no request"

LIB="$DIR/bin/lib/client-approval-verdict.sh"
if [ -r "$LIB" ]; then
  bash -n "$LIB" && ok || bad "L10c bash -n $LIB"
  grep -nE 'declare -A|mapfile|readarray|,,\}|\^\^\}' "$LIB" && bad "L10c the lib is not Bash 3.2 safe" || ok
else
  bad "L10c $LIB is missing"
fi

echo "lead-authority-client-approval: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
