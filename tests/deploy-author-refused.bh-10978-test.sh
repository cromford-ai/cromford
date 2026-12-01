#!/bin/bash
# tests/deploy-author-refused.bh-10978-test.sh — BH-10978 (#9211 item 4 and
# acceptance test 2): a PR head whose deploy host (Vercel) refused the commit
# author ("GitHub couldn't verify an account for commit <sha>") is an identity
# block, not a code red. The merge conductor parks it BLOCKED_HUMAN with no
# rerun, the blocked-resolver takes 0 rungs on it, and the review autopilot
# buys no review for it. A new head clears all three. Only the conductor reads
# GitHub; the resolver and the autopilot read the conductor's row file.
#
# Part T  dar_check (lib, gh_rest stubbed): refused, near misses, unread, knob.
# Part W  dar_row_parked: W1-W2 parked; W3-W6 and an absent file not parked.
# Part C  mc_deploy_author_hold (fragment, stubbed mc_* helpers, a real TSV):
#   C1 red + refused -> row BLOCKED_HUMAN, 1 comment, 1 log line, 0 reruns
#   C2 second call -> 0 reads, 0 new comments   C3 green, no mark -> 0 reads
#   C4 new head, not refused -> rc 1 + darclear  C5 status 502 -> rc 0, UNREAD
#   C6 MC_DEPLOY_AUTHOR_HOLD=0 -> rc 1, 0 reads  C7 green + e2eredhold -> parked
#   C8 a failed POST is retried  C9 observe: one WOULD line  C10 a refused row write
# Part S  wiring in the real bin/merge-conductor.sh and bin/blocked-resolver.sh.
# Part R  the resolver: br_from_conductor lifted from the real driver (R1),
#         br_dar_skip (R2, R4, R5), br_reason_of stays empty (R3).
# Part A  the REAL bin/review-autopilot.sh (fixture of the bh-3930 suite):
#   A1 parked row on the head -> 0 model calls, `skipped ...: deploy-author-refused`
#   A2 no rows file -> 1 call   A3 row parked on an older head -> 1 call
# Every gh call goes to a fake: 0 network calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/deploy-author-refused.bh-10978-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: deploy-author-refused: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
LIB="$DIR/bin/lib/deploy-author-refused.sh"
CFRAG="$DIR/bin/merge-conductor.d/bh-10978-deploy-author-refused.sh"
RFRAG="$DIR/bin/blocked-resolver.d/bh-10978-deploy-author-skip.sh"
for f in "$LIB" "$CFRAG" "$RFRAG"; do [ -r "$f" ] && bash -n "$f" && ok || bad "missing or does not parse: ${f#"$DIR"/}"; done
REFUSE="GitHub couldn't verify an account for commit"
CURLY="GitHub couldn’t verify an account for commit"
TEAMRE="The Vercel team blocks this deployment before it can verify the commit author."

# st_json <total> <spec>... — a combined-status page; spec = context|state|description.
st_json() {
  local tot="$1"; shift
  printf '%s\n' "$@" | jq -R -s -c --argjson tot "$tot" '[split("\n")[] | select(length > 0) | split("|")
    | {context: .[0], state: .[1], description: (.[2] // "")}] | {state: "failure", total_count: $tot, statuses: .}'
}
# cm_json <spec>... — an issue-comments page; spec = login|body.
cm_json() {
  printf '%s\n' "$@" | jq -R -s -c '[split("\n")[] | select(length > 0) | split("|")
    | {user: {login: .[0]}, body: (.[1:] | join("|"))}]'
}

# ============================================================================
# Part T — the classifier, sourced; gh_rest stubbed. Own subshell.
# ============================================================================
(
  FXD="$T/t"; mkdir -p "$FXD"
  SHA=1234567890abcdef1234567890abcdef12345678; OLD=fedcba0987654321fedcba0987654321fedcba09
  unset MC_DEPLOY_AUTHOR_RE MC_REST_PAGES_MAX
  lane_knob() { [ -f "$FXD/knob.$2.${3:-}" ] && cat "$FXD/knob.$2.${3:-}"; return 0; }
  # gh_rest GET <path>: statuses from $FXD/st.<page>, comments from $FXD/cm.<page>.
  gh_rest() {
    printf '%s %s\n' "$1" "$2" >> "$FXD/reads"
    local pg="${2##*page=}"
    case "$2" in
      */status\?*) [ -e "$FXD/st-fail" ] && { GH_REST_STATUS=502; return 75; }
                   GH_REST_STATUS=200; cat "$FXD/st.$pg" 2>/dev/null || echo '{"state":"pending","total_count":0,"statuses":[]}' ;;
      */comments\?*) [ -e "$FXD/cm-fail" ] && { GH_REST_STATUS=502; return 75; }
                   GH_REST_STATUS=200; cat "$FXD/cm.$pg" 2>/dev/null || echo '[]' ;;
      *) GH_REST_STATUS=404; return 44 ;;
    esac
  }
  # shellcheck source=bin/lib/deploy-author-refused.sh
  . "$LIB" || { echo "FAIL: deploy-author-refused: part T cannot source the lib"; exit 1; }
  F=0; no() { F=$((F+1)); echo "FAIL: deploy-author-refused: $1"; }
  reset() { scratch_rm "$FXD"; mkdir -p "$FXD"; }
  reads() { if [ -f "$FXD/reads" ]; then grep -c "${1:-.}" "$FXD/reads"; else echo 0; fi; }
  chk() { # chk <case> <want-rc> [num]
    local rc=0; dar_check o/r "$SHA" "${3-}" || rc=$?
    [ "$rc" = "$2" ] || no "$1: rc $rc, want $2 (DAR_WHY: $DAR_WHY; reads: $(tr '\n' ' ' < "$FXD/reads" 2>/dev/null))"
  }
  GREEN_CI="ci/build|success|ok"
  # T-a: a Vercel failure status with the bot text (#9211 body, cromford-web #48).
  reset; st_json 2 "$GREEN_CI" "Vercel|failure|$REFUSE ${SHA:0:7}" > "$FXD/st.1"
  chk T-a 0 41
  [ "$DAR_MSG" = "$REFUSE ${SHA:0:7}" ] || no "T-a DAR_MSG is the bot text (got '$DAR_MSG')"
  [ "$(reads comments)" = 0 ] || no "T-a a status hit reads no comments"
  # T-b: context "Vercel – project-14", state error, the team phrase.
  reset; st_json 1 "Vercel – project-14|error|$TEAMRE" > "$FXD/st.1"; chk T-b 0 41
  # T-c: no matching status; a vercel[bot] comment naming the head sha7.
  reset; st_json 1 "$GREEN_CI" > "$FXD/st.1"
  # A multi-line bot body (cm_json is one line per comment, so jq builds it).
  jq -nc --arg b "[vc]: #x
