#!/bin/bash
# tests/issue-record-pool-mc.bh-11117-test.sh — BH-11117 (slice 2c of
# BH-10199): the comment-list reads of fly-pool and merge-conductor go through
# the issue record (bin/lib/issue-record.sh irr_read, bin/lib/issue-record-list.sh
# irr_list_comments).
#
#   F1  fly-pool, block `# >>> issue record (BH-11117)` of bin/fly-pool.sh:
#       POOL_IRR_STEP from the knob GH_SOURCE_ISSUES; the lane's GH_SOURCE off
#       and no lib on the box are off
#   F2  the hold read of a listed ticket (pool_hold_check_issue): the verdict
#       and rc of hold_check_issue in off and shadow; a record hit makes 0
#       GitHub calls; a miss reads GitHub once and writes the answer back; a
#       failed read is the same `unreadable` line in off and shadow
#   F3  the re-arm read (pool_newest_rearm_at): the same timestamp in off,
#       shadow and record; a failed read prints an empty line
#   F4  the wiring: pool_hold_check and pool_newest_rearm_at use the block;
#       the ai-build listing and hold_check stay on GitHub
#   F5  the knob catalog/lanes.d/fly-pool.knobs.d/GH_SOURCE_ISSUES.json
#   F6  the fixture tick: 10 listed tickets, GitHub calls per step
#   M1  merge-conductor, fragment bin/merge-conductor.d/bh-11117-issue-record.sh:
#       the step of mc_issue_comments (read at each call); the fragment
#       defines one function and sets no variable; without the fragment the
#       dispatch mc_issue_comments_read (bin/lib/mc/queue.sh) is GitHub only
#   M2  mc_issue_comments_read: the stdout and rc of gh_rest_issue_comments;
#       the 1000 cap is never written back
#   M3  the 8 call lines read mc_issue_comments_read; the reads that need
#       fields the record lacks stay on GitHub
#   M4  the knob catalog/lanes.d/merge-conductor.knobs.d/GH_SOURCE_ISSUES.json
#   M5  the fixture tick: 10 PR threads, GitHub calls per step
#
# No vendor is called (BH-7563): gh is a local stub script, gh_rest_issue_comments
# and gh_rest are local stub functions, and the jobs worker is a stub _jobs_req.
# Fixture times only; no sleep. CI does not set HARNESS_TEST_SANDBOX, so every
# seam is set here.
# Run from anywhere: bash tests/issue-record-pool-mc.bh-11117-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

H="$T/h"; mkdir -p "$H/logs" "$H/bin/lib" "$T/fakebin" "$T/tmp"
export HARNESS="$H" TMPDIR="$T/tmp"
export IRR_NOW=1795000000
unset GH_SOURCE GH_SOURCE_LANE GH_SOURCE_ISSUES IRR_LANE IRR_STEP POOL_IRR_STEP
# gh: the fixture comment list for a --paginate comments read; a failure when
# $T/gh-fail exists. Each call is one line in $T/gh.txt.
ghfake_install "$T/fakebin/gh" --log "${T}/gh.txt" --then-rc 1
ghfake_route "$T/fakebin/gh" '*"/comments?per_page=100"*' --if -f "${T}/gh-fail" --err 'HTTP 502: fixture failure' --rc 1 --else --true --fi --true --cat "${T}/gh-comments.json" --rc 0
ghfake_route "$T/fakebin/gh" '*' --if -f "${T}/gh-fail" --err 'HTTP 502: fixture failure' --rc 1 --else --true --fi --true
chmod +x "$T/fakebin/gh"; export PATH="$T/fakebin:$PATH"

# TEST-CHANGE (BH-11527): the block's comment reads go through bin/lib/tracker/gh-thread.sh.
for L in bin/lib/issue-record-list.sh bin/lib/issue-record.sh bin/lib/prr-shadow.sh bin/lib/hold.sh bin/lib/tracker/gh-thread.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null || bad "setup: could not install $L"
done

