#!/bin/bash
# tests/fixed-sleep-guard.bh-10689-test.sh — BH-10689: no suite in tests/*.sh
# calls a fixed sleep with a literal over 1 second outside the poll helper.
#
# A fixed sleep before an assertion is a bet on timing. A wait for a fact uses
# wait_for / wait_file / wait_holder / wait_until_epoch (tests/lib/wait-for.sh).
# A process that only has to stay alive (a lock holder, a hung stub) uses
# wf_hold or tests/lib/wf-hold ("$WF_HOLD"). A deliberate slow step uses
# wf_stall. No waiver marker is honoured.
#
#   C1  the corpus: 0 offending lines in tests/*.sh (tests/lib/ is not scanned)
#   C2  the scanner's decision table on a fixture, by line number
#   C3  wait_until_epoch: 0 when the epoch passes, 1 and a stderr line on timeout
#   C4  wf_hold: the holder's comm is sleep (wait_holder sees it), no orphan child;
#       in a script's own shell it refuses (rc 2) instead of exec'ing over it
#   C5  tests/lib/wf-hold -a <argv0>: argv0 is the given name
#   C6  tests/lib/wf-hold refuses a non-number with exit 2; wf_stall returns 0
#   C7  timeout kills an exec'd tests/lib/wf-hold: rc 124 inside 3 s
#   C8  a fake sleep first on PATH (many suites install one) does not shadow
#       the hold
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
FAIL=0
pass() { echo "PASS $*"; }
fail() { echo "FAIL $*"; FAIL=1; }

