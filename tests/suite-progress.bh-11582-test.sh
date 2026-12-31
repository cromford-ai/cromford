#!/bin/bash
# tests/suite-progress.bh-11582-test.sh — BH-11582: the builder suite runs while
# it makes progress. No fixed 1,500 s limit stops it.
#
# THE DEFECT. HARNESS_SUITE_RUN ran `timeout 1500 npm run <script>` and
# HARNESS_IMPACT_GATE_RUN ran `timeout 1500 bin/test-impact-gate.sh`
# (bin/lib/rb/gates.sh). A suite that kept completing tests was killed at
# 1,500 s, the pre-PR verify ended BUILD_DEFERRED could-not-run (exit 124), and
# the build started again from the plan (project-6-os: 297 in 7 days).
#
# THE FIX UNDER TEST (bin/lib/suite-progress.sh, called from the
# `# >>> harness suite run` block):
#   K1-K5   the two rows: fallback, range, the .<project> row, the seed
#   A1      a suite that prints a result line again and again for longer than
#           the stall window ends HARNESS_EXIT: 0             (ticket test 1)
#   A2      3 result lines, then nothing and no CPU work: could-not-run (124),
#           HARNESS_STALL names the third line and "3 completed" (ticket test 2)
#   A3      no `timeout 1500` in bin/lib/rb/gates.sh            (ticket test 3)
#   A4      a silent suite that does CPU work (a reporter that prints only
#           failed files) is not stopped
#   A5      a stalled run leaves no child process behind
#   A5b     TERM first with up to 5 s to end, then KILL for what ignores it
#   A6      a selected run: the not-run count is the files named minus the done
#   A7      suite_stall_cpu_s=0: CPU work is not counted, a silent busy run stalls
#   B1-B5   CPU work alone is bounded by suite_stall_cpu_only_s (an endless
#           loop is stopped); HARNESS_SUITE_PROGRESS_FILE lines are real
#           progress and the count; lines of an earlier run are not; no ps
#           rows = CPU not counted, said in pipeline.log
#   K6-K7   the CPU-only row, the project-6-os row first, the seed
#   E1      a root that is already gone at the stop keeps its exit code (no mark)
#   E2      a root that exits 0 on the stop's TERM is could-not-run, not a pass
#   C1-C3   CPU counts inside the sliding window only (steady low CPU is
#           stopped), and the CPU of children that ended is counted (/proc)
#   N1      no lib: the suite runs and pipeline.log names the missing watch
#   G1-G2   the impact gate arm: `impact-gate: done` lines are progress; a
#           stalled gate is could-not-run and lists what completed
#   P1      pv_cause (bin/lib/prepr-verify.sh) names the stall line
#   R1-R4   the rule text: rules/CLAUDE.md heading (ticket test 8), the topic,
#           the stage law for plan, execute and review, the prompt-marker catalog
#
# DRIVEN, NOT GREPPED. The real `# >>> harness suite run` block is extracted
# from the flattened pipeline (tests/lib/rb-all.sh) and run against a fake
# `npm` and a fake bin/test-impact-gate.sh. The stall windows here are 3 to 4
# seconds, read each second; the fakes print every half second, or hold through
# tests/lib/wf-hold. No case asserts on elapsed time. 0 network, 0 vendor calls.
# DIFFERENCE FROM THE TICKET TEXT: the ticket's test 1 is "one line every 5 s
# for 40 s with suite_stall_s=10". The same ratio is run here in a quarter of
# the time (a line every 0.5 s for 10 s, window 4 s) to keep the suite short.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/suite-progress.bh-11582-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh") || { echo "FAIL: rb_all could not flatten the pipeline"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset TEST_SELECT_EFFECTIVE REPAIR_SELECT_EFFECTIVE

awk -v b="# >>> harness suite run" -v e="# <<< harness suite run" 'index($0,b)==1{f=1;next} index($0,e)==1{exit} f' "$RB_ALL" > "$T/suite-run.sh"
[ -s "$T/suite-run.sh" ] && ok || { bad "could not extract the '# >>> harness suite run' block"; exit 1; }
LIB="$DIR/bin/lib/suite-progress.sh"
[ -r "$LIB" ] && ok || { bad "bin/lib/suite-progress.sh is missing"; echo "suite-progress.bh-11582: $PASS passed, $FAIL failed"; exit 1; }
mkdir -p "$T/h" "$T/fakebin"
scratch_install_closure bin/lib/suite-progress.sh "$T/h" >/dev/null 2>&1
[ -r "$T/h/bin/lib/suite-progress.sh" ] && ok || { bad "the lib did not install into the scratch harness"; echo "suite-progress.bh-11582: $PASS passed, $FAIL failed"; exit 1; }