FP="$DIR/bin/fly-pool.sh"
awk '/^# >>> issue record \(BH-11117\)/{f=1} f{print} /^# <<< issue record \(BH-11117\)/{exit}' "$FP" > "$T/fpblock.sh"
{ grep -E '^POOL_REARM_(NEG_)?RE=' "$FP"; awk '/^pool_newest_rearm_at\(\) \{/{f=1} f{print} f && /^}/{exit}' "$FP"; } > "$T/rearm.sh"
MCF="$DIR/bin/merge-conductor.d/bh-11117-issue-record.sh"
awk '/^mc_issue_comments_read\(\) \{/{f=1} f{print} f && /^}/{exit}' "$DIR/bin/lib/mc/queue.sh" > "$T/mcdisp.sh"
if ! grep -q '^pool_hold_check_issue() {' "$T/fpblock.sh" || [ ! -r "$MCF" ] || ! grep -q '^mc_issue_comments_read() {' "$T/mcdisp.sh"; then
  echo "FAIL: setup: no '# >>> issue record (BH-11117)' block with pool_hold_check_issue in bin/fly-pool.sh, or no $MCF"
  echo "issue-record-pool-mc.bh-11117: $PASS passed, 1 failed"; exit 1
fi

AT1='2026-11-27T04:00:00Z'; AT2='2026-11-27T05:00:00Z'
IJ='{"number":5,"state":"open","title":"T","body":"b","labels":[{"name":"ai-build"}],"user":{"login":"operator","type":"User"}}'
gh_comments() { # <body> [login] [type] — one comment
  jq -nc --arg b "$1" --arg l "${2:-operator}" --arg t "${3:-User}" --arg a "$AT1" \
    '[{id: 11, body: $b, created_at: $a, updated_at: $a, html_url: "u", user: {login: $l, type: $t}}]' > "$T/gh-comments.json"
}
rec() { # <why|null> <body> [rev] [login] [type]
  jq -nc --arg w "$1" --arg b "$2" --argjson rv "${3:-3}" --arg l "${4:-operator}" --arg t "${5:-User}" --arg a1 "$AT1" --arg a2 "$AT2" '{
    row: {rev: $rv, state: "open", title: "T", body: "b", labels: ["ai-build"], gh_updated_at: $a2},
    comments: [{comment_id: 11, author: $l, author_type: $t, gh_created_at: $a1, gh_updated_at: $a1, body: $b, truncated: 0}],
    why: (if $w == "null" then null else $w end), sync: {synced_at: $a2, mark: $a2, age_s: 10}}' > "$T/rec.json"
}
reset() { rm -f "$T"/gh.txt "$T"/jobs.txt "$T"/put.json "$T"/gh-404 "$T"/gh-fail "$H/logs/prr-shadow.log"
  scratch_rm "$H/state/issue-record-claim"; gh_comments "${1:-HOLD}"; rec null "${1:-HOLD}"; }
cnt()    { if [ -f "$2" ]; then grep -cF -- "$1" "$2"; else echo 0; fi; }
n_gh()   { cnt '' "$T/gh.txt"; }
n_jobs() { cnt "${1:-}" "$T/jobs.txt"; }
n_put()  { cnt '' "$T/put.json"; }
n_log()  { cnt "$1" "$H/logs/prr-shadow.log"; }

# The stubs every run shares: the jobs worker and the REST list reader.
STUBS='
gh_rest_issue_comments() {
  printf "LIST %s %s %s\n" "$1" "$2" "${3:-200}" >> "$T/gh.txt"
  [ -f "$T/gh-404" ] && { GH_REST_STATUS=404; return 44; }
  GH_REST_STATUS=200; jq -c --argjson m "${3:-200}" ".[:\$m]" "$T/gh-comments.json"; }
gh_rest() { printf "%s %s\n" "$1" "$2" >> "$T/gh.txt"; GH_REST_STATUS=502; return 75; }
_jobs_req() { printf "%s %s\n" "$1" "$2" >> "$T/jobs.txt"
  case "$1 $2" in
    "GET /api/issue-records?"*) [ -f "$T/rec.json" ] && { cat "$T/rec.json"; return 0; }; return 1 ;;
    "PUT /api/issue-records") printf "%s\n" "$3" >> "$T/put.json"; echo "{\"applied\":true,\"rev\":9}" ;;
    "POST /api/issue-record-syncs/claim") echo "{\"due\":false}" ;;
    *) return 1 ;;
  esac; }
'