# The scanner. A code line is a line that is not comment-only; the text after
# " #" is a comment and is dropped. A hit is a sleep call (bare, /bin/, after
# exec -a, inside a string or heredoc) whose first argument is a numeric
# literal over 1. Prints file:line for each hit.
SCAN_AWK='
{
  line = $0
  if (line ~ /^[[:space:]]*#/) next
  p = index(line, " #"); if (p > 0) line = substr(line, 1, p - 1)
  rest = line
  while (match(rest, /(^|[^A-Za-z0-9_.-])sleep[[:space:]]+[0-9]+(\.[0-9]+)?/)) {
    m = substr(rest, RSTART, RLENGTH); sub(/.*sleep[[:space:]]+/, "", m)
    if (m + 0 > 1) { print FILENAME ":" FNR; next }
    rest = substr(rest, RSTART + RLENGTH)
  }
}'
scan() { awk "$SCAN_AWK" "$@"; }

# --- C1: the corpus -----------------------------------------------------------
HITS=$(cd "$REPO" && scan tests/*.sh)
N=$(printf '%s' "$HITS" | grep -c .)
if [ "$N" -eq 0 ]; then
  echo "fixed-sleep-guard: 0 offending lines in tests/*.sh"
  pass "C1 corpus has no fixed sleep over 1 s"
else
  printf '%s\n' "$HITS"
  fail "C1 $N offending line(s) in tests/*.sh: use wait_for, wait_until_epoch, wf_hold or wf_stall (tests/lib/wait-for.sh)"
fi

# --- C2: the decision table ---------------------------------------------------
# The banned word is built at run time, so this file holds no hit of its own.
S=$(printf 'sl%sep' e)
FX="$T/fixture-test.sh"
{
  echo "$S 2"                                     # 1  trigger
  echo "$S 1.5"                                   # 2  trigger
  echo "$S 30 & P=\$!"                            # 3  trigger
  echo "/bin/$S 30"                               # 4  trigger
  echo "exec $S 300"                              # 5  trigger
  echo "exec -a vitest $S 304"                    # 6  trigger
  echo "  x=\\\$($S 3)"                           # 7  trigger (a heredoc stub line)
  echo "printf '* * * * * $S 5\\n' > cron.txt"    # 8  trigger (a cron payload)
  echo "$S 1"                                     # 9  no
  echo "$S 0.5"                                   # 10 no
  echo "$S 0.05"                                  # 11 no
  echo "$S \"\$N\""                               # 12 no
  echo "# a comment: $S 300"                      # 13 no
  echo "echo ok  # $S 30"                         # 14 no
  echo "wf_hold 30"                               # 15 no
  echo "\"\$WF_HOLD\" 30"                         # 16 no
  echo "no$S 5"                                   # 17 no
  echo "${S}_ms 5"                                # 18 no
  echo "f() { mc_step x; $S 5; }"                 # 19 trigger (a stub function)
  echo "$S 1.0"                                   # 20 no
} > "$FX"
GOT=$(scan "$FX" | sed 's/.*://' | tr '\n' ' ')
WANT="1 2 3 4 5 6 7 8 19 "
if [ "$GOT" = "$WANT" ]; then pass "C2 scanner flags exactly lines $WANT"
else fail "C2 scanner flagged [$GOT], want [$WANT]"; sed -n '1,20p' "$FX" | cat -n; fi

# --- C3: wait_until_epoch -----------------------------------------------------
NOW=$(date +%s)
if wait_until_epoch $(( NOW + 1 )) 3 2>"$T/c3a.err"; then
  if [ "$(date +%s)" -gt $(( NOW + 1 )) ]; then pass "C3a wait_until_epoch returns 0 once the epoch has passed"
  else fail "C3a wait_until_epoch returned before the epoch passed"; fi
else fail "C3a wait_until_epoch now+1 with 3 s timed out: $(cat "$T/c3a.err")"; fi
wait_until_epoch $(( NOW + 60 )) 1 2>"$T/c3b.err"; RC=$?
if [ "$RC" = 1 ] && grep -q 'wait-for: timed out' "$T/c3b.err"; then pass "C3b wait_until_epoch times out with rc 1 and a stderr line"
else fail "C3b rc=$RC err=[$(cat "$T/c3b.err")]"; fi
wait_until_epoch abc 1 2>"$T/c3c.err"; RC=$?
if [ "$RC" = 2 ]; then pass "C3c wait_until_epoch refuses a non-number epoch with rc 2"
else fail "C3c rc=$RC err=[$(cat "$T/c3c.err")]"; fi

# --- C4: wf_hold --------------------------------------------------------------
( wf_hold 5 ) & P=$!
if wait_holder "$P" 5; then pass "C4a wait_holder sees the wf_hold holder"
else fail "C4a wait_holder timed out on the wf_hold holder"; fi
C=$(cat "/proc/$P/comm" 2>/dev/null)
if [ "$C" = sleep ]; then pass "C4b the wf_hold holder is the sleep process itself (exec)"
else fail "C4b /proc/$P/comm is [$C], want sleep"; fi
kill "$P" 2>/dev/null; wait "$P" 2>/dev/null
KIDS=$(pgrep -P "$P" 2>/dev/null)
if [ -z "$KIDS" ] && ! kill -0 "$P" 2>/dev/null; then pass "C4c kill of the holder leaves no child behind"
else fail "C4c after kill: pid $P alive or children [$KIDS]"; fi
OUT=$(timeout 10 bash -c '. "$1"; wf_hold 5; echo "rc=$?"' _ "$REPO/tests/lib/wait-for.sh" 2>"$T/c4d.err")
if [ "$OUT" = rc=2 ] && grep -q "suite's own shell" "$T/c4d.err"; then pass "C4d wf_hold in a script's own shell refuses with rc 2 and the script goes on"
else fail "C4d out=[$OUT] err=[$(cat "$T/c4d.err")]"; fi

# --- C5: wf-hold -a -----------------------------------------------------------
if [ "$WF_HOLD" = "$REPO/tests/lib/wf-hold" ] && [ -x "$REPO/tests/lib/wf-hold" ]; then pass "C5a WF_HOLD names tests/lib/wf-hold"
else fail "C5a WF_HOLD=[$WF_HOLD], want $REPO/tests/lib/wf-hold (executable)"; fi
"$WF_HOLD" -a fakename 5 & P=$!
wait_holder "$P" 5 || true
ARG0=$(tr '\0' '\n' < "/proc/$P/cmdline" 2>/dev/null | head -n1)
if [ "$ARG0" = fakename ] && [ "$(cat "/proc/$P/comm" 2>/dev/null)" = sleep ]; then pass "C5b wf-hold -a sets argv0 and stays a sleep"
else fail "C5b argv0=[$ARG0] comm=[$(cat "/proc/$P/comm" 2>/dev/null)]"; fi
kill "$P" 2>/dev/null; wait "$P" 2>/dev/null

# --- C6: argument check and wf_stall ------------------------------------------
"$WF_HOLD" abc 2>"$T/c6.err"; RC=$?
if [ "$RC" = 2 ] && [ -s "$T/c6.err" ]; then pass "C6a wf-hold abc exits 2 with a usage line"
else fail "C6a wf-hold abc rc=$RC"; fi
"$WF_HOLD" 2>/dev/null; RC=$?
if [ "$RC" = 2 ]; then pass "C6b wf-hold with no argument exits 2"; else fail "C6b rc=$RC"; fi
T0=$(date +%s%N); wf_stall 0.2; RC=$?; T1=$(date +%s%N)
if [ "$RC" = 0 ] && [ $(( (T1 - T0) / 1000000 )) -ge 150 ]; then pass "C6c wf_stall 0.2 returns 0 after the stall"
else fail "C6c wf_stall rc=$RC after $(( (T1 - T0) / 1000000 )) ms"; fi

# --- C7: timeout kills an exec'd hold ------------------------------------------
T0=$(date +%s)
timeout 1 bash -c 'exec "$WF_HOLD" 5'; RC=$?
EL=$(( $(date +%s) - T0 ))
if [ "$RC" = 124 ] && [ "$EL" -le 3 ]; then pass "C7 timeout 1 kills the hold: rc 124 in ${EL}s"
else fail "C7 rc=$RC after ${EL}s, want 124 within 3 s"; fi

# --- C8: a fake sleep on PATH does not shadow the hold --------------------------
mkdir -p "$T/fakebin"; printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/$S"; chmod +x "$T/fakebin/$S"
T0=$(date +%s%N); PATH="$T/fakebin:$PATH" "$WF_HOLD" 1; RC=$?; T1=$(date +%s%N)
MS=$(( (T1 - T0) / 1000000 ))
if [ "$RC" = 0 ] && [ "$MS" -ge 900 ]; then pass "C8 wf-hold 1 under a fake PATH sleep still holds (${MS} ms)"
else fail "C8 wf-hold 1 under a fake PATH sleep returned rc=$RC after ${MS} ms"; fi
( PATH="$T/fakebin:$PATH"; wf_hold 5 ) & P=$!
if wait_holder "$P" 5 && kill -0 "$P" 2>/dev/null; then pass "C8b wf_hold under a fake PATH sleep stays alive as a sleep"
else fail "C8b wf_hold under a fake PATH sleep did not stay alive"; fi
kill "$P" 2>/dev/null; wait "$P" 2>/dev/null

[ "$FAIL" = 0 ] && echo "fixed-sleep-guard: all cases pass"
exit "$FAIL"
