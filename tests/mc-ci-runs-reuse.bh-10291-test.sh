#!/bin/bash
# tests/mc-ci-runs-reuse.bh-10291-test.sh — BH-10291 (rest of BH-10257): one
# actions/runs read per head per conductor tick, and the per-read-class proof
# that a fresh record makes 0 GitHub reads.
#
# THE DEFECT. In one tick, a row whose CI word is not on the record read
# repos/<slug>/actions/runs?head_sha=<head> two times: _mc_ci_state_github (the
# CI word) and then mc_ci_flake_runs (the flake list, for CI none or green with
# BLOCKED/UNSTABLE). Same endpoint, same head, seconds apart. The fix:
# _mc_ci_state_github keeps the 2xx body with its slug, sha and tick dir
# (MC_CI_RUNS_BODY*), and mc_ci_flake_runs's GitHub path uses it when all three
# match this call and this tick.
#
#   R1   one keyed record-step tick, row #1 with no record row, CI none,
#        mergeable BLOCKED: exactly 1 actions/runs GET for its head (was 2)
#   U1   body set by a 2xx read, same sha, same tick: 0 GET
#   U1b  the reused flake list equals the list of a direct GET (cancelled and
#        timed_out listed; a cancel superseded by a success not listed)
#   U2   body set through mc_ci_github (the prr_read GitHub side) and read
#        through mc_flake_github: 0 GET
#   U3   another sha in the same tick: 1 GET
#   U3b  another slug, same sha, same tick: 1 GET
#   U4   the same sha in another tick dir: 1 GET
#   U5   MC_TICK_DIR empty (not a conductor tick): 1 GET
#   U6   the CI read failed (HTTP 500): body empty, 1 GET, rc 0
#   U7   CI word served by the record (mc_ci_state resets the body): 1 GET
#   U8   no CI read this row (CI memo hit): the body of an earlier row (other
#        sha) is not used: 1 GET
#   W1   step record, fresh record rows: a WAIT_CI (pending) row #1 and a
#        QUEUED row #7: 0 actions/runs, 0 check-runs, 0 pulls/7, 0 reviews/7;
#        a green row #1: 0 actions/runs, 0 check-runs
#   W2   the same rows with stale records: actions/runs exactly 1 per head,
#        pulls/7 and pulls/7/reviews at most 1 each
#   W3   step off: the reads of today; C1 prints BEFORE (off) and AFTER (record)
#   B1   no curl to api.github.com
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/mc-ci-runs-reuse.bh-10291-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }
command -v flock >/dev/null || { echo "SKIP: flock missing"; exit 0; }
unset GH_TOKEN GITHUB_TOKEN GH_TOKEN_INSTALLATION_ID GH_SOURCE GH_SOURCE_LANE MC_RECORD_MAX_AGE_S MC_TICK_DIR
[ -f "$DIR/bin/lib/mc/classify.sh" ] || exit 1   # impact: _mc_ci_state_github, mc_ci_flake_runs
[ -f "$DIR/bin/lib/prr-shadow.d/merge-conductor.sh" ] || exit 1   # impact: mc_ci_github, mc_flake_github

SLUG=example-org/demo-os
cnt() { local c=0; [ -f "$1" ] && c=$(grep -cE "$2" "$1"); echo "${c:-0}"; }
SA=$(printf 'a%.0s' {1..40}); SB=$(printf 'b%.0s' {1..40})
# runs_json: a fixture with 1 cancelled, 1 timed_out, and 1 cancel superseded by a success.
runs_json() {
  jq -nc --arg s "$1" '{total_count:4, workflow_runs:[
    {id:11, name:"build", status:"completed", conclusion:"cancelled", run_started_at:"2026-10-26T09:00:00Z", run_attempt:1, head_sha:$s},
    {id:12, name:"lint", status:"completed", conclusion:"timed_out", run_started_at:"2026-10-26T09:00:00Z", run_attempt:1, head_sha:$s},
    {id:13, name:"e2e", status:"completed", conclusion:"cancelled", run_started_at:"2026-10-26T09:00:00Z", run_attempt:1, head_sha:$s},
    {id:13, name:"e2e", status:"completed", conclusion:"success", run_started_at:"2026-10-26T09:05:00Z", run_attempt:2, head_sha:$s}]}'
}