**Deployment blocked**
$REFUSE ${SHA:0:7}. Add the email to an account." '[{user:{login:"operator"},body:"looks fine"},{user:{login:"vercel[bot]"},body:$b}]' > "$FXD/cm.1"
  chk T-c 0 41
  [ "$DAR_MSG" = "$REFUSE ${SHA:0:7}. Add the email to an account." ] || no "T-c DAR_MSG is the matching line only (got '$DAR_MSG')"
  grep -q "issues/41/comments?per_page=100&page=1" "$FXD/reads" || no "T-c the comment read is the PR's issue comments"
  # T-c2: the same comment, no PR number given -> not refused, no comment read.
  chk T-c2 1
  # T-d: the curly apostrophe.
  reset; st_json 1 "Vercel|failure|$CURLY ${SHA:0:7}" > "$FXD/st.1"; chk T-d 0 41
  # T-e: a real Vercel build failure (near miss).
  reset; st_json 1 "Vercel|failure|Deployment has failed" > "$FXD/st.1"; chk T-e 1 41
  # T-f: pending, even with the text.
  reset; st_json 1 "Vercel|pending|Building" > "$FXD/st.1"; chk T-f 1 41
  reset; st_json 1 "Vercel|pending|$REFUSE ${SHA:0:7}" > "$FXD/st.1"; chk T-f2 1 41
  # T-g: success.
  reset; st_json 1 "Vercel|success|Deployment has completed" > "$FXD/st.1"; chk T-g 1 41
  # T-h: a bot refusal comment for an OLDER head.
  reset; cm_json "vercel[bot]|$REFUSE ${OLD:0:7}" > "$FXD/cm.1"; chk T-h 1 41
  # T-i: a human quoting the bot with the head sha.
  reset; cm_json "operator|Vercel says: $REFUSE ${SHA:0:7}" > "$FXD/cm.1"; chk T-i 1 41
  # T-j: another host, same text.
  reset; st_json 1 "Netlify|failure|$REFUSE ${SHA:0:7}" > "$FXD/st.1"; chk T-j 1 41
  # T-n: a Vercel success next to a refusal comment for an older head.
  reset; st_json 1 "Vercel|success|Deployment has completed" > "$FXD/st.1"
  cm_json "vercel[bot]|$REFUSE ${OLD:0:7}" > "$FXD/cm.1"; chk T-n 1 41
  # T-k: the bot comment on page 2 after 100 others.
  reset; P1=(); for i in $(seq 1 100); do P1+=("someone|comment $i"); done
  cm_json "${P1[@]}" > "$FXD/cm.1"; cm_json "vercel[bot]|$REFUSE ${SHA:0:7}" > "$FXD/cm.2"
  chk T-k 0 41
  [ "$(reads comments)" = 2 ] || no "T-k two comment pages read (got $(reads comments))"
  # T-k2: more status pages than MC_REST_PAGES_MAX -> unread.
  reset; P1=(); for i in $(seq 1 100); do P1+=("ci/$i|success|ok"); done
  st_json 250 "${P1[@]}" > "$FXD/st.1"; cp "$FXD/st.1" "$FXD/st.2"; cp "$FXD/st.1" "$FXD/st.3"
  ( MC_REST_PAGES_MAX=2; chk T-k2 75 41 ); F=$((F + $?))
  [ "$(reads status)" = 2 ] || no "T-k2 stops after 2 status pages (got $(reads status))"
  # T-k3: two full status pages read whole -> the hit on page 3 is found.
  st_json 250 "${P1[@]:0:50}" "Vercel|failure|$REFUSE x" > "$FXD/st.3"; chk T-k3 0 41
  # T-l: status read 502 -> unread; GH_REST_STATUS still 502 in the caller.
  reset; : > "$FXD/st-fail"; GH_REST_STATUS=""
  chk T-l 75 41
  [ "$GH_REST_STATUS" = 502 ] || no "T-l GH_REST_STATUS survives the plain call (got '$GH_REST_STATUS')"
  case "$DAR_WHY" in *"HTTP 502"*) ;; *) no "T-l DAR_WHY names HTTP 502 (got '$DAR_WHY')" ;; esac
  # T-l2: comment read 502 -> unread, never "not refused".
  reset; : > "$FXD/cm-fail"; chk T-l2 75 41
  # T-o: a status body that is not JSON.
  reset; echo '{not json' > "$FXD/st.1"; chk T-o 75 41
  reset; echo '[1,2' > "$FXD/cm.1"; chk T-o2 75 41
  # T-m: a project row overrides; a regex that does not compile falls back.
  reset; P=proj; echo 'only this phrase' > "$FXD/knob.MC_DEPLOY_AUTHOR_RE.proj"
  [ "$(dar_re)" = 'only this phrase' ] || no "T-m the project row is the regex (got '$(dar_re)')"
  st_json 1 "Vercel|failure|$REFUSE ${SHA:0:7}" > "$FXD/st.1"; chk T-m 1 41
  st_json 1 "Vercel|failure|Only This Phrase here" > "$FXD/st.1"; chk T-m2 0 41
  echo 'couldn(' > "$FXD/knob.MC_DEPLOY_AUTHOR_RE.proj"
  [ "$(dar_re)" = "$DAR_RE_FALLBACK" ] || no "T-m a bad regex reads the fallback (got '$(dar_re)')"
  st_json 1 "Vercel|failure|$REFUSE ${SHA:0:7}" > "$FXD/st.1"; chk T-m3 0 41
  rm -f "$FXD/knob.MC_DEPLOY_AUTHOR_RE.proj"
  ( MC_DEPLOY_AUTHOR_RE='env phrase'; [ "$(dar_re)" = 'env phrase' ] ) || no "T-m with no row the env var is the regex"
  P=""; [ "$(dar_re)" = "$DAR_RE_FALLBACK" ] || no "T-m no row, no env: the fallback"
  echo "part T: $F failed"
  exit "$F"
)
FAIL=$((FAIL + $?))

