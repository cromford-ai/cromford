#!/bin/bash
# tests/mc-ci-progress.bh-12035-test.sh — BH-12035: a CI run past
# MC_CI_HUNG_AFTER_S is hung only when no job and no step of it started or
# completed inside that window.
#
# Incident (2026-12-29): run 52481341045 was cancelled after 97 minutes while
# its soak step still worked.
#
#   T*  the hung table: for each jobs body, the number of jobs GETs, the
#       number of cancel POSTs, MC_CI_HUNG and the log line
#   I*  the incident: no cancel at 10:02Z, a cancel at 10:05:07Z
#   X*  progress and unread ticks write no mark, take no budget and send no
#       alert; a later stale tick sends one cancel, then one re-run, one page
#   M*  two runs past the limit: only the one with no progress is cancelled
#   O1  observe mode; G1 the GET carries GH_REASON and the read timeout
#
# Drives the REAL mc_ci_state of bin/lib/merge-conductor-lib.sh and
# bin/merge-conductor.d/bh-8417-head-clock.sh.
# gh_rest is a stub and the clock is fixed: 0 network.
# The fixture tests/fixtures/bh-12035/run-52481341045-jobs.json is rebuilt from
# the facts in the ticket; its _note says which.
# hub-load: writes a fake bin/lane-alert.sh pager into the scratch harness, to count pages; no hub script runs
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-ci-progress.bh-12035-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-ci-progress: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset GH_TOKEN GITHUB_TOKEN MC_CI_HUNG_AFTER_S GH_REASON
FRAG="$DIR/bin/merge-conductor.d/bh-8417-head-clock.sh"
INCIDENT="$DIR/tests/fixtures/bh-12035/run-52481341045-jobs.json"

# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
fx_mc_harness "$DIR" "$T" || exit 1
export HARNESS="$T/h"
cat > "$HARNESS/bin/lane-alert.sh" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$T/alerts.txt"
STUB
chmod +x "$HARNESS/bin/lane-alert.sh"
: > "$T/alerts.txt"
# shellcheck source=/dev/null
. "$HARNESS/bin/lib/merge-conductor-lib.sh"
mc_init
H="$HARNESS"
# shellcheck source=bin/merge-conductor.d/bh-8417-head-clock.sh
. "$FRAG" || exit 1
export TMPDIR="$T"

NOW0=1800000000           # 2027-01-15T08:00:00Z
CLK=$NOW0
mc_now() { printf '%s\n' "$CLK"; }
SLUG=example-org/cromford
HEADX=b6e79c6a4fb6e79c6a4fb6e79c6a4fb6e79c6a4f
FX="$T/fx"; mkdir -p "$FX"
gh_rest() {
  printf '%s %s\n' "$1" "$2" >> "$FX/rest.log"
  case "$1 $2" in
    "GET "*"/actions/runs?head_sha="*) GH_REST_STATUS=200; cat "$FX/runs.json" ;;
    "GET "*"/actions/runs/"*"/jobs?"*)
      printf 'reason=%s timeout=%s\n' "${GH_REASON:-}" "${GH_REST_TIMEOUT_S:-}" >> "$FX/jobs-env.log"
      local id="${2#*/actions/runs/}"; id="${id%%/*}"
      if [ -e "$FX/jobsfail" ]; then GH_REST_STATUS=500; return 1; fi
      GH_REST_STATUS=200
      if [ -e "$FX/jobs-$id.json" ]; then cat "$FX/jobs-$id.json"; else cat "$FX/jobs.json"; fi ;;
    "GET "*"/pulls/"*) GH_REST_STATUS=200; printf '{"head":{"sha":"%s"}}\n' "$HEADX" ;;
    "POST "*) GH_REST_STATUS=202; echo '{}' ;;
    *) GH_REST_STATUS=404; return 1 ;;
  esac
}
mc_ci_read_timeout_s() { echo 30; }
# run_ <id> <name> <status> <age s> — one run line of the actions/runs body.
run_() { jq -nc --argjson id "$1" --arg n "$2" --arg s "$3" --argjson t "$((CLK - $4))" --arg h "$HEADX" \
  '{id: $id, name: $n, status: $s, conclusion: (if $s == "completed" then "cancelled" else null end),
    run_started_at: ($t | todate), created_at: ($t | todate), run_attempt: 1, head_sha: $h,
    head_commit: {id: $h, timestamp: ($t | todate)}}'; }
