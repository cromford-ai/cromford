#!/bin/bash
# tests/triage-advance-skip.bh-10303-test.sh — BH-10303 point 3. On an in-app
# tick, merged-ticket-advance and the parent close do not run when the board
# fingerprint and the closed-PR list are the same as on the last tick in which
# they really ran, unless that run is older than TRIAGE_ADVANCE_MAX_GAP_MIN.
#
# Drives bin/lib/triage-advance-skip.sh (tas_fp / tas_due / tas_run) directly,
# and through inapp_released_lines from bin/lib/rt/scope.sh. The two lanes are
# stubs with the real lanes' --cooled shape (exit on a fresh .last mark, else
# stamp it and do the work); the work is one call to a fake curl that logs.
# No network, no jobs worker, a pinned clock (TAS_NOW_S), one scratch tree.
# Projects x-os and x-os2 share a prefix on purpose (S9).
#
# Run from anywhere: tests/triage-advance-skip.bh-10303-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $*"; }

LIB="$DIR/bin/lib/triage-advance-skip.sh"
H="$T/h"
mkdir -p "$H/bin/lib/rt" "$H/state" "$H/logs" "$T/fakebin"
scratch_install_closure bin/lib/triage-advance-skip.sh "$H" >/dev/null || bad "scratch_install_closure bin/lib/triage-advance-skip.sh did not install"
scratch_install_closure bin/lib/tick-steps.sh "$H" >/dev/null || bad "scratch_install_closure bin/lib/tick-steps.sh did not install"
# the stage file under test, roots repointed the way tests/rt-split-layout-test.sh does it
sed -e "s|/root/harness|$H|g" "$DIR/bin/lib/rt/scope.sh" > "$H/bin/lib/rt/scope.sh"