H1=$(printf 'a%.0s' $(seq 40)); H2=$(printf 'b%.0s' $(seq 40))
WHY1="deploy-author-refused: deploy host refused the commit author ($REFUSE ${H1:0:7}) head=${H1:0:8}"
# row <key> <state> <head> <why> — one conductor row (key state since head reviewed alerted why url).
row() { printf '%s\t%s\t1700000000\t%s\t-\t-\t%s\thttps://github.com/%s/pull/%s\n' "$1" "$2" "$3" "$4" "${1%#*}" "${1##*#}"; }

# ============================================================================
# Part W — dar_row_parked, a local read of the conductor's row file.
# ============================================================================
(
  . "$LIB" || { echo "FAIL: deploy-author-refused: part W cannot source the lib"; exit 1; }
  F=0; no() { F=$((F+1)); echo "FAIL: deploy-author-refused: $1"; }
  R="$T/w.tsv"
  { row 'o/r#123' BLOCKED_HUMAN "$H1" "$WHY1"
    row 'o/r#200' BLOCKED_HUMAN "$H1" "deploy-author-refused: deploy host refused the commit author (x) head=zzzzzzzz"
    row 'o/r#124' BLOCKED_HUMAN "$H1" "hotfix-migration-hold: needs the prod DB"
    row 'o/r#125' RED_TWICE "$H1" "$WHY1"; } > "$R"
  dar_row_parked "$R" 'o/r#123' || no "W1 a parked row with no head arg is parked"
  [ "$DAR_ROW_WHY" = "$WHY1" ] || no "W1 DAR_ROW_WHY is field 7 (got '$DAR_ROW_WHY')"
  dar_row_parked "$R" 'o/r#123' "$H1" || no "W1 the head tag in the why matches the head"
  dar_row_parked "$R" 'o/r#200' "$H1" || no "W2 field 4 equal to the full head is parked"
  dar_row_parked "$R" 'o/r#124' && no "W3 another BLOCKED_HUMAN reason is not parked"
  dar_row_parked "$R" 'o/r#125' && no "W4 RED_TWICE is not parked"
  dar_row_parked "$R" 'o/r#12' && no "W5 a partial key is not parked"
  dar_row_parked "$R" 'o/r#123' "$H2" && no "W6 a row on an older head is not parked"
  [ -z "$DAR_ROW_WHY" ] || no "W6 DAR_ROW_WHY is empty when not parked"
  dar_row_parked "$T/absent.tsv" 'o/r#123' && no "W7 an absent rows file is not parked"
  echo "part W: $F failed"; exit "$F"
)
FAIL=$((FAIL + $?))

