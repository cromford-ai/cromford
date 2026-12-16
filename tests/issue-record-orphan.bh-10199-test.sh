#!/bin/bash
# tests/issue-record-orphan.bh-10199-test.sh — BH-10199 (slice 2b):
# orphan-reconcile's comment-thread read (pass 1, kind `thread`) goes through
# the issue record (bin/lib/issue-record-list.sh irr_list_comments, the
# slice-2a drop-in for gh_rest_issue_comments).
#
#   O1  the block `# >>> issue record (BH-10199)` of bin/orphan-reconcile.sh:
#       OR_IRR_STEP record = the record (0 GitHub calls); off = GitHub (0 jobs
#       calls); empty = shadow (1 jobs GET and 1 GitHub read); the lane's
#       GH_SOURCE off turns it off; no lib on the box = off
#   O2  the same stdout and rc as the REST read: off, shadow and a record hit
#       give the same thread; a 404 is rc 44 in off and in shadow
#   O3  a GitHub answer at the cap (200) is never written back
#   O4  pass 1 reads a thread through or_issue_comments; the blocker read
#       (state and closed_at, which the record does not hold) stays on GitHub
#   O5  the knob: catalog/lanes.d/_lib.orphan-reconcile.knobs.d/GH_SOURCE_ISSUES.json,
#       and the knob subshell gives both values (THREAD_FETCH_MAX, OR_IRR_STEP)
#   O6  the fixture tick: 10 commented orphans, GitHub calls per step
#
# No vendor is called (BH-7563): gh_rest_issue_comments and gh_rest are local
# stubs that answer fixture JSON and log each call; the jobs worker is a stub
# _jobs_req; gh is a stub that fails. Fixture times only; no sleep.
# Run from anywhere: bash tests/issue-record-orphan.bh-10199-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

H="$T/h"; mkdir -p "$H/logs" "$H/bin/lib" "$T/fakebin" "$T/tmp"
export HARNESS="$H" TMPDIR="$T/tmp"
# The fixture clock for the sync claim marker, set here: CI does not set
# HARNESS_TEST_SANDBOX, so no seam may depend on it.
export IRR_NOW=1795000000
unset GH_SOURCE GH_SOURCE_LANE GH_SOURCE_ISSUES IRR_LANE IRR_STEP
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/ghcli.txt"\nexit 1\n' "$T" > "$T/fakebin/gh"
chmod +x "$T/fakebin/gh"; export PATH="$T/fakebin:$PATH"

OR="$DIR/bin/orphan-reconcile.sh"
awk '/^# >>> issue record \(BH-10199\)/{f=1} f{print} /^# <<< issue record/{exit}' "$OR" > "$T/irblock.sh"
if ! grep -q '^or_issue_comments() {' "$T/irblock.sh"; then
  echo "FAIL: setup: no '# >>> issue record (BH-10199)' block with or_issue_comments in bin/orphan-reconcile.sh"
  echo "issue-record-orphan.bh-10199: 0 passed, 1 failed"; exit 1
fi
for L in bin/lib/issue-record-list.sh bin/lib/issue-record.sh bin/lib/prr-shadow.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null || bad "setup: could not install $L"
done

AT1='2026-11-27T04:00:00Z'; AT2='2026-11-27T05:00:00Z'
gh_comments() { # <body> — one comment by a person
  jq -nc --arg b "$1" --arg a "$AT1" '[{id: 11, body: $b, created_at: $a, updated_at: $a, html_url: "u", user: {login: "operator", type: "User"}}]' > "$T/gh-comments.json"
}
rec() { # <why|null> <comment body> [rev]
  jq -nc --arg w "$1" --arg b "$2" --argjson rv "${3:-3}" --arg a1 "$AT1" --arg a2 "$AT2" '{
    row: {rev: $rv, state: "open", title: "T", body: "b", labels: ["ai-build"], gh_updated_at: $a2},
    comments: [{comment_id: 11, author: "operator", author_type: "User", gh_created_at: $a1, gh_updated_at: $a1, body: $b, truncated: 0}],
    why: (if $w == "null" then null else $w end), sync: {synced_at: $a2, mark: $a2, age_s: 10}}' > "$T/rec.json"
}
reset() { rm -f "$T"/gh.txt "$T"/jobs.txt "$T"/put.json "$T"/gh-404 "$T"/ghcli.txt "$H/logs/prr-shadow.log"
  scratch_rm "$H/state/issue-record-claim"; gh_comments "HOLD"; rec null "HOLD"; }
cnt()    { if [ -f "$2" ]; then grep -cF -- "$1" "$2"; else echo 0; fi; }
n_gh()   { cnt '' "$T/gh.txt"; }
n_jobs() { cnt "${1:-}" "$T/jobs.txt"; }
n_put()  { cnt '' "$T/put.json"; }
n_log()  { cnt "$1" "$H/logs/prr-shadow.log"; }