# fleet-conf.sh: both projects are in-app boards (board_prefix X-)
cat > "$H/bin/fleet-conf.sh" <<'STUB'
#!/bin/sh
[ "$2" = board_prefix ] && { echo X-; exit 0; }
exit 1
STUB
chmod +x "$H/bin/fleet-conf.sh"
# fake curl: every request is one line in calls.log
cat > "$T/fakebin/curl" <<STUB
#!/bin/sh
echo "\$*" >> "$T/calls.log"
echo '{}'
STUB
chmod +x "$T/fakebin/curl"
# the two lanes, with the real --cooled shape (bin/merged-ticket-advance.sh:189-198)
for L in merged-ticket-advance:merged-advance decompose-parent-close:parent-close; do
  S=${L%%:*}; M=${L#*:}
  cat > "$H/bin/$S.sh" <<STUB
#!/bin/bash
MARK="\$HARNESS/state/$M-\$1.last"
LAST=\$(tr -dc '0-9' < "\$MARK" 2>/dev/null); LAST=\${LAST:-0}
NOW=\${LANE_NOW_S:-\$(date +%s)}
[ \$(( NOW - LAST )) -ge 600 ] || exit 0
echo "\$NOW" > "\$MARK"
curl -s "https://board.example.invalid/$S/\$1"
STUB
  chmod +x "$H/bin/$S.sh"
done

NOW0=2000000000
calls() { grep -c "/$1/$2\$" "$T/calls.log" 2>/dev/null || true; }
reset() { scratch_rm "$H/state"; rm -f "$T/calls.log"; mkdir -p "$H/state"; }
seed() { # seed <project> — a gate file, a prstates ledger, a postmerge list
  printf '{"b1":[{"id":1,"key":"X-1","status":"todo"}]}\n' > "$H/state/$1.gate.json"
  printf '12\tOPEN\t1999999000\n13\tMERGED\t1999999000\n' > "$H/state/$1.prstates"
  printf '2026-11-27 01:00:00Z %s-X-1-202611270100 abcdef12 PASS\n' "$1" >> "$H/state/postmerge-qa-done.txt"
}
# tick <project> <now> — one inapp_released_lines call, as the driver makes it
tick() {
  ( export HARNESS="$H" PROJECT="$1" TAS_NOW_S="$2" LANE_NOW_S="$2" LOG="$H/logs/$1.log" PATH="$T/fakebin:$PATH"
    TICK_STEPS_FILE="${MARKS:-}"
    . "$H/bin/lib/tick-steps.sh"   # the driver gets tick_step from bin/lib/rt/gate.sh
    . "$H/bin/lib/rt/scope.sh"
    inapp_released_lines >/dev/null 2>"$T/err" )
}
due() { ( export TAS_NOW_S="$3"; . "$H/bin/lib/triage-advance-skip.sh"; tas_due "$H" "$1" "$2" ); }
stamp() { cat "$H/state/triage-advance-skip/$1.$2" 2>/dev/null; }

# ── S1 first tick: both lanes run, a stamp per lane ──────────────────────────
reset; seed x-os
tick x-os "$NOW0"
[ "$(calls merged-ticket-advance x-os)" = 1 ] && ok || bad "S1 merged-ticket-advance did not run on the first tick ($(calls merged-ticket-advance x-os) calls)"
[ "$(calls decompose-parent-close x-os)" = 1 ] && ok || bad "S1 parent close did not run on the first tick"
for lane in merged-advance parent-close; do
  if grep -qE "^$NOW0	[0-9a-f]{64}\$" <<<"$(stamp x-os $lane)"; then ok
  else bad "S1 stamp for $lane is not '<epoch>\\t<64 hex>': '$(stamp x-os $lane)'"; fi
done

# ── S2 / S3 tick 2, nothing changed: tas_due rc 1, 0 requests, no marks ──────
T2=$((NOW0 + 700))   # past both lanes' own 600 s cooldown, inside the 30 min gap
due x-os merged-advance "$T2"; [ $? -eq 1 ] && ok || bad "S2 tas_due did not answer skip (rc 1) on an unchanged fingerprint"
MARKS="$T/marks"; printf 'start\t1\n' > "$MARKS"
tick x-os "$T2"
[ "$(calls merged-ticket-advance x-os)" = 1 ] && ok || bad "S3 merged-ticket-advance re-ran on an unchanged board ($(calls merged-ticket-advance x-os) calls)"
[ "$(calls decompose-parent-close x-os)" = 1 ] && ok || bad "S3 parent close re-ran on an unchanged board"
grep -q '^scope	' "$MARKS" && ok || bad "S3 no scope mark on the skipped tick: $(tr '\n' ' ' < "$MARKS")"
if grep -qE '^(merged_ticket_advance|parent_close)	' "$MARKS"; then bad "S3 a skipped lane still left a field: $(tr '\n' ' ' < "$MARKS")"; else ok; fi
MARKS=""

# ── S4 a changed gate.pending: runs. S5 TRIAGE_ADVANCE_SKIP=0: runs every tick ─
printf '{"b1":[{"id":1,"key":"X-1","status":"review"}]}\n' > "$H/state/x-os.gate.pending"
due x-os merged-advance "$T2"; [ $? -eq 0 ] && ok || bad "S4 a changed gate.pending did not make the lane due"
rm -f "$H/state/x-os.gate.pending"
( export TRIAGE_ADVANCE_SKIP=0; due x-os merged-advance "$T2" ); [ $? -eq 0 ] && ok || bad "S5 TRIAGE_ADVANCE_SKIP=0 still skipped"
reset; seed x-os
for n in 0 1 2; do ( export TRIAGE_ADVANCE_SKIP=0; tick x-os $((NOW0 + n * 700)) ); done
[ "$(calls merged-ticket-advance x-os)" = 3 ] && ok || bad "S5 TRIAGE_ADVANCE_SKIP=0: merged-ticket-advance ran $(calls merged-ticket-advance x-os) of 3 ticks"

# ── S6 the max gap: 30 min old runs, 29 min old skips ────────────────────────
reset; seed x-os; tick x-os "$NOW0"
due x-os parent-close $((NOW0 + 1800)); [ $? -eq 0 ] && ok || bad "S6 a stamp exactly 30 min old did not run"
due x-os parent-close $((NOW0 + 1740)); [ $? -eq 1 ] && ok || bad "S6 a stamp 29 min old did not skip"
( export TRIAGE_ADVANCE_MAX_GAP_MIN=5; due x-os parent-close $((NOW0 + 300)) ); [ $? -eq 0 ] && ok || bad "S6 TRIAGE_ADVANCE_MAX_GAP_MIN=5 was not read"
tick x-os $((NOW0 + 1800))
[ "$(calls merged-ticket-advance x-os)" = 2 ] && ok || bad "S6 the 30 min tick did not run merged-ticket-advance"

# ── S7 prstates epoch-only change skips; S8 OPEN -> MERGED runs ─────────────
reset; seed x-os; tick x-os "$NOW0"
printf '12\tOPEN\t1999999555\n13\tMERGED\t1999999777\n' > "$H/state/x-os.prstates"
due x-os merged-advance "$T2"; [ $? -eq 1 ] && ok || bad "S7 an epoch-only prstates refresh made the lane due"
printf '12\tMERGED\t1999999555\n13\tMERGED\t1999999777\n' > "$H/state/x-os.prstates"
due x-os merged-advance "$T2"; [ $? -eq 0 ] && ok || bad "S8 a PR going OPEN -> MERGED did not make the lane due"

# ── S9 another project's postmerge line (shared prefix) skips; ours runs ─────
reset; seed x-os; tick x-os "$NOW0"
printf '2026-11-27 02:00:00Z x-os2-X-9-202611270200 fedcba98 PASS\n' >> "$H/state/postmerge-qa-done.txt"
due x-os merged-advance "$T2"; [ $? -eq 1 ] && ok || bad "S9 an x-os2 postmerge line made x-os due"
printf '2026-11-27 02:00:00Z x-os-X-9-202611270200 fedcba98 PASS\n' >> "$H/state/postmerge-qa-done.txt"
due x-os merged-advance "$T2"; [ $? -eq 0 ] && ok || bad "S9 a new x-os postmerge line did not make x-os due"

# ── S10 a lane that exited on its own cooldown is not stamped ────────────────
reset; seed x-os
echo "$NOW0" > "$H/state/merged-advance-x-os.last"     # its cooldown runs until NOW0+600
tick x-os $((NOW0 + 10))
[ -z "$(stamp x-os merged-advance)" ] && ok || bad "S10 a lane that exited on its cooldown was stamped: $(stamp x-os merged-advance)"
[ -n "$(stamp x-os parent-close)" ] && ok || bad "S10 the lane that did run was not stamped"
tick x-os $((NOW0 + 700))
[ "$(calls merged-ticket-advance x-os)" = 1 ] && ok || bad "S10 the next tick did not run the lane that only cooled ($(calls merged-ticket-advance x-os) calls)"

# ── S11 no gate file: runs, writes no stamp with an empty fingerprint ───────
reset
printf '13\tMERGED\t1999999000\n' > "$H/state/x-os.prstates"
tick x-os "$NOW0"
[ "$(calls merged-ticket-advance x-os)" = 1 ] && ok || bad "S11 no gate file: merged-ticket-advance did not run"
[ ! -e "$H/state/triage-advance-skip/x-os.merged-advance" ] && ok || bad "S11 a stamp was written with no fingerprint: $(stamp x-os merged-advance)"
( . "$H/bin/lib/triage-advance-skip.sh"; tas_fp "$H" x-os ) >"$T/fp.out"; RC=$?
[ "$RC" = 1 ] && [ ! -s "$T/fp.out" ] && ok || bad "S11 tas_fp with no gate file: rc $RC, out '$(cat "$T/fp.out")' (want rc 1, nothing)"

# ── S12 a second inapp_released_lines call in the same tick skips ────────────
reset; seed x-os
( export HARNESS="$H" PROJECT=x-os TAS_NOW_S="$NOW0" LANE_NOW_S="$NOW0" LOG="$H/logs/x-os.log" PATH="$T/fakebin:$PATH"
  . "$H/bin/lib/rt/scope.sh"
  inapp_released_lines >/dev/null 2>&1
  export LANE_NOW_S=$((NOW0 + 700)) TAS_NOW_S=$((NOW0 + 700))   # past the lanes' cooldown, so only the skip holds
  inapp_released_lines >/dev/null 2>&1 )
[ "$(calls merged-ticket-advance x-os)" = 1 ] && ok || bad "S12 the second call in one tick re-ran merged-ticket-advance"
[ "$(calls decompose-parent-close x-os)" = 1 ] && ok || bad "S12 the second call in one tick re-ran the parent close"

# ── S13 no lib on the box: the two calls run exactly as today ────────────────
reset; seed x-os
mv "$H/bin/lib/triage-advance-skip.sh" "$T/tas.away"
tick x-os "$NOW0"; tick x-os $((NOW0 + 700))
[ "$(calls merged-ticket-advance x-os)" = 2 ] && [ "$(calls decompose-parent-close x-os)" = 2 ] && ok \
  || bad "S13 with no lib the lanes did not run every tick"
grep -q 'command not found' "$T/err" && bad "S13 a missing lib leaked 'command not found': $(cat "$T/err")" || ok
mv "$T/tas.away" "$H/bin/lib/triage-advance-skip.sh"

# the lib is named here so bin/test-impact.sh maps it to this suite
[ -r "$LIB" ] && ok || bad "bin/lib/triage-advance-skip.sh is missing"

echo "triage-advance-skip: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
