#!/bin/bash
# tests/mc-main-red-park.bh-11337-test.sh — BH-11337 (slice C0 of #11337,
# #9557 item 7): a red main PARKS the READY rows it holds, with a reason and a
# deadline tied to main's state, sends no STUCK page while the flag is up, and
# UNPARKS them in the first tick that sees main green.
#
# The defect: the READY arm held a row on a red main (mainredhold) but
# mc_stuck_check had no exit for it, so every held READY PR sent one
# "STUCK: ...m in one state (TTL 20m)" page per head for the whole freeze.
#
#   P1-P12  mc_stuck_check decision table (rc, alert count, marker file)
#   P2      five checks over a freeze: 0 pages, 1 park row, 1 PARKED line
#   P5/P6   first green unpark writes 1 row + 1 UNPARKED line; repeats add
#           nothing; the next check pages
#   R1/R2   round trip through mc_attempt_put / mc_attempt_has / mc_attempt_pr_key
#   D1      the READY arm's freeze block, extracted VERBATIM from the rendered
#           bin/merge-conductor.sh and run: a freeze parks, green unparks and
#           the arm goes on; the call sites sit in the right order; the
#           mc_stuck_check hook sits before the marker in bin/lib/mc/classify.sh
#   D2      bin/render-split.sh --check is clean for both renders
#
# Drives the REAL bin/lib/merge-conductor-lib.sh and the fragment
# bin/merge-conductor.d/bh-11337-main-red-park.sh. 0 network: the pr-rows twin
# is down (attempts are the scratch file), lane-alert.sh is a stub.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-main-red-park.bh-11337-test.sh  (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-main-red-park: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset GH_TOKEN GITHUB_TOKEN MC_MAIN_RED_PARK MAIN_RED MC_TICK_ID

# shellcheck source=tests/lib/fixture-harness.sh
. "$DIR/tests/lib/fixture-harness.sh" || exit 1
fx_mc_harness "$DIR" "$T" || exit 1
export HARNESS="$T/h"
FRAG="$DIR/bin/merge-conductor.d/bh-11337-main-red-park.sh"
cat > "$HARNESS/bin/lane-alert.sh" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$T/alerts.txt"
STUB
chmod +x "$HARNESS/bin/lane-alert.sh"
: > "$T/alerts.txt"

# shellcheck source=/dev/null
. "$HARNESS/bin/lib/merge-conductor-lib.sh"
mc_init
H="$HARNESS"
if [ -r "$FRAG" ]; then
  # shellcheck source=bin/merge-conductor.d/bh-11337-main-red-park.sh
  . "$FRAG" || bad "the fragment failed to source"
else
  bad "P0 the fragment bin/merge-conductor.d/bh-11337-main-red-park.sh is absent"
fi
export TMPDIR="$T"
# The pr-rows twin is down: every attempt read and write is the scratch file.
pr_rows_on() { return 1; }

CLK=1796198400                     # 2026-12-02T00:00:00Z, fixed
mc_now() { printf '%s\n' "$CLK"; }
SINCE=$((CLK - 10800))             # 3 h in READY, TTL 20 m
FLAG=main-red-example-org-x
SLUG=example-org/x
HEADA=aaaa1111aaaa1111aaaa1111aaaa1111aaaa1111
HEADB=bbbb2222bbbb2222bbbb2222bbbb2222bbbb2222

RESET() { : > "$T/alerts.txt"; : > "$MC_LOG"; scratch_rm "$MC_STUCK_DIR"; mkdir -p "$MC_STUCK_DIR"; : > "$MC_ATTEMPTS"; unset MAIN_RED MC_MAIN_RED_PARK; }
# stuck <num> <state> <head>
stuck() { mc_stuck_check "$SLUG#$1" "$2" "$SINCE" "$3" "https://github.com/$SLUG/pull/$1" "-" "verdict=APPROVE ci=success"; }
NALERT() { grep -c "STUCK:" "$T/alerts.txt" 2>/dev/null; }
NMARK()  { find "$MC_STUCK_DIR" -type f 2>/dev/null | wc -l | tr -d ' '; }
NATT()   { grep -cxF "$1" "$MC_ATTEMPTS" 2>/dev/null; }
NLOG()   { grep -cF -- "$1" "$MC_LOG" 2>/dev/null; }
have()   { declare -F "$1" >/dev/null; }

