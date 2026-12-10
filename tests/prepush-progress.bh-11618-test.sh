#!/bin/bash
# tests/prepush-progress.bh-11618-test.sh — BH-11618: the pre-push gate runs each
# component under the progress rule (BH-11582, bin/lib/suite-progress.sh), and
# the builder hands a checkout's own gate the lib and the project's windows.
#
#   E1-E8  sgp_int reads env HARNESS_SGP_ROWS after setting_get: an exact name
#          match only, the range check, a settings row wins; sgp_rows prints the
#          three windows, and its output fed back gives the same three
#   G1     a silent component is stopped: could-not-run, rc=124, the
#          HARNESS_STALL: line in <id>.err, verdict COULD-NOT-RUN, gate rc 1
#   G2     a component that writes the side file for 5 s with
#          PREPUSH_GATE_TIMEOUT_S=1 set is green (the fixed cap is not read)
#   G3     a fast red stays red, and its stderr is in .err, not in .out
#   G4     no bin/lib/suite-progress.sh in the checkout: the
#          PREPUSH_GATE_TIMEOUT_S cap as before (could-not-run, "1s cap")
#   G5     `true` is green, rc 0
#   G6     the G1 could-not-run text names the stall window, not a cap
#   G7     two components stall at once (--jobs 2): each .err has its own stall
#   G8     a component sees no HARNESS_SGP_ROWS or HARNESS_SGP_LIB
#   R1-R3  the real _ppg_run of bin/lib/rb/pr.sh: the gate gets HARNESS_SGP_LIB
#          and the project's resolved rows (a project row of 77 reaches the
#          gate); no HARNESS root: no prefix; the `prepush` gate-seconds row stays
#
# The gate runs on a scratch git repo with its closure installed. Windows are
# 2 s (read each second); the components hold through tests/lib/wf-hold. No case
# asserts on elapsed time. 0 network, 0 vendor calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/prepush-progress.bh-11618-test.sh  (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
. "$(dirname "$0")/lib/ratchet-delta.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
unset HARNESS_SGP_ROWS HARNESS_SGP_LIB PREPUSH_GATE_TIMEOUT_S PREPUSH_GATE_JOBS PREPUSH_GATE_TABLE PROJECT
SPL="$DIR/bin/lib/suite-progress.sh"

# --- E: sgp_int and sgp_rows ----------------------------------------------------
# ei <rows|-> <setting_get answer|absent|empty> <name> — sgp_int <name> with the
# fallback and range of sgp_run.
ei() {
  ( unset -f setting_get
    [ "$1" = - ] || export HARNESS_SGP_ROWS="$1"
    case "$2" in
      absent) ;;
      empty) setting_get() { echo ""; } ;;
      *) eval "setting_get() { echo '$2'; }" ;;
    esac
    . "$SPL" || exit 9
    case "$3" in
      suite_stall_s) sgp_int suite_stall_s 1 86400 600 ;;
      suite_stall_cpu_s) sgp_int suite_stall_cpu_s 0 86400 60 ;;
      suite_stall_cpu_only_s) sgp_int suite_stall_cpu_only_s 0 86400 1800 ;;
    esac )
}
v=$(ei 'suite_stall_s=7 suite_stall_cpu_s=0' absent suite_stall_s)
[ "$v" = 7 ] && ok || bad "E1: the env word suite_stall_s=7 is read: '$v'"
v=$(ei 'suite_stall_cpu_s=9' absent suite_stall_s)
[ "$v" = 600 ] && ok || bad "E2: a longer name that shares the prefix is not a match: '$v'"
v=$(ei 'xsuite_stall_s=9' absent suite_stall_s)
[ "$v" = 600 ] && ok || bad "E3: a name with a prefix is not a match: '$v'"
v=$(ei 'suite_stall_s=0' absent suite_stall_s)
[ "$v" = 600 ] && ok || bad "E4: 0 is out of range (min 1), the fallback: '$v'"
v=$(ei 'suite_stall_s=abc' absent suite_stall_s)
[ "$v" = 600 ] && ok || bad "E5: not a number, the fallback: '$v'"
v=$(ei 'suite_stall_s=7' 300 suite_stall_s)
[ "$v" = 300 ] && ok || bad "E6: a settings row wins over the env word: '$v'"
v=$(ei 'suite_stall_s=7' empty suite_stall_s)
[ "$v" = 7 ] && ok || bad "E7: an empty settings answer falls to the env word: '$v'"
v=$(ei 'suite_stall_s=* suite_stall_cpu_s=5' absent suite_stall_cpu_s)
[ "$v" = 5 ] && ok || bad "E7: a glob character in the words is not expanded: '$v'"
v="$(ei - absent suite_stall_s) $(ei - absent suite_stall_cpu_s) $(ei - absent suite_stall_cpu_only_s)"
[ "$v" = '600 60 1800' ] && ok || bad "E8: no rows, no env: the three fallbacks: '$v'"
R8=$( ( unset -f setting_get; . "$SPL"; sgp_rows ) )
[ "$R8" = 'suite_stall_s=600 suite_stall_cpu_s=60 suite_stall_cpu_only_s=1800' ] && ok || bad "E8: sgp_rows with no rows: '$R8'"
v="$(ei "$R8" absent suite_stall_s) $(ei "$R8" absent suite_stall_cpu_s) $(ei "$R8" absent suite_stall_cpu_only_s)"
[ "$v" = '600 60 1800' ] && ok || bad "E8: sgp_rows output fed back gives the same three: '$v'"
R8b=$( ( HARNESS_SGP_ROWS='suite_stall_s=9 suite_stall_cpu_only_s=0'; . "$SPL"; sgp_rows ) )
[ "$R8b" = 'suite_stall_s=9 suite_stall_cpu_s=60 suite_stall_cpu_only_s=0' ] && ok || bad "E8: sgp_rows resolves each window: '$R8b'"

