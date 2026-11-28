#!/bin/bash
# tests/mc-phase-rebuilding.bh-8732-test.sh — BH-8732 (review of #10479,
# BLOCK 2): the merge conductor's close-for-rebuild (a stacked child whose
# restack conflicts; the ticket stays open for a fresh build) moves the ticket
# phase to `building` BEFORE it closes the PR, so the jobs worker's close hook
# (worker/jobs/src/lib/pr-close-lifecycle.js) skips it (phase_building) and
# does not abandon a ticket that is due a rebuild.
#
# WHAT RUNS. The real fragment bin/merge-conductor.d/bh-8732-phase-rebuilding.sh
# (mc_phase_rebuilding) and the real mc_ticket_of_branch from bin/lib/mc/rebase.sh.
# Stubs: lifecycle_transition (records its args, answers a scripted rc and
# body) and mc_log. A fake gh and curl on PATH count any call that leaves the box.
#
#   M1  ticket/bh-5-r2 + .../pull/12 -> one call
#       <p>|BH-5|building|resolver|merge-conductor: closing <url> for a rebuild ...|12, no log line
#   M2  rc 1 -> one mc_log line naming the failure; rc 0 either way
#   M3  rc 9 with current == building -> no log line; rc 9 other phase -> one line
#   M4  a branch that is not a ticket branch -> 0 calls, rc 0
#   M5  bin/merge-conductor.sh calls mc_phase_rebuilding on the line right
#       before `if mc_close_for_rebuild`, so the move precedes the close
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-phase-rebuilding.bh-8732-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

FRAG="$DIR/bin/merge-conductor.d/bh-8732-phase-rebuilding.sh"
[ -r "$FRAG" ] || { bad "M0 no fragment $FRAG"; echo "mc-phase-rebuilding.bh-8732: $PASS passed, $FAIL failed"; exit 1; }
mkdir -p "$T/fakebin"
for c in gh curl; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/vendor.txt"\nexit 97\n' "$c" "$T" > "$T/fakebin/$c"
  chmod +x "$T/fakebin/$c"
done
export PATH="$T/fakebin:$PATH"
# mc_ticket_of_branch, lifted from the real lib.
sed -n '/^mc_ticket_of_branch() {/,/^}/p' "$DIR/bin/lib/mc/rebase.sh" > "$T/tob.sh"
grep -q '^mc_ticket_of_branch()' "$T/tob.sh" && ok || bad "M0 lift: mc_ticket_of_branch not found"

RUN() {
  : > "$T/calls.txt"; : > "$T/log.txt"
  ( STUB_RC="$1" STUB_BODY="$2"; shift 2
    mc_log() { printf '%s\n' "$*" >> "$T/log.txt"; }
    . "$T/tob.sh"
    . "$FRAG" || exit 99
    lifecycle_transition() {
      local IFS='|'; printf '%s\n' "$*" >> "$T/calls.txt"
      printf '%s' "$STUB_BODY"; return "$STUB_RC"
    }
    "$@"; echo $? > "$T/rc" )
}
NCALLS() { grep -c . "$T/calls.txt"; }
NLOG() { grep -c . "$T/log.txt"; }
URL=https://github.com/example-org/demo/pull/12

# ── M1 ──
RUN 0 '{"ok":true}' mc_phase_rebuilding demo ticket/bh-5-r2 "$URL"
eq "M1 one call" "$(NCALLS)" 1
eq "M1 key/phase/actor/pr" "$(cut -d'|' -f1-4,6 "$T/calls.txt")" "demo|BH-5|building|resolver|12"
case "$(cut -d'|' -f5 "$T/calls.txt")" in "merge-conductor: closing $URL for a rebuild"*) ok ;; *) bad "M1 reason: $(cat "$T/calls.txt")" ;; esac
eq "M1 rc" "$(cat "$T/rc")" 0
eq "M1 no log line" "$(NLOG)" 0
# ── M2 ──
RUN 1 'worker down' mc_phase_rebuilding demo ticket/bh-5 "$URL"
eq "M2 rc 0" "$(cat "$T/rc")" 0
eq "M2 one log line" "$(NLOG)" 1
grep -q 'BH-5.*building.*not recorded' "$T/log.txt" && ok || bad "M2 log text: $(cat "$T/log.txt")"
# ── M3 ──
RUN 9 '{"error":"illegal_transition","current":"building","to":"building"}' mc_phase_rebuilding demo ticket/bh-5 "$URL"
eq "M3 already building: no line" "$(NLOG)" 0
RUN 9 '{"error":"illegal_transition","current":"in_queue","to":"building"}' mc_phase_rebuilding demo ticket/bh-5 "$URL"
eq "M3 other phase: one line" "$(NLOG)" 1
# ── M4 ──
RUN 0 '{"ok":true}' mc_phase_rebuilding demo mergify/merge-queue/abc "$URL"
eq "M4 no ticket branch: 0 calls" "$(NCALLS)" 0
eq "M4 rc" "$(cat "$T/rc")" 0
# ── M5 ──
L=$(grep -n 'if mc_close_for_rebuild "\$SLUG" "\$NUM"' "$DIR/bin/merge-conductor.sh" | head -1 | cut -d: -f1)
[ -n "$L" ] && ok || bad "M5 the close-for-rebuild call site is not in bin/merge-conductor.sh"
PREV=$(sed -n "$((L-1))p" "$DIR/bin/merge-conductor.sh")
case "$PREV" in *'mc_phase_rebuilding "$P" "$BR" "$URL"'*) ok ;; *) bad "M5 the line before the close does not move the phase: $PREV" ;; esac

[ -s "$T/vendor.txt" ] && bad "a vendor call left the box: $(cat "$T/vendor.txt")" || ok
echo "mc-phase-rebuilding.bh-8732: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