# ── U: the decision table, on the real functions ────────────────────────────────
# ucase '<bash code>': runs the code in a subshell that sourced classify.sh and
# the merge-conductor seam. A stub gh_rest counts its GETs in $U/gets and
# answers HTTP 500 when $U/fail exists. MC_TICK_DIR starts empty.
U="$T/u"; mkdir -p "$U"
ucase() {
  rm -f "$U/gets"
  ( export TMPDIR="$U"; unset MC_TICK_DIR
    # shellcheck source=bin/lib/mc/classify.sh
    . "$DIR/bin/lib/mc/classify.sh" || exit 99
    # shellcheck source=bin/lib/prr-shadow.d/merge-conductor.sh
    . "$DIR/bin/lib/prr-shadow.d/merge-conductor.sh" || exit 99
    eval "$(sed -n '/^mc_rest_var() {/,/^}/p' "$DIR/bin/lib/mc/queue.sh")"
    command -v mc_rest_var >/dev/null || exit 98
    gh_rest() {
      printf '%s\n' "${2:-}" >> "$U/gets"
      if [ -f "$U/fail" ]; then GH_REST_STATUS=500; return 1; fi
      local s="${2##*head_sha=}"; s="${s%%&*}"; runs_json "$s"
    }
    eval "$1" )
}
gets() { cnt "$U/gets" 'actions/runs\?head_sha='; }
# The flake GETs only: the CI read is done first, then the count file is reset.
FL='rm -f "$U/gets"; '

DIRECT=$(ucase 'mc_ci_flake_runs "$SLUG" "$SA"')
eq "U1b setup: a direct flake read is 1 GET" "$(gets)" 1
eq "U1b the direct list: cancelled and timed_out, not the superseded cancel" "$(printf '%s' "$DIRECT" | tr '\n' ' ')" "11|build|$SA 12|lint|$SA"

OUT=$(ucase 'MC_TICK_DIR="$U/t1"; _mc_ci_state_github "$SLUG" "$SA" >/dev/null; '"$FL"'mc_ci_flake_runs "$SLUG" "$SA"')
eq "U1 same sha, same tick: 0 flake GET" "$(gets)" 0
eq "U1b the reused list equals the direct list" "$OUT" "$DIRECT"

OUT=$(ucase 'MC_TICK_DIR="$U/t1"; f=$(mktemp); mc_ci_github "$f" "$SLUG" "$SA"; '"$FL"'mc_flake_github "$f" "$SLUG" "$SA" 1; cat "$f"')
eq "U2 CI read through mc_ci_github, flake through mc_flake_github: 0 flake GET" "$(gets)" 0
eq "U2 the list is the direct list" "$OUT" "$DIRECT"

ucase 'MC_TICK_DIR="$U/t1"; _mc_ci_state_github "$SLUG" "$SA" >/dev/null; '"$FL"'mc_ci_flake_runs "$SLUG" "$SB" >/dev/null'
eq "U3 another sha, same tick: 1 flake GET" "$(gets)" 1
ucase 'MC_TICK_DIR="$U/t1"; _mc_ci_state_github "$SLUG" "$SA" >/dev/null; '"$FL"'mc_ci_flake_runs "example-org/other-os" "$SA" >/dev/null'
eq "U3b another slug, same sha, same tick: 1 flake GET" "$(gets)" 1

ucase 'MC_TICK_DIR="$U/t1"; _mc_ci_state_github "$SLUG" "$SA" >/dev/null; '"$FL"'MC_TICK_DIR="$U/t2"; mc_ci_flake_runs "$SLUG" "$SA" >/dev/null'
eq "U4 the same sha in another tick dir: 1 flake GET" "$(gets)" 1