# ============================================================================
# Part C — mc_deploy_author_hold, the fragment sourced with stubbed mc_* helpers.
# cx_env <dir> <rows> defines the stubs; mc_transition writes a real TSV row.
# ============================================================================
cx_env() {
  CX="$1"; ROWS="$2"; mkdir -p "$CX" "$(dirname "$ROWS")"; : >> "$CX/attempts"
  unset -f lane_knob 2>/dev/null
  mc_row_field() { awk -F'\t' -v k="$1" -v n="$2" '$1 == k { print $n; exit }' "$ROWS" 2>/dev/null; }
  mc_transition() { # key state why head reviewed url verdict mstate rec
    { awk -F'\t' -v k="$1" '$1 != k' "$ROWS" 2>/dev/null
      printf '%s\t%s\t1700000000\t%s\t%s\t-\t%s\t%s\n' "$1" "$2" "$4" "$5" "$3" "$6"; } > "$ROWS.new" && mv "$ROWS.new" "$ROWS"; }
  [ "${CX_TR_RC:-0}" = 0 ] || eval "mc_transition() { return $CX_TR_RC; }"
  mc_attempt_has() { grep -qxF "$1" "$CX/attempts"; }
  mc_attempt_put() { printf '%s\n' "$1" >> "$CX/attempts"; }
  mc_log() { printf '%s\n' "$*" >> "$CX/log"; }
  mc_issue_comment() { printf '%s\n---\n' "$3" >> "$CX/comments"; return "${CX_CMT_RC:-0}"; }
  mc_red_rerun() { echo rerun >> "$CX/reruns"; }
  gh_rest() {
    printf '%s\n' "$2" >> "$CX/reads"
    local s="${2#*/commits/}"; s="${s%%/*}"
    case "$2" in
      */status\?*) [ -e "$CX/st-fail" ] && { GH_REST_STATUS=502; return 75; }
                   GH_REST_STATUS=200; cat "$CX/st.$s" 2>/dev/null || echo '{"state":"success","total_count":0,"statuses":[]}' ;;
      *) GH_REST_STATUS=200; echo '[]' ;;
    esac
  }
  # tick — the pr_worker call-site line, then the red ladder it guards.
  tick() { if command -v mc_deploy_author_hold >/dev/null 2>&1 && mc_deploy_author_hold; then return 0; fi; mc_red_rerun; return 1; }
  # shellcheck source=bin/merge-conductor.d/bh-10978-deploy-author-refused.sh
  . "$CFRAG"
}
cnt() { if [ -f "$1" ]; then grep -c -- "${2:-.}" "$1"; else echo 0; fi; }
(
  F=0; no() { F=$((F+1)); echo "FAIL: deploy-author-refused: $1"; }
  cx_env "$T/c" "$T/c/pr-state.tsv"
  P=p1 SLUG=o/r NUM=41 KEY='o/r#41' URL=https://github.com/o/r/pull/41 ACTIONS=1 KILL=0; unset MC_DEPLOY_AUTHOR_HOLD
  st_json 2 "ci/build|success|ok" "Vercel|failure|$REFUSE ${H1:0:7}" > "$CX/st.$H1"
  st_json 1 "Vercel|failure|Deployment has failed" > "$CX/st.$H2"
  # C1: red + refused.
  HEAD=$H1 CI=red; rc=0; tick || rc=$?
  [ "$rc" = 0 ] || no "C1 a refused red head is HELD (rc $rc)"
  [ "$(mc_row_field "$KEY" 2)" = BLOCKED_HUMAN ] || no "C1 row state '$(mc_row_field "$KEY" 2)', want BLOCKED_HUMAN"
  [ "$(mc_row_field "$KEY" 7)" = "$WHY1" ] || no "C1 row why '$(mc_row_field "$KEY" 7)', want '$WHY1'"
  [ "$(cnt "$CX/comments" '^---$')" = 1 ] || no "C1 one PR comment (got $(cnt "$CX/comments" '^---$'))"
  grep -q 'HARNESS_GIT_EMAIL' "$CX/comments" && grep -qF "<!-- bh-deploy-author-refused:$H1 -->" "$CX/comments" \
    || no "C1 the comment names HARNESS_GIT_EMAIL and carries the head marker"
  [ "$(cnt "$CX/log" 'BLOCKED_HUMAN deploy-author-refused on')" = 1 ] || no "C1 one park log line: $(cat "$CX/log")"
  [ "$(cnt "$CX/reruns")" = 0 ] || no "C1 a refused head gets 0 reruns"
  cp "$ROWS" "$T/c1-row.tsv"
  # C2: a second tick on the same head reads nothing and posts nothing.
  : > "$CX/reads"; rc=0; tick || rc=$?
  [ "$rc" = 0 ] && [ "$(cnt "$CX/reads")" = 0 ] || no "C2 second tick: rc $rc, reads $(cnt "$CX/reads"), want 0 and 0"
  [ "$(cnt "$CX/comments" '^---$')" = 1 ] || no "C2 no second comment"
  # C3: a new green head with no mark costs 0 reads.
  HEAD=$H2 CI=green; rc=0; mc_deploy_author_hold || rc=$?
  [ "$rc" = 1 ] && [ "$(cnt "$CX/reads")" = 0 ] || no "C3 green head: rc $rc, reads $(cnt "$CX/reads"), want 1 and 0"
  # C4: the new head goes red with a plain build failure: not parked, darclear, the ladder runs.
  HEAD=$H2 CI=red; rc=0; tick || rc=$?
  [ "$rc" = 1 ] && [ "$(cnt "$CX/reruns")" = 1 ] || no "C4 a plain red runs the ladder (rc $rc, reruns $(cnt "$CX/reruns"))"
  mc_attempt_has "darclear $KEY $H2" || no "C4 the darclear mark is written"
  n=$(cnt "$CX/reads"); tick; [ "$(cnt "$CX/reads")" = "$n" ] || no "C4 a darclear head is not read again"
  # C5: status read 502 -> held this tick, no row write, one UNREAD line.
  KEY='o/r#42' NUM=42 HEAD=$H1 CI=red; : > "$CX/st-fail"; : > "$CX/reruns"
  rc=0; tick || rc=$?; tick
  [ "$rc" = 0 ] || no "C5 an unread head is held (rc $rc)"
  [ -z "$(mc_row_field "$KEY" 2)" ] || no "C5 an unread head writes no row"
  [ "$(cnt "$CX/log" "$KEY deploy-author check UNREAD.*HTTP 502")" = 1 ] || no "C5 one UNREAD line with HTTP 502: $(cat "$CX/log")"
  [ "$(cnt "$CX/reruns")" = 0 ] || no "C5 an unread head gets no rerun"
  rm -f "$CX/st-fail"
  # C6: the switch off.
  KEY='o/r#43' NUM=43; : > "$CX/reads"; rc=0; MC_DEPLOY_AUTHOR_HOLD=0 mc_deploy_author_hold || rc=$?
  [ "$rc" = 1 ] && [ "$(cnt "$CX/reads")" = 0 ] || no "C6 MC_DEPLOY_AUTHOR_HOLD=0: rc $rc, reads $(cnt "$CX/reads")"
  # C7: green, but the BH-9071 E2E hold marked the head red.
  KEY='o/r#44' NUM=44 CI=green; mc_attempt_put "e2eredhold $KEY $H1"
  rc=0; mc_deploy_author_hold || rc=$?
  [ "$rc" = 0 ] && [ "$(mc_row_field "$KEY" 2)" = BLOCKED_HUMAN ] || no "C7 an e2eredhold head is read and parked (rc $rc)"
  # C8: a POST that fails is not marked posted and is tried on the next tick.
  KEY='o/r#45' NUM=45 CI=red; n=$(cnt "$CX/comments" '^---$')
  CX_CMT_RC=1 tick; mc_attempt_has "darcmt $KEY $H1" && no "C8 a failed POST is not marked posted"
  tick; mc_attempt_has "darcmt $KEY $H1" || no "C8 the next tick posts the comment"
  [ "$(cnt "$CX/comments" '^---$')" = $((n + 2)) ] || no "C8 two POST tries in all"
  # C9: observe mode posts nothing and logs one WOULD line.
  KEY='o/r#46' NUM=46 ACTIONS=0; n=$(cnt "$CX/comments" '^---$'); tick; tick
  [ "$(cnt "$CX/comments" '^---$')" = "$n" ] && [ "$(cnt "$CX/log" "WOULD $KEY")" = 1 ] || no "C9 observe: no POST, one WOULD line"
  # C10: the row write is refused -> held this tick, no park line, no comment.
  ( CX_TR_RC=3 cx_env "$T/c10" "$T/c10/pr-state.tsv"; P=p1 SLUG=o/r NUM=47 KEY='o/r#47' HEAD=$H1 CI=red ACTIONS=1 KILL=0
    st_json 1 "Vercel|failure|$REFUSE ${H1:0:7}" > "$CX/st.$H1"; rc=0; tick || rc=$?
    [ "$rc" = 0 ] && [ "$(cnt "$CX/comments")" = 0 ] && [ "$(cnt "$CX/log" 'BLOCKED_HUMAN deploy-author-refused on')" = 0 ] \
      && [ "$(cnt "$CX/log" 'row write was refused (rc 3)')" = 1 ] && [ "$(cnt "$CX/reruns")" = 0 ] ) \
    || no "C10 a refused row write: held, no park line, no comment, no rerun"
  echo "part C: $F failed"; exit "$F"
)
FAIL=$((FAIL + $?))