# ---------------------------------------------------------------------------
# P1 — the repro: a held READY row 3 h past its 20 m TTL on a red main.
# ---------------------------------------------------------------------------
RESET; export MAIN_RED=$FLAG
mc_attempt_put "mainredhold $SLUG#101 $HEADA"
have mc_main_red_park && mc_main_red_park "$SLUG#101" "$HEADA" "$FLAG"
stuck 101 READY "$HEADA"; rc=$?
[ "$rc" = 1 ] && ok || bad "P1 a parked READY row is not paged (rc $rc, want 1)"
[ "$(NALERT)" = 0 ] && ok || bad "P1 no STUCK alert (got $(NALERT): $(cat "$T/alerts.txt"))"
[ "$(NMARK)" = 0 ] && ok || bad "P1 no stuck marker (the triple stays unspent) (got $(NMARK))"
[ "$(NATT "mainredpark $SLUG#101 $HEADA")" = 1 ] && ok || bad "P1 one mainredpark attempt row"
grep -qF "$SLUG#101 PARKED reason=main-red on ${HEADA:0:8} — deadline: main green (flags/$FLAG); no STUCK page while the flag is up" "$MC_LOG" \
  && ok || bad "P1 the PARKED line names the reason and the deadline (log: $(cat "$MC_LOG"))"

# P2 — five ticks of the freeze: 0 pages, one park row, one PARKED line.
RESET; export MAIN_RED=$FLAG
for _ in 1 2 3 4 5; do
  have mc_main_red_park && mc_main_red_park "$SLUG#102" "$HEADA" "$FLAG"
  stuck 102 READY "$HEADA"
done
[ "$(NALERT)" = 0 ] && ok || bad "P2 0 STUCK alerts over 5 checks (got $(NALERT))"
[ "$(NATT "mainredpark $SLUG#102 $HEADA")" = 1 ] && ok || bad "P2 exactly 1 mainredpark row (got $(NATT "mainredpark $SLUG#102 $HEADA"))"
[ "$(NLOG "$SLUG#102 PARKED reason=main-red")" = 1 ] && ok || bad "P2 exactly 1 PARKED line (got $(NLOG "$SLUG#102 PARKED reason=main-red"))"

# P3 — first freeze tick: the arm has not written the park yet. No page.
RESET; export MAIN_RED=$FLAG
stuck 103 READY "$HEADA"; rc=$?
[ "$rc" = 1 ] && [ "$(NALERT)" = 0 ] && ok || bad "P3 first freeze tick, no park row yet: no page (rc $rc, alerts $(NALERT))"

# P4 — an exempt row (mainredpass on this head) still pages.
RESET; export MAIN_RED=$FLAG
mc_attempt_put "mainredpass $SLUG#104 $HEADA"
stuck 104 READY "$HEADA"; rc=$?
[ "$rc" = 0 ] && [ "$(NALERT)" = 1 ] && ok || bad "P4 an exempt row pages as before (rc $rc, alerts $(NALERT))"

# P5 — the unpark tick: flag gone, park on this head, no unpark yet.
RESET
mc_attempt_put "mainredpark $SLUG#105 $HEADA"
stuck 105 READY "$HEADA"; rc=$?
[ "$rc" = 1 ] && [ "$(NALERT)" = 0 ] && ok || bad "P5 the unpark tick waits one tick before a page (rc $rc, alerts $(NALERT))"
for _ in 1 2 3; do have mc_main_red_unpark && mc_main_red_unpark "$SLUG#105" "$HEADA"; done
[ "$(NATT "mainredunpark $SLUG#105 $HEADA")" = 1 ] && ok || bad "P5 3 unpark calls write exactly 1 mainredunpark row (got $(NATT "mainredunpark $SLUG#105 $HEADA"))"
[ "$(NLOG "$SLUG#105 UNPARKED reason=main-red on ${HEADA:0:8} — main is green; this tick's READY arm goes on to merge")" = 1 ] \
  && ok || bad "P5 exactly 1 UNPARKED line (log: $(cat "$MC_LOG"))"
# P6 — the tick after the unpark: a row still READY pages as today.
stuck 105 READY "$HEADA"; rc=$?
[ "$rc" = 0 ] && [ "$(NALERT)" = 1 ] && ok || bad "P6 the tick after the unpark pages (rc $rc, alerts $(NALERT))"

# P5b — unpark on a red main does nothing; unpark with no park does nothing.
RESET; export MAIN_RED=$FLAG
mc_attempt_put "mainredpark $SLUG#115 $HEADA"
have mc_main_red_unpark && mc_main_red_unpark "$SLUG#115" "$HEADA"
[ "$(NATT "mainredunpark $SLUG#115 $HEADA")" = 0 ] && ok || bad "P5b no unpark while the flag is up"
unset MAIN_RED
have mc_main_red_unpark && mc_main_red_unpark "$SLUG#116" "$HEADA"
[ "$(NATT "mainredunpark $SLUG#116 $HEADA")" = 0 ] && [ "$(NLOG UNPARKED)" = 0 ] && ok || bad "P5b no unpark for a row that was never parked"

# P7 — never parked, main green: pages.
RESET
stuck 107 READY "$HEADA"; rc=$?
[ "$rc" = 0 ] && [ "$(NALERT)" = 1 ] && ok || bad "P7 green main, no park: pages (rc $rc, alerts $(NALERT))"

# P8 — park on the OLD head, row on a new head, main green: pages.
RESET
mc_attempt_put "mainredpark $SLUG#108 $HEADA"
stuck 108 READY "$HEADB"; rc=$?
[ "$rc" = 0 ] && [ "$(NALERT)" = 1 ] && ok || bad "P8 a park on another head does not hold this head's page (rc $rc, alerts $(NALERT))"

# P9 — other states under the freeze still page.
for st in QUEUED WAIT_CI BLOCKED_HUMAN; do
  RESET; export MAIN_RED=$FLAG
  mc_attempt_put "mainredpark $SLUG#109 $HEADA"
  stuck 109 "$st" "$HEADA"; rc=$?
  [ "$rc" = 0 ] && [ "$(NALERT)" = 1 ] && ok || bad "P9 $st under a freeze pages as before (rc $rc, alerts $(NALERT))"
done

# P10 — the kill flag: 0 = today's page, and no park row.
RESET; export MAIN_RED=$FLAG MC_MAIN_RED_PARK=0
have mc_main_red_park && mc_main_red_park "$SLUG#110" "$HEADA" "$FLAG"
[ "$(NATT "mainredpark $SLUG#110 $HEADA")" = 0 ] && ok || bad "P10 MC_MAIN_RED_PARK=0 writes no park row"
mc_attempt_put "mainredpark $SLUG#110 $HEADA"
stuck 110 READY "$HEADA"; rc=$?
[ "$rc" = 0 ] && [ "$(NALERT)" = 1 ] && ok || bad "P10 MC_MAIN_RED_PARK=0 pages as before (rc $rc, alerts $(NALERT))"

# P11 — key near miss: a park on #1 does not hold #11.
RESET
mc_attempt_put "mainredpark $SLUG#1 $HEADA"
stuck 11 READY "$HEADA"; rc=$?
[ "$rc" = 0 ] && [ "$(NALERT)" = 1 ] && ok || bad "P11 a park on #1 does not hold #11 (rc $rc, alerts $(NALERT))"

# P12 — a bad knob value reads as 1, with one log line.
RESET; export MAIN_RED=$FLAG MC_MAIN_RED_PARK=yes
stuck 112 READY "$HEADA"; rc1=$?
stuck 112 READY "$HEADA"; rc2=$?
[ "$rc1" = 1 ] && [ "$rc2" = 1 ] && [ "$(NALERT)" = 0 ] && ok || bad "P12 MC_MAIN_RED_PARK=yes reads as 1 (rc $rc1/$rc2, alerts $(NALERT))"
[ "$(NLOG "MC_MAIN_RED_PARK='yes'")" = 1 ] && ok || bad "P12 one log line names the bad value (got $(NLOG "MC_MAIN_RED_PARK='yes'"))"

# ---------------------------------------------------------------------------
# R1/R2 — the attempt store round trip.
# ---------------------------------------------------------------------------
RESET
mc_attempt_put "mainredpark $SLUG#120 $HEADA"
mc_attempt_has "mainredpark $SLUG#120 $HEADA" && ok || bad "R1 mainredpark reads back through mc_attempt_has"
mc_attempt_has "mainredunpark $SLUG#120 $HEADA" && bad "R1 mainredunpark is not there before it is written" || ok
mc_attempt_put "mainredunpark $SLUG#120 $HEADA"
mc_attempt_has "mainredunpark $SLUG#120 $HEADA" && ok || bad "R1 mainredunpark reads back through mc_attempt_has"
[ "$(mc_attempt_pr_key "mainredpark $SLUG#120 $HEADA")" = "$SLUG	120	mainredpark	$HEADA" ] && ok || bad "R2 mc_attempt_pr_key maps mainredpark to (repo, num, kind, head)"
[ "$(mc_attempt_pr_key "mainredunpark $SLUG#120 $HEADA")" = "$SLUG	120	mainredunpark	$HEADA" ] && ok || bad "R2 mc_attempt_pr_key maps mainredunpark to (repo, num, kind, head)"

# ---------------------------------------------------------------------------
# D1 — the production call sites. The READY arm's freeze block runs VERBATIM
# from the rendered bin/merge-conductor.sh, from its "THE FREEZE COMES FIRST"
# comment through the unpark line, in a function so its `return 0` is the arm's.
# ---------------------------------------------------------------------------
MCS="$DIR/bin/merge-conductor.sh"
CLS="$DIR/bin/lib/mc/classify.sh"
awk '/# THE FREEZE COMES FIRST, before the budget/{p=1} p{print} p && /mc_main_red_unpark "\$KEY" "\$HEAD"  # BH-11337/{exit}' "$MCS" > "$T/arm.body"
if grep -q 'mc_main_red_unpark "\$KEY" "\$HEAD"  # BH-11337' "$T/arm.body"; then
  ok
  { echo 'arm() {'; cat "$T/arm.body"; echo '  echo ARM-WENT-ON'; echo '}'; } > "$T/arm.sh"
  # shellcheck source=/dev/null
  . "$T/arm.sh" || bad "D1 the extracted arm does not source"
  main_red_exempt() { return 1; }
  READY_WHY=""; mc_ready_why() { READY_WHY="$3"; }
  KEY="$SLUG#130"; HEAD=$HEADA; NUM=130; URL="https://github.com/$SLUG/pull/130"; RAWLBL=""
  RESET; MAIN_RED=$FLAG
  out=$(arm); arm >/dev/null
  [ -z "$out" ] && ok || bad "D1 a red main holds the arm (got: $out)"
  [ "$(NATT "mainredpark $KEY $HEAD")" = 1 ] && [ "$(NATT "mainredhold $KEY $HEAD")" = 1 ] && ok || bad "D1 the freeze writes one hold and one park row ($(cat "$MC_ATTEMPTS"))"
  [ "$(NLOG "$KEY PARKED reason=main-red")" = 1 ] && ok || bad "D1 one PARKED line from the arm"
  [ "$READY_WHY" = main-red ] && ok || bad "D1 mc_ready_why main-red still runs (got '$READY_WHY')"
  MAIN_RED=""
  out=$(arm)
  [ "$out" = ARM-WENT-ON ] && ok || bad "D1 a green main unparks and the arm goes on in the same tick (got: $out)"
  [ "$(NATT "mainredunpark $KEY $HEAD")" = 1 ] && [ "$(NLOG "$KEY UNPARKED reason=main-red")" = 1 ] && ok || bad "D1 the green tick writes one unpark row and one UNPARKED line"
else
  bad "D1 the unpark call site is not in the READY arm's freeze block of bin/merge-conductor.sh"
fi
# Order: park inside the hold branch (before mc_ready_why main-red), unpark
# after the freeze block and before mc_prod_red_hold.
lp=$(grep -n 'mc_main_red_park "\$KEY" "\$HEAD" "\$MAIN_RED"' "$MCS" | head -1 | cut -d: -f1)
lh=$(grep -n 'mc_attempt_put "mainredhold \$KEY \$HEAD"' "$MCS" | head -1 | cut -d: -f1)
lw=$(grep -n 'mc_ready_why "\$KEY" "\$HEAD" main-red ' "$MCS" | head -1 | cut -d: -f1)
lu=$(grep -n 'mc_main_red_unpark "\$KEY" "\$HEAD"  # BH-11337' "$MCS" | head -1 | cut -d: -f1)
lr=$(grep -n 'command -v mc_prod_red_hold' "$MCS" | head -1 | cut -d: -f1)
if [ -n "$lp" ] && [ -n "$lh" ] && [ -n "$lw" ] && [ -n "$lu" ] && [ -n "$lr" ] \
   && [ "$lh" -lt "$lp" ] && [ "$lp" -lt "$lw" ] && [ "$lw" -lt "$lu" ] && [ "$lu" -lt "$lr" ]; then ok
else bad "D1 call order hold<park<ready_why<unpark<prod_red_hold (lines: $lh $lp $lw $lu $lr)"; fi
li=$(grep -n 'mc_identity_blocked "\$why" && return 1' "$CLS" | head -1 | cut -d: -f1)
lk=$(grep -n 'mc_main_red_parked "\$key" "\$st" "\$head" && return 1  # BH-11337' "$CLS" | head -1 | cut -d: -f1)
lm=$(grep -n 'mkdir -p "\$MC_STUCK_DIR"' "$CLS" | head -1 | cut -d: -f1)
if [ -n "$li" ] && [ -n "$lk" ] && [ -n "$lm" ] && [ "$li" -lt "$lk" ] && [ "$lk" -lt "$lm" ]; then ok
else bad "D1 the mc_stuck_check hook sits after mc_identity_blocked and before the marker (lines: $li $lk $lm)"; fi

# D2 — the renders match their fragments.
if (cd "$DIR" && HARNESS_TEST_SANDBOX=1 bin/render-split.sh --check >"$T/rs.out" 2>&1); then ok
else bad "D2 bin/render-split.sh --check: $(cat "$T/rs.out")"; fi

echo "mc-main-red-park.bh-11337: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