ucase '_mc_ci_state_github "$SLUG" "$SA" >/dev/null; '"$FL"'mc_ci_flake_runs "$SLUG" "$SA" >/dev/null'
eq "U5 MC_TICK_DIR empty: 1 flake GET" "$(gets)" 1

OUT=$(ucase 'MC_TICK_DIR="$U/t1"; _mc_ci_state_github "$SLUG" "$SA" >/dev/null; touch "$U/fail"; '"$FL"'_mc_ci_state_github "$SLUG" "$SA" >/dev/null; rm -f "$U/gets" "$U/fail"; mc_ci_flake_runs "$SLUG" "$SA"; echo "rc=$?"')
eq "U6 the CI read failed (HTTP 500) after an earlier 2xx: 1 flake GET" "$(gets)" 1
eq "U6 the flake read is rc 0 and the list of its own GET" "$(printf '%s' "$OUT" | tr '\n' ' ')" "11|build|$SA 12|lint|$SA rc=0"

# U7: mc_ci_state with a PR number, the record answers green (mc_ci_record stub).
ucase 'MC_TICK_DIR="$U/t1"; _mc_ci_state_github "$SLUG" "$SA" >/dev/null
  _mc_ci_prr_load() { return 0; }
  prr_read() { local f="$3"; "$4" "$f" "${@:7}"; }
  mc_ci_record() { echo green > "$1"; return 0; }
  mc_ci_state "$SLUG" "$SA" 1 >/dev/null
  '"$FL"'mc_ci_flake_runs "$SLUG" "$SA" >/dev/null'
eq "U7 CI word served by the record (mc_ci_state resets the body): 1 flake GET" "$(gets)" 1

ucase 'MC_TICK_DIR="$U/t1"; _mc_ci_state_github "$SLUG" "$SA" >/dev/null; '"$FL"'mc_ci_flake_runs "$SLUG" "$SB" >/dev/null'
eq "U8 a CI memo hit (no CI read this row), the body of an earlier row: 1 flake GET" "$(gets)" 1

ucase 'MC_TICK_DIR="$U/t1"; _mc_ci_state_github "$SLUG" "$SA" >/dev/null'
eq "U setup: the CI read itself is 1 GET" "$(gets)" 1

# ── the tick world (the fixture of tests/mc-record-reads-s2.bh-10257-test.sh) ──
# gh stub: $GHT/prs.json is the open list; $GHT/pr/<n>.json is pulls/<n>;
# $GHT/reviews-<n>.json is pulls/<n>/reviews; $GHT/checks-<head>.json is
# commits/<head>/check-runs; $GHT/runs-<head>.json is actions/runs?head_sha=<head>
# (empty list when absent). argv -> $GHT/argv, GET paths -> $GHT/paths.
UPD=2026-10-26T10:00:00Z
hd() { printf '%040x' "$((0xabc000 + $1))"; }   # the head of PR <n>
OTHER=$(printf 'd%.0s' {1..40})
mkdir -p "$T/stubs"
cat > "$T/stubs/gh" <<'EOF'
#!/bin/bash
p=""; prev=""; q=""
for a in "$@"; do [ "$prev" = GET ] && p="$a"; [ "$prev" = -q ] && q="$a"; prev="$a"; done
case "$*" in *"auth token"*) echo tok-fixture-1; exit 0 ;; esac
printf '%s\n' "$*" >> "$GHT/argv"
[ -n "$p" ] && printf '%s\n' "$p" >> "$GHT/paths"
pg=1; [[ " $* " =~ [\&\ ]page=([0-9]+) ]] && pg="${BASH_REMATCH[1]}"
case "$*" in
  *"api rate_limit"*)
    echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}'; exit 0 ;;
  *"pr merge"*|*"pr edit"*|*"pr close"*|*"-X PATCH"*|*"-X PUT"*|*"-X DELETE"*|*"-X POST"*)
    printf '%s\n' "$*" >> "$GHT/writes"; exit 1 ;;
  *"pr list"*) echo '[]'; exit 0 ;;
  *"/reviews"*)
    n="${p##*/pulls/}"; n="${n%%/*}"; f="$GHT/reviews-$n.json"; [ -f "$f" ] || f=/dev/null
    j=$(cat "$f"); [ -n "$j" ] || j='[]'
    if [ -n "$q" ]; then jq -r "$q" <<<"$j"; else printf '%s\n' "$j"; fi
    exit 0 ;;
  *"/collaborators/"*"/permission"*) echo write; exit 0 ;;
  "api repos/"*" -q .id") echo 1; exit 0 ;;
