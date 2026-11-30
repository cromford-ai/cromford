#!/bin/bash
# tests/mc-queue-clear.bh-8935-test.sh — BH-8935: no PR reaches merge-queue
# with no verdict row of any kind, or with an open pre-review self-check
# refusal (BH-5798) on its head. One decider, qc_decide (bin/lib/queue-clear.sh),
# used by the conductor's READY hold (bin/merge-conductor.d/bh-8935-queue-clear.sh)
# and by mc_enqueue_mergify / mc_requeue_mergify (bin/lib/mc/queue.sh).
#
# The case: example-org/project-6 #3531, 2026-11-02. The ledger had no row
# (rc 2), the record had no verdict, no lead row stood, and the conductor's own
# re-review alone let the READY arm label the PR at 08:01:10Z. 44 s later the
# self-check refused the body on that head.
#
# Part A (sourced libs, seams stubbed):
#   P1-P11  psc_refusal_open (bin/lib/psc-refusal-mark.sh)
#   R1      the real lgsc_hold writes a comment the real qc_decide reads open
#   D1-D19  qc_decide
#   G1-G11  mc_queue_clear_hold (the conductor READY hold)
# Part B (the real bin/lib/merge-conductor-lib.sh, so the real queue functions):
#   E1-E9   mc_enqueue_mergify, mc_requeue_mergify, mc_enqueue
#   X1-X4   the train and console exemptions
# Part C (static): O1 the shipped call site, V1 no vendor host.
# 0 network calls: a fake gh and a fake curl are first on PATH and log every
# call; job_verdict, vd_standing and gh_rest are stubs.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-queue-clear.bh-8935-test.sh   (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-queue-clear: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }
unset GH_TOKEN GH_ADMIN_TOKEN _GHAA_DEFAULT_TOK HARNESS_ENV_DIR PR_SELF_CHECK MC_QC_EXEMPT QC_OK JOBS_URL HARNESS_SECRET

MARK="$DIR/bin/lib/psc-refusal-mark.sh"
QC="$DIR/bin/lib/queue-clear.sh"
FRAG="$DIR/bin/merge-conductor.d/bh-8935-queue-clear.sh"
for SRC in "$MARK" "$QC" "$FRAG"; do
  [ -r "$SRC" ] && ok || bad "missing $SRC"
done

H1=$(printf 'a%.0s' $(seq 40)); H2=$(printf 'b%.0s' $(seq 40))
SLUG=example-org/qc-test
export VERDICT_WINDOW_LINES=40

# The fake vendors: every call is logged, nothing leaves the box.
mkdir -p "$T/bin"
cat > "$T/bin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "\${QC_GHLOG:-$T/gh-bin.log}"
printf '%s\n' "\$*" >> "$T/vendor-gh.log"
echo '{}'
exit 0
EOF
cat > "$T/bin/curl" <<EOF
#!/bin/bash
for a in "\$@"; do case "\$a" in http*) printf '%s\n' "\$a" >> "$T/vendor-curl.log" ;; esac; done
exit 7
EOF
chmod +x "$T/bin/gh" "$T/bin/curl"
export PATH="$T/bin:$PATH"

