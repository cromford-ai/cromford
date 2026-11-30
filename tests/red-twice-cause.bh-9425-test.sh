#!/bin/bash
# tests/red-twice-cause.bh-9425-test.sh — bin/lib/red-twice-cause.sh (BH-9425):
# the ONE decision rule (rtc_mark) the report and the conductor gate share, the
# merge-conductor.log parser (rtc_parse_line) and the name fold (rtc_norm).
#
# WHAT IT PINS:
#   M1-M9  rtc_mark: main-red > flaky > real; only the literal `1` counts.
#   P1-P8  rtc_parse_line: only a `<STATE> -> RED_TWICE head=` transition line
#          is an event; a re-reasoned line, a reason text that holds
#          `-> RED_TWICE`, a RED_TWICE -> RED_TWICE refresh are not. One line is
#          written by the real mc_transition (bin/lib/mc/settle.sh).
#   N1-N4  rtc_norm: case and runs of space fold; `CI` is not `CI / e2e`.
#
# Pure functions, no gh, no network. Run: HARNESS_TEST_SANDBOX=1 bash tests/red-twice-cause.bh-9425-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: red-twice-cause: $1"; }
LIB="$DIR/bin/lib/red-twice-cause.sh"
# shellcheck source=bin/lib/red-twice-cause.sh
. "$LIB" 2>/dev/null || { bad "bin/lib/red-twice-cause.sh did not load"; echo "red-twice-cause: $PASS passed, $FAIL failed"; exit 1; }
TAB=$(printf '\t')

# ---- M: the decision table -------------------------------------------------
mark() { # mark <want> <label> <args...>
  local want="$1" what="$2" got; shift 2
  got=$(rtc_mark "$@")
  [ "$got" = "$want" ] && ok || bad "$what: rtc_mark $* -> '$got', want '$want'"
}
mark main-red "M1 main failed the same job"            1 0 0
mark main-red "M2 main-red wins over every flaky sign" 1 1 1
mark flaky    "M3 passed on the same tree"             0 1 0
mark flaky    "M4 every failing test is a known flake" 0 0 1
mark real     "M5 no sign"                             0 0 0
mark real     "M6 unread is not an excuse"             "" "" ""
mark real     "M7 'yes' is not 1"                      yes 0 0
mark real     "M8 '2' is not 1"                        2 0 0
mark real     "M9 ' 1' is not 1"                       " 1" 0 0

# ---- P: the parser ---------------------------------------------------------
L1="2026-11-08 10:00:00Z example-org/project-6#101 WAIT_CI -> RED_TWICE head=aaaaaaaa reviewed=aaaaaaaa merge=CLEAN reason=red-twice: still red on aaaaaaaa after its failed jobs were re-run once; failing required checks: unit, e2e"
L2="2026-11-08 10:05:00Z example-org/project-6#102 BLOCKED_HUMAN re-reasoned: WAIT_CI -> RED_TWICE head=bbbbbbbb"
L3="2026-11-08 10:06:00Z example-org/project-6#103 RED_TWICE -> WAIT_CI head=cccccccc reviewed=cccccccc merge=CLEAN reason=was WAIT_CI -> RED_TWICE head=cccccccc"
L4="2026-11-08 10:07:00Z example-org/project-6#104 RED_TWICE -> RED_TWICE head=dddddddd reviewed=dddddddd merge=CLEAN reason=x"
L5="2026-11-08 10:08:00Z example-org/project-12#7 - -> RED_TWICE head=eeeeeeee reviewed=eeeeeeee merge=- reason=red-twice: red on consecutive heads 11111111 and eeeeeeee; failing checks: build"
L6="2026-11-08 10:09:00Z example-org/project-12#8 WAIT_CI -> RED_TWICE head=ffffffff reviewed=ffffffff merge=CLEAN reason=red-twice: still red on ffffffff after its failed jobs were re-run once"
out=$(printf '%s\n' "$L1" "$L2" "$L3" "$L4" "$L5" "$L6" | rtc_parse_line)
[ "$(grep -c . <<<"$out")" = 3 ] && ok || bad "P1 3 events of 6 lines, got: $out"
row1=$(grep -F "${TAB}101${TAB}" <<<"$out")
[ "$row1" = "2026-11-08 10:00:00Z${TAB}example-org/project-6${TAB}101${TAB}WAIT_CI${TAB}aaaaaaaa${TAB}unit, e2e${TAB}red-twice: still red on aaaaaaaa after its failed jobs were re-run once; failing required checks: unit, e2e" ] \
  && ok || bad "P2 the WAIT_CI -> RED_TWICE row, got '$row1'"
grep -qF "${TAB}102${TAB}" <<<"$out" && bad "P3 a re-reasoned line is not an event" || ok
grep -qF "${TAB}103${TAB}" <<<"$out" && bad "P4 a reason text holding '-> RED_TWICE' is not an event" || ok
grep -qF "${TAB}104${TAB}" <<<"$out" && bad "P5 a RED_TWICE -> RED_TWICE refresh is not an event" || ok
[ "$(grep -F "${TAB}7${TAB}" <<<"$out" | cut -f4,5,6)" = "-${TAB}eeeeeeee${TAB}build" ] && ok || bad "P6 prev '-' and 'failing checks:' parse, got '$(grep -F "${TAB}7${TAB}" <<<"$out")'"
[ "$(grep -F "${TAB}8${TAB}" <<<"$out" | cut -f6)" = "-" ] && ok || bad "P7 no check list = '-'"

# P8. The line the real mc_transition writes parses to one event.
M="$T/mc"; mkdir -p "$M/h/bin/lib" "$M/h/logs" "$M/h/state"
scratch_install_closure bin/lib/merge-conductor-lib.sh "$M/h" >/dev/null || bad "P8 closure install failed"
( export HARNESS="$M/h"
  # shellcheck source=/dev/null
  . "$M/h/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1 && mc_init >/dev/null 2>&1
  mc_row_put "example-org/project-6#9" WAIT_CI 1 "1234567890abcdef" "1234567890abcdef" - "checks red once" "u" >/dev/null 2>&1
  mc_transition "example-org/project-6#9" RED_TWICE "red-twice: still red on 12345678 after its failed jobs were re-run once" \
    "1234567890abcdef" "1234567890abcdef" u APPROVE CLEAN - >/dev/null 2>&1
  printf '%s\n' "$MC_LOG" > "$M/logpath" ) </dev/null
MLOG=$(cat "$M/logpath" 2>/dev/null)
pr=$(rtc_parse_line < "${MLOG:-/dev/null}")
[ "$(cut -f2,3,4,5 <<<"$pr")" = "example-org/project-6${TAB}9${TAB}WAIT_CI${TAB}12345678" ] \
  && ok || bad "P8 the real mc_transition line must parse to one event, got '$pr' from: $(cat "${MLOG:-/dev/null}" 2>/dev/null | tail -2)"

# ---- N: the name fold ------------------------------------------------------
[ "$(rtc_norm 'Unit Tests')" = "$(rtc_norm 'unit  tests')" ] && ok || bad "N1 case and space fold"
[ "$(rtc_norm ' CI ')" = ci ] && ok || bad "N2 trimmed, got '$(rtc_norm ' CI ')'"
[ "$(rtc_norm 'CI')" != "$(rtc_norm 'CI / e2e')" ] && ok || bad "N3 CI is not CI / e2e"
[ "$(rtc_norm "$(printf 'a\tb')")" = a_b ] && ok || bad "N4 a tab folds"

echo "red-twice-cause: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