# orr <n> <env…> — source the block in a fresh shell with the stubs, then one
# or_issue_comments read of o/r#<n> (cap 200). Prints "<step>|<rc>|<stdout>".
orr() {
  local n="$1"; shift
  env "$@" HARNESS="$H" T="$T" bash -c '
    set -uo pipefail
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
    . "$1"
    out=$(or_issue_comments o/r "$2" 200); rc=$?
    printf "%s|%s|%s" "$OR_IRR_STEP" "$rc" "$out"' _ "$T/irblock.sh" "$n"
}
step_of() { printf '%s' "${1%%|*}"; }
rest_of() { printf '%s' "${1#*|}"; }

# ── O1 the step ────────────────────────────────────────────────────────────
reset; got=$(orr 5 OR_IRR_STEP=record)
eq "O1 record step" "$(step_of "$got")" record
eq "O1 record GitHub calls" "$(n_gh)" 0
eq "O1 record jobs GET" "$(n_jobs 'GET /api/issue-records')" 1
reset; got=$(orr 5 OR_IRR_STEP=off)
eq "O1 off step" "$(step_of "$got")" off; eq "O1 off jobs calls" "$(n_jobs)" 0; eq "O1 off GitHub calls" "$(n_gh)" 1
reset; got=$(orr 5 OR_IRR_STEP=)
eq "O1 empty step is shadow" "$(step_of "$got")" ""
eq "O1 shadow jobs GET" "$(n_jobs 'GET /api/issue-records')" 1; eq "O1 shadow GitHub calls" "$(n_gh)" 1
reset; got=$(orr 5 OR_IRR_STEP=record GH_SOURCE=off GH_SOURCE_LANE=orphan-reconcile)
eq "O1 lane GH_SOURCE off" "$(step_of "$got")" off; eq "O1 lane off jobs calls" "$(n_jobs)" 0
reset; got=$(orr 5 OR_IRR_STEP=record GH_SOURCE=off GH_SOURCE_LANE=pipeline-health)
eq "O1 another lane's pinned GH_SOURCE is not this lane's" "$(step_of "$got")" record
H0="$H"; H="$T/bare"; mkdir -p "$H/bin/lib"
reset; got=$(orr 5 OR_IRR_STEP=record)
eq "O1 no lib on the box is off" "$(step_of "$got")" off; eq "O1 no lib jobs calls" "$(n_jobs)" 0; eq "O1 no lib GitHub calls" "$(n_gh)" 1
H="$H0"