esac
case "$p" in
  repos/*/pulls|repos/*/pulls\?state=open*)
    printf 'HTTP/2 200\r\n\r\n'; [ "$pg" = 1 ] && cat "$GHT/prs.json" || echo '[]' ;;
  repos/*/pulls/*/files*) printf 'HTTP/2 200\r\n\r\n[]\n' ;;
  repos/*/issues/*/comments*) printf 'HTTP/2 200\r\n\r\n[]\n' ;;
  repos/*/pulls/[0-9]*)
    n="${p##*/pulls/}"; n="${n%%[!0-9]*}"
    if [ -f "$GHT/pr/$n.json" ]; then printf 'HTTP/2 200\r\n\r\n'; cat "$GHT/pr/$n.json"
    else printf 'HTTP/2 404\r\n\r\n{"message":"Not Found"}\n'; fi ;;
  repos/*/commits/*/check-runs*)
    h="${p#*/commits/}"; h="${h%%/*}"
    if [ -f "$GHT/checks-$h.json" ]; then printf 'HTTP/2 200\r\n\r\n'; cat "$GHT/checks-$h.json"
    else printf 'HTTP/2 200\r\n\r\n{"total_count":0,"check_runs":[]}\n'; fi ;;
  repos/*/actions/runs\?head_sha=*)
    h="${p#*head_sha=}"; h="${h%%&*}"
    if [ -f "$GHT/runs-$h.json" ]; then printf 'HTTP/2 200\r\n\r\n'; cat "$GHT/runs-$h.json"
    else printf 'HTTP/2 200\r\n\r\n{"total_count":0,"workflow_runs":[]}\n'; fi ;;
  repos/*/git/ref/heads/main)
    printf 'HTTP/2 200\r\n\r\n'; jq -nc --arg s "$(printf 'f%.0s' {1..40})" '{ref:"refs/heads/main", object:{sha:$s}}' ;;
  *) printf 'HTTP/2 404\r\n\r\n{"message":"Not Found"}\n' ;;
