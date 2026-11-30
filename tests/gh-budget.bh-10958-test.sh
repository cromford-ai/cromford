#!/bin/bash
# tests/gh-budget.bh-10958-test.sh — BH-9595 (BH-9555 scope 5): the per-lane
# GitHub quota budget, bin/lib/gh-lane-budget.sh, driven through the real
# gh_rest (bin/lib/gh-rest.sh) with a `gh` stub, and the real
# bin/gh-ledger-push.sh with a `curl` stub for the worker.
#
#   B1  a lane at its share: rc 75, GH_REST_REASON=lane-budget, 0 stub calls,
#       no ledger line, and `gh-budget: deferred 1 non-essential reads (lane
#       pipeline-health at 15/15)`; the second refusal says 2
#   B2  the same state with GH_REST_ESSENTIAL=1 reaches the stub once, spend +1
#   B3  an essential-row lane passes inside the reserve; a non-essential lane
#       in the same bucket state is refused; outside the reserve it passes
#   B4  calls across 3 lanes give spend lines per lane; the push POSTs those
#       deltas, a second push sends none, a failed push keeps .sent and the
#       next push re-sends; the GET writes fleet.tsv and the gate reads it
#   B5  the kill row 0 (and env GH_LANE_BUDGET=0) restores today's gate; an
#       optional read below gh.quota.reserve still says quota-reserve
#   B6  the near misses of the decision rule (plan "Failure modes")
#   B7  gh_lane_budget_summary prints the tick total once, then nothing
#
#   HARNESS_TEST_SANDBOX=1 bash tests/gh-budget.bh-10958-test.sh   exit 0 = pass
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

LIB="$DIR/bin/lib/gh-lane-budget.sh"
PUSH="$DIR/bin/gh-ledger-push.sh"
[ -r "$LIB" ] && ok || bad "B0: $LIB must exist"
unset GH_REST_LANE GH_REST_ESSENTIAL GH_REST_OPTIONAL GH_HOURLY_CEILING GH_LANE_BUDGET LANE_GATE_RUN HARNESS_LANE GITHUB_TOKEN
export GH_TOKEN=fixture-pat-token-not-real GH_QUOTA_RESERVE=600 GH_ETAG=0 GH_REST_EMPTY_BUDGET_GATE=0
export GH_LANE_BUDGET_HOUR=2026-11-28T10
HOUR=$GH_LANE_BUDGET_HOUR
# shellcheck source=bin/lib/gh-rest.sh
. "$DIR/bin/lib/gh-rest.sh" || { echo "FAIL: cannot source bin/lib/gh-rest.sh"; exit 1; }
command -v glb_gate >/dev/null && ok || bad "B0: gh-rest-ledger.sh must source gh-lane-budget.sh (glb_gate missing)"
BKT=$(gh_quota_bucket)
FUTURE=$(( $(date -u +%s) + 1800 ))
PAST=$(( $(date -u +%s) - 60 ))

# The GitHub stub: counts calls, answers STUB_STATUS with the bucket headers.
STUB_STATUS=200; STUB_REM=7100; STUB_LIM=7100
gh() {
  echo x >> "$HARNESS/stub.calls"
  printf 'HTTP/2.0 %s OK\r\nX-RateLimit-Limit: %s\r\nX-RateLimit-Remaining: %s\r\nX-RateLimit-Reset: %s\r\nX-RateLimit-Resource: core\r\n\r\n{}\n' \
    "$STUB_STATUS" "$STUB_LIM" "$STUB_REM" "$FUTURE"
}

# mk <case> [settings values json] — a fresh harness root per case (no shared data).
mk() {
  export HARNESS="$T/$1"
  mkdir -p "$HARNESS/state/gh-rest-ledger/lanes" "$HARNESS/state/gh-lane-budget" "$HARNESS/logs"
  printf '{"values":%s}\n' "${2:-"{}"}" > "$HARNESS/state/settings-cache.json"
  : > "$HARNESS/stub.calls"
  # A new process would load its own settings and memo; this shell resets them.
  _GLB_ROWS_LOADED=0; _GLB_MEMO=
}
calls()   { grep -c . "$HARNESS/stub.calls" 2>/dev/null || true; }
ledger()  { cat "$HARNESS/state/gh-rest-ledger/"*.tsv 2>/dev/null | grep -c . || true; }
spend()   { grep -cx "$1" "$HARNESS/state/gh-rest-ledger/lanes/$HOUR.tsv" 2>/dev/null || true; }
preload() { local i; for ((i = 0; i < $2; i++)); do printf '%s\n' "$1"; done >> "$HARNESS/state/gh-rest-ledger/lanes/$HOUR.tsv"; }
setq()    { printf '%s %s %s %s\n' "$1" "$2" "$3" "$(date -u +%s)" > "$HARNESS/state/gh-rest-ledger/.quota-$BKT"; }
# rd <method> — one gh_rest call; RC, REASON and ERR (its stderr) are set.
rd() {
  gh_rest "${1:-GET}" repos/o/r/pulls >/dev/null 2>"$HARNESS/err"
  RC=$?; REASON=$GH_REST_REASON; ERR=$(cat "$HARNESS/err")
}