# fp <call> <env…> — hold.sh, the stubs, then the fly-pool block in a fresh
# shell; <call> runs after. Prints what <call> prints.
fp() {
  local call="$1"; shift
  env "$@" HARNESS="$H" T="$T" DIR="$DIR" IJ="$IJ" bash -c '
    set -uo pipefail
    . "$DIR/bin/lib/hold.sh"
    '"$STUBS"'
    . "$T/fpblock.sh"
    POOL_SLUG=o/r; declare -A _POOL_COMMENT_CACHE=()
    . "$T/rearm.sh"
    '"$call"
}
HOLD='out=$(pool_hold_check_issue o/r 5 "$IJ"); rc=$?; printf "%s|%s|%s" "$POOL_IRR_STEP" "$rc" "$out"'
REARM='out=$(pool_newest_rearm_at 5); printf "%s|%s" "$POOL_IRR_STEP" "$out"'
step_of() { printf '%s' "${1%%|*}"; }
rest_of() { printf '%s' "${1#*|}"; }

# ── F1 the fly-pool step ────────────────────────────────────────────────────
reset; got=$(fp "$HOLD" GH_SOURCE_ISSUES=record)
eq "F1 record step" "$(step_of "$got")" record
eq "F1 record GitHub calls" "$(n_gh)" 0
eq "F1 record jobs GET" "$(n_jobs 'GET /api/issue-records')" 1
reset; got=$(fp "$HOLD" GH_SOURCE_ISSUES=off)
eq "F1 off step" "$(step_of "$got")" off; eq "F1 off jobs calls" "$(n_jobs)" 0; eq "F1 off GitHub calls" "$(n_gh)" 1
# The default is record (the operator, 2026-11-30): an empty or unset knob is record.
reset; got=$(fp "$HOLD" GH_SOURCE_ISSUES=)
eq "F1 empty step is record" "$(step_of "$got")" record
eq "F1 empty: jobs GET" "$(n_jobs 'GET /api/issue-records')" 1; eq "F1 empty: GitHub calls" "$(n_gh)" 0
reset; got=$(fp "$HOLD" -u GH_SOURCE_ISSUES)
eq "F1 unset step is record" "$(step_of "$got")" record; eq "F1 unset: GitHub calls" "$(n_gh)" 0
reset; got=$(fp "$HOLD" GH_SOURCE_ISSUES=shadow)
eq "F1 shadow step" "$(step_of "$got")" shadow
eq "F1 shadow jobs GET" "$(n_jobs 'GET /api/issue-records')" 1; eq "F1 shadow GitHub calls" "$(n_gh)" 1
reset; got=$(fp "$HOLD" GH_SOURCE_ISSUES=record GH_SOURCE=off GH_SOURCE_LANE=fly-pool)
eq "F1 lane GH_SOURCE off" "$(step_of "$got")" off; eq "F1 lane off jobs calls" "$(n_jobs)" 0
reset; got=$(fp "$HOLD" GH_SOURCE_ISSUES=record GH_SOURCE=off GH_SOURCE_LANE=pipeline-health)
eq "F1 another lane's pinned GH_SOURCE is not this lane's" "$(step_of "$got")" record
H0="$H"; H="$T/bare"; mkdir -p "$H/bin/lib"
reset; got=$(fp "$HOLD" GH_SOURCE_ISSUES=record)
eq "F1 no lib on the box is off" "$(step_of "$got")" off; eq "F1 no lib jobs calls" "$(n_jobs)" 0; eq "F1 no lib GitHub calls" "$(n_gh)" 1
H="$H0"

# ── F2 the hold read ────────────────────────────────────────────────────────
for body in HOLD "looks fine"; do
  reset "$body"; off=$(rest_of "$(fp "$HOLD" GH_SOURCE_ISSUES=off)")
  reset "$body"; sh=$(rest_of "$(fp "$HOLD" GH_SOURCE_ISSUES=shadow)")
  reset "$body"; rh=$(rest_of "$(fp "$HOLD" GH_SOURCE_ISSUES=record)"); rgh=$(n_gh)
  eq "F2 [$body] shadow = off" "$sh" "$off"
  eq "F2 [$body] record hit = off" "$rh" "$off"
  eq "F2 [$body] record hit GitHub calls" "$rgh" 0
