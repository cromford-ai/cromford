#!/bin/bash
# tests/builds-retention-unreadable-age.bh-11154-test.sh — BH-11154: a rule-2
# group with no ticket id ends by age in bin/builds-retention.sh. Drives the
# real script in a scratch tree: the clock is BUILDS_RETENTION_NOW, the settings
# come from the settings-cache seam, and every ticket state comes from the
# BUILDS_RETENTION_TICKET_STATE_FILE fake. `curl` and `gh` PATH shims log every
# call; U9 asserts the log is empty (0 vendor calls).
#
#   U1  a no-id group (no job.json) 40 d old moves; knob 30, settled window 10
#   U2  a no-id group of two dirs (ticket_id `-` and no job.json) 40 d moves
#   U3  a no-id group 20 d old stays tracker-unreadable (under the knob)
#   U4  a group with an id whose read failed, 90 d, stays tracker-unreadable
#   U5  an open ticket 90 d stays settled-open
#   U6  the ends line: no-ticket-aged=2 unreadable_age_days=30
#   U7  rate limit: a 95 d rate-limited id and a 90 d closed id after it stay;
#       a 40 d no-id group still moves (it needs no read)
#   U8  knob 0: the 40 d no-id group stays; knob abc: 30(default); dry run counts
#   U9  0 vendor calls
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/builds-retention-unreadable-age.bh-11154-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v jq >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 || { echo "SKIP: jq or flock missing"; exit 0; }
find /dev/null -maxdepth 0 -printf '' 2>/dev/null || { echo "SKIP: find is not GNU find"; exit 0; }

NOW=1792000000            # 2026-10-14
DAY=86400
export BUILDS_RETENTION_NOW="$NOW" LANE_GATE_NOW="$NOW"
export HARNESS_SECRET=fixture-harness-secret JOBS_URL="" JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 BOX_NAME=box-fixture

mkdir -p "$T/vshim"
: > "$T/vendor.log"
for v in curl gh; do
  printf '#!/bin/bash\nprintf "%%s %%s\\n" %s "$*" >> "%s"\nexit 7\n' "$v" "$T/vendor.log" > "$T/vshim/$v"
  chmod +x "$T/vshim/$v"
done
export PATH="$T/vshim:$PATH"