SHARES='{"gh.lane_budget.pipeline-health.share_pct":"15","gh.lane_budget.merge-conductor.share_pct":"25","gh.lane_budget.merge-conductor.essential":"1"}'

# ══ B1. a lane at its share ═══════════════════════════════════════════════════
mk b1 "$SHARES"; setq 7100 7100 "$FUTURE"; preload pipeline-health 15
export GH_HOURLY_CEILING=100 GH_REST_LANE=pipeline-health GH_REST_OPTIONAL=1
rd GET
[ "$RC" = 75 ] && [ "$REASON" = lane-budget ] && ok || bad "B1a: rc $RC reason '$REASON', want 75 lane-budget"
[ "$(calls)" = 0 ] && ok || bad "B1b: a refused read sent $(calls) gh call(s), want 0"
[ "$(ledger)" = 0 ] && ok || bad "B1c: a refused read wrote $(ledger) ledger line(s), want 0"
[ "$ERR" = "gh-budget: deferred 1 non-essential reads (lane pipeline-health at 15/15)" ] && ok || bad "B1d: stderr '$ERR'"
[ "$(spend pipeline-health)" = 15 ] && ok || bad "B1e: a refusal adds no spend line, got $(spend pipeline-health)"
unset GH_REST_OPTIONAL
rd GET
[ "$RC" = 75 ] && [ "$REASON" = lane-budget ] && ok || bad "B1f: a non-optional read is refused too, rc $RC '$REASON'"
[ "$ERR" = "gh-budget: deferred 2 non-essential reads (lane pipeline-health at 15/15)" ] && ok || bad "B1g: n counts real refusals, stderr '$ERR'"
rd HEAD
[ "$RC" = 75 ] && [ "$(calls)" = 0 ] && ok || bad "B1h: HEAD at cap is refused, rc $RC calls $(calls)"
# The lane id from LANE_GATE_RUN (id/project), with no GH_REST_LANE.
unset GH_REST_LANE; export LANE_GATE_RUN=pipeline-health/project-3
mk b1l "$SHARES"; setq 7100 7100 "$FUTURE"; preload pipeline-health 15
rd GET
[ "$RC" = 75 ] && [ "$REASON" = lane-budget ] && [ "$(calls)" = 0 ] && ok || bad "B1i: LANE_GATE_RUN lane at cap, rc $RC '$REASON' calls $(calls)"
unset LANE_GATE_RUN

# ══ B2. an essential read in the same state ═══════════════════════════════════
mk b2 "$SHARES"; setq 7100 7100 "$FUTURE"; preload pipeline-health 15
export GH_REST_LANE=pipeline-health GH_REST_ESSENTIAL=1
rd GET
[ "$RC" = 0 ] && [ "$(calls)" = 1 ] && ok || bad "B2a: essential read rc $RC calls $(calls), want 0 and 1"
[ "$(spend pipeline-health)" = 16 ] && ok || bad "B2b: spend after the essential read is $(spend pipeline-health), want 16"
[ "$(ledger)" = 1 ] && ok || bad "B2c: one ledger line, got $(ledger)"
unset GH_REST_ESSENTIAL