done
eq "F2 a plain comment is clear, rc 0" "$(cut -d'|' -f1 <<<"$off")" 0
reset HOLD; got=$(rest_of "$(fp "$HOLD" GH_SOURCE_ISSUES=off)")
eq "F2 HOLD verdict rc" "${got%%|*}" 1
case "${got#*|}" in held*) ok ;; *) bad "F2 HOLD verdict: got [${got#*|}]" ;; esac
reset HOLD; rec no-backfill HOLD; got=$(rest_of "$(fp "$HOLD" GH_SOURCE_ISSUES=record)")
eq "F2 record miss rc" "${got%%|*}" 1
eq "F2 record miss GitHub reads" "$(n_gh)" 1
eq "F2 record miss written back" "$(n_put)" 1
eq "F2 PRR_MISS" "$(n_log 'PRR_MISS lane=fly-pool key=o/r#5@comments why=no-backfill')" 1
reset HOLD; rec null "other"; got=$(fp "$HOLD" GH_SOURCE_ISSUES=shadow)
eq "F2 shadow difference logged" "$(n_log 'PRR_SHADOW lane=fly-pool key=o/r#5@comments')" 1
eq "F2 shadow difference written back" "$(n_put)" 1
case "$(rest_of "$got")" in "1|held"*) ok ;; *) bad "F2 shadow acts on GitHub: got [$got]" ;; esac
reset HOLD; : > "$T/gh-fail"; o5=$(rest_of "$(fp "$HOLD" GH_SOURCE_ISSUES=off)")
reset HOLD; : > "$T/gh-fail"; s5=$(rest_of "$(fp "$HOLD" GH_SOURCE_ISSUES=shadow)")
eq "F2 failed read off rc" "${o5%%|*}" 2
eq "F2 failed read shadow = off" "$s5" "$o5"
eq "F2 failed read text" "${o5#*|}" "unreadable	HTTP 502: fixture failure"
eq "F2 failed read no PUT" "$(n_put)" 0

# ── F3 the re-arm read ──────────────────────────────────────────────────────
reset RETRY; off=$(rest_of "$(fp "$REARM" GH_SOURCE_ISSUES=off)")
reset RETRY; sh=$(rest_of "$(fp "$REARM" GH_SOURCE_ISSUES=shadow)")
reset RETRY; rh=$(rest_of "$(fp "$REARM" GH_SOURCE_ISSUES=record)"); rgh=$(n_gh)
eq "F3 off timestamp" "$off" "$AT1"
eq "F3 shadow = off" "$sh" "$off"; eq "F3 record hit = off" "$rh" "$off"; eq "F3 record hit GitHub calls" "$rgh" 0
reset RETRY; rec null RETRY 3 mergify Bot; got=$(rest_of "$(fp "$REARM" GH_SOURCE_ISSUES=record)")
eq "F3 a bot RETRY in the record does not re-arm" "$got" ""
reset RETRY; : > "$T/gh-fail"; o5=$(fp "$REARM" GH_SOURCE_ISSUES=off)
reset RETRY; : > "$T/gh-fail"; s5=$(fp "$REARM" GH_SOURCE_ISSUES=shadow)
eq "F3 failed read off is empty" "$(rest_of "$o5")" ""; eq "F3 failed read shadow is empty" "$(rest_of "$s5")" ""
eq "F3 failed read no PUT" "$(n_put)" 0

# ── F4 the wiring ───────────────────────────────────────────────────────────
PHC=$(awk '/^pool_hold_check\(\) \{/{f=1} f{print} f && /^}/{exit}' "$FP")
eq "F4 pool_hold_check no longer calls hold_check_issue itself" "$(grep -cE '[^_]hold_check_issue "\$POOL_SLUG"' <<<"$PHC")" 0
eq "F4 pool_hold_check reads through the block" "$(grep -c ' pool_hold_check_issue "\$POOL_SLUG" "\$ticket" "\$ij"' <<<"$PHC")" 1
eq "F4 an unlisted ticket stays on hold_check" "$(grep -c ' hold_check "\$POOL_SLUG" "\$ticket"' <<<"$PHC")" 1
RA=$(cat "$T/rearm.sh")
eq "F4 the re-arm read goes through pool_irr_comments" "$(grep -c 'pool_irr_comments pool_rearm_gh "\$POOL_SLUG" "\$ticket"' <<<"$RA")" 1
eq "F4 no direct gh read left in pool_newest_rearm_at" "$(grep -c 'gh api' <<<"$RA")" 0
eq "F4 the listing stays on GitHub" "$(grep -c 'pool_rest_read "repos/\$POOL_SLUG/issues?state=open&labels=ai-build' "$FP")" 1
eq "F4 the block is loaded after hold.sh" \
  "$(awk '/bin\/lib\/hold.sh" \] && \./{h=NR} /^# >>> issue record \(BH-11117\)/{b=NR} END{print (h && b && h < b) ? 1 : 0}' "$FP")" 1

