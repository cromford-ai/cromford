#!/bin/bash
# tests/br-row-closed-lifecycle.bh-8732-test.sh — BH-8732 (lifecycle 2/6): the
# resolver tells the jobs worker the ticket phase of a PR it closes.
#
# WHAT RUNS. The real bin/lib/br/record.sh (br_row_closed, br_phase_set,
# _br_lifecycle_api) and the real fragment
# bin/blocked-resolver.d/bh-8732-phase-rebuilding.sh (br_phase_rebuilding)
# from a scratch harness, and the real
# br_rebuild_fresh lifted out of bin/blocked-resolver.sh. Stubs:
# lifecycle_transition (records its args, answers a scripted rc and body),
# say, beat.sh, and every resolver helper br_rebuild_fresh calls before its
# close. A fake gh and curl on PATH count any call that would leave the box.
#
#   S1  stage abandoned with url .../pull/8601 -> one call
#       <p> <key> abandoned resolver <detail> 8601; a detail with newlines and
#       tabs is flattened to one line and cut to 500 characters
#   S2  stage superseded -> 0 calls; a rebuild-* reason -> 0 calls; rc 9 with
#       current == to -> no log line; rc 9 refused and rc 1 -> one line each;
#       no ticket key -> 0 calls; every case returns 0
#   S3  br_phase_rebuilding -> one call `building resolver`; br_rebuild_fresh
#       moves the phase to building BEFORE br_close_pr closes the PR
#   S4  no jobs transport and no lifecycle verb -> 0 calls, rc 0, no line;
#       the verb is sourced from $H/bin/lib/jobs/lifecycle.sh when absent
#   S5  a rebuild pre-move the worker refuses or cannot take is ONE lane alert
#       (bin/lane-alert.sh, id phase-rebuilding-<p>-<key>); a 200 and rc 9
#       with current == building send none
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/br-row-closed-lifecycle.bh-8732-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3] got [$2]"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$T/fakebin"
( cd "$DIR" && scratch_install_closure bin/lib/br/record.sh "$H" ) >/dev/null || exit 1
( cd "$DIR" && scratch_install_closure bin/lib/jobs/lifecycle.sh "$H" ) >/dev/null || exit 1
mkdir -p "$H/bin/blocked-resolver.d"
cp "$DIR/bin/blocked-resolver.d/bh-8732-phase-rebuilding.sh" "$H/bin/blocked-resolver.d/" || exit 1
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"; chmod +x "$H/bin/beat.sh"
for c in gh curl; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/vendor.txt"\nexit 97\n' "$c" "$T" > "$T/fakebin/$c"
  chmod +x "$T/fakebin/$c"
done
export PATH="$T/fakebin:$PATH"

# RUN <rc> <body> <fn> [args...] — the function in a subshell with the stubs;
# calls go to $T/calls.txt (one per line, fields joined by |), say lines to
# $T/say.txt, the function's rc to $T/rc.
RUN() {
  : > "$T/calls.txt"; : > "$T/say.txt"
  ( export H HARNESS="$H"
    STUB_RC="$1" STUB_BODY="$2"; shift 2
    STAMP() { echo 2026-11-02T12:00:00Z; }
    say() { printf '%s\n' "$*" >> "$T/say.txt"; }
    . "$H/bin/lib/br/record.sh" || exit 99
    . "$H/bin/blocked-resolver.d/bh-8732-phase-rebuilding.sh" || exit 99
    lifecycle_transition() {
      local IFS='|'; printf '%s\n' "$*" >> "$T/calls.txt"
      printf '%s' "$STUB_BODY"; return "$STUB_RC"
    }
    "$@"; echo $? > "$T/rc" )
}
NCALLS() { grep -c . "$T/calls.txt"; }
NSAY() { grep -c . "$T/say.txt"; }
URL=https://github.com/example-org/cromford/pull/8601