TKS="$T/tickets.tsv"
export BUILDS_RETENTION_TICKET_STATE_FILE="$TKS"
H="$T/h"
install_tree() {
  scratch_rm "$H"
  mkdir -p "$H/builds" "$H/logs" "$H/locks" "$H/state" "$H/flags" "$H/env"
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
# expect <label> <line kind> <field=value>...
expect() {
  local lbl="$1" kind="$2" kv miss=""; shift 2
  for kv in "$@"; do [ "$(fieldof "$kind" "${kv%%=*}")" = "${kv#*=}" ] || miss="$miss ${kv%%=*}=$(fieldof "$kind" "${kv%%=*}")(want ${kv#*=})"; done
  [ -z "$miss" ] && ok "$lbl" || bad "$lbl:$miss :: $(lastof "$kind")"
}
# mk <name> <age-days> <ticket_id|none> <result1> [marker...]
mk() {
  local n="$1" age="$2" tid="$3" r="$4" d="$H/builds/$1" m
  shift 4
  mkdir -p "$d"
  printf '%s\n' "$r" > "$d/RESULT"
  [ "$tid" = none ] || printf '{\n  "project": "x",\n  "ticket_id": "%s",\n  "key": "x"\n}\n' "$tid" > "$d/job.json"
  for m in "$@"; do : > "$d/$m"; done
  touch -c -d "@$(( NOW - age * DAY ))" "$d"/* "$d" 2>/dev/null
}
stamp() { date -u -d "@$(( NOW - $1 * DAY ))" +%Y%m%d%H%M; }
here() { [ -d "$H/builds/$1" ]; }
gone() { [ ! -e "$H/builds/$1" ] && [ -n "$(find "$H/builds-archive" -mindepth 2 -maxdepth 2 -name "$1" -type d 2>/dev/null)" ]; }
S20=$(stamp 20); S40=$(stamp 40); S41=$(stamp 41); S90=$(stamp 90); S95=$(stamp 95)
BASE='"builds_retention.dry_run":"0","builds_retention.settled_window_days":"10"'

# ============================================================================
echo "Scenario A: the age end (U1-U6)"
install_tree
settings "{$BASE}"
mk "alpha-os-UA-1-$S40" 40 none "PLAN_BLOCKED x" COMMENTED               # U1 moves
mk "alpha-os-UB-1-$S41" 41 - "PLAN_BLOCKED x" COMMENTED                  # U2 moves whole
mk "alpha-os-UB-1-$S40" 40 none "REVIEW_BLOCKED y" COMMENTED
mk "alpha-os-UC-1-$S20" 20 none "PLAN_BLOCKED x" COMMENTED               # U3 stays
mk "alpha-os-UD-1-$S90" 90 601 "PLAN_BLOCKED x" COMMENTED; tk alpha-os 601 unreadable   # U4 stays
mk "alpha-os-UG-1-$S90" 90 604 "PLAN_BLOCKED x" COMMENTED; tk alpha-os 604 open         # U5 stays
run
[ "$RC" = 0 ] && ok "U rc 0" || bad "U rc=$RC $(cat "$T/run.out")"
gone "alpha-os-UA-1-$S40" && ok "U1 the 40 d no-id group moved" || bad "U1 UA-1 not moved :: $(lastof run)"
gone "alpha-os-UB-1-$S41" && gone "alpha-os-UB-1-$S40" && ok "U2 the two-dir no-id group moved whole" || bad "U2 UB-1 not moved"
here "alpha-os-UC-1-$S20" && ok "U3 the 20 d no-id group stays" || bad "U3 UC-1 moved"
here "alpha-os-UD-1-$S90" && ok "U4 a failed read keeps the 90 d group" || bad "U4 UD-1 moved"
here "alpha-os-UG-1-$S90" && ok "U5 an open ticket keeps the 90 d group" || bad "U5 UG-1 moved"
expect "U run line: moved=3 eligible_groups=2 tracker-unreadable=2 settled-open=1 tracker_reads=2 errors=0" run \
  moved=3 eligible_groups=2 tracker-unreadable=2 settled-open=1 tracker_reads=2 errors=0
expect "U6 ends line: no-ticket-aged=2 unreadable_age_days=30(default)" ends no-ticket-aged=2 'unreadable_age_days=30(default)'
grep -q "	alpha-os-UA-1-$S40	" "$H/builds-archive/index.tsv" 2>/dev/null && ok "U1 the moved dir has its index row" || bad "U1 no index row"
[ "$(tail -1 "$H/logs/builds-retention.log" | cut -d' ' -f2)" = run ] && ok "U the run line stays the last line" || bad "U last line: $(tail -1 "$H/logs/builds-retention.log")"
run
expect "U a second run: the failed read is read again (tracker_reads=2), moved=0" run tracker_reads=2 moved=0 tracker-unreadable=2

# ============================================================================
echo "Scenario R: rate limit (U7)"
install_tree
settings "{$BASE}"
mk "alpha-os-RE-1-$S95" 95 701 "PLAN_BLOCKED x" COMMENTED; tk alpha-os 701 ratelimited
mk "alpha-os-RF-1-$S90" 90 702 "PLAN_BLOCKED x" COMMENTED; tk alpha-os 702 closed
mk "alpha-os-RH-1-$S40" 40 none "PLAN_BLOCKED x" COMMENTED
run
here "alpha-os-RE-1-$S95" && here "alpha-os-RF-1-$S90" && ok "U7 the rate-limited group and the closed group after it stay" || bad "U7 moved"
gone "alpha-os-RH-1-$S40" && ok "U7 the 40 d no-id group moves after a rate limit" || bad "U7 RH-1 not moved"
expect "U7 tracker_reads=1 tracker-unreadable=2 no-ticket-aged=1" run tracker_reads=1 tracker-unreadable=2 moved=1
expect "U7 ends no-ticket-aged=1" ends no-ticket-aged=1

# ============================================================================
echo "Scenario K: the knob (U8)"
install_tree
settings "{$BASE,\"builds_retention.unreadable_age_days\":\"0\"}"
mk "alpha-os-KA-1-$S40" 40 none "PLAN_BLOCKED x" COMMENTED
run
here "alpha-os-KA-1-$S40" && ok "U8 knob 0: the 40 d no-id group stays" || bad "U8 knob 0 moved"
expect "U8 knob 0: tracker-unreadable=1 no-ticket-aged=0" run tracker-unreadable=1 moved=0
expect "U8 knob 0 in the ends line" ends no-ticket-aged=0 unreadable_age_days=0
settings "{$BASE,\"builds_retention.unreadable_age_days\":\"50\"}"
run
here "alpha-os-KA-1-$S40" && ok "U8 knob 50: the 40 d no-id group stays" || bad "U8 knob 50 moved"
expect "U8 knob 50 in the ends line" ends no-ticket-aged=0 unreadable_age_days=50
settings "{\"builds_retention.dry_run\":\"1\",\"builds_retention.settled_window_days\":\"10\",\"builds_retention.unreadable_age_days\":\"abc\"}"
run
here "alpha-os-KA-1-$S40" && ok "U8 dry run moves nothing" || bad "U8 dry moved"
expect "U8 abc: 30(default); the dry run counts the group" ends no-ticket-aged=1 'unreadable_age_days=30(default)'
expect "U8 dry run line: would_move=1" run dry=1 would_move=1 moved=0

[ ! -s "$T/vendor.log" ] && ok "U9 0 curl/gh calls" || bad "U9 vendor calls: $(cat "$T/vendor.log")"

echo "builds-retention-unreadable-age.bh-11154: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