# ── O2 same stdout and rc as the REST read ─────────────────────────────────
reset; off=$(rest_of "$(orr 5 OR_IRR_STEP=off)")
reset; sh=$(rest_of "$(orr 5 OR_IRR_STEP=shadow)")
reset; rh=$(rest_of "$(orr 5 OR_IRR_STEP=record)")
eq "O2 shadow = off" "$sh" "$off"
eq "O2 off rc" "${off%%|*}" 0
eq "O2 record hit, the same fields" "$(jq -c '[.[] | [.id, .body, .created_at, .user.login, .user.type]]' <<<"${rh#*|}")" \
  "$(jq -c '[.[] | [.id, .body, .created_at, .user.login, .user.type]]' <<<"${off#*|}")"
reset; : > "$T/gh-404"; o4=$(rest_of "$(orr 5 OR_IRR_STEP=off)")
reset; : > "$T/gh-404"; s4=$(rest_of "$(orr 5 OR_IRR_STEP=shadow)")
eq "O2 404 off rc" "${o4%%|*}" 44; eq "O2 404 shadow = off" "$s4" "$o4"; eq "O2 404 no PUT" "$(n_put)" 0

# ── O3 the cap: a GitHub answer at 200 is not written back ─────────────────
reset; rec no-backfill "HOLD"
jq -nc --arg a "$AT1" '[range(1; 201) | {id: ., body: "c", created_at: $a, user: {login: "a", type: "User"}}]' > "$T/gh-comments.json"
got=$(orr 5 OR_IRR_STEP=record)
eq "O3 GitHub's 200 out" "$(jq length <<<"${got##*|}")" 200
eq "O3 a capped answer is not written back" "$(n_put)" 0
reset; rec null "old"
jq -nc --arg a "$AT1" '[range(1; 201) | {id: ., body: "c", created_at: $a, user: {login: "a", type: "User"}}]' > "$T/gh-comments.json"
got=$(orr 5 OR_IRR_STEP=shadow)
eq "O3 shadow difference logged" "$(n_log 'PRR_SHADOW lane=orphan-reconcile key=o/r#5@comments:200')" 1
eq "O3 shadow capped answer not written back" "$(n_put)" 0
reset; rec no-backfill "HOLD"; got=$(orr 5 OR_IRR_STEP=record)
eq "O3 below the cap a miss is written back" "$(n_put)" 1
eq "O3 PRR_MISS" "$(n_log 'PRR_MISS lane=orphan-reconcile key=o/r#5@comments:200 why=no-backfill')" 1

# ── O4 the pass-1 reads ────────────────────────────────────────────────────
P1=$(awk '/^# ---- pass 1:/{f=1} /^# ---- pass 2:/{exit} f' "$OR")
eq "O4 the thread read goes through or_issue_comments" \
  "$(grep -c 'cnr_retry "${CNR_RETRY_BUDGET_S:-}" or_issue_comments "$REPO" "$NUM" 200 > "$TD/extra/thread-$NUM.json"' <<<"$P1")" 1
eq "O4 no direct comment read left in pass 1" "$(grep -c 'gh_rest_issue_comments' <<<"$P1")" 0
# TEST-CHANGE: BH-11550 — the blocker read moved onto the GitHub adapter: pass 1
# calls or_blocker_read, which is trk_gh_issue_raw (gh_rest GET repos/<slug>/issues/<n>),
# still GitHub and never the record. The pin follows the call; the premise is unchanged.
eq "O4 the blocker read stays on GitHub" "$(grep -c 'cnr_retry "${CNR_RETRY_BUDGET_S:-}" or_blocker_read "$REPO" "$NUM" > "$TD/extra/blocker-$NUM.json"' <<<"$P1")" 1
eq "O4 or_blocker_read is the adapter's GitHub issue GET" \
  "$(awk '/^# >>> blocker read \(BH-11550\)/{f=1} f && /TRK_SLUG=[^ ]* trk_gh_issue_raw /{n++} /^# <<< blocker read/{f=0} END{print n+0}' "$OR")" 1
eq "O4 the block is loaded before pass 1" \
  "$(awk '/^# >>> issue record \(BH-10199\)/{b=NR} /^# ---- pass 1:/{p=NR} END{print (b && p && b < p) ? 1 : 0}' "$OR")" 1

# ── O5 the knob ────────────────────────────────────────────────────────────
K="$DIR/catalog/lanes.d/_lib.orphan-reconcile.knobs.d/GH_SOURCE_ISSUES.json"
eq "O5 knob" "$(jq -c '[.env, .default, .read_in, .type]' "$K" 2>/dev/null)" '["GH_SOURCE_ISSUES","shadow","bin/orphan-reconcile.sh","string"]'
awk '/^_OR_KN=\$\(/{f=1} f{print} f && /^unset _OR_TFM _OR_KN$/{exit}' "$OR" > "$T/knob.sh"
kn() { # <env…> — run the knob lines with a stub lib_env_apply; prints "<tfm>|<step>"
  env "$@" HARNESS="$H" PROJECT=p bash -c '
    lib_env_apply() { [ -n "${ROW_TFM:-}" ] && ORPHAN_THREAD_FETCH_MAX=$ROW_TFM; [ -n "${ROW_GSI:-}" ] && GH_SOURCE_ISSUES=$ROW_GSI; return 0; }
    . "$1"; printf "%s|%s" "$THREAD_FETCH_MAX" "${OR_IRR_STEP-unset}"' _ "$T/knob.sh"
}
eq "O5 knob lines found" "$(grep -c 'OR_IRR_STEP=' "$T/knob.sh")" 1
eq "O5 both rows" "$(kn ROW_TFM=7 ROW_GSI=record)" "7|record"
eq "O5 no rows" "$(kn -u GH_SOURCE_ISSUES -u ORPHAN_THREAD_FETCH_MAX)" "200|"
eq "O5 step row only" "$(kn -u ORPHAN_THREAD_FETCH_MAX ROW_GSI=off)" "200|off"
eq "O5 cap row only" "$(kn -u GH_SOURCE_ISSUES ROW_TFM=12)" "12|"

# ── O6 the fixture tick: 10 commented orphans ──────────────────────────────
tick() { # <step> <why>
  reset; rec "$2" "HOLD"
  local i; for i in 1 2 3 4 5 6 7 8 9 10; do orr "$i" OR_IRR_STEP="$1" >/dev/null; done
  n_gh
}
OFF=$(tick off null); SH=$(tick shadow null); RH=$(tick record null); RM=$(tick record no-backfill)
eq "O6 off" "$OFF" 10; eq "O6 shadow" "$SH" 10; eq "O6 record, all hits" "$RH" 0; eq "O6 record, all misses" "$RM" 10
echo "O6 fixture tick, 10 commented orphans: GitHub calls off=$OFF shadow=$SH record-hit=$RH record-miss=$RM"

echo "issue-record-orphan.bh-10199: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