# step <name> <status> <conclusion> <start age|-> <end age|-> — one step.
step() { jq -nc --arg n "$1" --arg s "$2" --arg c "$3" --arg a "$4" --arg b "$5" --argjson now "$CLK" \
  'def t: if . == "-" then null else ($now - tonumber | todate) end;
   {name: $n, status: $s, conclusion: (if $c == "" then null else $c end), started_at: ($a | t), completed_at: ($b | t)}'; }
# job <name> <status> <conclusion> <start age|-> <end age|-> [step json...]
job() { local n="$1" s="$2" c="$3" a="$4" b="$5"; shift 5
  step "$n" "$s" "$c" "$a" "$b" | jq -c --argjson st "$(printf '%s\n' "$@" | jq -sc .)" '. + {steps: $st}'; }
# body <total|-> [job json...] — a jobs body; `-` counts the jobs.
body() { local n="$1"; shift; printf '%s\n' "$@" | jq -sc --arg n "$n" \
  '{total_count: (if $n == "-" then length else ($n | tonumber) end), jobs: .}'; }
count() { grep -cE -- "$1" "$2" 2>/dev/null || true; }
JGETS()   { count '^GET .*/actions/runs/[0-9]+/jobs' "$FX/rest.log"; }
CANCELS() { count '^POST .*/cancel$' "$FX/rest.log"; }
POSTS()   { count '^POST ' "$FX/rest.log"; }

P=cromford; NUM=11997; KEY="$SLUG#$NUM"; URL="https://github.com/$SLUG/pull/$NUM"; ACTIONS=1
tick() { # tick <run json...>
  printf '%s\n' "$@" | jq -sc '{total_count: length, workflow_runs: .}' > "$FX/runs.json"
  HEAD=$HEADX; mc_ci_state "$SLUG" "$HEAD" > "$T/ci.out"
  MC_TICK_ID="t$CLK"; mc_ci_hung_check
}
RESET() { : > "$FX/rest.log"; : > "$FX/jobs-env.log"; : > "$MC_LOG"; : > "$MC_ATTEMPTS"; : > "$T/alerts.txt"
  rm -f "$FX"/jobs*.json "$FX/jobsfail"; CLK=$NOW0; ACTIONS=1; BUDGET=0; }
BUDGET=0
mst_max_per_tick() { echo 5; }
mc_tick_budget_take() { BUDGET=$((BUDGET+1)); return 0; }

RID=52481341045
OLDSTEP=$(step checkout completed success 6000 5990)
# row <label> <want: cancel|progress|unread> <log regex> — one tick on a run
# that is 7200 s old, with the body in FX/jobs.json.
row() {
  local l="$1" want="$2" re="$3" wc=0 wh="" wb=0
  tick "$(run_ $RID 'Harness CI' in_progress 7200)"
  [ "$want" = cancel ] && { wc=1; wb=1; wh="CI run $RID hung 120m"; }
  [ "$(JGETS)" = 1 ] && ok || bad "$l: one jobs GET (got $(JGETS))"
  [ "$(CANCELS)" = "$wc" ] && [ "$(POSTS)" = "$wc" ] && ok || bad "$l: want $wc cancel (got $(CANCELS), posts $(POSTS))"
  [ "${MC_CI_HUNG:-}" = "$wh" ] && ok || bad "$l: MC_CI_HUNG want '$wh' got '${MC_CI_HUNG:-}'"
  [ "$BUDGET" = "$wb" ] && ok || bad "$l: budget units want $wb got $BUDGET"
  [ "$(count "CI run $RID" "$MC_LOG")" = 1 ] && grep -qE -- "$re" "$MC_LOG" && ok || bad "$l: one log line /$re/ ($(cat "$MC_LOG"))"
  if [ "$want" != cancel ]; then
    [ ! -s "$MC_ATTEMPTS" ] && [ ! -s "$T/alerts.txt" ] && ok || bad "$l: no mark and no alert ($(cat "$MC_ATTEMPTS" "$T/alerts.txt"))"
  fi
}
jobs_() { body "$@" > "$FX/jobs.json"; }

# ---- T: the hung table ----
RESET; jobs_ - "$(job lint in_progress '' 7100 - "$OLDSTEP" "$(step 'a|b soak' completed success 4000 300)")"
row "T1 a step completed 300 s ago" progress \
  "$KEY CI run $RID \(Harness CI\) is 120m old on b6e79c6a and still makes progress: newest step \"lint / a b soak\" completed 5m ago; no cancel"
RESET; jobs_ - "$(job lint in_progress '' 7100 - "$OLDSTEP" "$(step soak in_progress '' 5399 -)")"
row "T2 a step started 5399 s ago and still runs" progress 'newest step "lint / soak" started 89m ago; no cancel'
RESET; jobs_ - "$(job lint in_progress '' 7100 - "$OLDSTEP" "$(step soak in_progress '' 5400 -)")"
row "T3 the newest event is exactly 5400 s old" cancel 'hung 120m \(Harness CI\) on b6e79c6a.*newest step change 90m ago.*cancel requested'
RESET; jobs_ - "$(job lint in_progress '' 7100 - "$OLDSTEP")" "$(job evals completed skipped 60 60)"
row "T4 only a skipped job is recent" cancel 'cancel requested'
for s in queued waiting pending; do
  RESET; jobs_ - "$(job lint in_progress '' 7100 - "$OLDSTEP")" "$(job shard "$s" '' 60 -)"
  row "T5 only a $s job is recent" cancel 'cancel requested'
done
RESET; jobs_ - "$(job lint in_progress '' 7100 - "$OLDSTEP")" "$(job evals in_progress '' 120 -)"
row "T6 a job that started with no step yet" progress 'newest job "evals" started 2m ago; no cancel'
RESET; jobs_ 0; echo '{"total_count":0,"jobs":[]}' > "$FX/jobs.json"
row "T7 0 jobs" cancel 'no step has started.*cancel requested'
RESET; jobs_ - "$(job lint queued '' - - "$(step a pending '' - -)" "$(step b pending '' - -)")"
row "T8 all steps pending, null times" cancel 'no step has started.*cancel requested'
RESET; touch "$FX/jobsfail"
row "T9 HTTP 500" unread "$KEY CI run $RID \(Harness CI\) is 120m old on b6e79c6a, jobs not read \(HTTP 500\); no cancel this tick"
RESET; : > "$FX/jobs.json"
row "T10 an empty body" unread 'jobs not read \(.+\); no cancel this tick'
RESET; echo '{"message":"x","total_count":3}' > "$FX/jobs.json"
row "T11 a body with no jobs" unread 'jobs not read \(.+\); no cancel this tick'
RESET; echo '{"jobs":[]}' > "$FX/jobs.json"
row "T12 a body with no total_count" unread 'jobs not read \(.+\); no cancel this tick'
RESET; echo '<html>' > "$FX/jobs.json"
row "T13 a body that is not JSON" unread 'jobs not read \(.+\); no cancel this tick'
RESET; OLDJOB=$(job lint in_progress '' 7100 - "$OLDSTEP"); J=(); for ((i=0; i<100; i++)); do J+=("$OLDJOB"); done
body 140 "${J[@]}" > "$FX/jobs.json"
row "T14 100 of 140 jobs read, all old" unread 'jobs not read \(100 of 140 jobs read, none with a recent change\); no cancel this tick'
RESET; J[7]=$(job lint in_progress '' 7100 - "$(step soak completed success 900 300)"); body 140 "${J[@]}" > "$FX/jobs.json"
row "T15 100 of 140 jobs read, one recent step" progress 'still makes progress'
RESET; jobs_ - "$(job lint in_progress '' 7100 - "$OLDSTEP" '{"name":"odd","status":"in_progress","started_at":"not a time","completed_at":"0001-01-01T00:00:00Z"}')"
row "T16 times that do not parse are left out" cancel 'newest step change 99m ago.*cancel requested'

# Under the limit, and a completed run: no jobs GET at all.
RESET; jobs_ -; tick "$(run_ $RID 'Harness CI' in_progress 5399)"
[ "$(JGETS)" = 0 ] && [ "$(POSTS)" = 0 ] && [ -z "$MC_CI_HUNG" ] && [ ! -s "$MC_LOG" ] && ok || bad "T17 a run under the limit: 0 jobs GETs, no line ($(cat "$FX/rest.log" "$MC_LOG"))"
RESET; tick "$(run_ $RID 'Harness CI' completed 7200)"
[ "$(JGETS)" = 0 ] && [ "$(POSTS)" = 0 ] && ok || bad "T18 a completed run: 0 jobs GETs ($(cat "$FX/rest.log"))"

# ---- I: the incident ----
inc() { RESET; CLK=$(date -u -d "$1" +%s); cp "$INCIDENT" "$FX/jobs.json"
  tick "$(run_ $RID 'Harness CI' in_progress "$((CLK - $(date -u -d 2026-12-29T08:25:40Z +%s)))")"; }
inc 2026-12-29T10:02:00Z
[ "$(JGETS)" = 1 ] && [ "$(POSTS)" = 0 ] && [ -z "$MC_CI_HUNG" ] && ok || bad "I1 10:02Z: no cancel (posts $(POSTS), '$MC_CI_HUNG')"
grep -qF 'newest step "Syntax + shellcheck + config integrity / new-test soak (BH-11757)" started 86m ago; no cancel' "$MC_LOG" && ok || bad "I1 the line names the soak step ($(cat "$MC_LOG"))"
inc 2026-12-29T10:05:07Z
[ "$(CANCELS)" = 1 ] && [ "$MC_CI_HUNG" = "CI run $RID hung 99m" ] && ok || bad "I2 10:05:07Z: one cancel ($(CANCELS), '$MC_CI_HUNG')"

# ---- X: progress, unread, then a real hang ----
RESET; jobs_ - "$(job lint in_progress '' 7100 - "$(step soak completed success 900 300)")"
tick "$(run_ $RID 'Harness CI' in_progress 7200)"
touch "$FX/jobsfail"; CLK=$((NOW0 + 300)); tick "$(run_ $RID 'Harness CI' in_progress 7500)"
[ ! -s "$MC_ATTEMPTS" ] && [ "$(POSTS)" = 0 ] && [ "$BUDGET" = 0 ] && [ ! -s "$T/alerts.txt" ] && ok || bad "X1 no mark, POST, budget unit or alert after a progress and an unread tick"
rm -f "$FX/jobsfail"; CLK=$((NOW0 + 5400)); tick "$(run_ $RID 'Harness CI' in_progress 12600)"
[ "$(CANCELS)" = 1 ] && [ "$BUDGET" = 1 ] && grep -qx "cihung $KEY $HEADX $RID" "$MC_ATTEMPTS" && ok || bad "X2 the later hang gets its one cancel ($(CANCELS), budget $BUDGET)"
CLK=$((CLK + 300)); tick "$(run_ $RID 'Harness CI' in_progress 12900)"
[ "$(CANCELS)" = 1 ] && ok || bad "X3 no second cancel ($(CANCELS))"
tick "$(run_ $RID 'Harness CI' completed 12900)"
[ "$(count '^POST .*/rerun$' "$FX/rest.log")" = 1 ] && [ "$(POSTS)" = 2 ] && ok || bad "X4 one re-run once it reports completed ($(grep POST "$FX/rest.log"))"
# The re-run works: no page. Then it hangs: one page.
CLK=$((CLK + 9000)); jobs_ - "$(job lint in_progress '' 7100 - "$(step soak completed success 900 300)")"
tick "$(run_ $RID 'Harness CI' in_progress 7200)"
[ "$(count CI_HUNG_TWICE "$T/alerts.txt")" = 0 ] && ok || bad "X5 a re-run that makes progress is not paged"
CLK=$((CLK + 5400)); tick "$(run_ $RID 'Harness CI' in_progress 12600)"; tick "$(run_ $RID 'Harness CI' in_progress 12600)"
[ "$(count CI_HUNG_TWICE "$T/alerts.txt")" = 1 ] && [ "$(POSTS)" = 2 ] && ok || bad "X6 a second hang is one page ($(count CI_HUNG_TWICE "$T/alerts.txt"), posts $(POSTS))"

# ---- M: two runs past the limit ----
RESET; body - "$(job lint in_progress '' 9000 - "$(step soak completed success 900 300)")" > "$FX/jobs-71.json"
body - "$(job e2e in_progress '' 7100 - "$OLDSTEP")" > "$FX/jobs-72.json"
tick "$(run_ 72 'E2E' in_progress 7200)" "$(run_ 71 'Harness CI' in_progress 9100)"
[ "$(CANCELS)" = 1 ] && grep -q 'actions/runs/72/cancel' "$FX/rest.log" && [ "$MC_CI_HUNG" = "CI run 72 hung 120m" ] && ok || bad "M1 only the stale run is cancelled ($(grep POST "$FX/rest.log"), '$MC_CI_HUNG')"
[ "$(grep -oE 'runs/[0-9]+/jobs' "$FX/rest.log" | tr '\n' ' ')" = "runs/71/jobs runs/72/jobs " ] && ok || bad "M1 one GET per run, oldest run first ($(grep jobs "$FX/rest.log"))"
RESET; body - "$(job lint in_progress '' 9000 - "$OLDSTEP")" > "$FX/jobs-71.json"; echo '{}' > "$FX/jobs-72.json"
tick "$(run_ 72 'E2E' in_progress 7200)" "$(run_ 71 'Harness CI' in_progress 9100)"
[ "$(JGETS)" = 1 ] && [ "$MC_CI_HUNG" = "CI run 71 hung 151m" ] && ok || bad "M2 the loop ends at the first hung run (GETs $(JGETS), '$MC_CI_HUNG')"

# ---- O1, G1 ----
RESET; ACTIONS=0; jobs_ - "$(job lint in_progress '' 7100 - "$OLDSTEP")"; tick "$(run_ $RID 'Harness CI' in_progress 7200)"
[ "$(POSTS)" = 0 ] && [ ! -s "$MC_ATTEMPTS" ] && grep -q 'would cancel and re-run it once (observe mode' "$MC_LOG" && ok || bad "O1 observe mode: one WOULD line, no POST ($(cat "$MC_LOG"))"
[ "$(cat "$FX/jobs-env.log")" = "reason=record-miss:hung-ci timeout=30" ] && ok || bad "G1 the GET's reason and bound ($(cat "$FX/jobs-env.log"))"
grep -qF "GET repos/$SLUG/actions/runs/$RID/jobs?filter=latest&per_page=100" "$FX/rest.log" && ok || bad "G1 the GET path ($(cat "$FX/rest.log"))"

echo "mc-ci-progress.bh-12035: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