# ══ B3. the reserve ═══════════════════════════════════════════════════════════
# ceiling 1000, reserve 35 (the code fallback) -> non-essential reads stop at used >= 650.
mk b3 "$SHARES"; export GH_HOURLY_CEILING=1000
setq 150 1000 "$FUTURE"; STUB_REM=149; STUB_LIM=1000
export GH_REST_LANE=merge-conductor
rd GET
[ "$RC" = 0 ] && [ "$(calls)" = 1 ] && ok || bad "B3a: the essential-row lane in the reserve: rc $RC calls $(calls)"
export GH_REST_LANE=review-prs
rd GET
[ "$RC" = 75 ] && [ "$REASON" = lane-budget ] && [ "$(calls)" = 1 ] && ok || bad "B3b: a non-essential lane inside the reserve: rc $RC '$REASON' calls $(calls)"
[ "$ERR" = "gh-budget: deferred 1 non-essential reads (lane review-prs at 0/100)" ] && ok || bad "B3c: stderr '$ERR'"
setq 351 1000 "$FUTURE"; STUB_REM=350
rd GET
[ "$RC" = 0 ] && [ "$(calls)" = 2 ] && ok || bad "B3d: used 649 < 650 passes, rc $RC calls $(calls)"
setq 350 1000 "$FUTURE"
rd GET
[ "$RC" = 75 ] && [ "$(calls)" = 2 ] && ok || bad "B3e: used 650 = the reserve floor is refused, rc $RC calls $(calls)"
STUB_REM=7100; STUB_LIM=7100

# ══ B4. spend per lane, the push, the fleet view ══════════════════════════════
mk b4 '{}'; export GH_HOURLY_CEILING=100000
setq 7100 7100 "$FUTURE"
export GH_REST_LANE=lane-a; rd GET; rd GET; rd POST
export GH_REST_LANE=lane-b; rd GET; rd GET
export GH_REST_LANE=lane-c; rd GET
STUB_STATUS=304; rd GET; STUB_STATUS=200      # a 304 is not charged: no spend line
unset GH_REST_LANE; rd GET                      # no lane: nothing counted
[ "$(spend lane-a) $(spend lane-b) $(spend lane-c)" = "3 2 1" ] && ok \
  || bad "B4a: spend lines per lane $(spend lane-a) $(spend lane-b) $(spend lane-c), want 3 2 1"
[ "$(calls)" = 8 ] && ok || bad "B4b: 8 stub calls, got $(calls)"
[ "$(grep -c . "$HARNESS/state/gh-rest-ledger/lanes/$HOUR.tsv")" = 6 ] && ok || bad "B4c: 6 spend lines in all"

# The worker, as a curl stub on PATH (the same shape as gh-ledger-fleet.bh-1574).
mkdir -p "$T/fake" "$T/req" "$T/tmp" "$HARNESS/env" "$HARNESS/locks"
ln -s "$DIR/bin" "$HARNESS/bin"
cat > "$T/fake/curl" <<'SH'
#!/bin/bash
M=GET; URL=""; DATA=""
while [ $# -gt 0 ]; do
  case "$1" in
    -X) M="$2"; shift 2 ;;
    -H|-m|--connect-timeout|-w|-o|-D) shift 2 ;;
    --data-binary|-d|--data) DATA="$2"; shift 2 ;;
    http*) URL="$1"; shift ;;
    *) shift ;;
  esac
done
n=$(ls "$STUB_DIR/req" | wc -l | tr -dc 0-9)
printf '%s %s\n' "$M" "$URL" > "$STUB_DIR/req/$n.line"
case "$DATA" in @*) cp "${DATA#@}" "$STUB_DIR/req/$n.json" ;; '') ;; *) printf '%s' "$DATA" > "$STUB_DIR/req/$n.json" ;; esac
code=200
case "$M $URL" in
  "POST "*/api/gh-lane-budget/spend) code="${STUB_SPEND_CODE:-200}"; printf '{"ok":true}' ;;
  "GET "*/api/gh-lane-budget\?hour=*) cat "$STUB_DIR/fleet.json" ;;
  "POST "*/api/metrics/gh-ledger) printf '{"accepted":1}' ;;
  *) code=404; printf '{"error":"unknown endpoint"}' ;;
esac
printf '\n%s' "$code"
SH
chmod +x "$T/fake/curl"
export STUB_DIR="$T"
printf '{"hour":"%s","total":53,"lanes":[{"lane":"lane-a","calls":3,"share_pct":10},{"lane":"lane-b","calls":50,"share_pct":10}],"as_of":"x"}' "$HOUR" > "$T/fleet.json"
spendposts() { grep -l '^POST .*/api/gh-lane-budget/spend$' "$T/req/"*.line 2>/dev/null; }
pushit() { rm -f "$T/req/"*; PATH="$T/fake:$PATH" TMPDIR="$T/tmp" HARNESS_SECRET=fixture-secret JOBS_URL=http://jobs.test \
  JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 LANE_GATE_DISABLE=1 bash "$PUSH" boxA > "$T/push.out" 2>&1; }
rows() { local f; f=$(spendposts | head -1); [ -n "$f" ] && jq -r '[.rows[] | "\(.hour) \(.lane) \(.calls)"] | sort | join(",")' "${f%.line}.json"; }