# ── S1 ──────────────────────────────────────────────────────────────────────
RUN 0 '{"ok":true}' br_row_closed cromford BH-8533 - "$URL" abandoned "ladder exhausted after 3 rebuilds" ladder-exhausted
eq "S1 one call" "$(NCALLS)" 1
eq "S1 args" "$(cat "$T/calls.txt")" "cromford|BH-8533|abandoned|resolver|ladder exhausted after 3 rebuilds|8601"
eq "S1 rc" "$(cat "$T/rc")" 0
eq "S1 no say line on 200" "$(NSAY)" 0
LONG="first line"$'\n'"second	tabbed"$'\r\n'"$(printf 'x%.0s' $(seq 1 700))"
RUN 0 '{"ok":true}' br_row_closed cromford BH-8533 - "$URL" abandoned "$LONG" ladder-exhausted
REASON=$(cut -d'|' -f5 "$T/calls.txt")
eq "S1 reason is one line" "$(printf '%s' "$REASON" | wc -l | tr -d ' ')" 0
eq "S1 reason cut to 500" "${#REASON}" 500
case "$REASON" in "first line second tabbed  x"*) ok ;; *) bad "S1 flattened reason starts wrong: ${REASON:0:40}" ;; esac
RUN 0 '{"ok":true}' br_row_closed cromford BH-8533 - - abandoned "no PR url" hold-abandon
eq "S1 no url -> no pr field" "$(cat "$T/calls.txt")" "cromford|BH-8533|abandoned|resolver|no PR url|"

# ── S2 ──────────────────────────────────────────────────────────────────────
RUN 0 '{"ok":true}' br_row_closed cromford BH-8533 - "$URL" superseded "rebuilt as job x" rebuild-fresh
eq "S2 superseded -> 0 calls" "$(NCALLS)" 0
eq "S2 superseded rc" "$(cat "$T/rc")" 0
RUN 0 '{"ok":true}' br_row_closed cromford BH-8533 - "$URL" abandoned "x" rebuild-build-dead
eq "S2 rebuild-* reason -> 0 calls" "$(NCALLS)" 0
RUN 9 '{"error":"illegal_transition","current":"abandoned","to":"abandoned"}' br_row_closed cromford BH-8533 - "$URL" abandoned "x" ladder-exhausted
eq "S2 current == to: one call" "$(NCALLS)" 1
eq "S2 current == to: silent" "$(NSAY)" 0
eq "S2 current == to: rc 0" "$(cat "$T/rc")" 0
RUN 9 '{"error":"illegal_transition","current":"merged","to":"abandoned"}' br_row_closed cromford BH-8533 - "$URL" abandoned "x" ladder-exhausted
eq "S2 refused: one line" "$(NSAY)" 1
grep -q 'BH-8533: lifecycle abandoned not recorded (rc 9)' "$T/say.txt" && ok || bad "S2 refused line: $(cat "$T/say.txt")"
eq "S2 refused: rc 0" "$(cat "$T/rc")" 0
RUN 1 '' br_row_closed cromford BH-8533 - "$URL" abandoned "x" ladder-exhausted
eq "S2 rc 1: one line" "$(NSAY)" 1
eq "S2 rc 1: rc 0" "$(cat "$T/rc")" 0
RUN 0 '{"ok":true}' br_row_closed cromford - - "$URL" abandoned "x" ladder-exhausted
eq "S2 no ticket key -> 0 calls" "$(NCALLS)" 0

# ── S3 ──────────────────────────────────────────────────────────────────────
RUN 0 '{"ok":true}' br_phase_rebuilding cromford BH-8217 "$URL"
eq "S3 one call" "$(NCALLS)" 1
eq "S3 args" "$(cat "$T/calls.txt")" "cromford|BH-8217|building|resolver|rebuild-fresh: closing $URL for a fresh build|8601"
eq "S3 rc" "$(cat "$T/rc")" 0
# The real br_rebuild_fresh, lifted out of the driver. Every helper it calls
# before its close is a stub that lets the rung reach the close.
awk '/^br_rebuild_fresh\(\) *\{/ {p=1} p {print} p && /^}$/ {exit}' "$DIR/bin/blocked-resolver.sh" > "$T/lift.sh"
grep -q '^br_rebuild_fresh()' "$T/lift.sh" && ok || bad "S3 lift: br_rebuild_fresh() not found in bin/blocked-resolver.sh"
: > "$T/seq.txt"
( export H HARNESS="$H" OBSERVE=0
  STAMP() { echo 2026-11-02T12:00:00Z; }
  say() { :; }
  . "$H/bin/lib/br/record.sh" || exit 99
  . "$H/bin/blocked-resolver.d/bh-8732-phase-rebuilding.sh" || exit 99
  . "$T/lift.sh" || exit 99
  lifecycle_transition() { printf 'PHASE %s %s\n' "$3" "$4" >> "$T/seq.txt"; printf '{"ok":true}'; return 0; }
  br_close_pr() { printf 'CLOSE %s\n' "$1" >> "$T/seq.txt"; return 1; }
  br_is_external() { return 1; }
  br_pr_state() { echo open; }
  br_hold_gate() { return 0; }
  br_board_done_gate() { return 0; }
  br_load() { echo '{}'; }
  br_num() { echo 0; }
  br_cap_rows() { echo 0; }
  br_rebuild_cap() { echo 3; }
  br_jobs_count() { echo 0; }
  br_rebuild_inflight() { return 1; }
  br_supersede_guard() { return 0; }
  br_close_facts() { :; }
  br_rebuild_fresh cromford bh-8217 rebuild-fresh "$URL" - BH-8217 >/dev/null 2>&1 )