esac
exit 0
EOF
# curl: the jobs worker. Row GETs answer $W/rec-<repo>-<n>.json; PUTs merge
# into the row (age_s 0, fields_at.<field> = the PUT's at). Every URL on
# api.github.com goes to $W/github-curl.log.
cat > "$T/stubs/curl" <<'EOF'
#!/bin/bash
URL="${!#}"; M=GET; D=""
while [ $# -gt 0 ]; do case "$1" in -X) M="$2"; shift 2 ;; --data-binary|-d|--data) D="$2"; shift 2 ;; *) shift ;; esac; done
printf '%s %s\n' "$M" "$URL" >> "$W/curl.log"
case "$URL" in *api.github.com*) printf '%s\n' "$URL" >> "$W/github-curl.log" ;; esac
case "$M $URL" in
  "GET "*"/api/pr-records?"*"&state=open"*) printf '{"error":"x"}\n500\n' ;;
  "GET "*"/api/pr-records?"*number=*)
    n=${URL##*number=}; n=${n%%&*}; r=${URL#*repo=}; r=${r%%&*}
    f="$W/rec-${r//\//_}-$n.json"
    if [ -f "$f" ]; then printf '%s\n200\n' "$(cat "$f")"; else printf '{"row":null,"age_s":null}\n200\n'; fi ;;
  "PUT "*"/api/pr-records")
    printf '%s\n' "$D" >> "$W/puts"
    r=$(jq -r .repo <<<"$D"); n=$(jq -r .number <<<"$D"); f="$W/rec-${r//\//_}-$n.json"
    old=$(jq -c '.row // {}' "$f" 2>/dev/null); [ -n "$old" ] || old='{}'
    row=$(jq -c --argjson o "$old" '. as $d | $o + .fields + {repo, number}
      + {fields_at: (($o.fields_at // {}) + (.fields | with_entries(.value = $d.at)))}' <<<"$D")
    printf '{"row":%s,"age_s":0}\n' "$row" > "$f"
    printf '{"row":%s,"applied":%s,"stale":[]}\n200\n' "$row" "$(jq -c '.fields | keys' <<<"$D")" ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
chmod +x "$T/stubs/gh" "$T/stubs/curl"

# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
LT="$T/lt"; mkdir -p "$LT"
( export HARNESS="$LT/h"; fx_mc_harness "$DIR" "$LT" && fx_conductor_tick "$DIR" "$LT" ) || { echo "FAIL: conductor fixture"; exit 1; }
scratch_install_closure bin/merge-conductor.sh "$LT/h" >/dev/null || { echo "FAIL: closure install failed for bin/merge-conductor.sh"; exit 1; }
[ -f "$DIR/bin/merge-conductor.sh" ] || exit 1   # impact: this suite drives the whole tick
# Loaded by name or by path at run time, so no closure scan of the tick sees them.
for s in bin/merge-conductor.d/bh-8457-pr-record-serve.sh bin/merge-conductor.d/bh-9938-prr-open-list.sh bin/lib/prr-shadow.d/merge-conductor.sh bin/lib/prr-shadow.sh \
         bin/lib/pr-record.sh bin/lib/prr-ci-state.sh bin/lib/pr-snapshot.sh bin/lib/mc/external-enqueue.sh bin/lib/block-gate.sh; do
  scratch_install_closure "$s" "$LT/h" >/dev/null || { echo "FAIL: closure install failed for $s"; exit 1; }
done
mkdir -p "$LT/repos/demo-os/.git" "$LT/h/tmp" "$LT/w" "$LT/pr"
printf 'demo-os example-org/demo-os https://demo.example /api/board 2 box-demo\n' > "$LT/h/fleet.conf"
: > "$LT/h/env/global.env"
printf '#!/bin/bash\necho "" > "$4"; exit 0\n' > "$LT/h/bin/agent-call.sh"; chmod +x "$LT/h/bin/agent-call.sh"
cp "$T/stubs/gh" "$T/stubs/curl" "$LT/fakebin/"
MCLOG="$LT/h/logs/merge-conductor.log"
SHADOW="$LT/h/logs/prr-shadow.log"
H1=$(hd 1); H7=$(hd 7)
NOWISO=$(date -u -d @1793000000 '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r 1793000000 '+%Y-%m-%dT%H:%M:%SZ')
iso_ago() { date -u -d '@'"$(( $(date +%s) - $1 ))" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r "$(( $(date +%s) - $1 ))" '+%Y-%m-%dT%H:%M:%SZ'; }

# pr <n> [labels-json] [list-head] [mergeable_state]: one open PR in the list and its pulls/<n> body.
pr() {
  local n=$1 h lb="${2:-[]}" lh ms="${4:-clean}"; h=$(hd "$1"); lh="${3:-$h}"
  jq -c --argjson n "$n" --arg h "$lh" --arg u "$UPD" --argjson lb "$lb" '. + [{number:$n,
    html_url:("https://github.com/example-org/demo-os/pull/"+($n|tostring)), title:"t", draft:false, state:"open",
    updated_at:$u, created_at:"2026-10-01T00:00:00Z", labels:($lb | map({name:.})), user:{login:"operator",type:"User"},
    head:{sha:$h, ref:("ticket/bh-"+($n|tostring)), repo:{full_name:"example-org/demo-os"}},
    base:{ref:"main", repo:{full_name:"example-org/demo-os", default_branch:"main"}}}]' "$LT/prs.json" > "$LT/prs.tmp" && mv "$LT/prs.tmp" "$LT/prs.json"
  jq -nc --argjson n "$n" --arg h "$h" --arg u "$UPD" --argjson lb "$lb" --arg ms "$ms" '{number:$n, state:"open",
    merged_at:null, draft:false, html_url:("https://github.com/example-org/demo-os/pull/"+($n|tostring)), user:{login:"operator"},
    labels:($lb | map({name:.})), head:{sha:$h, ref:("ticket/bh-"+($n|tostring)), repo:{full_name:"example-org/demo-os"}},
    base:{ref:"main", sha:"'"$(printf 'f%.0s' {1..40})"'", repo:{full_name:"example-org/demo-os"}},
    mergeable:true, mergeable_state:$ms, updated_at:$u}' > "$LT/pr/$n.json"
}
# rec1 <age_s> <check status> <check conclusion> [check at]: the record row of #1, one
# workflow check on H1, at the test clock (PRR_CI_NOW) unless [check at] is given.
rec1() {
  jq -nc --argjson a "$1" --arg s "$2" --arg c "$3" --arg h "$H1" --arg at "${4:-$NOWISO}" --arg ms clean --arg fs "$(iso_ago 0)" \
    '{row:{repo:"example-org/demo-os", number:1, state:"open", draft:0, head_sha:$h, head_ref:"ticket/bh-1", base_ref:"main",
      mergeable_state:$ms, labels:[],
      checks:{"workflow:CI": ({status:$s, sha:$h, at:$at} + (if $c == "" then {} else {conclusion:$c} end))},
      reviews:{}, fields_at:{state:$fs, head_sha:$fs, mergeable_state:$fs, checks:$fs},
      refreshed_at:"2026-10-26T10:00:00Z"}, age_s:$a}' > "$LT/w/rec-example-org_demo-os-1.json"
}
# rec7 <age_s>: the record row of #7 (QUEUED on Mergify), with a fresh review sync of H7.
rec7() {
  local now; now=$(iso_ago 0)
  jq -nc --argjson a "$1" --arg h "$H7" --arg fs "$now" \
    '{row:{repo:"example-org/demo-os", number:7, state:"open", draft:0, head_sha:$h, head_ref:"ticket/bh-7", base_ref:"main",
      mergeable_state:"clean", labels:["merge-queue"],
      checks:{"Mergify Merge Queue": {status:"completed", conclusion:"success", sha:$h, at:"2026-10-26T09:59:00Z"},
              "workflow:CI": {status:"completed", conclusion:"success", sha:$h, at:"2026-10-26T09:59:00Z"}},
      reviews:{}, fields_at:{state:$fs, head_sha:$fs},
      refreshed_at:"2026-10-26T10:00:00Z", reviews_sync:{head_sha:$h, at:$fs, cr:0}}, age_s:$a}' > "$LT/w/rec-example-org_demo-os-7.json"
}
# world [#1 mergeable_state]: #1 open (the keyed PR); #7 open with our label,
# QUEUED in the conductor's rows at H7, in the open list at another head.
world() {
  scratch_rm "$LT/pr"; scratch_rm "$LT/w"; scratch_rm "$LT/h/state"; mkdir -p "$LT/pr" "$LT/w" "$LT/h/state/merge-conductor"
  rm -f "$LT/paths" "$LT/argv" "$LT/writes" "$MCLOG" "$SHADOW" "$LT"/checks-*.json "$LT"/reviews-*.json "$LT"/runs-*.json; echo '[]' > "$LT/prs.json"
  pr 1 '[]' "" "${1:-clean}"; pr 7 '["merge-queue"]' "$OTHER"
  echo mergify > "$LT/h/tmp/merge-queue-example-org_demo-os.provider"
  printf '%s#7\tQUEUED\t%s\t%s\t%s\t-\tenqueued\thttps://github.com/%s/pull/7\n' "$SLUG" "$(date +%s)" "$H7" "$H7" "$SLUG" \
    > "$LT/h/state/merge-conductor/pr-state.tsv"
}
# ltick <GH_SOURCE> [VAR=value ...]: one whole keyed tick (#1).
ltick() { local src="$1"; shift; ( cd "$LT" && env PATH="$LT/fakebin:$PATH" HARNESS="$LT/h" GHT="$LT" W="$LT/w" HARNESS_SECRET=fixture-secret \
  JOBS_URL=https://jobs.test JOBS_RETRIES=0 TMPDIR="$LT/h/tmp" LANE_GATE_DISABLE=1 GH_ETAG=0 GH_APP_TOKENS=0 \
  MC_REPOS="$LT/repos" MC_MERGE_SETTLE=0 MC_MERGE_TREE=0 MC_DETACHED_REBASE=0 MC_PR_PARALLEL=8 MC_TICK_SECS=0 \
  MC_HEAD_LAG_MINS=0 PR_SNAPSHOT=1 PR_SNAPSHOT_TTL_S=600 PR_RECORD_MAX_AGE_S=900 PR_RECORD_LIST_MAX_AGE_S=900 \
  MC_QUEUE_TTL=3600 PRR_CI_NOW=1793000000 MC_ONLY_PR="$SLUG#1" GH_SOURCE="$src" "$@" \
  bash "$LT/h/bin/merge-conductor.sh" >/dev/null 2>"$LT/tick.err" ); }
