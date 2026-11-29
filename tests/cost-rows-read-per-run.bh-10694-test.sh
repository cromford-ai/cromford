#!/bin/bash
# tests/cost-rows-read-per-run.bh-10694-test.sh — BH-10694 T5:
# bin/lib/cost-rows-read.sh cost_rows_per_run <out> <since> <until>.
# A stub _jobs_req stands in for the worker (0 network calls). Cases:
#   1. a good body writes <out> whole, and the GET asks per=run_id with the
#      window URL-encoded;
#   2. a failed GET, 3. an off-contract body and 4. the DB read switched off
#   each return non-zero, leave no <out> (and no <out>.tmp) and log one line.
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)

# $T is scratch.sh's tree; its EXIT trap removes it.
export HARNESS="$T/h"
mkdir -p "$HARNESS/logs" "$HARNESS/flags"
LOG="$HARNESS/logs/agent-rules.log"

# shellcheck source=bin/lib/cost-rows-read.sh
. "$REPO/bin/lib/cost-rows-read.sh" || exit 1

fail=0
pass() { echo "PASS: $*"; }
bad() { echo "FAIL: $*"; fail=1; }
lines() { [ -f "$LOG" ] || { echo 0; return; }; grep -c "\[cost-rows-read\]" "$LOG" || true; }

STUB_MODE=good
CALLS="$T/calls"
_jobs_req() {
  echo "$1 $2" >> "$CALLS"
  case "$STUB_MODE" in
    good) printf '%s' '{"since":"x","until":"y","per":"run_id","group":["project","stage"],"groups":[{"project":"alpha","stage":"plan","runs":5,"input_toks_p50":300}],"total":{"runs":5},"truncated":false}' ;;
    fail) JOBS_HTTP=503; return 1 ;;
    offcontract) printf '%s' '{"group":["project"],"groups":[]}' ;;
  esac
}

# 1. good body
OUT="$T/out1.json"
if cost_rows_per_run "$OUT" "2099-11-23T00:00:00Z" "2099-11-29T23:59:59.999Z"; then
  pass "good body returns 0"
else bad "good body returned non-zero"; fi
[ "$(jq -r '.groups[0].input_toks_p50' "$OUT" 2>/dev/null)" = "300" ] && pass "good body written whole" || bad "out file wrong: $(cat "$OUT" 2>&1)"
[ -e "$OUT.tmp" ] && bad "tmp file left" || pass "no tmp file left"
q=$(tail -n1 "$CALLS")
[ "$q" = "GET /api/metrics/cost-breakdown?per=run_id&since=2099-11-23T00%3A00%3A00Z&until=2099-11-29T23%3A59%3A59.999Z" ] \
  && pass "GET asks per=run_id with an encoded window" || bad "GET was: $q"
[ "$(lines)" = "0" ] && pass "good read logs nothing" || bad "good read logged: $(cat "$LOG")"

check_fail() {  # <case-name>
  local out="$T/out-$1.json" before after
  before=$(lines)
  if cost_rows_per_run "$out" "2099-11-23T00:00:00Z" "2099-11-29T23:59:59.999Z"; then
    bad "$1: returned 0"
  else pass "$1: returns non-zero"; fi
  [ -e "$out" ] && bad "$1: left <out>" || pass "$1: no <out>"
  [ -e "$out.tmp" ] && bad "$1: left <out>.tmp" || pass "$1: no <out>.tmp"
  after=$(lines)
  [ "$((after - before))" = "1" ] && pass "$1: one log line" || bad "$1: $((after - before)) log lines"
}

# 2. failed GET
STUB_MODE=fail; check_fail http-fail
# 3. off-contract body
STUB_MODE=offcontract; check_fail off-contract
# 4. DB read switched off: no GET at all
STUB_MODE=good; n_before=$(wc -l < "$CALLS")
COST_ROWS_FROM_DB=0 check_fail db-off
[ "$(wc -l < "$CALLS")" = "$n_before" ] && pass "db-off: no GET" || bad "db-off: a GET ran"
# A stale <out> from an earlier read does not survive a failed one.
STUB_MODE=fail; echo '{"per":"run_id","groups":[]}' > "$T/out-stale.json"
cost_rows_per_run "$T/out-stale.json" "2099-11-23T00:00:00Z" "2099-11-29T23:59:59.999Z" && bad "stale: returned 0"
[ -e "$T/out-stale.json" ] && bad "stale: an old <out> survived a failed read" || pass "stale: an old <out> is removed"

[ "$fail" = 0 ] && echo "ALL PASS" || { echo "FAILED"; exit 1; }
