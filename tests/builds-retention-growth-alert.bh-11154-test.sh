#!/bin/bash
# tests/builds-retention-growth-alert.bh-11154-test.sh — BH-11154: one warn alert
# (builds-retention:growth) when `dirs` rises on 3 real runs in a row while
# `moved` is under builds_retention.growth_moved_min on each. Drives the real
# bin/builds-retention.sh and the real bin/lane-alert.sh in a scratch tree; every
# run line the check reads is one the script wrote. The clock is
# BUILDS_RETENTION_NOW; the settings come from the settings-cache seam.
#
#   G1  3 real runs, one new young dir each, nothing eligible: no alert after 2,
#       exactly 1 ALERTS line after 3, warn, it names the knob, the box, the dirs
#   G2  a 4th rising run: still 1 ALERTS line
#   G3  a real run with dirs flat resolves it
#   G4  a dry run among the 3: no alert
#   G5  moved=2 on each run: knob 2 (equal is not under) no alert; knob 3 alert
#   G6  knob 0: no alert
#   G7  the 3 run lines span more than builds_retention.growth_span_days: no alert
#   G8  dirs 1, 1, 2 (flat, then rising): no alert
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/builds-retention-growth-alert.bh-11154-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2' want '$3'"; fi; }
command -v jq >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 || { echo "SKIP: jq or flock missing"; exit 0; }
find /dev/null -maxdepth 0 -printf '' 2>/dev/null || { echo "SKIP: find is not GNU find"; exit 0; }