# refbody <head> <cksum|-> [rule lines...] — a refusal comment as lgsc_hold
# writes it (cksum - = a legacy comment, posted before the marker existed).
refbody() {
  local h="$1" ck="$2"; shift 2
  local rules; rules=$(printf -- '- %s\n' "${@:-builder-rules.TK-749 R1: claim refuted}")
  printf 'The pre-review self-check (`bin/pr-self-check.sh`, BH-5798) refused this PR body on head `%s`, so no lead review is requested yet:\n\n%s\n\nFix the body (or the branch) and the next tick checks again. After 30 minutes the lead review is requested anyway, with these findings in its notes.\n' "${h:0:12}" "$rules"
  [ "$ck" = - ] || printf '\n<!-- pr-self-check-refused head=%s body-cksum=%s -->\n' "$h" "$ck"
}
# comments <out> <created_at> <body> [<created_at> <body>]... — a comments array
comments() {
  local out="$1"; shift
  local acc='[]' c b
  while [ $# -ge 2 ]; do
    c="$1"; b="$2"; shift 2
    acc=$(jq -c --arg c "$c" --arg b "$b" '. + [{user:{login:"cromford[bot]"},created_at:$c,body:$b}]' <<<"$acc")
  done
  printf '%s\n' "$acc" > "$out"
}
BODY_TEXT="Closes #12. The PR body."
BODY_CK=$(printf '%s\n' "$BODY_TEXT" | cksum | cut -d' ' -f1)

# ============================================================================
# Part A — the libs and the hold fragment, sourced, seams stubbed.
# ============================================================================
(
  A="$T/a"; FX="$A/fx"; mkdir -p "$A/h/bin" "$FX"
  export HARNESS="$A/h"; H="$A/h"; MC_H="$A/h"
  cat > "$A/h/bin/lead-verdict.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$FX/requests"
rc=\$(cat "$FX/req-rc" 2>/dev/null || echo 0)
[ "\$rc" = 0 ] && echo "requested lead review #7 on \$2#\$3 @ \${4:0:12} (queued)"
[ "\$rc" = 0 ] || echo "lead-verdict: request refused: HTTP 503" >&2
exit "\$rc"
EOF
  chmod +x "$A/h/bin/lead-verdict.sh"
  # The real REST contract helpers, then the gh_rest seam over them.
  # shellcheck source=bin/lib/gh-rest.sh
  . "$DIR/bin/lib/gh-rest.sh" || exit 90
  gh_rest() {
    printf '%s\n' "$*" >> "$FX/gh.log"
    local a p=1
    for a in "$@"; do case "$a" in page=*) p="${a#page=}" ;; esac; done
    case "$1 $2" in
      "GET repos/"*/issues/*/comments)
        if [ -f "$FX/comments-rc" ]; then GH_REST_STATUS=503; return "$(cat "$FX/comments-rc")"; fi
        GH_REST_STATUS=200
        if [ -f "$FX/comments.json" ]; then jq -c ".[$(( (p-1)*100 )):$(( p*100 ))]" "$FX/comments.json"; else echo '[]'; fi ;;
      "GET repos/"*/pulls/*)
        GH_REST_STATUS=200; cat "$FX/pr.json" 2>/dev/null || { GH_REST_STATUS=404; return 44; } ;;
      "POST repos/"*/comments)
        for a in "$@"; do case "$a" in body=@*) cp "${a#body=@}" "$FX/posted-body" ;; esac; done
        GH_REST_STATUS=201; echo '{"id":1}' ;;
      *) GH_REST_STATUS=200; echo '{}' ;;
    esac
    return 0
  }
  job_verdict() { echo "$1" >> "$FX/jv-reads"; local rc; rc=$(cat "$FX/jv-rc" 2>/dev/null || echo 2)
    [ "$rc" = 0 ] && printf 'APPROVE\t2\tjudge\t-\tjob-9\t-'; return "$rc"; }
  vd_standing() { echo "$3" >> "$FX/vd-reads"
    [ -f "$FX/vd-rc" ] && return "$(cat "$FX/vd-rc")"
    [ -f "$FX/standing.$3" ] || return 1; cat "$FX/standing.$3"; }
  mc_log() { printf '%s\n' "$*" >> "$FX/log"; }
  mc_attempt_has() { grep -qxF "$1" "$FX/attempts" 2>/dev/null; }
  mc_attempt_put() { echo "$1" >> "$FX/attempts"; }
  # shellcheck source=bin/lib/psc-refusal-mark.sh
  . "$MARK"
  # shellcheck source=bin/lib/queue-clear.sh
  . "$QC"
  # shellcheck source=bin/merge-conductor.d/bh-8935-queue-clear.sh
  . "$FRAG"
  F=0; no() { F=$((F+1)); echo "FAIL: mc-queue-clear: $1"; }
  n() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
  reset() { scratch_rm "$FX"; mkdir -p "$FX"; printf '{"number":1,"body":%s}\n' "$(jq -Rn --arg b "$BODY_TEXT" '$b')" > "$FX/pr.json"
            printf '%s\n' "$BODY_TEXT" > "$FX/body"; unset PR_SELF_CHECK; }
  stand() { printf '%s\tlead\t11\t%s\t-\t-\n' "${3:-MERGE}" "$2" > "$FX/standing.$1"; }
  rec() { mkdir -p "$A/h/builds/$1"; [ -z "${2:-}" ] || printf '## Review\n\nall good\n\nTIER: 2\nVERDICT: %s\n' "$2" > "$A/h/builds/$1/review.md"; printf '%s' "$A/h/builds/$1"; }
  url() { printf 'https://github.com/%s/pull/%s' "$SLUG" "$1"; }

  # ---- P1-P11 psc_refusal_open ----
  po() { # po <want rc> <label> <head> <body|-> <newer|-> — fixture in FX/comments.json
    OUT=$(psc_refusal_open "$FX/comments.json" "$3" "$4" "$5"); local rc=$?
    [ "$rc" = "$1" ] || no "$2: want rc $1, got $rc (out: $OUT)"; }
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK" 'builder-rules.TK-749 R1: refuted' 'e2e-zone-label.TK-3524 Case 1: refuted')"
  po 0 "P1 a marker for this head with the body's cksum is open" "$H1" "$FX/body" -
  [ "$OUT" = "2026-11-28T08:00:00Z	builder-rules.TK-749 R1,e2e-zone-label.TK-3524 Case 1" ] || no "P1b the comment time and the rule ids (got '$OUT')"
  po 0 "P1c the head is matched case-insensitively" "$(printf '%s' "$H1" | tr a-f A-F)" "$FX/body" -
  po 0 "P2 a lead row OLDER than the refusal does not close it (AT2)" "$H1" "$FX/body" 2026-11-28T07:00:00Z
  po 1 "P8 a lead row NEWER than the refusal closes it" "$H1" "$FX/body" 2026-11-28T09:00:00Z
  po 0 "P8b a lead row at the same second does not close it" "$H1" "$FX/body" 2026-11-28T08:00:00Z
  po 2 "P11 a marker with a cksum and no body file: cannot tell" "$H1" - -
  po 2 "P11b a marker with a cksum and an unreadable body file: cannot tell" "$H1" "$FX/nope" -
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" -)"
  po 0 "P3 a legacy comment (no marker) naming this head's h12 is open" "$H1" - -
  reset; comments "$FX/comments.json" 2026-11-28T07:00:00Z "$(refbody "$H1" 12345)" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"
  po 0 "P4 two refusals on this head, the newest matches the body" "$H1" "$FX/body" -
  reset; comments "$FX/comments.json" 2026-11-28T07:00:00Z "$(refbody "$H1" "$BODY_CK")" 2026-11-28T08:00:00Z "$(refbody "$H1" 12345)"
  po 1 "P4b two refusals on this head, the newest is for an older body" "$H1" "$FX/body" -
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "LGTM" 2026-11-28T08:01:00Z "@mergifyio queue"
  po 1 "P5 no refusal comment" "$H1" "$FX/body" -
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H2" "$BODY_CK")"
  po 1 "P6 a marker for another head of the PR" "$H1" "$FX/body" -
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" 12345)"
  po 1 "P7 the body was fixed (cksum differs)" "$H1" "$FX/body" -
  reset
  { printf '['; for i in $(seq 1 160); do
      [ "$i" = 1 ] || printf ','
      if [ "$i" = 150 ]; then jq -c -n --arg b "$(refbody "$H1" "$BODY_CK")" '{created_at:"2026-11-28T08:00:00Z",body:$b}'
      else printf '{"created_at":"2026-11-28T07:00:00Z","body":"note %s"}' "$i"; fi
    done; printf ']\n'; } > "$FX/comments.json"
  po 0 "P9 the refusal is comment 150 of 160" "$H1" "$FX/body" -
  cp "$FX/comments.json" "$A/comments-160.json"
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "> $(refbody "$H2" - | head -1)" 2026-11-28T08:01:00Z "> $(refbody "$H1" - | head -1)"
  po 1 "P10 a quoted copy of the refusal text (another h12, and this h12 quoted) is not a refusal" "$H1" "$FX/body" -
  printf '[{"body": "oops' > "$FX/comments.json"
  po 2 "P10b unparseable JSON: cannot tell" "$H1" "$FX/body" -
  [ "$(psc_refusal_mark "$(printf '%s' "$H1" | tr a-f A-F)" 77)" = "<!-- pr-self-check-refused head=$H1 body-cksum=77 -->" ] || no "P0 the marker line format"

  # ---- R1 the real lgsc_hold writes, the real qc_decide reads ----
  reset
  (
    lgs_dir() { mkdir -p "$A/lgs"; printf '%s' "$A/lgs"; }
    lgs_skip_once() { echo "$*" >> "$FX/skips"; }
    _lgt_log() { echo "$*" >> "$FX/lgt"; }
    _lgt_once() { echo "$*" >> "$FX/lgt"; }
    # shellcheck source=bin/lib/lead-gates-selfcheck.sh
    . "$DIR/bin/lib/lead-gates-selfcheck.sh" || exit 1
    LGK_PSCMAX=30; LGSC_BODY="$A/lgsc-body"
    jq -r '.body // ""' "$FX/pr.json" > "$LGSC_BODY"
    lgsc_hold "$SLUG" 61 "$H1" "builder-rules.TK-749 R1: refuted"; [ "$?" = 11 ] || exit 2
    exit 0
  ) || no "R1 lgsc_hold did not hold (rc 11) in the fixture"
  head -1 "$FX/posted-body" 2>/dev/null | grep -qF 'refused this PR body on head `'"${H1:0:12}"'`, so no lead review is requested yet:' \
    || no "R1b the visible text is unchanged ($(head -1 "$FX/posted-body" 2>/dev/null))"
  grep -qxF "<!-- pr-self-check-refused head=$H1 body-cksum=$BODY_CK -->" "$FX/posted-body" 2>/dev/null \
    || no "R1c the posted comment ends with the marker for this head and body ($(tail -1 "$FX/posted-body" 2>/dev/null))"
  comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(cat "$FX/posted-body" 2>/dev/null)"
  OUT=$(qc_decide strict "$SLUG" 61 "$H1" "$(url 61)" - job-1); RC=$?
  [ "$RC" = 1 ] && [ "${OUT%%	*}" = selfcheck-open ] || no "R1d qc_decide reads the posted refusal as open (rc $RC, out '$OUT')"
  printf '{"number":61,"body":"Closes #12. The fixed body."}\n' > "$FX/pr.json"
  OUT=$(qc_decide strict "$SLUG" 61 "$H1" "$(url 61)" - job-1); RC=$?
  [ "$RC" = 0 ] || no "R1e after a body edit the refusal is closed (rc $RC, out '$OUT')"

  # ---- D1-D19 qc_decide ----
  dq() { # dq <want rc> <label> <mode> <num> [rec] [job]
    OUT=$(qc_decide "$3" "$SLUG" "$4" "$H1" "$(url "$4")" "${5:--}" "${6:--}"); local rc=$?
    [ "$rc" = "$1" ] || no "$2: want rc $1, got $rc (out: $OUT)"; }
  reset; R=$(rec d1 APPROVE); dq 0 "D1 record APPROVE, ledger rc 2" strict 81 "$R"
  [ "$(n "$FX/jv-reads")" = 0 ] || no "D1b a record verdict reads no ledger"
  reset; R=$(rec d2 BLOCK); dq 0 "D2 record BLOCK, ledger rc 2" strict 82 "$R"
  reset; dq 0 "D3 no record, a JOB id" strict 83 - job-7
  [ "$(n "$FX/jv-reads")" = 0 ] || no "D3b a JOB id reads no ledger"
  reset; echo 0 > "$FX/jv-rc"; dq 0 "D4 no record, ledger rc 0" strict 84
  reset; stand "$H1" 2026-11-28T07:00:00Z; dq 0 "D5 no record, ledger rc 2, a lead MERGE stands" strict 85
  reset; printf 'MERGE-WITH-NOTES\thuman\t12\t2026-11-28T07:00:00Z\t-\t-\n' > "$FX/standing.$H1"; dq 0 "D6 a human MERGE-WITH-NOTES stands" strict 86
  reset; dq 1 "D7 no record, ledger rc 2, nothing stands (#3531)" strict 87
  [ "${OUT%%	*}" = no-verdict-row ] || no "D7b the class is no-verdict-row (got '$OUT')"
  dq 1 "D7c the same in affirm mode" affirm 87
  reset; R=$(rec d8); dq 1 "D8 a record dir with no review.md" strict 88 "$R"
  reset; R=$(rec d9q); printf '```\nVERDICT: APPROVE\n```\n' > "$R/review.md"; dq 1 "D9 a VERDICT line inside a fence is not a verdict" strict 89 "$R"
  reset; echo 2 > "$FX/jv-rc"; dq 1 "D9b a provisional ledger row (job_verdict rc 2)" strict 89
  reset; echo 1 > "$FX/jv-rc"; dq 2 "D10 ledger rc 1: strict holds" strict 90
  [ "${OUT%%	*}" = ledger-unreadable ] || no "D10b the class is ledger-unreadable (got '$OUT')"
  dq 0 "D10c ledger rc 1: affirm clears" affirm 90
  reset; echo 124 > "$FX/jv-rc"; dq 2 "D10d ledger rc 124: strict holds" strict 90
  reset; echo 2 > "$FX/vd-rc"; dq 2 "D11 vd_standing rc 2: strict holds" strict 91
  [ "${OUT%%	*}" = standing-unreadable ] || no "D11b the class is standing-unreadable (got '$OUT')"
  dq 0 "D11c vd_standing rc 2: affirm clears" affirm 91
  reset; stand "$H2" 2026-11-28T07:00:00Z; dq 1 "D11d a lead row on an older head only" strict 91
  reset; ( unset -f vd_standing; OUT=$(qc_decide affirm "$SLUG" 92 "$H1" "$(url 92)" - -); [ "$?" = 0 ] ) || no "D12 affirm with no vd_standing loaded clears"
  reset; ( unset -f job_verdict; OUT=$(qc_decide affirm "$SLUG" 92 "$H1" "$(url 92)" - -); [ "$?" = 0 ] ) || no "D12b affirm with no job_verdict loaded clears"
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"
  dq 1 "D13 a verdict row and an open refusal" strict 93 - job-7
  [ "${OUT%%	*}" = selfcheck-open ] && [[ "$OUT" == *"builder-rules.TK-749 R1"* ]] || no "D13b the class and the ids (got '$OUT')"
  # affirm mode loads no reader: bin/lib/mc/queue.sh has loaded the list lib by then.
  # shellcheck source=bin/lib/gh-rest-list.sh
  . "$DIR/bin/lib/gh-rest-list.sh"
  dq 1 "D13c the same in affirm mode" affirm 93 - job-7
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H2" "$BODY_CK")"
  dq 0 "D14 a refusal for an older head" strict 94 - job-7
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"; stand "$H1" 2026-11-28T09:00:00Z
  dq 0 "D15 a lead row newer than the refusal closes it" strict 95 - job-7
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"
  dq 1 "D16 PR_SELF_CHECK unset: the check is on" strict 96 - job-7
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"
  ( export PR_SELF_CHECK=0; OUT=$(qc_decide strict "$SLUG" 97 "$H1" "$(url 97)" - job-7); [ "$?" = 0 ] ) || no "D17 PR_SELF_CHECK=0: an open refusal does not refuse"
  grep -q 'comments' "$FX/gh.log" 2>/dev/null && no "D17b PR_SELF_CHECK=0 reads no comments"
  # TEST-CHANGE (BH-8935 lead review): D18 pinned a fail-open (strict cleared
  # on a failed comments read). The conductor hold is the fail-closed gate, so
  # strict now holds (rc 2 selfcheck-unreadable); affirm still clears and logs.
  reset; echo 75 > "$FX/comments-rc"; dq 2 "D18 the comments read fails: strict holds" strict 98 - job-7
  [ "${OUT%%	*}" = selfcheck-unreadable ] || no "D18a the class is selfcheck-unreadable (got '$OUT')"
  reset; echo 75 > "$FX/comments-rc"; dq 0 "D18c the comments read fails: affirm clears" affirm 98 - job-7
  [ "$(grep -c 'QUEUE_CLEAR selfcheck unverifiable' "$FX/log" 2>/dev/null)" = 1 ] || no "D18b affirm: one unverifiable line ($(cat "$FX/log" 2>/dev/null))"
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"
  ( unset -f gh_rest_issue_comments; _QC_DIR=/nonexistent; OUT=$(qc_decide strict "$SLUG" 98 "$H1" "$(url 98)" - job-7); [ "$?" = 2 ] ) || no "D18d strict with no comment reader loaded holds (rc 2)"
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"; rm -f "$FX/pr.json"
  dq 2 "D18e strict: a marked refusal whose PR body cannot be read holds" strict 98 - job-7
  [ "${OUT%%	*}" = selfcheck-unreadable ] || no "D18f the class is selfcheck-unreadable (got '$OUT')"
  reset; cp "$A/comments-160.json" "$FX/comments.json"
  dq 1 "D19 the refusal on page 2 of the comments is read" strict 99 - job-7
  grep -q 'page=2' "$FX/gh.log" 2>/dev/null || no "D19b the second page was asked ($(cat "$FX/gh.log" 2>/dev/null))"
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"; echo 2 > "$FX/vd-rc"
  dq 2 "D21 an open refusal and an unreadable lead verdict: strict holds" strict 99 - job-7
  [ "${OUT%%	*}" = standing-unreadable ] || no "D21b the class is standing-unreadable (got '$OUT')"
  dq 0 "D21c the same in affirm mode clears" affirm 99 - job-7
  grep -q 'QUEUE_CLEAR selfcheck unverifiable on aaaaaaaa: a refusal is open' "$FX/log" || no "D21d affirm logs the unverifiable refusal ($(cat "$FX/log" 2>/dev/null))"
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"
  ( unset -f gh_rest_issue_comments; OUT=$(qc_decide affirm "$SLUG" 99 "$H1" "$(url 99)" - job-7); [ "$?" = 0 ] ) || no "D22 affirm with no comment reader loaded clears"
  grep -q 'QUEUE_CLEAR selfcheck unverifiable on aaaaaaaa: no comment reader loaded' "$FX/log" || no "D22b one unverifiable line ($(cat "$FX/log" 2>/dev/null))"
  reset; comments "$FX/comments.json" 2026-11-28T08:00:00Z "LGTM"
  dq 0 "D20 no refusal comment: no PR body read" strict 99 - job-7
  grep -q 'pulls/' "$FX/gh.log" 2>/dev/null && no "D20b no marker, no body read ($(cat "$FX/gh.log"))"

  # ---- G1-G11 mc_queue_clear_hold ----
  g() { # g <num> [state] — run the hold with pr_worker's variables
    STATE="${2:-READY}"; WHY="READY ok"; SLUG_="$SLUG"; NUM="$1"; HEAD="$H1"; URL=$(url "$1"); KEY="$SLUG#$1"
    REC="${GREC:-}"; JOB="${GJOB:--}"; QC_OK=""
    SLUG="$SLUG_" mc_queue_clear_hold; }
  ACTIONS=1; KILL=0; GREC=""; GJOB=-
  reset; g 101
  [ "$STATE" = WAIT_LEAD ] && [[ "$WHY" == "WAIT_LEAD no verdict row"* ]] || no "G1 no verdict row: WAIT_LEAD (got $STATE / $WHY)"
  [ "$(grep -c "QUEUE_CLEAR_REFUSED no-verdict-row on ${H1:0:8} (https://github.com/$SLUG/pull/101)" "$FX/log")" = 1 ] || no "G2 one refusal line naming the head and URL ($(cat "$FX/log"))"
  [ "$(n "$FX/requests")" = 1 ] || no "G3 one lead review asked ($(n "$FX/requests"))"
  [ -z "$QC_OK" ] || no "G1b QC_OK stays empty on a refusal"
  reset; echo 1 > "$FX/req-rc"; g 102
  [ "$(n "$FX/requests")" = 1 ] && grep -qxF "leadreq $SLUG#102 $H1" "$FX/attempts" || no "G3b a failed ask still wrote its mark first"
  grep -q "LEAD_REQUEST_FAILED rc=1" "$FX/log" || no "G3c the failed ask is logged ($(cat "$FX/log"))"
  g 102
  [ "$(n "$FX/requests")" = 1 ] && [ "$(grep -c QUEUE_CLEAR_REFUSED "$FX/log")" = 1 ] && [ "$STATE" = WAIT_LEAD ] || no "G4 a second tick on the head: no second ask, no second line"
  reset; ACTIONS=0; g 103
  [ "$STATE" = WAIT_LEAD ] && [ "$(n "$FX/requests")" = 0 ] && ! grep -q leadreq "$FX/attempts" 2>/dev/null && grep -q "WOULD request a lead review" "$FX/log" || no "G5 observe mode: one WOULD line, no ask, no mark"
  ACTIONS=1
  reset; echo "mhreq $SLUG#104 $H1" > "$FX/attempts"; g 104
  [ "$(n "$FX/requests")" = 0 ] || no "G5b a BH-10644 mhreq mark on the head: no second ask"
  for s in QUEUED WAIT_CI; do
    reset; g 105 "$s"
    [ "$STATE" = "$s" ] && [ ! -e "$FX/jv-reads" ] && [ ! -e "$FX/vd-reads" ] && [ ! -e "$FX/gh.log" ] || no "G6 STATE=$s is not touched and nothing is read"
  done
  reset; GJOB=job-7; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK" 'builder-rules.TK-749 R1: x' 'e2e-zone-label.TK-3524 Case 2: y')"; g 107
  [ "$STATE" = WAIT_LEAD ] && [[ "$WHY" == *"builder-rules.TK-749 R1,e2e-zone-label.TK-3524 Case 2"* ]] || no "G7 an open refusal: WAIT_LEAD naming the ids (got $STATE / $WHY)"
  [ "$(grep -c "QUEUE_CLEAR_REFUSED selfcheck-open on ${H1:0:8}" "$FX/log")" = 1 ] && [ "$(n "$FX/requests")" = 0 ] || no "G7b one selfcheck-open line, no ask ($(cat "$FX/log"))"
  GJOB=-
  reset; stand "$H1" 2026-11-28T07:00:00Z; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"; g 108
  [ "$STATE" = WAIT_LEAD ] || no "G8 AT2: a lead MERGE and an open refusal on the head: not cleared (got $STATE)"
  reset; stand "$H1" 2026-11-28T07:00:00Z; g 109
  [ "$STATE" = READY ] && [ "$QC_OK" = "$SLUG#109@$H1" ] || no "G9 AT3: a lead MERGE and no refusal: READY, QC_OK set (got $STATE / '$QC_OK')"
  [ ! -s "$FX/log" ] || no "G9b a cleared row writes no log line ($(cat "$FX/log"))"
  reset; stand "$H1" 2026-11-28T09:00:00Z; comments "$FX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"; g 110
  [ "$STATE" = READY ] || no "G10 a lead MERGE newer than the refusal: READY (got $STATE / $WHY)"
  reset; echo 1 > "$FX/jv-rc"; g 111
  [ "$STATE" = WAIT_LEAD ] && [ "$(n "$FX/requests")" = 0 ] && [ ! -e "$FX/attempts" ] || no "G11 strict undecidable: WAIT_LEAD, no mark, no ask (got $STATE)"
  [ "$(grep -c "WAIT_LEAD" "$FX/log" 2>/dev/null)" = 1 ] || no "G11b one log line naming the hold ($(cat "$FX/log" 2>/dev/null))"
  reset; GREC=$(rec g112 APPROVE); g 112; GREC=""
  [ "$STATE" = READY ] || no "G12 a record APPROVE with ledger rc 2 stays READY (the whole-tick fixture shape)"
  exit "$F"
)
AF=$?; [ "$AF" = 0 ] && ok || { FAIL=$((FAIL+AF)); }

# ============================================================================
# Part B — the real queue functions (bin/lib/merge-conductor-lib.sh).
# ============================================================================
B="$T/b"; BFX="$B/fx"; mkdir -p "$B/h/bin/lib" "$B/h/logs" "$B/h/state" "$B/h/builds"
breset() { scratch_rm "$BFX"; mkdir -p "$BFX"; scratch_rm "$B/h/builds"; mkdir -p "$B/h/builds"
  printf '{"number":1,"state":"open","body":%s}\n' "$(jq -Rn --arg b "$BODY_TEXT" '$b')" > "$BFX/pr.json"; }
cat > "$B/stubs.sh" <<EOF
la_decide() { return 0; }
mc_la_decide() { return 0; }
la_human_needed() { return 0; }
vs_publish() { printf '%s\n' "\$*" >> "$BFX/vs"; return 0; }
vs_context() { echo lead-verdict; }
mc_queue_state() { printf 'queued'; }
mc_mergify_witness() { return 0; }
mc_queue_provider() { printf mergify; }
mc_log() { printf '%s\n' "\$*" >> "$BFX/log"; }
mc_tm_on() { return 1; }
job_verdict() { echo "\$1" >> "$BFX/jv-reads"; local rc; rc=\$(cat "$BFX/jv-rc" 2>/dev/null || echo 2); return "\$rc"; }
vd_standing() { echo "\$3" >> "$BFX/vd-reads"; [ -f "$BFX/standing.\$3" ] || return 1; cat "$BFX/standing.\$3"; }
gh_rest() {
  printf '%s\n' "\$*" >> "$BFX/gh.log"
  case "\$1 \$2" in
    "GET repos/"*/issues/*/comments) GH_REST_STATUS=200; cat "$BFX/comments.json" 2>/dev/null || echo '[]' ;;
    "GET repos/"*/pulls/*) GH_REST_STATUS=200; cat "$BFX/pr.json" ;;
    *) GH_REST_STATUS=200; echo '{}' ;;
  esac
  return 0
}
EOF
# be <fn> [args...] — one call in a fresh shell over the real lib; stdout = its
# stdout, BFX/rc = its rc. MC_QC_EXEMPT and QC_OK pass through from the env.
be() { ( export HARNESS="$B/h" QC_GHLOG="$BFX/gh.log"
  . "$DIR/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
  # mc/queue.sh sources the decider at _mc_qc_affirm's first call, not at
  # load; load it here, before the stubs, so the counting wrapper below sees it.
  # shellcheck source=bin/lib/queue-clear.sh
  . "$QC"
  . "$B/stubs.sh"
  [ -n "${BE_NO_VD:-}" ] && unset -f vd_standing
  if declare -F qc_decide >/dev/null; then
    eval "$(declare -f qc_decide | sed '1s/^qc_decide/_qc_real_decide/')"
    qc_decide() { echo "$*" >> "$BFX/qc-calls"; _qc_real_decide "$@"; }
  fi
  MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 "$@"; echo $? > "$BFX/rc" ) 2>"$BFX/err"; }
URLB() { printf 'https://github.com/%s/pull/%s' "$SLUG" "$1"; }
labels() { cat "$BFX/gh.log" 2>/dev/null | grep -c 'labels\[\]=merge-queue'; }
asks() { cat "$BFX/gh.log" 2>/dev/null | grep -c '@mergifyio'; }
brc() { cat "$BFX/rc" 2>/dev/null; }
bstand() { printf 'MERGE\tlead\t11\t%s\t-\t-\n' "$2" > "$BFX/standing.$1"; }

breset; OUT=$(be mc_enqueue_mergify "$SLUG" "$(URLB 201)" "$H1")
[ "$(brc)" = 4 ] && [[ "$OUT" == refused:* ]] && ok || bad "E1 no verdict row: rc 4 and 'refused:' (rc $(brc), out '$OUT', err $(head -3 "$BFX/err"))"
[ "$(labels)" = 0 ] && [ "$(asks)" = 0 ] && [ ! -e "$BFX/vs" ] && ok || bad "E1b no label, no @mergifyio, no status ($(cat "$BFX/gh.log" "$BFX/vs" 2>/dev/null))"
[ "$(grep -c "https://github.com/$SLUG/pull/201" "$BFX/log" 2>/dev/null)" = 1 ] && grep -q "${H1:0:12}" "$BFX/log" && ok || bad "E2 one mc_log line naming the PR and head ($(cat "$BFX/log" 2>/dev/null))"
breset; OUT=$(be mc_requeue_mergify "$SLUG" "$(URLB 203)" "$H1")
[ "$(brc)" = 4 ] && [ "$(labels)" = 0 ] && ! grep -q 'DELETE' "$BFX/gh.log" 2>/dev/null && ok || bad "E3 requeue with no verdict row: rc 4, no label DELETE, nothing written (rc $(brc), $(cat "$BFX/gh.log" 2>/dev/null))"
breset; mkdir -p "$B/h/builds/qc-test-BH-1-1"; printf 'PR_CREATED %s\n' "$(URLB 204)" > "$B/h/builds/qc-test-BH-1-1/RESULT"
printf 'TIER: 2\nVERDICT: APPROVE\n' > "$B/h/builds/qc-test-BH-1-1/review.md"
OUT=$(be mc_enqueue_mergify "$SLUG" "$(URLB 204)" "$H1")
[ "$(brc)" = 0 ] && [ "$(labels)" = 1 ] && ok || bad "E4 a record APPROVE: labelled as today (rc $(brc), out '$OUT', err $(head -3 "$BFX/err"))"
breset; OUT=$(BE_NO_VD=1 be mc_enqueue_mergify "$SLUG" "$(URLB 205)" "$H1")
[ "$(brc)" = 0 ] && [ "$(labels)" = 1 ] && ok || bad "E5 affirm with no vd_standing loaded: labelled (rc $(brc), out '$OUT')"
breset; OUT=$(be mc_enqueue "$(URLB 206)" "$H1")
[ "$(brc)" = 4 ] && [ "$(labels)" = 0 ] && ok || bad "E6 mc_enqueue (the rule-adopt call) with no verdict row: rc 4 (rc $(brc), out '$OUT')"
breset; bstand "$H1" 2026-11-28T07:00:00Z; comments "$BFX/comments.json" 2026-11-28T08:00:00Z "$(refbody "$H1" "$BODY_CK")"
OUT=$(be mc_enqueue_mergify "$SLUG" "$(URLB 207)" "$H1")
[ "$(brc)" = 4 ] && [ "$(labels)" = 0 ] && [[ "$OUT" == *selfcheck-open* ]] && ok || bad "E7 AT2: a lead MERGE and an open refusal: rc 4, no label (rc $(brc), out '$OUT')"
breset; OUT=$(QC_OK="$SLUG#208@$H1" be mc_enqueue_mergify "$SLUG" "$(URLB 208)" "$H1")
[ "$(brc)" = 0 ] && [ "$(labels)" = 1 ] && [ ! -e "$BFX/qc-calls" ] && ok || bad "E8 QC_OK for this head: not decided again (rc $(brc), qc calls $(cat "$BFX/qc-calls" 2>/dev/null))"
breset; OUT=$(QC_OK="$SLUG#208@$H2" be mc_enqueue_mergify "$SLUG" "$(URLB 208)" "$H1")
[ "$(brc)" = 4 ] && ok || bad "E8b QC_OK for another head does not skip the check (rc $(brc))"
breset; bstand "$H1" 2026-11-28T07:00:00Z
OUT=$(be mc_enqueue_mergify "$SLUG" "$(URLB 209)" "$H1")
[ "$(brc)" = 0 ] && [ "$(labels)" = 1 ] && ok || bad "E9 AT3: a lead MERGE, no refusal: labelled (rc $(brc), out '$OUT')"
breset; bstand "$H1" 2026-11-28T07:00:00Z
OUT=$(be mc_requeue_mergify "$SLUG" "$(URLB 210)" "$H1")
[ "$(brc)" = 0 ] && [ "$(labels)" = 1 ] && grep -q 'DELETE' "$BFX/gh.log" && [ "$(grep -c . "$BFX/qc-calls" 2>/dev/null)" = 1 ] && ok \
  || bad "E9b requeue with a verdict: dequeued DELETE, label, and ONE decision (rc $(brc), qc calls $(grep -c . "$BFX/qc-calls" 2>/dev/null))"

# ---- X1-X4 exemptions ----
breset; OUT=$(MC_QC_EXEMPT=train be mc_enqueue_mergify "$SLUG" "$(URLB 211)" "$H1")
[ "$(brc)" = 0 ] && [ "$(labels)" = 1 ] && ok || bad "X1 MC_QC_EXEMPT=train: labelled (rc $(brc), out '$OUT')"
breset; OUT=$(MC_QC_EXEMPT=console be mc_enqueue_mergify "$SLUG" "$(URLB 212)" "$H1")
[ "$(brc)" = 0 ] && [ "$(labels)" = 1 ] && ok || bad "X2 MC_QC_EXEMPT=console: labelled (rc $(brc), out '$OUT')"
breset; OUT=$(MC_QC_EXEMPT=archie be mc_enqueue_mergify "$SLUG" "$(URLB 213)" "$H1")
[ "$(brc)" = 4 ] && [ "$(labels)" = 0 ] && ok || bad "X3 MC_QC_EXEMPT=archie (not a word): rc 4 (rc $(brc))"
grep -qE '^[[:space:]]*QOUT=\$\(MC_QC_EXEMPT=train mc_enqueue "\$turl" "\$UNION_SHA" 2>/dev/null\)' "$DIR/bin/batch-resolve.sh" && ok || bad "X4 bin/batch-resolve.sh land_union enqueues the train with MC_QC_EXEMPT=train"
grep -qE 'MOUT=\$\(MC_QC_EXEMPT=console mc_enqueue_mergify "\$MSLUG" "\$URL" "\$MHEAD"\)' "$DIR/bin/poll-commands.sh" && ok || bad "X4b bin/poll-commands.sh console merge sets MC_QC_EXEMPT=console"

# ============================================================================
# Part C — the shipped call site and the vendor budget.
# ============================================================================
MC="$DIR/bin/merge-conductor.sh"
LOVH=$(grep -n 'command -v mc_ovh_ready_hold >/dev/null 2>&1 && mc_ovh_ready_hold' "$MC" | head -1 | cut -d: -f1)
LQC=$(grep -n 'command -v mc_queue_clear_hold >/dev/null 2>&1 && mc_queue_clear_hold' "$MC" | head -1 | cut -d: -f1)
LARM=$(grep -n 'the merge-queue re-entry arm (BH-636)' "$MC" | head -1 | cut -d: -f1)
[ -n "$LQC" ] && [ -n "$LOVH" ] && [ -n "$LARM" ] && [ "$LQC" -gt "$LOVH" ] && [ "$LQC" -lt "$LARM" ] && ok \
  || bad "O1 bin/merge-conductor.sh calls mc_queue_clear_hold after mc_ovh_ready_hold and before the re-entry arm (lines ovh=$LOVH qc=$LQC arm=$LARM)"
grep -q '^mc_queue_clear_hold()' "$FRAG" 2>/dev/null && ok || bad "O1b the hold is a bin/merge-conductor.d fragment the BH-7453 loader sources"
if [ -s "$T/vendor-curl.log" ] && grep -vE '^https?://[^/]*\.test(/|:|$)' "$T/vendor-curl.log" | grep -q .; then
  bad "V1 a curl call left for a non-.test host: $(grep -vE '^https?://[^/]*\.test(/|:|$)' "$T/vendor-curl.log" | head -3)"
else ok; fi

echo "mc-queue-clear: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
