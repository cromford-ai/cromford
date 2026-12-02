#!/bin/bash
# tests/builds-retention-relay-backlog.bh-11154-test.sh — BH-11154: the rr-relay
# read in bin/builds-retention.sh is the LAST check before a group moves, a pool
# dir past relay_reads_max keeps its group (relay-deferred) for a later run, and
# the relay line reports the backlog in dirs and in days. Drives the real script
# in a scratch tree. The jobs client is a stub: a ledger of one file per row
# (none here, so every read answers "no row", rc 2) that logs every read, and a
# setting_get over a JSON file. No network.
#
#   L1  500 merged swept pool groups 20..519 d old, cap 200: run 1 moves the 200
#       oldest, relay_deferred=300 relay_deferred_dirs=300 relay_days=2
#   L2  run 2 moves the next 200 oldest: relay_deferred=100 relay_days=1
#   L3  run 3 moves the last 100: relay_deferred=0 relay_days=0, builds/ empty
#   L4  every relay read goes to a group that then moved (reads = moved)
#   L5  groups kept by tracker-unreadable, settled-open, unswept and young
#       cost 0 relay reads
#   L6  cap 0: relay_reads=0 relay_days=-, the group moves (no keep)
#   L7  the run line stays the last line; the relay line comes before it
#   L8  a group of 3 pool dirs, cap 1: 1 dir read, then the cap: the group is
#       kept (relay-deferred) and relay_deferred_dirs=2 (only the unread dirs)
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/builds-retention-relay-backlog.bh-11154-test.sh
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
H="$T/h"
LEDGER="$T/ledger"
export LEDGER
reset() {
  scratch_rm "$H"; scratch_rm "$LEDGER"; mkdir -p "$LEDGER"
  mkdir -p "$H/builds" "$H/logs" "$H/locks" "$H/state" "$H/flags" "$H/env"
  ( cd "$DIR" && scratch_install_closure bin/builds-retention.sh "$H" ) >/dev/null || { echo "setup: could not install builds-retention"; exit 1; }
  # The jobs client: a ledger stub (every read logged; a row is a file) and a
  # settings reader over $H/state/settings.json.
  cat > "$H/bin/jobs-client.sh" <<SH
job_ledger_row() {
  printf '%s\t%s\n' "\$1" "\$2" >> "\$LEDGER/.reads"
  local f="\$LEDGER/\$1/\$(printf '%s' "\$2" | tr '/@' '__')"
  [ -f "\$f" ] || return 2
  cat "\$f"
}
setting_get() { jq -er --arg k "\$1" '.[\$k] // empty' "$H/state/settings.json" 2>/dev/null; }
SH
  printf '#!/bin/bash\nexit 0\n' > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
  printf 'alpha-os  Org/alpha  https://alpha.example  /api/board  2 box-alpha\n' > "$H/fleet.conf"
  : > "$LEDGER/.reads"
}
sset() { printf '%s\n' "$1" > "$H/state/settings.json"; }
stamp() { date -u -d "@$(( NOW - $1 * DAY ))" +%Y%m%d%H%M; }
# mkd <name> <age-days> <result1> [marker...] — one build dir with a job.json.
mkd() {
  local d="$H/builds/$1" age="$2" r="$3" m; shift 3
  mkdir -p "$d"
  printf '%s\n' "$r" > "$d/RESULT"; printf '{"ticket_id":"t-%s"}\n' "${d##*/}" > "$d/job.json"
  for m in "$@"; do : > "$d/$m"; done
  touch -d "@$(( NOW - age * DAY ))" "$d"/* "$d"
}
brun() {
  ( export HARNESS="$H" FLEET_CONF="$H/fleet.conf" BUILDS_RETENTION_NOW="$NOW" LANE_GATE_NOW="$NOW" \
      LEDGER BOX_NAME=hub BUILDS_RETENTION_TICKET_STATE_FILE="$H/state/tks.tsv"
    "$H/bin/builds-retention.sh" ) > "$T/brun.out" 2>&1
}
rline() { grep ' relay ' "$H/logs/builds-retention.log" | tail -1; }
rfield() { rline | tr ' ' '\n' | sed -n "s/^$1=//p" | head -1; }
runf() { grep ' run ' "$H/logs/builds-retention.log" | tail -1 | tr ' ' '\n' | sed -n "s/^$1=//p" | head -1; }
nreads() { local n; n=$(grep -c . "$LEDGER/.reads" 2>/dev/null); echo "${n:-0}"; }
MERGED="PR_MERGED https://github.com/o/alpha/pull/1"

# ============================================================================
echo "Scenario L: a 500-group backlog drains oldest first (L1-L4, L7)"
reset
sset '{"builds_retention.dry_run":"0"}'
for i in $(seq 0 499); do mkd "pool-alpha-os-RB-$i-$(stamp $((20 + i)))" $((20 + i)) "$MERGED" COMMENTED; done
# left <n> — the ages of the dirs still in builds/ are exactly 20..(20+n-1).
left() {
  local want got
  want=$(seq 0 $(( $1 - 1 )) | sed 's/^/RB-/' | sort)
  got=$(find "$H/builds" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sed -E 's/^pool-alpha-os-(RB-[0-9]+)-.*/\1/' | sort)
  [ "$want" = "$got" ]
}
brun
eq "L1 run 1 moved the 200 oldest" "$(runf moved)" 200
left 300 && ok "L1 the dirs left are the 300 newest" || bad "L1 the moved set is not the 200 oldest"
eq "L1 relay_deferred=300" "$(rfield relay_deferred)" 300
eq "L1 relay_deferred_dirs=300" "$(rfield relay_deferred_dirs)" 300
eq "L1 relay_days=2" "$(rfield relay_days)" 2
eq "L1 relay_reads=200" "$(rfield relay_reads)" 200
eq "L4 run 1: one read per moved group" "$(nreads)" 200
[ "$(tail -1 "$H/logs/builds-retention.log" | cut -d' ' -f2)" = run ] && ok "L7 the run line is the last line" || bad "L7 last line: $(tail -1 "$H/logs/builds-retention.log")"
[ "$(tail -2 "$H/logs/builds-retention.log" | head -1 | cut -d' ' -f2)" = relay ] && ok "L7 the relay line is just before it" || bad "L7 order"
brun
eq "L2 run 2 moved 200" "$(runf moved)" 200
left 100 && ok "L2 the dirs left are the 100 newest" || bad "L2 the moved set is not the next 200 oldest"
eq "L2 relay_deferred=100" "$(rfield relay_deferred)" 100
eq "L2 relay_days=1" "$(rfield relay_days)" 1
brun
eq "L3 run 3 moved 100" "$(runf moved)" 100
eq "L3 relay_deferred=0" "$(rfield relay_deferred)" 0
eq "L3 relay_days=0" "$(rfield relay_days)" 0
eq "L3 builds/ is empty" "$(find "$H/builds" -mindepth 1 -maxdepth 1 | wc -l)" 0
eq "L4 500 reads for 500 moved groups" "$(nreads)" 500