# --- G: the real gate on a scratch repo -------------------------------------------
R="$T/r"; mkdir -p "$R"
scratch_install_closure bin/prepush-gate.sh "$R" > /dev/null || { echo "FAIL: cannot install the gate's closure"; exit 1; }
[ -r "$R/bin/lib/suite-progress.sh" ] && ok || bad "G0: the gate's closure brings bin/lib/suite-progress.sh"
rd_fixture_repo "$R" || { echo "FAIL: cannot build the fixture repo"; exit 1; }
# The no-lib checkout for G4: the same closure, then the progress lib removed.
R4="$T/r4"; mkdir -p "$R4"
scratch_install_closure bin/prepush-gate.sh "$R4" > /dev/null || { echo "FAIL: cannot install the gate's closure (r4)"; exit 1; }
rm -f "$R4/bin/lib/suite-progress.sh"
rd_fixture_repo "$R4" || { echo "FAIL: cannot build the no-lib fixture repo"; exit 1; }

state_of() { awk -F'\t' -v i="$2" '$1==i {print $2}' "$1/summary.tsv" 2>/dev/null; }
rc_of()    { awk -F'\t' -v i="$2" '$1==i {print $3}' "$1/summary.tsv" 2>/dev/null; }
# gate <tree> <out> <table-rows> [VAR=val...] [-- gate args] — the real gate with the table seam.
gate() {
  local tree="$1" o="$2" rows="$3"; shift 3
  local vars=(); while [ $# -gt 0 ] && [ "$1" != -- ]; do vars+=("$1"); shift; done; [ "${1:-}" = -- ] && shift
  printf '%b' "$rows" > "$T/$o.tsv"
  ( cd "$tree" && env PREPUSH_GATE_TABLE="$T/$o.tsv" HARNESS_TEST_SANDBOX=1 ${vars[@]+"${vars[@]}"} \
      bash bin/prepush-gate.sh --base origin/main --out "$T/$o" "$@" ) > "$T/$o.txt" 2>&1
  RC=$?; OUT=$(cat "$T/$o.txt")
}
W2='HARNESS_SGP_ROWS=suite_stall_s=2 suite_stall_cpu_s=0 suite_stall_cpu_only_s=0'

# G1 + G6: a silent component.
gate "$R" g1 "hang\t\"$WF_HOLD\" 20\n" "$W2"
[ "$RC" = 1 ] && ok || bad "G1: gate rc $RC, want 1: $OUT"
[ "$(state_of "$T/g1" hang)" = could-not-run ] && [ "$(rc_of "$T/g1" hang)" = 124 ] && ok \
  || bad "G1: hang is $(state_of "$T/g1" hang) rc=$(rc_of "$T/g1" hang), want could-not-run rc=124"
grep -q '^HARNESS_STALL: no progress for [0-9]*s (window 2s, row run_build.verify.suite_stall_s)' "$T/g1/hang.err" && ok \
  || bad "G1: hang.err has the HARNESS_STALL line: $(cat "$T/g1/hang.err" 2>/dev/null)"
grep -q '^prepush-gate: COULD-NOT-RUN ' <<<"$OUT" && ok || bad "G1: the verdict line is COULD-NOT-RUN: $OUT"
grep -q 'a rc 124 is a stall: no progress for the window (row run_build.verify.suite_stall_s)' <<<"$OUT" && ok \
  || bad "G6: the could-not-run text names the stall window: $OUT"
grep -q 's cap' <<<"$OUT" && bad "G6: the could-not-run text still names a cap: $OUT" || ok

# G2: progress in the side file, with the old 1 s cap set.
gate "$R" g2 'work\tfor i in 1 2 3 4 5 6 7 8 9 10; do echo "done step $i" >> "$HARNESS_SUITE_PROGRESS_FILE"; sleep 0.5; done\n' "$W2" PREPUSH_GATE_TIMEOUT_S=1  # determinism: ok the sleep paces the component's progress lines; no case waits on it
[ "$RC" = 0 ] && [ "$(state_of "$T/g2" work)" = green ] && ok || bad "G2: a component with progress for 5 s is green past the old 1 s cap: rc $RC $OUT"

# G3: a fast red, stderr apart.
gate "$R" g3 'redc\techo "rules-pack-x: y" >&2; echo plain-out; exit 1\n' "$W2"
[ "$RC" = 1 ] && [ "$(state_of "$T/g3" redc)" = red ] && ok || bad "G3: a fast red is red: rc $RC $OUT"
grep -qx 'rules-pack-x: y' "$T/g3/redc.err" && ok || bad "G3: stderr is in .err: $(cat "$T/g3/redc.err" 2>/dev/null)"
grep -q 'rules-pack-x' "$T/g3/redc.out" && bad "G3: stderr leaked into .out: $(cat "$T/g3/redc.out")" || ok
grep -qx 'plain-out' "$T/g3/redc.out" && ok || bad "G3: stdout is in .out: $(cat "$T/g3/redc.out" 2>/dev/null)"
grep -q '^HARNESS_STALL' "$T/g3/redc.err" && bad "G3: a red is not a stall: $(cat "$T/g3/redc.err")" || ok

# G4: no lib: the per-component cap, as before.
gate "$R4" g4 "slow\t\"$WF_HOLD\" 20\n" PREPUSH_GATE_TIMEOUT_S=1
[ "$RC" = 1 ] && [ "$(state_of "$T/g4" slow)" = could-not-run ] && [ "$(rc_of "$T/g4" slow)" = 124 ] && ok \
  || bad "G4: with no lib the 1 s cap stops it (could-not-run rc 124): rc $RC $OUT"
grep -q 'a rc 124 is the 1s cap' <<<"$OUT" && ok || bad "G4: the no-lib text names the cap: $OUT"

# G5: green.
gate "$R" g5 'fine\ttrue\n' "$W2"
[ "$RC" = 0 ] && [ "$(state_of "$T/g5" fine)" = green ] && grep -q '^prepush-gate: GREEN ' <<<"$OUT" && ok || bad "G5: true is GREEN rc 0: rc $RC $OUT"

# G7: two stalls at once, each its own record.
gate "$R" g7 "h1\t\"$WF_HOLD\" 20\nh2\t\"$WF_HOLD\" 20\n" "$W2" -- --jobs 2
[ "$(state_of "$T/g7" h1)$(state_of "$T/g7" h2)" = could-not-runcould-not-run ] && ok || bad "G7: both stall: $OUT"
[ "$(grep -c '^HARNESS_STALL:' "$T/g7/h1.err" 2>/dev/null)$(grep -c '^HARNESS_STALL:' "$T/g7/h2.err" 2>/dev/null)" = 11 ] && ok \
  || bad "G7: each .err has exactly one stall line: h1=$(cat "$T/g7/h1.err" 2>/dev/null) h2=$(cat "$T/g7/h2.err" 2>/dev/null)"

# G8: the components do not see the builder's windows.
gate "$R" g8 'envc\tenv | grep "^HARNESS_SGP_" || echo none\n' "$W2" HARNESS_SGP_LIB=/nonexistent/fixture-lib.sh
[ "$(cat "$T/g8/envc.out" 2>/dev/null)" = none ] && ok || bad "G8: a component sees HARNESS_SGP_*: $(cat "$T/g8/envc.out" 2>/dev/null)"

# --- R: the real _ppg_run hands a checkout's gate the lib and the rows ----------------
PPG=$(sed -n '/^  _ppg_run() {/,/^  }/p' "$DIR/bin/lib/rb/pr.sh")
[ -n "$PPG" ] && ok || bad "R0: _ppg_run not found in bin/lib/rb/pr.sh"
mkdir -p "$T/hh"
scratch_install_closure bin/lib/suite-progress.sh "$T/hh" > /dev/null || bad "R0: cannot install bin/lib/suite-progress.sh"
scratch_install_closure bin/lib/pool-stage.sh "$T/hh" > /dev/null || bad "R0: cannot install bin/lib/pool-stage.sh"
RT="$T/rtree"; mkdir -p "$RT/bin"
cat > "$RT/bin/prepush-gate.sh" <<'EOF'
#!/bin/bash
e=$(env | grep '^HARNESS_SGP_' | sort)
if [ -n "$e" ]; then printf '%s\n' "$e"; else echo no-sgp-env; fi
if [ -n "${HARNESS_SGP_LIB:-}" ]; then . "$HARNESS_SGP_LIB" && echo "window=$(sgp_int suite_stall_s 1 86400 600)"; fi
exit 0
EOF
chmod +x "$RT/bin/prepush-gate.sh"
# R1: a project row of 77 reaches the checkout's gate through the env.
b="$T/b-r1"; mkdir -p "$b"
r=$( cd "$RT" && BUILD="$b"; BASE=main; _PPG="$b/prepush-gate"; HARNESS="$T/hh"; PROJECT=proj-fixture
     setting_get() { [ "$1" = run_build.verify.suite_stall_s.proj-fixture ] && echo 77; return 0; }
     . "$T/hh/bin/lib/pool-stage.sh"; eval "$PPG"; _ppg_run; echo "rc=$?" )
[ "$r" = rc=0 ] && ok || bad "R1: _ppg_run rc: '$r'"
grep -qx "HARNESS_SGP_LIB=$T/hh/bin/lib/suite-progress.sh" "$b/prepush-gate.txt" && ok || bad "R1: the gate gets HARNESS_SGP_LIB: $(cat "$b/prepush-gate.txt")"
grep -qx 'HARNESS_SGP_ROWS=suite_stall_s=77 suite_stall_cpu_s=60 suite_stall_cpu_only_s=1800' "$b/prepush-gate.txt" && ok \
  || bad "R1: the gate gets the project's resolved rows: $(cat "$b/prepush-gate.txt")"
grep -qx 'window=77' "$b/prepush-gate.txt" && ok || bad "R1: the gate's sgp_int reads 77: $(cat "$b/prepush-gate.txt")"
# R3: the `prepush` gate-seconds row is still written by ps_gate_run.
grep -qE '^prepush	[0-9]+$' "$b/cap-gate-seconds.tsv" 2>/dev/null && ok || bad "R3: cap-gate-seconds.tsv has the prepush row: $(cat "$b/cap-gate-seconds.tsv" 2>/dev/null)"
# R2: no HARNESS root: no prefix.
b="$T/b-r2"; mkdir -p "$b"
r=$( cd "$RT" && unset HARNESS; BUILD="$b"; BASE=main; _PPG="$b/prepush-gate"
     eval "$PPG"; _ppg_run; echo "rc=$?" )
[ "$r" = rc=0 ] && grep -qx 'no-sgp-env' "$b/prepush-gate.txt" && ok || bad "R2: with no HARNESS the gate gets no HARNESS_SGP_*: '$r' $(cat "$b/prepush-gate.txt")"

echo "prepush-progress.bh-11618: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