ar()  { cnt "$LT/paths" "^repos/$SLUG/actions/runs\\?head_sha=$1"; }
cr()  { cnt "$LT/paths" "^repos/$SLUG/commits/$1/check-runs"; }
p7()  { cnt "$LT/paths" "^repos/$SLUG/pulls/7( |\$|\?)"; }
r7()  { cnt "$LT/paths" "^repos/$SLUG/pulls/7/reviews"; }
calls() { grep -c . "$LT/argv" 2>/dev/null || true; }
row1log() { grep "#1 " "$MCLOG" 2>/dev/null | tail -3; }

# ── R1: the reproduction ────────────────────────────────────────────────────────
world blocked
ltick record; RC=$?
eq "R1 tick rc (record)" "$RC" 0
eq "R1 setup: the CI read of #1 missed the record (one PRR_MISS line)" "$(cnt "$SHADOW" "PRR_MISS lane=merge-conductor key=$SLUG#1@${H1:0:12} ")" 1
eq "R1 setup: the flake read of #1 ran and missed the record (one PRR_MISS line)" "$(cnt "$SHADOW" "PRR_MISS lane=merge-conductor key=$SLUG#1@${H1:0:12}:flake ")" 1
eq "R1 no record row, CI none, BLOCKED: actions/runs for H1 is read 1 time in the tick" "$(ar "$H1")" 1