# ============================================================================
# Part S — the call sites in the real drivers.
# ============================================================================
# fn_lines <file> <fn> — the line range "start end" of a top-level function.
fn_lines() { awk -v n="$2" '!s && $0 ~ "^"n"\\(\\) *\\{" {s=NR; if ($0 ~ /\}[ \t]*$/) {print s, NR; exit}; next}
  s && /^\}/ {print s, NR; exit}' "$1"; }
read -r S E < <(fn_lines "$DIR/bin/merge-conductor.sh" pr_worker)
first_in() { awk -v s="$2" -v e="$3" -v re="$4" 'NR > s && NR < e && $0 ~ re {print NR; exit}' "$1"; }
MCH=$(first_in "$DIR/bin/merge-conductor.sh" "${S:-0}" "${E:-0}" 'mc_ci_hung_check')
MCD=$(first_in "$DIR/bin/merge-conductor.sh" "${S:-0}" "${E:-0}" 'mc_deploy_author_hold; then return 0')
MCR=$(first_in "$DIR/bin/merge-conductor.sh" "${S:-0}" "${E:-0}" 'mc_red_rerun')
[ -n "$MCD" ] && [ -n "$MCH" ] && [ -n "$MCR" ] && [ "$MCH" -lt "$MCD" ] && [ "$MCD" -lt "$MCR" ] && ok \
  || bad "S1 pr_worker: the hold call must sit after mc_ci_hung_check and before mc_red_rerun (lines '$MCH' '$MCD' '$MCR')"
