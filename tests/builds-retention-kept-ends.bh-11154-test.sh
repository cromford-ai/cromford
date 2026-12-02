#!/bin/bash
# tests/builds-retention-kept-ends.bh-11154-test.sh — BH-11154: the remote-json,
# unswept and no-stamp keeps of bin/builds-retention.sh are kept with NO end
# (docs/notes/2026-11-30-BH-11154-cleanup-lane-ends.md). A remote-json dir is
# the dedupe evidence staging reads; an unswept dir is an owed close-out
# comment; a no-stamp dir has no age. Drives the real script in a scratch
# tree: the clock is BUILDS_RETENTION_NOW, the settings come from the
# settings-cache seam, every ticket state comes from the
# BUILDS_RETENTION_TICKET_STATE_FILE fake. No network.
#
#   J1  a merged swept group whose json names a GitHub pull, 400 d: remote-json
#   J2  an all-terminal rule-2 group, json PR_CLOSED, 400 d: remote-json
#   J3  json {} 400 d: remote-json
#   J4  near miss: the same merged swept group with no json moves
#   N1  a merged unswept group 400 d: unswept
#   N2  a rule-2 unswept group 400 d with a closed ticket: unswept
#   N3  COMMENTED on one dir, none on the other, 400 d: unswept
#   X1  a no-stamp dir stays, at any age
#   E1  the ends line has only no-ticket-aged and unreadable_age_days (no
#       remote-json-settled or unswept-aged field); the run line keeps its
#       pinned shape (R18 regex) and is the last line
#   E2  the r1 rows unswept_age_days=1 and remote_json_settled_days=1 change
#       nothing: the groups stay
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/builds-retention-kept-ends.bh-11154-test.sh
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
export BUILDS_RETENTION_NOW="$NOW" LANE_GATE_NOW="$NOW"
export HARNESS_SECRET=fixture-harness-secret JOBS_URL="" JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 BOX_NAME=box-fixture
TKS="$T/tickets.tsv"
export BUILDS_RETENTION_TICKET_STATE_FILE="$TKS"
H="$T/h"
install_tree() {
  scratch_rm "$H"
  mkdir -p "$H/builds" "$H/logs" "$H/locks" "$H/state/remote-results/alpha-os" "$H/flags" "$H/env"
  local s
  for s in bin/builds-retention.sh bin/lib/ticket-state.sh bin/jobs-client.sh bin/lane-alert.sh bin/fleet-conf.sh bin/internal-token-for.sh; do
    ( cd "$DIR" && scratch_install_closure "$s" "$H" ) >/dev/null || { echo "setup: could not install $s"; exit 1; }
  done
  printf 'alpha-os  Org/alpha  https://alpha.example  -  2  box-alpha\n' > "$H/fleet.conf"
  : > "$TKS"
}
export HARNESS="$H" FLEET_CONF="$H/fleet.conf"
run() { "$H/bin/builds-retention.sh" "$@" > "$T/run.out" 2>&1; RC=$?; }
lastof() { grep " $1 " "$H/logs/builds-retention.log" 2>/dev/null | tail -1; }
fieldof() { lastof "$1" | tr ' ' '\n' | sed -n "s/^$2=//p" | head -1; }
settings() { jq -nc --argjson fa "$NOW" --argjson v "$1" '{fetched_at:$fa,values:$v,seeded:{}}' > "$H/state/settings-cache.json"; }
tk() { printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$TKS"; }
# mk <name> <age-days> <ticket_id|none> <result1> [marker...]
mk() {
  local n="$1" age="$2" tid="$3" r="$4" d="$H/builds/$1" m
  shift 4
  mkdir -p "$d"
  printf '%s\n' "$r" > "$d/RESULT"
  [ "$tid" = none ] || printf '{"ticket_id":"%s"}\n' "$tid" > "$d/job.json"
  for m in "$@"; do : > "$d/$m"; done
  touch -c -d "@$(( NOW - age * DAY ))" "$d"/* "$d" 2>/dev/null
}
# rj <KEY> <age-days> <json> — the hub's remote-results json for alpha-os/<KEY>.
rj() { printf '%s\n' "$3" > "$H/state/remote-results/alpha-os/$1.json"; touch -d "@$(( NOW - $2 * DAY ))" "$H/state/remote-results/alpha-os/$1.json"; }
stamp() { date -u -d "@$(( NOW - $1 * DAY ))" +%Y%m%d%H%M; }
here() { [ -d "$H/builds/$1" ]; }
gone() { [ ! -e "$H/builds/$1" ] && [ -n "$(find "$H/builds-archive" -mindepth 2 -maxdepth 2 -name "$1" -type d 2>/dev/null)" ]; }
MERGED="PR_MERGED https://github.com/o/alpha/pull/1"
S400=$(stamp 400); S401=$(stamp 401)

# ============================================================================
echo "Scenario J: remote-json (J1-J4), unswept (N1-N3), no-stamp (X1)"
install_tree
settings '{"builds_retention.dry_run":"0"}'
mk "alpha-os-JA-1-$S400" 400 none "$MERGED" COMMENTED;  rj JA-1 400 '{"result":"PR_MERGED https://github.com/o/a/pull/1"}'    # J1
mk "alpha-os-JB-1-$S400" 400 none "FAILED x" COMMENTED; rj JB-1 400 '{"result":"PR_CLOSED https://github.com/o/a/pull/2"}'    # J2
mk "alpha-os-JC-1-$S400" 400 none "$MERGED" COMMENTED;  rj JC-1 400 '{}'                                                      # J3
mk "alpha-os-JD-1-$S400" 400 none "$MERGED" COMMENTED                                                                         # J4
mk "alpha-os-NA-1-$S400" 400 none "$MERGED"                                                                                   # N1
mk "alpha-os-NC-1-$S400" 400 801 "PLAN_BLOCKED x"; tk alpha-os 801 closed                                                     # N2
mk "alpha-os-ND-1-$S401" 401 none "$MERGED" COMMENTED                                                                         # N3
mk "alpha-os-ND-1-$S400" 400 none "$MERGED"
mkdir -p "$H/builds/cost-rows-db-20200902"; touch -d "@$(( NOW - 400 * DAY ))" "$H/builds/cost-rows-db-20200902"              # X1
run
eq "J rc 0" "$RC" 0
here "alpha-os-JA-1-$S400" && ok "J1 a 400 d PR json keeps the merged group" || bad "J1 JA-1 moved :: $(lastof run)"
here "alpha-os-JB-1-$S400" && ok "J2 a 400 d PR_CLOSED json keeps the all-terminal group" || bad "J2 JB-1 moved"
here "alpha-os-JC-1-$S400" && ok "J3 a 400 d {} json keeps the group" || bad "J3 JC-1 moved"
gone "alpha-os-JD-1-$S400" && ok "J4 near miss: the same group with no json moves" || bad "J4 JD-1 not moved :: $(lastof run)"
[ -f "$H/state/remote-results/alpha-os/JA-1.json" ] && ok "J1 the json itself is not touched" || bad "J1 json gone"
here "alpha-os-NA-1-$S400" && ok "N1 a merged unswept group at 400 d stays" || bad "N1 NA-1 moved"
here "alpha-os-NC-1-$S400" && ok "N2 a rule-2 unswept group at 400 d with a closed ticket stays" || bad "N2 NC-1 moved"
here "alpha-os-ND-1-$S401" && here "alpha-os-ND-1-$S400" && ok "N3 one swept dir and one unswept at 400 d: the group stays" || bad "N3 moved"
here cost-rows-db-20200902 && ok "X1 the no-stamp dir stays" || bad "X1 moved"
eq "J run line: moved / remote-json / unswept / no-stamp" \
  "$(fieldof run moved)/$(fieldof run remote-json)/$(fieldof run unswept)/$(fieldof run no-stamp)" "1/3/3/1"
eq "E1 ends: no-ticket-aged=0" "$(fieldof ends no-ticket-aged)" 0
eq "E1 ends: no remote-json-settled field" "$(fieldof ends remote-json-settled)" ""
eq "E1 ends: no unswept-aged field" "$(fieldof ends unswept-aged)" ""
re='^[0-9T:-]+Z run dry=[01] window=[0-9]+(\(default\))? cut=[0-9]{12} dirs=[0-9]+ groups=[0-9]+ eligible_groups=[0-9]+ moved=[0-9]+ would_move=[0-9]+ kept no-stamp=[0-9]+ young=[0-9]+ not-merged=[0-9]+ unswept=[0-9]+ remote-json=[0-9]+ live=[0-9]+ collision=[0-9]+ settled-open=[0-9]+ settled-young=[0-9]+ tracker-unreadable=[0-9]+ tracker-budget=[0-9]+ capped=[01] errors=[0-9]+ settled=[0-9]+(\(default\))? tracker_reads=[0-9]+ wall=[0-9]+s$'
tail -1 "$H/logs/builds-retention.log" | grep -qE "$re" && ok "E1 the last line is the pinned run line" || bad "E1 last line: $(tail -1 "$H/logs/builds-retention.log")"
re2='^[0-9T:-]+Z ends no-ticket-aged=[0-9]+ unreadable_age_days=[0-9]+(\(default\))?$'
grep ' ends ' "$H/logs/builds-retention.log" | tail -1 | grep -qE "$re2" && ok "E1 the ends line has exactly its two fields" || bad "E1 ends: $(lastof ends)"

# ============================================================================
echo "Scenario K: the r1 rows have no effect (E2)"
install_tree
settings '{"builds_retention.dry_run":"0","builds_retention.remote_json_settled_days":"1","builds_retention.unswept_age_days":"1"}'
mk "alpha-os-KA-1-$S400" 400 none "$MERGED" COMMENTED; rj KA-1 400 '{"result":"PR_MERGED https://github.com/o/a/pull/9"}'
mk "alpha-os-KB-1-$S400" 400 none "$MERGED"
run
eq "E2 rc 0" "$RC" 0
here "alpha-os-KA-1-$S400" && ok "E2 remote_json_settled_days=1: the 400 d PR json still keeps the group" || bad "E2 KA-1 moved"
here "alpha-os-KB-1-$S400" && ok "E2 unswept_age_days=1: the 400 d unswept group still stays" || bad "E2 KB-1 moved"
eq "E2 moved=0" "$(fieldof run moved)" 0

echo "builds-retention-kept-ends.bh-11154: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