# ── W1: step record, fresh record rows: 0 GitHub reads per read class ───────────
# W1a: #1 WAIT_CI (a pending check, at the test clock: the missed-event guard does
# not fire) and #7 QUEUED.
world; rec1 10 in_progress ""; rec7 10
ltick record
eq "W1a fresh pending row #1: 0 actions/runs for H1" "$(ar "$H1")" 0
eq "W1a fresh pending row #1: 0 check-runs for H1" "$(cr "$H1")" 0
eq "W1a fresh QUEUED row #7: 0 pulls/7" "$(p7)" 0
eq "W1a fresh QUEUED row #7: 0 pulls/7/reviews" "$(r7)" 0
eq "W1a fresh QUEUED row #7: 0 actions/runs and 0 check-runs for H7" "$(ar "$H7") $(cr "$H7")" "0 0"
eq "W1a no PRR_MISS line for #1 or #7" "$(cnt "$SHADOW" "PRR_MISS lane=merge-conductor key=$SLUG#[17]@")" 0
AFTER=$(calls)
# W1b: #1 green on the record (a clean merge state: no flake read).
world; rec1 10 completed success; rec7 10
ltick record
eq "W1b fresh green row #1: 0 actions/runs for H1" "$(ar "$H1")" 0
eq "W1b fresh green row #1: 0 check-runs for H1" "$(cr "$H1")" 0
eq "W1b no PRR_MISS line for the CI read of #1" "$(cnt "$SHADOW" "PRR_MISS lane=merge-conductor key=$SLUG#1@${H1:0:12} ")" 0