BRF="$DIR/bin/blocked-resolver.sh"
read -r S E < <(fn_lines "$BRF" br_from_conductor)
BU=$(first_in "$BRF" "${S:-0}" "${E:-0}" '^ *\\*\\) declare -F br_dar_conductor_skip >/dev/null && br_dar_conductor_skip "\\$key" "\\$why" "\\$url" \\|\\| br_unmapped "\\$key" "\\$why" "\\$url" unmapped; continue ;;')
[ -n "$BU" ] && ok || bad "S1 br_from_conductor: the unmapped arm must ask br_dar_conductor_skip before it calls the reason unmapped"
read -r S E < <(fn_lines "$BRF" br_one)
BP=$(first_in "$BRF" "${S:-0}" "${E:-0}" 'prh_gate "\\$p"')
[ -n "$BP" ] && sed -n "${BP}p" "$BRF" | grep -qF '! prh_gate "$p" "$rkey" "$reason" "$url" "$tkey" || (declare -F br_dar_skip >/dev/null && br_dar_skip "$p" "$rkey" "$reason" "$url"); then br_reset_token; return 3' && ok \
  || bad "S1 br_one: the prh_gate line must ask br_dar_skip after prh_gate and return 3 on a skip (prh_gate at '$BP')"

# ============================================================================
# Part R — the resolver. br_from_conductor, br_unmapped and br_reason_of are
# lifted from the real files by name; lane-alert is a counter.
# ============================================================================
lift() { local r; r=$(fn_lines "$1" "$2"); [ -n "$r" ] && sed -n "${r% *},${r#* }p" "$1"; }
(
  F=0; no() { F=$((F+1)); echo "FAIL: deploy-author-refused: $1"; }
  RD="$T/r"; H="$RD/h"; ST="$RD/st"; mkdir -p "$H/bin" "$ST"; OBSERVE=1
  printf '#!/bin/bash\necho "$*" >> %q\n' "$RD/alerts" > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
  eval "$(lift "$BRF" br_from_conductor)"; eval "$(lift "$BRF" br_unmapped)"
  eval "$(lift "$DIR/bin/lib/br/ladder.sh" br_reason_of)"; eval "$(lift "$DIR/bin/lib/br/record.sh" br_rkey)"
  command -v br_from_conductor >/dev/null && command -v br_unmapped >/dev/null && command -v br_reason_of >/dev/null \
    || { echo "FAIL: deploy-author-refused: R cannot lift the resolver functions"; exit 1; }
  say() { printf '%s\n' "$*" >> "$RD/say"; }
  mc_ttl() { echo 3600; }; br_key_in_only() { return 0; }; br_rereview_inflight() { return 1; }
  br_prov_promote() { return 1; }; br_handoff_rows() { return 2; }; br_handoff_lines() { :; }; br_conductor_emit() { printf '%s %s\n' "$1" "$2" >> "$RD/emits"; }
  MC_ROWS="$RD/pr-state.tsv"
  . "$RFRAG" || { echo "FAIL: deploy-author-refused: R cannot source the fragment"; exit 1; }
  br_dar_conductor_skip 'o/r#60' 'hotfix-migration-hold: x' u && no "R1 br_dar_conductor_skip claims a why that is not deploy-author-refused"
  { cat "$T/c1-row.tsv" 2>/dev/null; row 'o/r#52' RED_TWICE "$H2" "red-twice: CI red after one rerun"; } > "$MC_ROWS"
  grep -q '^o/r#41	BLOCKED_HUMAN	' "$MC_ROWS" || no "R1 setup: the C1 row is missing"
  br_from_conductor
  [ "$(cnt "$RD/emits" 'o/r#41')" = 0 ] || no "R1 a deploy-author-refused park is emitted to no rung"
  [ "$(cnt "$RD/emits" 'o/r#52 red-twice')" = 1 ] || no "R1 control: the red-twice row is still emitted"
  [ "$(cnt "$RD/alerts")" = 0 ] || no "R1 no alert for the park: $(cat "$RD/alerts" 2>/dev/null)"
  [ "$(cnt "$RD/say" '^deploy-author-refused-skip o/r#41: deploy host refused the commit author')" = 1 ] \
    || no "R1 one skip line: $(cat "$RD/say" 2>/dev/null)"
  # R3: no rung maps the reason, on purpose.
  [ -z "$(br_reason_of "$WHY1")" ] || no "R3 br_reason_of maps deploy-author-refused to '$(br_reason_of "$WHY1")'"
  # R2, R4, R5: br_dar_skip, the gate br_one asks for every source.
  br_unmapped() { printf '%s|%s|%s\n' "$1" "$4" "$5" >> "$RD/skips"; }
  H="$DIR"; . "$RFRAG" || { echo "FAIL: deploy-author-refused: R cannot source the fragment"; exit 1; }
  row 'o/r#53' WAIT_CI "$H1" "-" >> "$MC_ROWS"
  br_dar_skip p1 o-r-41 review-changes-requested https://github.com/o/r/pull/41 || no "R2 a parked PR is skipped"
  grep -q '^o/r#41|skip|deploy host refused the commit author' "$RD/skips" || no "R2 one skip call: $(cat "$RD/skips" 2>/dev/null)"
  br_dar_skip p1 o-r-53 red-twice https://github.com/o/r/pull/53 && no "R4 a WAIT_CI row is not skipped"
  br_dar_skip p1 o-r-41 red-twice https://gitlab.com/o/r/-/merge_requests/41 && no "R5 a non-GitHub url is not skipped"
  [ "$(cnt "$RD/skips")" = 1 ] || no "R4/R5 add no skip call"
  echo "part R: $F failed"; exit "$F"
)
FAIL=$((FAIL + $?))
(
  # R6: the lib absent on the box -> rc 1 (fail-open, the rungs run as before).
  H="$T/nolib"; mkdir -p "$H"; MC_ROWS="$T/c1-row.tsv"; br_unmapped() { :; }
  . "$RFRAG" 2>/dev/null || exit 1
  br_dar_skip p1 o-r-41 red-twice https://github.com/o/r/pull/41 && { echo "FAIL: deploy-author-refused: R6 no lib must not skip"; exit 1; }
  exit 0
)
FAIL=$((FAIL + $?))

