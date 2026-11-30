#!/bin/bash
# tests/gh-quota-sim.bh-10958-test.sh — BH-9595 (BH-9555 scope 5): one hour of
# lane calls after a bucket reset, at the measured post-reset rate, through the
# real lane gate (bin/lib/gh-lane-budget.sh glb_gate and glb_count) with the
# share and reserve rows SEEDED by the schema fragment, against a stub bucket.
#
# Fixture tests/fixtures/gh-quota-sim.bh-10958.tsv: lane, essential, calls/h
# (14,550 calls/h in the measured lane mix). The calls of each lane are spread
# evenly over the hour and merged into one deterministic sequence.
# The stub bucket: limit 7,100, reset at the hour end, remaining - 1 per call
# sent; at 0 it answers 403 (a call sent and wasted).
#
# Asserts: calls sent <= GH_HOURLY_CEILING (7,100), so no call ever hit an
# empty bucket; every essential read was sent and answered (none refused by the
# gate, none 403); and the gate did refuse non-essential reads (the budget acted).
#
#   HARNESS_TEST_SANDBOX=1 bash tests/gh-quota-sim.bh-10958-test.sh   exit 0 = pass
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

FIX="$DIR/tests/fixtures/gh-quota-sim.bh-10958.tsv"
FRAG="$DIR/worker/jobs/schema.d/202611300442-bh-10958-gh-lane-budget.sql"
[ -r "$FIX" ] && [ -r "$FRAG" ] && ok || { echo "FAIL: fixture or schema fragment missing"; exit 1; }

export HARNESS="$T/h"
mkdir -p "$HARNESS/state/gh-rest-ledger/lanes" "$HARNESS/state/gh-lane-budget"
unset GH_REST_LANE GH_REST_ESSENTIAL GH_REST_OPTIONAL GH_LANE_BUDGET LANE_GATE_RUN GH_TOKEN GITHUB_TOKEN
export GH_HOURLY_CEILING=7100 GH_LANE_BUDGET_HOUR=2026-11-11T19
LIMIT=7100

# The settings the fleet gets: every gh.lane_budget.* / lib.gh-budget.* seed row
# of the fragment, as the settings cache.
grep -oE "\('(gh\.lane_budget\.[A-Za-z0-9._-]+|lib\.gh-budget\.[a-z_]+)','[^']*'" "$FRAG" \
  | sed -E "s/^\('([^']*)','([^']*)'$/\1\t\2/" \
  | jq -R -s '{values: (split("\n") | map(select(length > 0) | split("\t") | {(.[0]): .[1]}) | add)}' \
  > "$HARNESS/state/settings-cache.json"
RES=$(jq -r '.values["gh.lane_budget.reserve_pct"] // empty' "$HARNESS/state/settings-cache.json")
[ -n "$RES" ] && ok || bad "S0: the fragment seeds gh.lane_budget.reserve_pct"
[ "$(jq -r '.values["gh.lane_budget.merge-conductor.essential"] // empty' "$HARNESS/state/settings-cache.json")" = 1 ] && ok \
  || bad "S0: the fragment seeds merge-conductor as essential"

# shellcheck source=bin/lib/gh-rest-ledger.sh
. "$DIR/bin/lib/gh-rest-ledger.sh" || { echo "FAIL: cannot source gh-rest-ledger.sh"; exit 1; }
command -v glb_gate >/dev/null || { echo "FAIL: glb_gate missing"; exit 1; }
BKT=$(gh_quota_bucket)
RESET=$(( $(date -u +%s) + 3600 ))
QF="$HARNESS/state/gh-rest-ledger/.quota-$BKT"

# The fixture's essential column must agree with the seeded rows.
while IFS=$'\t' read -r lane ess _; do
  case "$lane" in ''|'#'*) continue ;; esac
  row=$(jq -r --arg k "gh.lane_budget.$lane.essential" '.values[$k] // "0"' "$HARNESS/state/settings-cache.json")
  [ "$row" = "$ess" ] || bad "S1: fixture lane $lane essential=$ess, seeded row says $row"
done < "$FIX"

# One deterministic sequence: lane L's k-th call at (k + 0.5) / n of the hour.
awk -F'\t' '!/^#/ && NF >= 3 { n = $3 + 0; for (k = 0; k < n; k++) printf "%.6f\t%s\t%s\n", (k + 0.5) / n, $1, $2 }' "$FIX" \
  | sort -t$'\t' -k1,1n -k2,2 > "$T/seq.tsv"
TOTAL=$(grep -c . "$T/seq.tsv")
[ "$TOTAL" = 14550 ] && ok || bad "S2: the hour holds 14550 calls, got $TOTAL"

rem=$LIMIT; sent=0; e_ok=0; e_refused=0; e_403=0; n_refused=0; n_403=0; e_total=0
printf '%s %s %s %s\n' "$rem" "$LIMIT" "$RESET" "$(date -u +%s)" > "$QF"
while IFS=$'\t' read -r _ lane ess; do
  export GH_REST_LANE=$lane
  [ "$ess" = 1 ] && e_total=$((e_total + 1))
  if ! glb_gate GET 2>/dev/null; then
    if [ "$ess" = 1 ]; then e_refused=$((e_refused + 1)); else n_refused=$((n_refused + 1)); fi
    continue
  fi
  sent=$((sent + 1))
  if [ "$rem" -le 0 ]; then
    if [ "$ess" = 1 ]; then e_403=$((e_403 + 1)); else n_403=$((n_403 + 1)); fi
    continue
  fi
  rem=$((rem - 1))
  printf '%s %s %s 0\n' "$rem" "$LIMIT" "$RESET" > "$QF"
  glb_count 1 core repos/o/r
  [ "$ess" = 1 ] && e_ok=$((e_ok + 1))
done < "$T/seq.tsv"

echo "sim: reserve_pct=$RES sent=$sent remaining=$rem essential=$e_ok/$e_total (refused $e_refused, 403 $e_403) non-essential refused=$n_refused 403=$n_403"
[ "$sent" -le "$GH_HOURLY_CEILING" ] && ok || bad "S3: $sent calls sent, ceiling $GH_HOURLY_CEILING"
[ "$e_refused" = 0 ] && [ "$e_403" = 0 ] && [ "$e_ok" = "$e_total" ] && ok \
  || bad "S4: every essential read passed: $e_ok of $e_total, $e_refused refused by the gate, $e_403 answered 403"
[ "$n_403" = 0 ] && ok || bad "S5: no non-essential call reached an empty bucket, got $n_403"
[ "$n_refused" -gt 0 ] && ok || bad "S6: the budget refused non-essential reads (it acted), got 0"

echo "gh-quota-sim.bh-10958: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
