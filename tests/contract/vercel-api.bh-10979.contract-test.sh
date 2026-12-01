#!/bin/bash
# contract-test
# tests/contract/vercel-api.bh-10979.contract-test.sh — the REAL Vercel
# deployment-list read through the seam bin/lib/vendor/vercel-api.sh
# (BH-10979; iron law BH-7563 rule 4). It is not in the PR loop
# `tests/*.sh tests/mc/*.sh`: .github/workflows/vendor-contract.yml runs it,
# one job at a time, on a push to main, nightly, and on a PR that touches
# bin/lib/vendor/** or tests/contract/**. It only reads: no push, no commit.
#   C1  the real token lists the deployments of one vercel.conf project
#       (VERCEL_CONTRACT_PROJECT, default the first row): rc 0, HTTP 2xx,
#       `.deployments` an array
#   C2  a bad token answers 401 or 403 (rc 1), and the output does not hold
#       the token
#   C3  vercel_api_sha_verdict on the newest real deployment's own sha is
#       `found` (SKIP the case when the window holds no git deployment)
#   C4  the same call in fake mode answers the seed and adds 0 lines to
#       VENDOR_CALL_LOG
# A vendor failure is not a code failure (rule 7): no VERCEL_TOKEN, a curl
# failure (000), or a 429/5xx prints `SKIP vendor: <reason>`, writes one
# bin/lane-alert.sh --severity warn line (into the checkout's own logs/, never
# a live harness), prints a ::warning:: and exits 0.
# Run: VERCEL_TOKEN=... bash tests/contract/vercel-api.bh-10979.contract-test.sh
set -uo pipefail
DIR=$(cd "$(dirname "$0")/../.." && pwd)
. "$DIR/bin/lib/vendor/vercel-api.sh" || exit 1
export HARNESS_VENDOR_FAKE=0
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }

skip() {
  echo "SKIP vendor: $1"
  HARNESS="$DIR" HARNESS_ENV_DIR="$DIR/env" "$DIR/bin/lane-alert.sh" --severity warn --id vendor-contract-vercel \
    vendor-contract "vercel contract suite skipped: $1" >/dev/null 2>&1
  echo "::warning::vercel contract suite skipped: $1"
  exit 0
}
# vendor_down <code> — rc 0 when the answer is the vendor's failure.
vendor_down() { case "$1" in 000|429|5[0-9][0-9]) return 0 ;; esac; return 1; }

[ -n "${VERCEL_TOKEN:-}" ] || skip "no VERCEL_TOKEN"
command -v jq >/dev/null 2>&1 || skip "jq is not installed"
command -v curl >/dev/null 2>&1 || skip "curl is not installed"
BASE="${ENDPOINT_VERCEL:-https://api.vercel.com}"
P="${VERCEL_CONTRACT_PROJECT:-}"
if [ -n "$P" ]; then
  ROW=$(awk -v p="$P" '$1 == p { print $2, $3; exit }' "$DIR/vercel.conf")
else
  ROW=$(awk '$1 !~ /^#/ && NF >= 3 { print $2, $3; exit }' "$DIR/vercel.conf")
fi
read -r TEAM PID <<<"$ROW"
[ -n "${TEAM:-}" ] && [ -n "${PID:-}" ] || { bad "no vercel.conf row to read"; echo "vercel.contract: $PASS passed, $FAIL failed"; exit 1; }
SINCE=$(( ($(date -u +%s) - 30 * 86400) * 1000 ))

# C1 — the real token lists deployments.
vercel_api_token || skip "no VERCEL_TOKEN"
out=$(vercel_api_deployments "$BASE" "$TEAM" "$PID" "$SINCE"); rc=$?
code="${out##*$'\n'}"; body="${out%$'\n'*}"
vendor_down "$code" && skip "deployments call answered HTTP $code"
eq "C1 rc (HTTP $code)" "$rc" 0
eq "C1 .deployments is an array" "$(jq -r '.deployments | type' <<<"$body" 2>/dev/null)" array
case "$out" in *"$VERCEL_TOKEN"*) bad "C1 the token is in the output" ;; *) ok ;; esac

# C3 — the judge finds the newest git deployment by its own sha.
sha=$(jq -r '[.deployments[]? | (.meta.githubCommitSha // .gitSource.sha // empty)] | .[0] // empty' <<<"$body" 2>/dev/null)
if [ -n "$sha" ]; then
  eq "C3 verdict on a real sha" "$(printf '%s\n' "$out" | vercel_api_sha_verdict "$sha" | cut -d' ' -f1)" found
else
  echo "SKIP C3: $PID has no git deployment in the last 30 days"
fi

# C2 — a bad token is a Vercel refusal, and the token is not in the output.
VB='vbad_fixture_token_10979'
out=$(VERCEL_API_TOKEN="$VB" vercel_api_deployments "$BASE" "$TEAM" "$PID" "$SINCE"); rc=$?
code="${out##*$'\n'}"
vendor_down "$code" && skip "bad-token call answered HTTP $code"
eq "C2 bad token rc" "$rc" 1
case "$code" in 401|403) ok ;; *) bad "C2 bad token HTTP code: $code" ;; esac
case "$out" in *"$VB"*) bad "C2 the bad token is in the output" ;; *) ok ;; esac

# C4 — fake mode answers the seed and logs no real call.
LOG=$(mktemp "${TMPDIR:-/tmp}/vercel-contract-calls.XXXXXX") || skip "cannot make a temp file"
out=$(HARNESS_VENDOR_FAKE=1 HARNESS_VENDOR_FAKE_DIR="$DIR/tests/fixtures/vendor-fake" VENDOR_CALL_LOG="$LOG" \
  vercel_api_deployments "$BASE" team_t prj_found 1 2>&1)
eq "C4 fake verdict" "$(printf '%s\n' "$out" | vercel_api_sha_verdict b10979a1b2c3d4e5f60718293a4b5c6d7e8f9012)" "found dpl_found1 BUILDING"
eq "C4 fake calls" "$(grep -c . "$LOG")" 0
rm -f "$LOG"

echo "vercel.contract: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