# ── F5 the fly-pool knob ────────────────────────────────────────────────────
K="$DIR/catalog/lanes.d/fly-pool.knobs.d/GH_SOURCE_ISSUES.json"
eq "F5 knob" "$(jq -c '[.env, .default, .read_in, .type]' "$K" 2>/dev/null)" '["GH_SOURCE_ISSUES","record","bin/fly-pool.sh","string"]'

# ── F6 the fixture tick: 10 listed tickets ──────────────────────────────────
ftick() { # <step> <why>
  reset HOLD; rec "$2" HOLD
  local i; for i in 1 2 3 4 5 6 7 8 9 10; do fp "$HOLD" GH_SOURCE_ISSUES="$1" >/dev/null; done
  n_gh
}
FOFF=$(ftick off null); FSH=$(ftick shadow null); FRH=$(ftick record null); FRM=$(ftick record no-backfill)
eq "F6 off" "$FOFF" 10; eq "F6 shadow" "$FSH" 10; eq "F6 record, all hits" "$FRH" 0; eq "F6 record, all misses" "$FRM" 10
echo "F6 fixture tick, 10 listed tickets (hold read): GitHub calls off=$FOFF shadow=$FSH record-hit=$FRH record-miss=$FRM"

# mc <n> <max> <env…> — the stubs, the merge-conductor fragment (unless
# NOFRAG=1) and the dispatch in a fresh shell, then one read of o/r#<n>
# through mc_issue_comments_read. Prints "<rc>|<stdout>".
mc() {
  local n="$1" max="$2"; shift 2
  env "$@" H="$H" HARNESS="$H" T="$T" bash -c '
    set -uo pipefail
    '"$STUBS"'
    [ "${NOFRAG:-0}" = 1 ] || . "$1"
    . "$T/mcdisp.sh"
    out=$(mc_issue_comments_read o/r "$2" "$3"); rc=$?
    printf "%s|%s" "$rc" "$out"' _ "$MCF" "$n" "$max"
}
mrest() { printf '%s' "$1"; }