# The fake suite. NPM_MODE picks what `npm run <script>` does.
cat > "$T/fakebin/npm" <<'EOF'
#!/bin/bash
[ "${1:-}" = run ] || exit 0
line() { echo " ✓ src/f$1.test.ts (3 tests) 5ms"; }
busy() { local e=$((SECONDS + $1)); while [ "$SECONDS" -lt "$e" ]; do :; done; }
case "${NPM_MODE:-}" in
  moving)      for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do line "$i"; sleep 0.5; done; echo "Tests 60 passed"; exit 0 ;;
  stall3)      line 1; line 2; line 3; exec "$WF_HOLD" 300 ;;
  silent-busy) busy 9; exit 0 ;;
  silent-idle) exec "$WF_HOLD" 300 ;;
  child-hold)  line 1; "$WF_HOLD" -a "$HOLD_NAME" 300 & wait ;;
  term-slow)   trap 'sleep 1; echo ended-by-term > "$TERM_REC"; exit 0' TERM
               line 1; while :; do sleep 0.5; done ;;
  term-ignore) trap '' TERM; line 1; exec "$WF_HOLD" -a "$HOLD_NAME" 300 ;;
  term-exit0)  trap 'exit 0' TERM; line 1; while :; do sleep 0.5; done ;;
  fakecpu)     # No output and no real work: only the fake /proc stat of this
               # process shows CPU, all of it in cutime (children that ended).
               mkdir -p "$SGP_PROC_ROOT/$$"; t=0
               for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18; do
                 t=$((t + FAKE_TICKS))
                 echo "$$ (fake npm) S 1 1 1 0 -1 0 0 0 0 0 0 0 $t 0 20 0 1 0 0 0 0" > "$SGP_PROC_ROOT/$$/stat.new"
                 mv "$SGP_PROC_ROOT/$$/stat.new" "$SGP_PROC_ROOT/$$/stat"
                 sleep 0.5
               done; exit 0 ;;
  forks)       e=$((SECONDS + 9)); while [ "$SECONDS" -lt "$e" ]; do bash -c 'i=0; while [ "$i" -lt 20000 ]; do i=$((i+1)); done'; done; exit 0 ;;
  loop)        busy 300; exit 0 ;;
  busy-side)   e=$((SECONDS + 9)); while [ "$SECONDS" -lt "$e" ]; do busy 1; echo "done src/f$SECONDS.test.ts" >> "$HARNESS_SUITE_PROGRESS_FILE"; done; exit 0 ;;
  idle-side)   for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18; do echo "done src/f$i.test.ts" >> "$HARNESS_SUITE_PROGRESS_FILE"; sleep 0.5; done; exit 0 ;;
  red)         line 1; echo " ❯ src/f2.test.ts (2 tests | 1 failed) 9ms"; exit 1 ;;
  *)           echo "fake npm: no mode armed" >&2; exit 99 ;;
esac
EOF
chmod +x "$T/fakebin/npm"

# case_dir <name> <npm|impact> — a checkout with one suite shape; prints the dir.
case_dir() {
  local d="$T/c-$1"
  mkdir -p "$d/wt/bin" "$d/b"
  case "$2" in
    npm) echo '{"scripts":{"test":"vitest run"}}' > "$d/wt/package.json" ;;
    impact)
      cat > "$d/wt/bin/test-impact-gate.sh" <<'EOF'
#!/bin/bash
echo "impact-gate: running up to 4 of 4 selected suites (cap 80)"
case "${GATE_MODE:-}" in
  moving) for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do echo "impact-gate: done tests/s$i-test.sh rc=0"; sleep 0.5; done; exit 0 ;;
  stall)  echo "impact-gate: done tests/s1-test.sh rc=0"; echo "impact-gate: done tests/s2-test.sh rc=0"; exec "$WF_HOLD" 300 ;;