# ============================================================================
# Part A — the REAL bin/review-autopilot.sh on a copy of the scratch fixture of
# tests/review-autopilot-dedupe.bh-3930-test.sh (no review-bought lib: the
# ledger skip is passed over). The conductor row is written by the fragment.
# ============================================================================
# shellcheck source=tests/lib/verdict-fixture.sh
. "$DIR/tests/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
# shellcheck source=tests/lib/model-route-stub.sh
. "$DIR/tests/lib/model-route-stub.sh" || exit 1
unset VERDICT_SINGLE_HOME REVIEW_DEDUPE AGENT_CALL_GUARD_STAGE AGENT_CALL_FP
NOW=$(date -u +%s)
CREATED=$(date -u -d "@$((NOW - 46800))" '+%Y-%m-%dT%H:%M:%SZ')
AT="$T/a"; AH="$AT/h"
# scratch-closure-allow: part A copies the exact lib set of the tests/review-autopilot-dedupe.bh-3930-test.sh fixture; a closure install would also bring bin/lib/review-bought.sh, whose real ledger reads this suite must not make
mkdir -p "$AH/bin/lib/mc" "$AH/logs" "$AH/locks" "$AH/env" "$AH/state" "$AT/fakebin"
cp "$DIR/bin/review-autopilot.sh" "$DIR/bin/fleet-conf.sh" "$AH/bin/"
cp "$DIR/bin/lib/gh-pr-list.sh" "$DIR/bin/lib/merge-conductor-lib.sh" "$DIR/bin/lib/gh-rest.sh" \
   "$DIR/bin/lib/gh-rest-var.sh" "$DIR/bin/lib/review-model.sh" "$AH/bin/lib/"