# ============================================================================
echo "Scenario K: a group kept by an earlier rule costs 0 relay reads (L5)"
reset
sset '{"builds_retention.dry_run":"0"}'
mkd "pool-alpha-os-KU-1-$(stamp 40)" 40 "PLAN_BLOCKED x" COMMENTED      # tracker-unreadable (no ticket row)
mkd "pool-alpha-os-KO-1-$(stamp 40)" 40 "PLAN_BLOCKED x" COMMENTED      # settled-open
printf 'alpha-os\tt-pool-alpha-os-KO-1-%s\topen\n' "$(stamp 40)" > "$H/state/tks.tsv"
mkd "pool-alpha-os-KW-1-$(stamp 40)" 40 "$MERGED"                       # unswept (no COMMENTED)
mkd "pool-alpha-os-KY-1-$(stamp 5)" 5 "$MERGED" COMMENTED               # young
brun
eq "L5 4 groups kept" "$(find "$H/builds" -mindepth 1 -maxdepth 1 -type d | wc -l)" 4
eq "L5 tracker-unreadable=1" "$(runf tracker-unreadable)" 1
eq "L5 settled-open=1" "$(runf settled-open)" 1
eq "L5 unswept=1" "$(runf unswept)" 1
eq "L5 young=1" "$(runf young)" 1
eq "L5 0 relay reads" "$(nreads)" 0
eq "L5 relay line relay_reads=0" "$(rfield relay_reads)" 0

# ============================================================================
echo "Scenario Z: cap 0 (L6)"
reset
sset '{"builds_retention.dry_run":"0","builds_retention.relay_reads_max":"0"}'
mkd "pool-alpha-os-ZA-1-$(stamp 30)" 30 "$MERGED" COMMENTED
brun
eq "L6 cap 0: the group moves" "$(runf moved)" 1
eq "L6 cap 0: 0 reads" "$(nreads)" 0
eq "L6 cap 0: relay_days=-" "$(rfield relay_days)" -
eq "L6 cap 0: relay_deferred_dirs=0" "$(rfield relay_deferred_dirs)" 0

# ============================================================================
echo "Scenario C: a group capped part way counts only its unread dirs (L8)"
reset
sset '{"builds_retention.dry_run":"0","builds_retention.relay_reads_max":"1"}'
mkd "pool-alpha-os-CG-1-$(stamp 32)" 32 "$MERGED" COMMENTED
mkd "pool-alpha-os-CG-1-$(stamp 31)" 31 "$MERGED" COMMENTED
mkd "pool-alpha-os-CG-1-$(stamp 30)" 30 "$MERGED" COMMENTED
brun
eq "L8 the group is kept" "$(find "$H/builds" -mindepth 1 -maxdepth 1 -type d | wc -l)" 3
eq "L8 moved=0" "$(runf moved)" 0
eq "L8 1 relay read" "$(nreads)" 1
eq "L8 relay_deferred=1" "$(rfield relay_deferred)" 1
eq "L8 relay_deferred_dirs=2 (the 2 unread dirs)" "$(rfield relay_deferred_dirs)" 2
eq "L8 relay_days=2" "$(rfield relay_days)" 2

echo "builds-retention-relay-backlog.bh-11154: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
