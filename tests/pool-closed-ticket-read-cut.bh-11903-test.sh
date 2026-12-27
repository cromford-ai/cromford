#!/bin/bash
# tests/pool-closed-ticket-read-cut.bh-11903-test.sh — the closed-ticket sweep
# reads an issue with the hold read's cut (BH-7942), set by the lane's own
# fragment and not by bin/lib/pool-closed-ticket.sh (BH-7436, BH-11903).
#
#   C1  no knob: cut at 45, the closed row is parked
#   C2  POOL_HOLD_READ_TIMEOUT_S=7: cut at 7
#   C3  POOL_HOLD_READ_TIMEOUT_S=0: no cut
#   C4  a read that was cut keeps the row and stops the sweep for the tick
#   Each case: the caller's POOL_GH_READ_TIMEOUT_S is still 20 after the sweep.
#
# The real sweep and the lane's real read functions, taken from their fragments
# (bin/render-split.sh --check ties those to the committed script), with a fake
# timeout and a fake gh. Seconds, not a whole pool tick. No network.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-closed-ticket-read-cut.bh-11903-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }

load_fn() { # load_fn <function> <fragment> — define one function of the lane here
  local src
  src=$(sed -n "/^$1() {/,/^}/p" "$2")
  [ -n "$src" ] || { echo "FAIL: ${2##*/} does not define $1"; exit 1; }
  eval "$src"
}
load_fn pool_rest_read "$REPO/config/fly-pool.d/0900-terminal-and-pr-reads.sh"
load_fn pool_hold_issue_read "$REPO/config/fly-pool.d/1200-hold-cache.sh"
. "$REPO/bin/lib/pool-closed-ticket.sh" || exit 1

mkdir -p "$T/fakebin" "$T/q" "$T/marks"
cat > "$T/fakebin/timeout" <<TO
#!/bin/bash
printf '%s\n' "\$1" >> "$T/limits"
[ -e "$T/cut" ] && exit 124
shift; exec "\$@"
TO
cat > "$T/fakebin/gh" <<GH
#!/bin/bash
printf '%s\n' "\$*" >> "$T/reads"
printf 'HTTP/1.1 200 OK\n\n{"number":1016,"state":"closed"}\n'
GH
chmod +x "$T/fakebin/timeout" "$T/fakebin/gh"
export PATH="$T/fakebin:$PATH"

# What the pool tick gives the sweep.
P=fixture QDIR="$T/q" PDIR="" PMARKS="$T/marks" POOL_SLUG=example-org/fixture POOL_SLUG_TOK=""
POOL_GH_READ_KILL_ARGS=()
declare -A _POOL_HOLD_LKEY=()
pool_gates_applicable() { return 0; }
pool_hold_cache_knobs() { _PHC_TTL=0; }
pool_hold_clear() { :; }
QROW() { printf '%s\n' "$*" >> "$T/qrow"; }
say() { printf '%s\n' "$*" >> "$T/say"; }

# sweep <hold knob> — one queued row for issue 1016, one sweep; sets LIMIT.
sweep() {
  : > "$T/limits"; : > "$T/reads"; : > "$T/qrow"; : > "$T/say"
  printf '{"ticket_id":"1016","key":"BH-1016"}\n' > "$T/q/BH-1016.json"
  POOL_GH_READ_TIMEOUT_S=20 POOL_HOLD_READ_TIMEOUT_S="$1"
  pool_closed_ticket_sweep
  LIMIT=$(tr '\n' ' ' < "$T/limits")
  [ "$POOL_GH_READ_TIMEOUT_S" = 20 ] && ok || bad "$2: the cut of the other reads changed to $POOL_GH_READ_TIMEOUT_S"
}
parked() {
  [ ! -e "$T/q/BH-1016.json" ] && grep -q '^failed BH-1016 ticket 1016 is closed' "$T/qrow" \
    && [ "$(cat "$T/reads")" = "api -i repos/example-org/fixture/issues/1016" ]
}

sweep "" C1; [ "$LIMIT" = "45 " ] && parked && ok || bad "C1: limit '$LIMIT', want 45; reads: $(cat "$T/reads")"
sweep 7 C2;  [ "$LIMIT" = "7 " ]  && parked && ok || bad "C2: limit '$LIMIT', want 7"
sweep 0 C3;  [ "$LIMIT" = "" ]    && parked && ok || bad "C3: limit '$LIMIT', want none"
: > "$T/cut"; sweep "" C4
[ -e "$T/q/BH-1016.json" ] && [ ! -s "$T/qrow" ] && grep -q 'issue 1016 did not answer' "$T/say" && ok \
  || bad "C4: a cut read must keep the row ($(cat "$T/say"))"

echo "pool-closed-ticket-read-cut.bh-11903: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