cp "$DIR"/bin/lib/mc/*.sh "$AH/bin/lib/mc/"
[ -r "$LIB" ] && cp "$LIB" "$AH/bin/lib/"
printf 'p1 o/p1 - - 2 box-p1 192.0.2.1\n' > "$AH/fleet.conf"
: > "$AH/env/global.env"
mrs_fixture "$AH" p1
ASHA=0123456789abcdef0123456789abcdef01234567; AOLD=fedcba9876543210fedcba9876543210fedcba98
AKEY="$AH/state/review-autopilot/o-p1-7-${ASHA:0:12}"; ALOG="$AH/logs/review-autopilot.log"
AROWS="$AH/state/merge-conductor/pr-state.tsv"
jq -n --arg sha "$ASHA" --arg c "$CREATED" \
  '[{number:7,html_url:"https://github.com/o/p1/pull/7",title:"BH-x: a thing",
     body:"Closes #7",head:{sha:$sha,ref:"ticket/x"},base:{ref:"main"},
     draft:false,user:{login:"operator",type:"User"},created_at:$c,updated_at:$c,
     merged_at:null,closed_at:null,labels:[],state:"open"}]' > "$AT/pulls.json"
{ printf '#!/bin/bash\nT=%q\n' "$AT"; cat <<'EOS'
if [ "${1:-}" = pr ] && [ "${2:-}" = comment ]; then echo post >> "$T/post-count.txt"; exit 0; fi
case "$*" in
  api\ repos/o/p1/pulls*|*repos/o/p1/pulls\?*)
    case "$*" in *" -i "*) printf 'HTTP/2.0 200 OK\r\n\r\n' ;; esac
    cat "$T/pulls.json" ;;
  *"pr diff"*--name-only*)  printf 'bin/x.sh\n' ;;
  *"pr diff"*)              printf 'diff --git a/bin/x.sh b/bin/x.sh\n+echo hi\n' ;;
  *"pr view"*--json\ body*) printf 'Closes #7\n' ;;
  *"pr view"*)              printf 'mergeable=MERGEABLE mergeState=CLEAN checks=ci=SUCCESS\n' ;;
  *)                        : ;;
esac
exit 0
EOS
} > "$AT/fakebin/gh"
{ printf '#!/bin/bash\nT=%q\n' "$AT"; cat <<'EOS'
printf '%s\n' "$*" >> "$T/agent-calls.txt"
printf 'Nothing deferred.\n\nVERDICT: MERGE — reads fine\n' > "$5"
exit 0
EOS
} > "$AH/bin/agent-call.sh"
printf '#!/bin/bash\nexit 0\n' > "$AH/bin/beat.sh"
chmod +x "$AT/fakebin/gh" "$AH/bin/agent-call.sh" "$AH/bin/beat.sh"
ARUN() { scratch_rm "$AH/state/review-autopilot"; : > "$AT/agent-calls.txt"; : > "$ALOG"
         ( PATH="$AT/fakebin:$PATH" HARNESS="$AH" FLEET_CONF="$AH/fleet.conf" GH_TOKEN="" \
           bash "$AH/bin/review-autopilot.sh" >>"$AT/run.log" 2>&1 ) || true; }
ACALLS() { wc -l < "$AT/agent-calls.txt" | tr -d ' '; }
# The conductor parks o/p1#7 on head $1 through the real fragment (part C's stubs).
apark() { ( cx_env "$AT/cx-$1" "$AROWS"; P=p1 SLUG=o/p1 NUM=7 KEY='o/p1#7' URL=https://github.com/o/p1/pull/7 \
            ACTIONS=0 KILL=0 HEAD="$1" CI=red
            st_json 1 "Vercel|failure|$REFUSE ${1:0:7}" > "$CX/st.$1"; mc_deploy_author_hold ) >/dev/null 2>&1; }
# A1: the conductor parked this head -> no review bought.
rm -f "$AROWS"; apark "$ASHA"
grep -q "^o/p1#7	BLOCKED_HUMAN	.*deploy-author-refused: .*head=${ASHA:0:8}" "$AROWS" 2>/dev/null && ok \
  || bad "A1 setup: the fragment did not park o/p1#7 (rows: $(cat "$AROWS" 2>/dev/null))"
ARUN
[ "$(ACALLS)" = 0 ] && ok || bad "A1 a parked head buys no review (calls=$(ACALLS)): $(tail -3 "$ALOG")"
head -1 "$AKEY" 2>/dev/null | grep -qE '^skipped .*: deploy-author-refused \(conductor BLOCKED_HUMAN\)$' && ok \
  || bad "A1 record: '$(head -1 "$AKEY" 2>/dev/null)'"
[ "$(grep -c 'deploy host refused the commit author (conductor parked BLOCKED_HUMAN) — no review bought' "$ALOG")" = 1 ] && ok \
  || bad "A1 one log line: $(cat "$ALOG")"
# A2: no rows file -> today's behavior, one review.
rm -f "$AROWS"; ARUN
[ "$(ACALLS)" = 1 ] && ok || bad "A2 no conductor row: one review (calls=$(ACALLS)): $(tail -3 "$ALOG")"
# A3: the row is parked on an OLDER head -> one review.
apark "$AOLD"; ARUN
[ "$(ACALLS)" = 1 ] && ok || bad "A3 a park on an older head does not cover this head (calls=$(ACALLS))"

echo "deploy-author-refused.bh-10978: $PASS ok, $FAIL failed"
[ "$FAIL" = 0 ]
