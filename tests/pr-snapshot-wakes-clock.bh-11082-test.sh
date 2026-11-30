#!/bin/bash
# tests/pr-snapshot-wakes-clock.bh-11082-test.sh — BH-11082: the wake mirror
# "$DIR/bin/lib/pr-snapshot-wakes.sh" reads its clock through _prsw_now, a
# test seam: PR_SNAPSHOT_WAKES_NOW (epoch seconds) under HARNESS_TEST_SANDBOX=1
# only, else `date +%s`. Production sets neither, so it keeps the box clock.
#   K1    sandbox 1 + PR_SNAPSHOT_WAKES_NOW=1795800000 -> 1795800000
#   K2    sandbox unset + the same var -> the box clock
#   K3    sandbox 1 + var "abc" -> the box clock
#   K4    sandbox 1 + var empty -> the box clock
#   K5    sandbox 0 + var set -> the box clock
#   K6    no `now=$(date +%s)` is left in the lib (a missing file fails)
#   K7    prs_wake_seen answers on the fixture clock: a wakes.state read at the
#         fixture time is inside the TTL, so a wake 60 s before it is seen
#         (rc 0) with no jobs call; on the box clock the same state is days
#         old, the refresh runs, the stub jobs call fails, and the answer is
#         rc 2 ("cannot tell").
# No vendor is called (BH-7563). K2-K5 compare with the box clock on purpose:
# they prove the seam is OFF there.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/pr-snapshot-wakes-clock.bh-11082-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

LIB="$DIR/bin/lib/pr-snapshot-wakes.sh"
[ -r "$LIB" ] || { echo "FAIL: $LIB missing"; exit 1; }
unset PR_SNAPSHOT_WAKES_LIB
# shellcheck source=/dev/null
. "$LIB" || { echo "FAIL: source $LIB"; exit 1; }
type -t _prsw_now >/dev/null 2>&1 || { echo "FAIL: _prsw_now is not defined by $LIB"; exit 1; }

NOW0=1795800000
# near_box <value> — rc 0 when <value> is within 5 s of the box clock
near_box() {
  local b; b=$(date +%s)  # determinism: ok K2-K5 prove the seam is off, so they must read the box clock
  case "$1" in ''|*[!0-9]*) return 1 ;; esac
  [ $((b - $1)) -ge 0 ] && [ $((b - $1)) -le 5 ]
}

# K1
v=$(HARNESS_TEST_SANDBOX=1 PR_SNAPSHOT_WAKES_NOW=$NOW0 _prsw_now)
[ "$v" = "$NOW0" ] && ok || bad "K1 sandbox 1 + fixture: want $NOW0, got '$v'"
# K2
v=$(unset HARNESS_TEST_SANDBOX; PR_SNAPSHOT_WAKES_NOW=$NOW0 _prsw_now)
near_box "$v" && ok || bad "K2 sandbox unset + fixture: want the box clock, got '$v'"
# K3
v=$(HARNESS_TEST_SANDBOX=1 PR_SNAPSHOT_WAKES_NOW=abc _prsw_now)
near_box "$v" && ok || bad "K3 sandbox 1 + 'abc': want the box clock, got '$v'"
# K4
v=$(HARNESS_TEST_SANDBOX=1 PR_SNAPSHOT_WAKES_NOW='' _prsw_now)
near_box "$v" && ok || bad "K4 sandbox 1 + empty: want the box clock, got '$v'"
# K5
v=$(HARNESS_TEST_SANDBOX=0 PR_SNAPSHOT_WAKES_NOW=$NOW0 _prsw_now)
near_box "$v" && ok || bad "K5 sandbox 0 + fixture: want the box clock, got '$v'"
# K6
n=$(grep -c 'now=$(date +%s)' "$LIB"); rc=$?
[ "$rc" -le 1 ] && [ "$n" = 0 ] && ok || bad "K6 want 0 'now=\$(date +%s)' in $LIB, got '$n' (grep rc $rc)"

# K7 — prs_wake_seen through the seam
SD="$T/snap"; mkdir -p "$SD"
_prs_dir() { printf '%s' "$SD"; }
JOBS_CALLS="$T/jobs-calls"; : > "$JOBS_CALLS"
_jobs_req() { echo "$*" >> "$JOBS_CALLS"; return 2; }
k7_seed() {
  printf '%s\t1\t1\t%s\n' "$NOW0" "$((NOW0 - 7200))" > "$SD/wakes.state"
  echo 500 > "$SD/wakes.wm"
  printf 'pr\t7\t101\t%s\n' "$((NOW0 - 60))" > "$SD/changed.tsv"
}
k7_seed
( export HARNESS_TEST_SANDBOX=1 PR_SNAPSHOT_WAKES_NOW=$NOW0 PR_SNAPSHOT_TTL_S=600 PR_SNAPSHOT_FEED_STALE_S=900
  prs_wake_seen example-org/demo-os pr 7 "$((NOW0 - 120))" ); rc=$?
[ "$rc" = 0 ] && ok || bad "K7a fixture clock: want rc 0 (wake seen), got rc $rc"
[ ! -s "$JOBS_CALLS" ] && ok || bad "K7a fixture clock: want 0 jobs calls, got: $(cat "$JOBS_CALLS")"
k7_seed
( export HARNESS_TEST_SANDBOX=1 PR_SNAPSHOT_TTL_S=600 PR_SNAPSHOT_FEED_STALE_S=900; unset PR_SNAPSHOT_WAKES_NOW
  prs_wake_seen example-org/demo-os pr 7 "$((NOW0 - 120))" ); rc=$?
[ "$rc" = 2 ] && ok || bad "K7b box clock: want rc 2 (state is old, refresh failed), got rc $rc"
[ -s "$JOBS_CALLS" ] && ok || bad "K7b box clock: want the refresh to call jobs, got 0 calls"

echo "pr-snapshot-wakes-clock.bh-11082: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