esac
exit 99
EOF
      chmod +x "$d/wt/bin/test-impact-gate.sh"
      # TEST-CHANGE (BH-11957): the gate and the rules pack run from $HARNESS/bin, never from the checkout, so the stub is installed there too.
      cp "$d/wt/bin/test-impact-gate.sh" "$T/h/bin/" ;;
  esac
  : > "$d/settings"
  echo "$d"
}
# run_suite <dir> <outfile> [VAR=value ...] — HARNESS_SUITE_RUN in <dir>/wt.
run_suite() {
  local d="$1" out="$2"; shift 2
  : >> "$d/b/pipeline.log"
  ( cd "$d/wt" || exit 99
    export HARNESS="$T/h" PROJECT=p KEY=BH-1 BUILD="$d/b" BASE=main TEST_SELECT=0 CASE_DIR="$d" PATH="$T/fakebin:$PATH"
    for kv in "$@"; do export "${kv?}"; done
    bash -c 'set -uo pipefail
      STAMP() { echo TS; }
      setting_get() { local v; v=$(grep -m1 "^$1=" "$CASE_DIR/settings") || return 2; printf "%s" "${v#*=}"; }
      . "$1"
      HARNESS_SUITE_RUN "$2" prepr' _ "$T/suite-run.sh" "$out" ) > "$d/run.out" 2>&1
}
# run_watch — the same, through sgp_run itself. HARNESS_SUITE_RUN's suite has its
# own PID namespace (BH-11957), so the pid a fake /proc is keyed by is not the
# pid the watcher sees. C3 is the end-to-end case, on the real /proc.
run_watch() {
  local d="$1" out="$2"; shift 2
  ( cd "$d/wt" || exit 99
    export PROJECT=p CASE_DIR="$d" PATH="$T/fakebin:$PATH"
    for kv in "$@"; do export "${kv?}"; done
    bash -c 'set -uo pipefail
      setting_get() { local v; v=$(grep -m1 "^$1=" "$CASE_DIR/settings") || return 2; printf "%s" "${v#*=}"; }
      . "$1"; : > "$2"
      sgp_run "$2" npm "" npm run test; rc=$?
      printf "%s\nHARNESS_EXIT: %s\n" "$SGP_STALL" "$rc" >> "$2"' _ "$LIB" "$d/b/$out" ) > "$d/run.out" 2>&1
}
knobs() { printf '%s\n' "${@:2}" > "$1/settings"; }
exit_of() { sed -n 's/^HARNESS_EXIT: *//p' "$1" | tail -1; }

# ── K1-K4: the rows ─────────────────────────────────────────────────────────
k_eval() { # k_eval <settings-lines> <expr>
  printf '%s\n' "$1" > "$T/k.settings"
  ( PROJECT=p
    setting_get() { local v; v=$(grep -m1 "^$1=" "$T/k.settings") || return 2; printf '%s' "${v#*=}"; }
    . "$LIB"; eval "$2" )
}
[ "$(k_eval '' 'sgp_int suite_stall_s 1 86400 600')" = 600 ] && ok || bad "K1: no row must read the fallback 600"
[ "$(k_eval 'run_build.verify.suite_stall_s=abc' 'sgp_int suite_stall_s 1 86400 600')" = 600 ] \
  && [ "$(k_eval 'run_build.verify.suite_stall_s=0' 'sgp_int suite_stall_s 1 86400 600')" = 600 ] \
  && [ "$(k_eval 'run_build.verify.suite_stall_s=999999' 'sgp_int suite_stall_s 1 86400 600')" = 600 ] \
  && ok || bad "K2: a value that is not a number or out of 1..86400 must read the fallback"
[ "$(k_eval 'run_build.verify.suite_stall_s=900' 'sgp_int suite_stall_s 1 86400 600')" = 900 ] && ok || bad "K3: the row's value must be read"
[ "$(k_eval $'run_build.verify.suite_stall_s=900\nrun_build.verify.suite_stall_s.p=1200' 'sgp_int suite_stall_s 1 86400 600')" = 1200 ] \
  && ok || bad "K4: the .<project> row must win over the global row"
SEED=$(ls "$DIR"/worker/jobs/schema.d/*-bh-11582-suite-stall-knobs.sql 2>/dev/null | head -1)
if [ -n "$SEED" ] && grep -qF "('run_build.verify.suite_stall_s','600'," "$SEED" && grep -qF "('run_build.verify.suite_stall_cpu_s','60'," "$SEED"; then ok
else bad "K5: the seed must carry run_build.verify.suite_stall_s=600 and run_build.verify.suite_stall_cpu_s=60"; fi

# ── A1: a suite that keeps completing files is not stopped ──────────────────
D=$(case_dir a1 npm); knobs "$D" run_build.verify.suite_stall_s=4 run_build.verify.suite_stall_cpu_s=0
run_suite "$D" a1.txt NPM_MODE=moving
[ "$(exit_of "$D/b/a1.txt")" = 0 ] && ok || bad "A1: a suite that prints a result line every 0.5 s for 10 s with a 4 s window must end HARNESS_EXIT: 0 (got '$(exit_of "$D/b/a1.txt")': $(tail -3 "$D/b/a1.txt" | tr '\n' '|'))"
if grep -q '^HARNESS_STALL:' "$D/b/a1.txt"; then bad "A1: a moving suite must write no HARNESS_STALL line"; else ok; fi
grep -qF 'SUITE-PROGRESS prepr files=20/unknown' "$D/b/pipeline.log" && grep -qF 'outcome=done' "$D/b/pipeline.log" \
  && ok || bad "A1: pipeline.log must record the run (got: $(grep SUITE-PROGRESS "$D/b/pipeline.log"))"

# ── A2: 3 lines, then nothing ───────────────────────────────────────────────
D=$(case_dir a2 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1
run_suite "$D" a2.txt NPM_MODE=stall3
[ "$(exit_of "$D/b/a2.txt")" = 124 ] && ok || bad "A2: a stalled suite must end HARNESS_EXIT: 124, could-not-run as before (got '$(exit_of "$D/b/a2.txt")')"
ST=$(grep '^HARNESS_STALL:' "$D/b/a2.txt" | tail -1)
case "$ST" in *"3 completed"*"src/f3.test.ts (3 tests)"*) ok ;; *) bad "A2: HARNESS_STALL must say '3 completed' and carry the third line (got: $ST)" ;; esac
case "$ST" in *"row run_build.verify.suite_stall_s"*) ok ;; *) bad "A2: HARNESS_STALL must name its row (got: $ST)" ;; esac
grep -qF 'outcome=stalled' "$D/b/pipeline.log" && ok || bad "A2: pipeline.log must record outcome=stalled"
# P1: the pre-PR verify reads this record as could-not-run and names the stall.
PVL="$DIR/bin/lib/prepr-verify.sh"
P1=$( . "$PVL"; printf '%s|%s' "$(pv_suite_class "$D/b/a2.txt")" "$(pv_cause "$D/b/a2.txt")" )
case "$P1" in "cnr|HARNESS_STALL: "*"3 completed"*) ok ;; *) bad "P1: pv_suite_class must be cnr and pv_cause the stall line (got: $P1)" ;; esac

# ── A3: the fixed limit is gone ─────────────────────────────────────────────
if grep -nE 'timeout 1500' "$DIR/bin/lib/rb/gates.sh" > "$T/a3.out"; then bad "A3: bin/lib/rb/gates.sh still has: $(cat "$T/a3.out")"; else ok; fi

# ── A4: a silent suite that works is not stopped ────────────────────────────
D=$(case_dir a4 npm); knobs "$D" run_build.verify.suite_stall_s=4 run_build.verify.suite_stall_cpu_s=1
run_suite "$D" a4.txt NPM_MODE=silent-busy
[ "$(exit_of "$D/b/a4.txt")" = 0 ] && ok || bad "A4: a silent suite that uses CPU for 9 s with a 4 s window must end HARNESS_EXIT: 0 (got '$(exit_of "$D/b/a4.txt")': $(grep HARNESS_STALL "$D/b/a4.txt"))"

# ── A5: a stalled run leaves no child behind ────────────────────────────────
D=$(case_dir a5 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1
HOLD_NAME="sgp-hold-$$-a5"
run_suite "$D" a5.txt NPM_MODE=child-hold HOLD_NAME="$HOLD_NAME"
[ "$(exit_of "$D/b/a5.txt")" = 124 ] && ok || bad "A5: the run must stall (got '$(exit_of "$D/b/a5.txt")')"
gone() { ps -A -o args= > "$T/ps.out" 2>/dev/null; ! grep -qF -- "$HOLD_NAME" "$T/ps.out"; }
wait_for 10 gone && ok || bad "A5: the suite's child process is still alive after the stall"

# ── A5b: TERM first, with time to end; KILL only for what stays ─────────────
# A runner that traps TERM and needs about 1 s to end is ended by TERM: it
# writes its record after that second, which a KILL right after the TERM would
# prevent. A runner that ignores TERM is gone after the KILL.
D=$(case_dir a5t npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1
run_suite "$D" a5t.txt NPM_MODE=term-slow TERM_REC="$D/term.rec"
[ "$(exit_of "$D/b/a5t.txt")" = 124 ] && ok || bad "A5b: the run must stall (got '$(exit_of "$D/b/a5t.txt")')"
wait_file "$D/term.rec" 10; [ "$(cat "$D/term.rec" 2>/dev/null)" = ended-by-term ] \
  && ok || bad "A5b: a runner that ends 1 s after TERM must end by itself, not by KILL (no record written)"
D=$(case_dir a5k npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1
HOLD_NAME="sgp-hold-$$-a5k"
run_suite "$D" a5k.txt NPM_MODE=term-ignore HOLD_NAME="$HOLD_NAME"
[ "$(exit_of "$D/b/a5k.txt")" = 124 ] && ok || bad "A5b: a run that ignores TERM must still end stalled (got '$(exit_of "$D/b/a5k.txt")')"
wait_for 10 gone && ok || bad "A5b: a runner that ignores TERM is still alive after the KILL"

# ── E1-E2: the mark means "the watcher's TERM reached a live root" ──────────
# E1: the root is already gone when the watcher decides to stop it (a green run
# that ends at the edge of the window): the stop does nothing and leaves no
# mark, so sgp_run keeps the root's own exit code.
( . "$LIB"; ( exit 0 ) & p=$!; wait "$p"
  _sgp_end_tree "$p" "$T/e1.mark" "3 idle"; [ "$?" = 1 ] && [ ! -e "$T/e1.mark" ] ) \
  && ok || bad "E1: a stop of a root that is already gone must return 1 and leave no mark"
# A mark that still says `pending` (the watcher was ended before its TERM) is
# not a stall: the run keeps its 0.
D=$(case_dir e1 npm); knobs "$D" run_build.verify.suite_stall_s=600
( cd "$D/wt" && export PATH="$T/fakebin:$PATH" NPM_MODE=red && . "$LIB" \
  && : > "$D/b/e1.txt" \
  && { sgp_run "$D/b/e1.txt" npm "" bash -c 'echo pending > "$0"; exit 0' "$D/b/e1.txt.sgp-stall"; rc=$?; [ "$rc" = 0 ] && [ -z "$SGP_STALL" ] && [ "$SGP_OUTCOME" = done ]; } ) \
  && ok || bad "E1: a pending mark with a root that exited 0 must stay rc 0 with no stall line"
# E2: the root traps TERM and exits 0 when the watcher stops it. Its tests did
# not run: the run is stopped (124) with the stall record, never a pass.
D=$(case_dir e2 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1
run_suite "$D" e2.txt NPM_MODE=term-exit0
[ "$(exit_of "$D/b/e2.txt")" = 124 ] && grep -q '^HARNESS_STALL: no progress .* 1 completed' "$D/b/e2.txt" && grep -qF 'outcome=stalled' "$D/b/pipeline.log" \
  && ok || bad "E2: a root that exits 0 on the stop's TERM must be could-not-run, not a pass (got '$(exit_of "$D/b/e2.txt")': $(grep SUITE-PROGRESS "$D/b/pipeline.log"))"

# ── C1-C2: CPU counts inside the window only, children that ended included ──
# The fake /proc (SGP_PROC_ROOT) holds one stat file, the runner's own, whose
# cutime grows FAKE_TICKS each half second. Window 4 s, 2 CPU seconds needed.
# C1: 10 ticks per half second is 0.8 CPU seconds per window: steady low CPU
# never adds up to progress, and the run is stopped. C2: 100 ticks per half
# second is 8 CPU seconds per window: the run goes on to its own exit 0.
TCK=$(getconf CLK_TCK 2>/dev/null); case "$TCK" in ''|*[!0-9]*|0) TCK=100 ;; esac
D=$(case_dir c1 npm); knobs "$D" run_build.verify.suite_stall_s=4 run_build.verify.suite_stall_cpu_s=2
run_watch "$D" c1.txt NPM_MODE=fakecpu SGP_PROC_ROOT="$D/proc" FAKE_TICKS=$(( TCK / 10 ))
[ "$(exit_of "$D/b/c1.txt")" = 124 ] && grep -q '^HARNESS_STALL: .* 0 completed' "$D/b/c1.txt" \
  && ok || bad "C1: steady CPU under the threshold per window must be stopped (got '$(exit_of "$D/b/c1.txt")')"
D=$(case_dir c2 npm); knobs "$D" run_build.verify.suite_stall_s=4 run_build.verify.suite_stall_cpu_s=2
run_watch "$D" c2.txt NPM_MODE=fakecpu SGP_PROC_ROOT="$D/proc" FAKE_TICKS="$TCK"
[ "$(exit_of "$D/b/c2.txt")" = 0 ] && ok || bad "C2: CPU over the threshold per window, read from cutime, must not be stopped (got '$(exit_of "$D/b/c2.txt")': $(grep HARNESS_STALL "$D/b/c2.txt"))"
# C3 (Linux, the real /proc): a silent runner whose work is all in short-lived
# children. ps alone shows whole seconds of live processes and misses it.
if [ -r /proc/self/stat ]; then
  D=$(case_dir c3 npm); knobs "$D" run_build.verify.suite_stall_s=4 run_build.verify.suite_stall_cpu_s=1
  run_suite "$D" c3.txt NPM_MODE=forks
  [ "$(exit_of "$D/b/c3.txt")" = 0 ] && ok || bad "C3: a runner that works in short-lived children must not be stopped (got '$(exit_of "$D/b/c3.txt")': $(grep HARNESS_STALL "$D/b/c3.txt"))"
else
  echo "suite-progress.bh-11582: C3 needs /proc (Linux) — not run here"
fi

# ── N1: no lib, no watch, and pipeline.log says so ──────────────────────────
D=$(case_dir n1 npm); mkdir -p "$T/h-nolib"
run_suite "$D" n1.txt NPM_MODE=red HARNESS="$T/h-nolib"
[ "$(exit_of "$D/b/n1.txt")" = 1 ] && grep -qF 'SUITE-PROGRESS prepr watch unavailable (suite-progress.sh not loaded): the run has no stall watch' "$D/b/pipeline.log" \
  && ok || bad "N1: with no lib the suite runs and pipeline.log names the missing watch (got '$(exit_of "$D/b/n1.txt")': $(grep SUITE-PROGRESS "$D/b/pipeline.log"))"

# ── B1-B4: CPU work alone is bounded; the side file is real progress ────────
# B1: an endless loop with no output (a test that never returns). Window 3 s,
# CPU work may carry the run for 5 s after the last real progress: stopped, and
# the record names the CPU-only rule and its row.
D=$(case_dir b1 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1 run_build.verify.suite_stall_cpu_only_s=5
run_suite "$D" b1.txt NPM_MODE=loop
[ "$(exit_of "$D/b/b1.txt")" = 124 ] && grep -qE '^HARNESS_STALL: no result line for [0-9]+s; CPU-only progress is allowed for 5s \(row run_build\.verify\.suite_stall_cpu_only_s\)' "$D/b/b1.txt" \
  && ok || bad "B1: an endless CPU loop with no output must be stopped at suite_stall_cpu_only_s (got '$(exit_of "$D/b/b1.txt")': $(grep HARNESS_STALL "$D/b/b1.txt"))"
# B2: the same CPU work for 9 s, with one side-file line a second: the run goes
# past the 4 s CPU-only bound to its own exit 0, and the lines are the count.
D=$(case_dir b2 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1 run_build.verify.suite_stall_cpu_only_s=4
run_suite "$D" b2.txt NPM_MODE=busy-side
[ "$(exit_of "$D/b/b2.txt")" = 0 ] && grep -qE 'SUITE-PROGRESS prepr files=[1-9][0-9]*/unknown .* outcome=done' "$D/b/pipeline.log" \
  && ok || bad "B2: a silent CPU-heavy run that writes side-file lines must run past cpu_only_s and end 0 (got '$(exit_of "$D/b/b2.txt")': $(grep SUITE-PROGRESS "$D/b/pipeline.log"))"
# B3: side-file lines alone (no CPU counted, no output) keep a run alive.
D=$(case_dir b3 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=0
run_suite "$D" b3.txt NPM_MODE=idle-side
[ "$(exit_of "$D/b/b3.txt")" = 0 ] && grep -qF 'files=18/unknown' "$D/b/pipeline.log" \
  && ok || bad "B3: side-file lines alone must keep the run alive and be the count (got '$(exit_of "$D/b/b3.txt")': $(grep SUITE-PROGRESS "$D/b/pipeline.log"))"
# B4: lines that the side file had before the run are not progress.
D=$(case_dir b4 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1
printf 'done old/a.test.ts\ndone old/b.test.ts\n' > "$D/b/b4.txt.progress"
run_suite "$D" b4.txt NPM_MODE=silent-idle
[ "$(exit_of "$D/b/b4.txt")" = 124 ] && grep -q '^HARNESS_STALL: no progress .* 0 completed' "$D/b/b4.txt" \
  && ok || bad "B4: a side file with lines of an earlier run must give no progress (got '$(exit_of "$D/b/b4.txt")': $(grep HARNESS_STALL "$D/b/b4.txt"))"
# B5: ps shows no row: CPU work is not counted, and pipeline.log says so.
mkdir -p "$T/nops"; printf '#!/bin/bash\nexit 0\n' > "$T/nops/ps"; chmod +x "$T/nops/ps"
D=$(case_dir b5 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1
run_suite "$D" b5.txt NPM_MODE=silent-busy PATH="$T/nops:$T/fakebin:$PATH"
[ "$(exit_of "$D/b/b5.txt")" = 124 ] && grep -qF 'SUITE-PROGRESS prepr watch unavailable for CPU' "$D/b/pipeline.log" \
  && ok || bad "B5: with no ps rows CPU work must not count and pipeline.log must say so (got '$(exit_of "$D/b/b5.txt")': $(grep SUITE-PROGRESS "$D/b/pipeline.log"))"
# K6-K7: the CPU-only row: fallback, the project row first, the two seed rows.
[ "$(k_eval '' 'sgp_int suite_stall_cpu_only_s 0 86400 1800')" = 1800 ] \
  && [ "$(k_eval $'run_build.verify.suite_stall_cpu_only_s=1800\nrun_build.verify.suite_stall_cpu_only_s.project-6-os=7200' 'PROJECT=project-6-os; sgp_int suite_stall_cpu_only_s 0 86400 1800')" = 7200 ] \
  && ok || bad "K6: suite_stall_cpu_only_s reads fallback 1800, and the project-6-os row before the global row"
if grep -qF "('run_build.verify.suite_stall_cpu_only_s','1800'," "$SEED" && grep -qF "('run_build.verify.suite_stall_cpu_only_s.project-6-os','7200'," "$SEED"; then ok
else bad "K7: the seed must carry suite_stall_cpu_only_s=1800 and the project-6-os row 7200"; fi

# ── A6: a selected run counts what was not run ──────────────────────────────
# The block's selector seam: TEST_SELECT=1 with a fake bin/lib/test-select.sh
# that names 5 files.
D=$(case_dir a6 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1
mkdir -p "$T/h6/bin/lib"; scratch_install_closure bin/lib/suite-progress.sh "$T/h6" >/dev/null 2>&1
printf '#!/bin/bash\nprintf "%%s\\n" src/f1.test.ts src/f2.test.ts src/f3.test.ts src/f4.test.ts src/f5.test.ts\n' > "$T/h6/bin/lib/test-select.sh"
chmod +x "$T/h6/bin/lib/test-select.sh"
run_suite "$D" a6.txt NPM_MODE=stall3 TEST_SELECT=1 HARNESS="$T/h6"
ST=$(grep '^HARNESS_STALL:' "$D/b/a6.txt" | tail -1)
case "$ST" in *"3 completed, 2 not run"*) ok ;; *) bad "A6: 5 files named and 3 done must read '3 completed, 2 not run' (got: $ST / $(head -1 "$D/b/a6.txt"))" ;; esac

# ── A7: with the CPU row at 0 only result lines count ───────────────────────
D=$(case_dir a7 npm); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=0
run_suite "$D" a7.txt NPM_MODE=silent-busy
[ "$(exit_of "$D/b/a7.txt")" = 124 ] && grep -q '^HARNESS_STALL: .* 0 completed' "$D/b/a7.txt" \
  && ok || bad "A7: suite_stall_cpu_s=0 must stop a silent run (got '$(exit_of "$D/b/a7.txt")')"
# A red suite keeps its own exit code and writes no stall.
D=$(case_dir a8 npm); knobs "$D" run_build.verify.suite_stall_s=3
run_suite "$D" a8.txt NPM_MODE=red
if [ "$(exit_of "$D/b/a8.txt")" = 1 ] && ! grep -q '^HARNESS_STALL:' "$D/b/a8.txt"; then ok; else bad "A8: a red suite must end HARNESS_EXIT: 1 with no stall line (got '$(exit_of "$D/b/a8.txt")')"; fi
grep -qF 'files=2/unknown' "$D/b/pipeline.log" && ok || bad "A8: a failed-file line counts as a completed file (got: $(grep SUITE-PROGRESS "$D/b/pipeline.log"))"

# ── G1-G2: the impact gate arm ──────────────────────────────────────────────
D=$(case_dir g1 impact); knobs "$D" run_build.verify.suite_stall_s=4 run_build.verify.suite_stall_cpu_s=0
run_suite "$D" g1.txt GATE_MODE=moving
[ "$(exit_of "$D/b/g1.txt")" = 0 ] && ok || bad "G1: a gate that prints a done line every 0.5 s for 10 s with a 4 s window must end HARNESS_EXIT: 0 (got '$(exit_of "$D/b/g1.txt")')"
D=$(case_dir g2 impact); knobs "$D" run_build.verify.suite_stall_s=3 run_build.verify.suite_stall_cpu_s=1
run_suite "$D" g2.txt GATE_MODE=stall
[ "$(exit_of "$D/b/g2.txt")" = could-not-run ] && ok || bad "G2: a stalled gate must end HARNESS_EXIT: could-not-run (got '$(exit_of "$D/b/g2.txt")')"
grep -q '^impact-gate: STALLED' "$D/b/g2.txt" && grep -q '^  tests/s2-test.sh rc=0' "$D/b/g2.txt" \
  && ok || bad "G2: the record must say STALLED and list the suites that completed"
ST=$(grep '^HARNESS_STALL:' "$D/b/g2.txt" | tail -1)
case "$ST" in *"2 completed, 2 not run"*"impact-gate: done tests/s2-test.sh rc=0"*) ok ;; *) bad "G2: HARNESS_STALL must say '2 completed, 2 not run' and carry the last done line (got: $ST)" ;; esac
grep -qF 'stopped for no progress' "$D/b/impact-gate-prepr.md" && ok || bad "G2: the gate table must say the gate was stopped for no progress"

# ── R1-R4: the rule text ────────────────────────────────────────────────────
HEAD_LINE='## Progress, not the clock (BH-11582)'
grep -qF 'Progress, not the clock' "$DIR/rules/CLAUDE.md" && grep -qxF "$HEAD_LINE" "$DIR/rules/CLAUDE.md" \
  && ok || bad "R1: rules/CLAUDE.md has no heading '$HEAD_LINE'"
TOPIC=$(ls "$DIR"/rules/topics/*-progress-not-clock.md 2>/dev/null | head -1)
LAW=$(ls "$DIR"/prompts/iron-laws.d/*-progress-not-clock.md 2>/dev/null | head -1)
S1='No fixed time limit stops work that follows its plan.'
S2='Work continues while it shows progress and stops only when progress stops.'
S3='Spend is limited by how much work starts, not by a kill in the middle.'
for f in "$TOPIC" "$LAW"; do
  if [ -n "$f" ] && grep -qF "$S1" "$f" && grep -qF "$S2" "$f" && grep -qF "$S3" "$f"; then ok
  else bad "R2: ${f:-the topic or law file} must carry the three sentences of the rule"; fi
done
LINE1=$(head -1 "${LAW:-/dev/null}" 2>/dev/null)
case " ${LINE1#stages:} " in *" plan "*) ok ;; *) bad "R3: the law's stages line must name plan (got: $LINE1)" ;; esac
case " ${LINE1#stages:} " in *" execute "*) ok ;; *) bad "R3: the law's stages line must name execute (got: $LINE1)" ;; esac
case " ${LINE1#stages:} " in *" review "*) ok ;; *) bad "R3: the law's stages line must name review (got: $LINE1)" ;; esac
# The real composer hands the law to each of the three stages.
if [ -r "$DIR/bin/lib/stage-iron-laws.sh" ] && [ -n "$LAW" ]; then
  for st in plan execute review; do
    TXT=$( . "$DIR/bin/lib/stage-iron-laws.sh"; sil_text "$st" "$DIR/prompts/iron-laws.d" )
    case "$TXT" in *"$S1"*) ok ;; *) bad "R3: sil_text $st does not carry the rule" ;; esac
  done
else bad "R3: bin/lib/stage-iron-laws.sh or the law file is missing"; fi
jq -e --arg h "$HEAD_LINE" '[.. | strings] | index($h) != null' "$DIR/catalog/prompt-markers.json" >/dev/null 2>&1 \
  && ok || bad "R4: catalog/prompt-markers.json does not list '$HEAD_LINE'"

echo "suite-progress.bh-11582: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