# ── W2: stale record rows: GitHub at most once per read class per head ─────────
# #1's check is pending since 2 hours before the test clock (a missed webhook,
# the CI word's stale case): the guard reads actions/runs once, GitHub says
# green, and the merge state BLOCKED asks for the flake list, which the row the
# guard wrote back answers. #7's row is past MC_RECORD_MAX_AGE_S.
world blocked; rec1 5000 in_progress "" "$(date -u -d @$((1793000000 - 7200)) '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || date -u -r $((1793000000 - 7200)) '+%Y-%m-%dT%H:%M:%SZ')"; rec7 5000
jq -nc --arg s "$H1" '{total_count:1, workflow_runs:[{id:21, name:"CI", status:"completed", conclusion:"success",
  run_started_at:"2026-10-26T07:00:00Z", run_attempt:1, head_sha:$s}]}' > "$LT/runs-$H1.json"
ltick record
eq "W2 the guard read GitHub for #1's stale pending check (one PRR_CI_GUARD line, word green)" "$(cnt "$SHADOW" "PRR_CI_GUARD repo=$SLUG n=1 .* gh_rc=0 put=ok word=green")" 1
eq "W2 stale row #1 (CI word and flake list): actions/runs for H1 exactly 1" "$(ar "$H1")" 1
[ "$(p7)" -le 1 ] && ok "W2 stale QUEUED row #7: pulls/7 at most 1 ($(p7))" || bad "W2 stale QUEUED row #7: pulls/7 read $(p7) times"
[ "$(r7)" -le 1 ] && ok "W2 stale QUEUED row #7: pulls/7/reviews at most 1 ($(r7))" || bad "W2 stale QUEUED row #7: reviews read $(r7) times"
[ "$(cr "$H1")" -le 1 ] && ok "W2 check-runs for H1 at most 1 ($(cr "$H1"))" || bad "W2 check-runs for H1 read $(cr "$H1") times"

# ── W3 / C1: step off is the read of today ─────────────────────────────────────
world; rec1 10 in_progress ""; rec7 10
ltick off
eq "W3 step off: no PRR_MISS line (the record is not asked for CI, flake or the QUEUED reads)" "$(cnt "$SHADOW" "PRR_MISS lane=merge-conductor key=$SLUG#[17]@")" 0
[ "$(ar "$H1")" -ge 1 ] && ok "W3 step off: actions/runs for H1 is read from GitHub ($(ar "$H1"))" || bad "W3 step off: no actions/runs read for H1"
[ "$(p7)" -ge 1 ] && ok "W3 step off: pulls/7 is read from GitHub ($(p7))" || bad "W3 step off: no pulls/7 read"
BEFORE=$(calls)
echo "  info C1 BEFORE $BEFORE AFTER $AFTER (GitHub calls of one keyed tick, a WAIT_CI row #1 and a QUEUED row #7: step off vs step record, fresh records)"
[ "$AFTER" -lt "$BEFORE" ] && ok "C1 step record with fresh records makes fewer GitHub calls ($BEFORE -> $AFTER)" \
  || bad "C1 step record made $AFTER GitHub calls, step off $BEFORE"

# ── B1 ──────────────────────────────────────────────────────────────────────────
[ ! -s "$LT/w/github-curl.log" ] && ok "B1 no curl to api.github.com" || bad "B1 curl reached GitHub: $(head -3 "$LT/w/github-curl.log")"

echo "mc-ci-runs-reuse.bh-10291: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