NOW=1792000000; DAY=86400
export LANE_GATE_NOW="$NOW"
export HARNESS_SECRET=fixture-harness-secret JOBS_URL="" JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 BOX_NAME=box-fixture
H="$T/h"
install_tree() {
  scratch_rm "$H"
  mkdir -p "$H/builds" "$H/logs" "$H/locks" "$H/state" "$H/flags" "$H/env"
  local s
  for s in bin/builds-retention.sh bin/jobs-client.sh bin/lane-alert.sh bin/fleet-conf.sh; do
    ( cd "$DIR" && scratch_install_closure "$s" "$H" ) >/dev/null || { echo "setup: could not install $s"; exit 1; }
  done
  printf 'alpha-os  Org/alpha  https://alpha.example  -  2  box-alpha\n' > "$H/fleet.conf"
}
export HARNESS="$H" FLEET_CONF="$H/fleet.conf"
# run <epoch> [--dry-run]
run() { local at="$1"; shift; BUILDS_RETENTION_NOW="$at" "$H/bin/builds-retention.sh" "$@" > "$T/run.out" 2>&1; RC=$?; }
settings() { jq -nc --argjson fa "$NOW" --argjson v "$1" '{fetched_at:$fa,values:$v,seeded:{}}' > "$H/state/settings-cache.json"; }
runf() { grep ' run ' "$H/logs/builds-retention.log" | tail -1 | tr ' ' '\n' | sed -n "s/^$1=//p" | head -1; }
nalerts() { local n; n=$(grep -c "$1" "$H/logs/ALERTS.log" 2>/dev/null); echo "${n:-0}"; }
GROW='moved under'
# young <name> <at-epoch> — a dir one day younger than the run clock (kept young).
young() { mkdir -p "$H/builds/$1-$(date -u -d "@$(( $2 - DAY ))" +%Y%m%d%H%M)"; }
# old <name> <at-epoch> — a merged, swept dir 30 d older than the run clock (moves).
old() {
  local d; d="$H/builds/$1-$(date -u -d "@$(( $2 - 30 * DAY ))" +%Y%m%d%H%M)"
  mkdir -p "$d"; printf 'PR_MERGED https://github.com/o/alpha/pull/1\n' > "$d/RESULT"; : > "$d/COMMENTED"
  touch -d "@$(( $2 - 30 * DAY ))" "$d"/* "$d"
}

# ============================================================================
echo "Scenario G: three rising runs (G1-G3)"
install_tree
settings '{"builds_retention.dry_run":"0"}'
young alpha-os-GA-1 "$NOW"; run "$NOW"
young alpha-os-GA-2 "$((NOW + DAY))"; run "$((NOW + DAY))"
eq "G1 rc 0" "$RC" 0
eq "G1 two rising runs: no alert" "$(nalerts "$GROW")" 0
young alpha-os-GA-3 "$((NOW + 2 * DAY))"; run "$((NOW + 2 * DAY))"
eq "G1 run 3: dirs=3 moved=0" "$(runf dirs)/$(runf moved)" 3/0
eq "G1 three rising runs with moved=0: one alert" "$(nalerts "$GROW")" 1
grep -q '"warn"' "$H/state/alerts/builds-retention_growth.json" 2>/dev/null && ok "G1 the alert is warn" || bad "G1 alert state: $(ls "$H/state/alerts" 2>/dev/null)"
grep "$GROW" "$H/logs/ALERTS.log" 2>/dev/null | grep -q 'moved under 10 dirs on 3 runs in a row on box-fixture while builds/ grew from 1 to 3 dirs' \
  && ok "G1 the alert names the knob, the box and the dirs" || bad "G1 text: $(grep "$GROW" "$H/logs/ALERTS.log")"
young alpha-os-GA-4 "$((NOW + 3 * DAY))"; run "$((NOW + 3 * DAY))"
eq "G2 a 4th rising run: still one ALERTS line" "$(nalerts "$GROW")" 1
run "$((NOW + 4 * DAY))"
eq "G3 dirs flat: dirs=4" "$(runf dirs)" 4
eq "G3 the flat real run resolves" "$(nalerts 'builds-retention moves dirs again')" 1

# ============================================================================
echo "Scenario D: a dry run among the 3 (G4)"
install_tree
settings '{"builds_retention.dry_run":"0"}'
young alpha-os-GD-1 "$NOW"; run "$NOW"
young alpha-os-GD-2 "$((NOW + DAY))"; run "$((NOW + DAY))" --dry-run
young alpha-os-GD-3 "$((NOW + 2 * DAY))"; run "$((NOW + 2 * DAY))"
eq "G4 real, dry, real: no alert" "$(nalerts "$GROW")" 0

# ============================================================================
echo "Scenario F: flat, then rising (G8)"
install_tree
settings '{"builds_retention.dry_run":"0"}'
young alpha-os-GF-1 "$NOW"; run "$NOW"
run "$((NOW + DAY))"
young alpha-os-GF-2 "$((NOW + 2 * DAY))"; run "$((NOW + 2 * DAY))"
eq "G8 dirs 1, 1, 2 (not strictly rising): no alert" "$(nalerts "$GROW")" 0

# ============================================================================
echo "Scenario M: moved against the knob (G5, G6)"
# three runs: each moves 2 old dirs and finds 3 more dirs than the last.
three() {
  install_tree
  settings "$1"
  local i a
  for i in 0 1 2; do
    a=$(( NOW + i * DAY ))
    old "alpha-os-M$i-1" "$a"; old "alpha-os-M$i-2" "$a"; young "alpha-os-M$i-3" "$a"; young "alpha-os-M$i-4" "$a"; young "alpha-os-M$i-5" "$a"
    run "$a"
  done
}
three '{"builds_retention.dry_run":"0","builds_retention.growth_moved_min":"2"}'
eq "G5 moved=2 each run" "$(runf moved)" 2
eq "G5 knob 2, moved 2: no alert" "$(nalerts "$GROW")" 0
three '{"builds_retention.dry_run":"0","builds_retention.growth_moved_min":"3"}'
eq "G5 knob 3, moved 2: one alert" "$(nalerts "$GROW")" 1
three '{"builds_retention.dry_run":"0","builds_retention.growth_moved_min":"0"}'
eq "G6 knob 0: no alert" "$(nalerts "$GROW")" 0

# ============================================================================
echo "Scenario S: the span (G7)"
install_tree
settings '{"builds_retention.dry_run":"0"}'
young alpha-os-GS-1 "$NOW"; run "$NOW"
young alpha-os-GS-2 "$((NOW + DAY))"; run "$((NOW + DAY))"
young alpha-os-GS-3 "$((NOW + 5 * DAY))"; run "$((NOW + 5 * DAY))"
eq "G7 3 runs over 5 days (span 4): no alert" "$(nalerts "$GROW")" 0
settings '{"builds_retention.dry_run":"0","builds_retention.growth_span_days":"6"}'
young alpha-os-GS-4 "$((NOW + 5 * DAY + 3600))"; run "$((NOW + 5 * DAY + 3600))"
eq "G7 span 6: the last 3 runs fit, one alert" "$(nalerts "$GROW")" 1

echo "builds-retention-growth-alert.bh-11154: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