eq "S3 building before the close" "$(cat "$T/seq.txt")" "PHASE building resolver
CLOSE $URL"

# ── S4 ──────────────────────────────────────────────────────────────────────
: > "$T/say.txt"
( export H HARNESS="$H"
  say() { printf '%s\n' "$*" >> "$T/say.txt"; }
  . "$H/bin/lib/br/record.sh" || exit 99
  br_row_closed cromford BH-8533 - "$URL" abandoned "x" ladder-exhausted; echo $? > "$T/rc"
  command -v lifecycle_transition >/dev/null 2>&1 && echo sourced > "$T/s4" || echo none > "$T/s4" )
eq "S4 no transport: rc 0" "$(cat "$T/rc")" 0
eq "S4 no transport: the verb is not sourced" "$(cat "$T/s4")" none
eq "S4 no transport: no line" "$(NSAY)" 0
: > "$T/req.txt"
( export H HARNESS="$H"
  say() { :; }
  _jobs_req() { printf '%s %s %s\n' "$1" "$2" "$3" >> "$T/req.txt"; printf '{"ok":true}'; return 0; }
  . "$H/bin/lib/br/record.sh" || exit 99
  br_row_closed cromford BH-8533 - "$URL" abandoned "ladder exhausted" ladder-exhausted )
grep -q '^POST /api/lifecycle/transition ' "$T/req.txt" && ok || bad "S4 the lib's verb sends the POST: $(cat "$T/req.txt")"
BODY=$(sed 's#^POST /api/lifecycle/transition ##' "$T/req.txt")
eq "S4 body actor" "$(jq -r .actor <<<"$BODY")" resolver
eq "S4 body to_phase" "$(jq -r .to_phase <<<"$BODY")" abandoned
eq "S4 body pr" "$(jq -r .pr <<<"$BODY")" 8601

# ── S5 ──────────────────────────────────────────────────────────────────────
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\nexit 0\n' "$T" > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
: > "$T/alerts.txt"
RUN 1 'worker down' br_phase_rebuilding cromford BH-8218 "$URL"
eq "S5 refused: rc 0" "$(cat "$T/rc")" 0
eq "S5 refused: one alert" "$(grep -c . "$T/alerts.txt")" 1
grep -q -- '--id phase-rebuilding-cromford-BH-8218 blocked-resolver ' "$T/alerts.txt" && ok || bad "S5 alert id and lane: $(cat "$T/alerts.txt")"
: > "$T/alerts.txt"
RUN 9 '{"error":"illegal_transition","current":"in_queue","to":"building"}' br_phase_rebuilding cromford BH-8218 "$URL"
eq "S5 rc 9 other phase: one alert" "$(grep -c . "$T/alerts.txt")" 1
: > "$T/alerts.txt"
RUN 9 '{"error":"illegal_transition","current":"building","to":"building"}' br_phase_rebuilding cromford BH-8218 "$URL"
eq "S5 already building: no alert" "$(grep -c . "$T/alerts.txt")" 0
RUN 0 '{"ok":true}' br_phase_rebuilding cromford BH-8218 "$URL"
eq "S5 200: no alert" "$(grep -c . "$T/alerts.txt")" 0

[ -s "$T/vendor.txt" ] && bad "a vendor call left the box: $(cat "$T/vendor.txt")" || ok
echo "br-row-closed-lifecycle.bh-8732: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