pushit; rc=$?
[ "$rc" = 0 ] && ok || bad "B4d: gh-ledger-push exits 0, got $rc: $(cat "$T/push.out")"
[ "$(spendposts | grep -c .)" = 1 ] && ok || bad "B4e: one spend POST, got $(spendposts | grep -c .)"
[ "$(rows)" = "$HOUR lane-a 3,$HOUR lane-b 2,$HOUR lane-c 1" ] && ok || bad "B4f: POST rows '$(rows)'"
B=$(f=$(spendposts | head -1); cat "${f%.line}.json" 2>/dev/null)
[ "$(jq -r .box <<<"$B" 2>/dev/null)" = boxA ] && ok || bad "B4g: the box rides the body: $B"
[ "$(sort "$HARNESS/state/gh-lane-budget.sent" 2>/dev/null | tr '\t\n' ' ,')" = "$HOUR lane-a 3,$HOUR lane-b 2,$HOUR lane-c 1," ] && ok \
  || bad "B4h: .sent after a good push: $(cat "$HARNESS/state/gh-lane-budget.sent" 2>/dev/null)"
[ "$(cat "$HARNESS/state/gh-lane-budget/fleet.tsv" 2>/dev/null | tr '\t\n' ' ,')" = "#hour $HOUR,$HOUR lane-a 3,$HOUR lane-b 50," ] && ok \
  || bad "B4i: fleet.tsv from the GET: $(cat "$HARNESS/state/gh-lane-budget/fleet.tsv" 2>/dev/null)"
pushit
[ -z "$(spendposts)" ] && ok || bad "B4j: a second push with no new line sends no spend POST"
export GH_REST_LANE=lane-a; rd GET
pushit
[ "$(rows)" = "$HOUR lane-a 1" ] && ok || bad "B4k: the next push sends the delta only, got '$(rows)'"
rd GET; SENT0=$(cat "$HARNESS/state/gh-lane-budget.sent")
STUB_SPEND_CODE=500 pushit
[ "$(rows)" = "$HOUR lane-a 1" ] && ok || bad "B4l: the failed push tried the delta, got '$(rows)'"
[ "$(cat "$HARNESS/state/gh-lane-budget.sent")" = "$SENT0" ] && ok || bad "B4m: a failed push leaves .sent unchanged"
grep -q 'gh-lane-budget: push FAILED' "$HARNESS/logs/gh-ledger-push.log" && ok || bad "B4n: the failure is logged: $(cat "$HARNESS/logs/gh-ledger-push.log")"
pushit
[ "$(rows)" = "$HOUR lane-a 1" ] && ok || bad "B4o: the next push re-sends the owed delta, got '$(rows)'"
# The round trip into the gate: fleet says lane-b 50; ceiling 500, share 10 -> cap 50.
export GH_HOURLY_CEILING=500 GH_REST_LANE=lane-b; _GLB_MEMO=
n0=$(calls); rd GET
[ "$RC" = 75 ] && [ "$REASON" = lane-budget ] && [ "$(calls)" = "$n0" ] && ok || bad "B4p: fleet spend 50 >= cap 50 refuses lane-b, rc $RC '$REASON'"
[ "$ERR" = "gh-budget: deferred 1 non-essential reads (lane lane-b at 50/50)" ] && ok || bad "B4q: stderr '$ERR'"
export GH_REST_LANE=lane-a; rd GET
[ "$RC" = 0 ] && ok || bad "B4r: lane-a (fleet 3, local 5) passes, rc $RC"
# A lane-hour delta above the route's 100000 calls per row is split, never refused.
mk b4big '{}'; preload lane-z 100002
mkdir -p "$HARNESS/env" "$HARNESS/locks" "$HARNESS/state/gh-rest-ledger"; ln -s "$DIR/bin" "$HARNESS/bin"
pushit
[ "$(f=$(spendposts | head -1); jq -r '[.rows[].calls] | sort | map(tostring) | join(" ")' "${f%.line}.json" 2>/dev/null)" = "2 100000" ] && ok \
  || bad "B4s: a 100002 delta goes as 100000 + 2"

# ══ B5. the kill row ══════════════════════════════════════════════════════════
export GH_HOURLY_CEILING=100 GH_REST_LANE=pipeline-health
for w in 0 off OFF false; do
  mk "b5-$w" "$(jq -c --arg w "$w" '. + {"lib.gh-budget.gh_lane_budget": $w}' <<<"$SHARES")"
  setq 7100 7100 "$FUTURE"; preload pipeline-health 15
  rd GET
  [ "$RC" = 0 ] && [ "$(calls)" = 1 ] && ok || bad "B5a: kill row '$w' lets the read through, rc $RC calls $(calls)"