# ── M1 the merge-conductor step ─────────────────────────────────────────────
reset; mc 5 1000 GH_SOURCE_ISSUES=record >/dev/null
eq "M1 record GitHub calls" "$(n_gh)" 0; eq "M1 record jobs GET" "$(n_jobs 'GET /api/issue-records')" 1
reset; mc 5 1000 GH_SOURCE_ISSUES=off >/dev/null
eq "M1 off jobs calls" "$(n_jobs)" 0; eq "M1 off GitHub calls" "$(n_gh)" 1
reset; mc 5 1000 GH_SOURCE_ISSUES= >/dev/null
eq "M1 empty is record: jobs GET" "$(n_jobs 'GET /api/issue-records')" 1; eq "M1 empty is record: GitHub calls" "$(n_gh)" 0
reset; mc 5 1000 -u GH_SOURCE_ISSUES >/dev/null
eq "M1 unset is record: GitHub calls" "$(n_gh)" 0
reset; mc 5 1000 GH_SOURCE_ISSUES=shadow >/dev/null
eq "M1 shadow jobs GET" "$(n_jobs 'GET /api/issue-records')" 1; eq "M1 shadow GitHub calls" "$(n_gh)" 1
reset; mc 5 1000 GH_SOURCE_ISSUES=record GH_SOURCE=off GH_SOURCE_LANE=merge-conductor >/dev/null
eq "M1 lane GH_SOURCE off: jobs calls" "$(n_jobs)" 0; eq "M1 lane GH_SOURCE off: GitHub calls" "$(n_gh)" 1
reset; mc 5 1000 GH_SOURCE_ISSUES=record NOFRAG=1 >/dev/null
eq "M1 no fragment: jobs calls" "$(n_jobs)" 0; eq "M1 no fragment: GitHub calls" "$(n_gh)" 1
H0="$H"; H="$T/bare"
reset; mc 5 1000 GH_SOURCE_ISSUES=record >/dev/null
eq "M1 no lib on the box: jobs calls" "$(n_jobs)" 0; eq "M1 no lib on the box: GitHub calls" "$(n_gh)" 1
H="$H0"
# The fragment rule (tests/merge-conductor-frags.bh-7453-test.sh F1): only
# its declared function, no variable, no output.
FV=$(env -i PATH="$PATH" H="$T/bare" bash --norc --noprofile -c '
  compgen -v | sort > "$0.v1"; declare -F | sort > "$0.f1"; o=$(. "$1"); . "$1"
  compgen -v | grep -vxE "o|PIPESTATUS" | sort > "$0.v2"; declare -F | sort > "$0.f2"
  printf "%s|%s|%s" "$(comm -13 "$0.v1" "$0.v2" | grep -v "^_" | paste -sd, -)" "$o" "$(comm -13 "$0.f1" "$0.f2" | awk "{print \$NF}" | grep -c "^mc_issue_comments$")"' "$T/fv" "$MCF")
eq "M1 the fragment adds no public variable and no output, and defines mc_issue_comments" "$FV" "||1"

# ── M2 the stdout and rc of the REST read ───────────────────────────────────
gh_comments "@mergifyio dequeue" mergify[bot] Bot; rec null "@mergifyio dequeue" 3 mergify[bot] Bot
cp "$T/gh-comments.json" "$T/m-gh.json"; cp "$T/rec.json" "$T/m-rec.json"
mreset() { reset; cp "$T/m-gh.json" "$T/gh-comments.json"; cp "$T/m-rec.json" "$T/rec.json"; }
mreset; off=$(mrest "$(mc 5 1000 GH_SOURCE_ISSUES=off)")
mreset; sh=$(mrest "$(mc 5 1000 GH_SOURCE_ISSUES=shadow)")
mreset; rh=$(mrest "$(mc 5 1000 GH_SOURCE_ISSUES=record)")
eq "M2 shadow = off" "$sh" "$off"; eq "M2 off rc" "${off%%|*}" 0
F='[.[] | [.id, .body, .created_at, .user.login, .user.type]]'
eq "M2 record hit, the same fields" "$(jq -c "$F" <<<"${rh#*|}")" "$(jq -c "$F" <<<"${off#*|}")"
mreset; : > "$T/gh-404"; o4=$(mrest "$(mc 5 1000 GH_SOURCE_ISSUES=off)")
mreset; : > "$T/gh-404"; s4=$(mrest "$(mc 5 1000 GH_SOURCE_ISSUES=shadow)")
eq "M2 404 off rc" "${o4%%|*}" 44; eq "M2 404 shadow = off" "$s4" "$o4"; eq "M2 404 no PUT" "$(n_put)" 0
reset; rec no-backfill x
jq -nc --arg a "$AT1" '[range(1; 1001) | {id: ., body: "c", created_at: $a, user: {login: "a", type: "User"}}]' > "$T/gh-comments.json"
got=$(mc 5 1000 GH_SOURCE_ISSUES=record)
eq "M2 GitHub's 1000 out" "$(jq length <<<"${got##*|}")" 1000
eq "M2 a capped answer is not written back" "$(n_put)" 0
mreset; rec no-backfill x; got=$(mc 5 1000 GH_SOURCE_ISSUES=record)
eq "M2 below the cap a miss is written back" "$(n_put)" 1
eq "M2 PRR_MISS" "$(n_log 'PRR_MISS lane=merge-conductor key=o/r#5@comments:1000 why=no-backfill')" 1

# ── M3 the call lines ───────────────────────────────────────────────────────
ICF=mc_issue_comments_read
for pair in "bin/lib/mc/queue.sh:3" "bin/merge-conductor.d/bh-9253-batch-victim.sh:1" \
            "bin/merge-conductor.d/bh-8186-failed-batch.sh:1" "bin/merge-conductor.d/bh-9817-held-operator-alert.sh:2"; do
  f="${pair%%:*}"; want="${pair##*:}"
  eq "M3 $f reads through mc_issue_comments_read" "$(grep -v '^[[:space:]]*#' "$DIR/$f" | grep -cF "mc_rest_var raw $ICF" )$(grep -v '^[[:space:]]*#' "$DIR/$f" | grep -cF "mc_rest_var comments $ICF")" \
    "$([ "$f" = bin/merge-conductor.d/bh-9817-held-operator-alert.sh ] && echo "0$want" || echo "${want}0")"
  eq "M3 $f no direct comment-list read" "$(grep -v '^[[:space:]]*#' "$DIR/$f" | grep -cE 'mc_rest_var [a-z]+ (gh_rest_issue_comments|_gh_rest_list "\$SLUG" "issues/\$NUM/comments")')" 0
done
# bin/lib/mc-batch-impact.sh is also sourced alone (the culprit suites), so
# its member read is _bim_comments: the dispatch when the conductor loaded it,
# else gh_rest_issue_comments.
BIM="$DIR/bin/lib/mc-batch-impact.sh"
eq "M3 batch-impact reads through _bim_comments" "$(grep -v '^[[:space:]]*#' "$BIM" | grep -cF 'mc_rest_var raw _bim_comments "$slug" "$i" 1000')" 1
eq "M3 batch-impact no direct comment-list read" "$(grep -v '^[[:space:]]*#' "$BIM" | grep -cE 'mc_rest_var [a-z]+ gh_rest_issue_comments')" 0
bim() { # <with-dispatch 0|1> — _bim_comments o/r 5 1000 in a fresh shell; prints "<rc>|<stdout>"
  env -i PATH="$PATH" T="$T" W="$1" bash --norc --noprofile -c '
    gh_rest_issue_comments() { echo "GH $*"; }
    [ "$W" = 1 ] && mc_issue_comments_read() { echo "REC $*"; }
    . "$1" >/dev/null 2>&1
    out=$(_bim_comments o/r 5 1000); printf "%s|%s" "$?" "$out"' _ "$BIM"
}
eq "M3 batch-impact alone falls back to GitHub" "$(bim 0)" "0|GH o/r 5 1000"
eq "M3 batch-impact in the conductor uses the dispatch" "$(bim 1)" "0|REC o/r 5 1000"
eq "M3 bg_read stays on GitHub (html_url)" "$(grep -c 'bg_read "repos/\$slug/issues/\$num/comments" created_at' "$DIR/bin/lib/mc/queue.sh")" 1
eq "M3 the events read stays on GitHub" "$(grep -c 'mc_rest_var raw gh_rest_issue_events "$1" "$2" 300' "$DIR/bin/merge-conductor.d/bh-10201-queue-return.sh")" 1
eq "M3 the closer read stays on GitHub" "$(grep -c 'gh_rest GET "repos/\$slug/issues/\$num"' "$DIR/bin/lib/mc/settle.sh")" 1

# ── M4 the merge-conductor knob ─────────────────────────────────────────────
K="$DIR/catalog/lanes.d/merge-conductor.knobs.d/GH_SOURCE_ISSUES.json"
eq "M4 knob" "$(jq -c '[.env, .default, .read_in, .type]' "$K" 2>/dev/null)" '["GH_SOURCE_ISSUES","record","bin/merge-conductor.d/bh-11117-issue-record.sh","string"]'

# ── M5 the fixture tick: 10 PR threads ──────────────────────────────────────
mtick() { # <step> <why>
  mreset; rec "$2" "@mergifyio dequeue" 3 mergify[bot] Bot
  local i; for i in 1 2 3 4 5 6 7 8 9 10; do mc "$i" 1000 GH_SOURCE_ISSUES="$1" >/dev/null; done
  n_gh
}
MOFF=$(mtick off null); MSH=$(mtick shadow null); MRH=$(mtick record null); MRM=$(mtick record no-backfill)
eq "M5 off" "$MOFF" 10; eq "M5 shadow" "$MSH" 10; eq "M5 record, all hits" "$MRH" 0; eq "M5 record, all misses" "$MRM" 10
echo "M5 fixture tick, 10 PR threads: GitHub calls off=$MOFF shadow=$MSH record-hit=$MRH record-miss=$MRM"

echo "issue-record-pool-mc.bh-11117: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