done
mk b5env "$SHARES"; setq 7100 7100 "$FUTURE"; preload pipeline-health 15
GH_LANE_BUDGET=0 rd GET
[ "$RC" = 0 ] && [ "$(calls)" = 1 ] && ok || bad "B5b: env GH_LANE_BUDGET=0 over row 1, rc $RC calls $(calls)"
mk b5res "$(jq -c '. + {"lib.gh-budget.gh_lane_budget": "0"}' <<<"$SHARES")"
setq 100 7100 "$FUTURE"
GH_REST_OPTIONAL=1 rd GET
[ "$RC" = 75 ] && [ "$REASON" = quota-reserve ] && [ "$(calls)" = 0 ] && ok || bad "B5c: optional read under gh.quota.reserve says quota-reserve, rc $RC '$REASON'"
mk b5res2 "$SHARES"; setq 100 7100 "$FUTURE"; preload pipeline-health 15
GH_REST_OPTIONAL=1 rd GET
[ "$RC" = 75 ] && [ "$REASON" = quota-reserve ] && ok || bad "B5d: the gh.quota.reserve rule runs first and keeps its reason, got '$REASON'"

# ══ B6. near misses ═══════════════════════════════════════════════════════════
# nm <label> <want rc> <spend> [settings] — one read of pipeline-health (cap 15 at ceiling 100).
nm() {
  mk "b6-$1" "${4:-$SHARES}"; setq 7100 7100 "$FUTURE"; preload pipeline-health "$3"
  rd "${NM_METHOD:-GET}"
  if [ "$2" = 0 ]; then
    [ "$RC" = 0 ] && [ "$(calls)" = 1 ] && ok || bad "B6 $1: want PROCEED, rc $RC '$REASON' calls $(calls)"
  else
    [ "$RC" = 75 ] && [ "$REASON" = lane-budget ] && [ "$(calls)" = 0 ] && ok || bad "B6 $1: want REFUSE, rc $RC '$REASON' calls $(calls)"
  fi
}
export GH_HOURLY_CEILING=100 GH_REST_LANE=pipeline-health
nm spend-cap-minus-1 0 14
nm spend-equals-cap 75 15
nm spend-over-cap 75 40
NM_METHOD=POST nm post-at-cap 0 40
NM_METHOD=PATCH nm patch-at-cap 0 40
GH_REST_ESSENTIAL=1 nm essential-env-at-cap 0 40
GH_REST_LANE=merge-conductor nm essential-row-at-cap 0 0 '{"gh.lane_budget.merge-conductor.essential":"1","gh.lane_budget.merge-conductor.share_pct":"0"}'
GH_REST_LANE=other-lane nm default-share-10-under 0 0
mk b6-default-at "$SHARES"; setq 7100 7100 "$FUTURE"; preload other-lane 10
GH_REST_LANE=other-lane rd GET
[ "$RC" = 75 ] && [ "$ERR" = "gh-budget: deferred 1 non-essential reads (lane other-lane at 10/10)" ] && ok || bad "B6 a lane with no row gets 10%: rc $RC '$ERR'"
GH_HOURLY_CEILING=1 nm cap-zero-tiny-ceiling 75 0
mk b6-nolane "$SHARES"; setq 7100 7100 "$FUTURE"
( unset GH_REST_LANE; rd GET; [ "$RC" = 0 ] ) && ok || bad "B6 no lane at all proceeds"
# The ceiling: env, then the row, then the bucket limit (> 100); unknown never gates.
unset GH_HOURLY_CEILING
mk b6-unknown "$SHARES"; preload pipeline-health 40
rd GET; [ "$RC" = 0 ] && ok || bad "B6 ceiling unknown (no env, no row, no reading) proceeds, rc $RC"
mk b6-row0 "$(jq -c '. + {"lib.gh-budget.gh_hourly_ceiling": "0"}' <<<"$SHARES")"; preload pipeline-health 40
rd GET; [ "$RC" = 0 ] && ok || bad "B6 ceiling row 0 with no reading proceeds, rc $RC"
mk b6-row "$(jq -c '. + {"lib.gh-budget.gh_hourly_ceiling": "100"}' <<<"$SHARES")"; preload pipeline-health 15
rd GET; [ "$RC" = 75 ] && [ "$ERR" = "gh-budget: deferred 1 non-essential reads (lane pipeline-health at 15/15)" ] && ok || bad "B6 ceiling from the row: rc $RC '$ERR'"
mk b6-bucket "$SHARES"; setq 7100 7100 "$FUTURE"; preload pipeline-health 1065
rd GET; [ "$RC" = 75 ] && [ "$ERR" = "gh-budget: deferred 1 non-essential reads (lane pipeline-health at 1065/1065)" ] && ok || bad "B6 ceiling from the bucket limit 7100: rc $RC '$ERR'"
mk b6-search "$SHARES"; setq 25 30 "$FUTURE"; preload pipeline-health 40
STUB_LIM=30; STUB_REM=24; rd GET; STUB_LIM=7100; STUB_REM=7100
[ "$RC" = 0 ] && ok || bad "B6 a search-bucket limit (30) is no ceiling, rc $RC"
export GH_HOURLY_CEILING=100
# The reserve reading: stale, no reset.
mk b6-stale "$SHARES"; setq 1 7100 "$PAST"
rd GET; [ "$RC" = 0 ] && ok || bad "B6 a stale reading (reset passed) does not apply the reserve, rc $RC"
mk b6-noreset "$SHARES"; printf '1 7100 - %s\n' "$(date -u +%s)" > "$HARNESS/state/gh-rest-ledger/.quota-$BKT"
rd GET; [ "$RC" = 0 ] && ok || bad "B6 a reading with no reset does not apply the reserve, rc $RC"
# fleet.tsv: an older hour counts nothing; this hour counts.
mk b6-fleetold "$SHARES"; setq 7100 7100 "$FUTURE"; printf '#hour\t2026-11-28T09\n2026-11-28T09\tpipeline-health\t99\n' > "$HARNESS/state/gh-lane-budget/fleet.tsv"
rd GET; [ "$RC" = 0 ] && ok || bad "B6 fleet.tsv of an earlier hour is ignored, rc $RC"
mk b6-fleetnow "$SHARES"; setq 7100 7100 "$FUTURE"; printf '#hour\t%s\n%s\tpipeline-health\t15\n' "$HOUR" "$HOUR" > "$HARNESS/state/gh-lane-budget/fleet.tsv"
rd GET; [ "$RC" = 75 ] && ok || bad "B6 fleet.tsv of this hour at cap refuses, rc $RC"
# GH_REST_LANE wins over LANE_GATE_RUN.
mk b6-both "$SHARES"; setq 7100 7100 "$FUTURE"; preload pipeline-health 15
LANE_GATE_RUN=review-prs/project-3 rd GET
[ "$RC" = 75 ] && ok || bad "B6 GH_REST_LANE wins over LANE_GATE_RUN, rc $RC"
# glb_count: GraphQL, a 304/cache replay (counted 0) and no lane are never counted.
mk b6-count '{}'
GH_REST_LANE=lane-q glb_count 1 graphql graphql "$HOUR"
GH_REST_LANE=lane-q glb_count 1 core graphql "$HOUR"
GH_REST_LANE=lane-q glb_count 0 core repos/o/r "$HOUR"
( unset GH_REST_LANE; glb_count 1 core repos/o/r "$HOUR" )
GH_REST_LANE=lane-q glb_count 1 core repos/o/r "$HOUR"
[ "$(grep -c . "$HARNESS/state/gh-rest-ledger/lanes/$HOUR.tsv")" = 1 ] && ok || bad "B6 glb_count counts only a charged REST call of a lane: $(cat "$HARNESS/state/gh-rest-ledger/lanes/$HOUR.tsv")"

# ══ B7. the summary ═══════════════════════════════════════════════════════════
mk b7 "$SHARES"; setq 7100 7100 "$FUTURE"; preload pipeline-health 15
export GH_REST_LANE=pipeline-health
rd GET; rd GET
S1=$(gh_lane_budget_summary pipeline-health); S2=$(gh_lane_budget_summary pipeline-health)
[ "$S1" = "gh-budget: deferred 2 non-essential reads (lane pipeline-health, hour $HOUR)" ] && ok || bad "B7a: summary '$S1'"
[ -z "$S2" ] && ok || bad "B7b: a second summary prints nothing, got '$S2'"
mk b7none "$SHARES"
[ -z "$(gh_lane_budget_summary pipeline-health)" ] && ok || bad "B7c: a tick with no refusal prints nothing"

echo "gh-budget.bh-10958: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
