#!/bin/bash
# tests/gate-run-row.bh-11674-test.sh — BH-11674: one GATE_RUN stage event per
# builder gate run (owner comment 7529350093 on #11583, item 3: "One row per gate
# run (project, key, files completed, files total, seconds, outcome) for the
# console").
#
# THE FEATURE UNDER TEST (bin/lib/rb/gates.sh, `# >>> harness suite run` block):
# gate_run_row <phase> <rc> <outfile> posts ONE `LIVE gate GATE_RUN` event with
# the detail `phase=<p> files=<done>/<total> secs=<s> outcome=<o> rc=<rc>`.
# HARNESS_SUITE_RUN and HARNESS_IMPACT_GATE_RUN call it after every
# HARNESS_EXIT line they write. Project and key are the job's own columns.
#
#   G1-G6  the outcome table, on the function: 0 green; could-not-run;
#          no-test-script no-suite; 1, 124 and 00 red; the last HARNESS_EXIT
#          line wins over the rc argument; no record and no rc is unknown
#   G7     no JOB_ID: 0 events and rc 0; a job_event that fails: rc 0
#   G8     the detail parses back into phase, done, total, secs, outcome
#   D1-D5  DRIVEN through HARNESS_SUITE_RUN (the production entry point) with a
#          fake bin/test-impact-gate.sh, a fake npm and a recording job_event:
#          green, red, a runner that cannot start (125, could-not-run), no test
#          script (no-suite, and a stale SGP_DONE from an earlier run is not
#          reported), the npm arm red. Exactly 1 event per run.
#   G9     every HARNESS_EXIT write in the two runners has a gate_run_row call
#
# 0 network, 0 vendor calls: LIVE is the real function from gates.sh and
# job_event is a fake that writes its arguments to a file.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/gate-run-row.bh-11674-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh") || { echo "FAIL: rb_all could not flatten the pipeline"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset TEST_SELECT_EFFECTIVE REPAIR_SELECT_EFFECTIVE JOB_ID

GATES="$DIR/bin/lib/rb/gates.sh"
awk -v b="# >>> harness suite run" -v e="# <<< harness suite run" 'index($0,b)==1{f=1;next} index($0,e)==1{exit} f' "$RB_ALL" > "$T/suite-run.sh"
[ -s "$T/suite-run.sh" ] && ok || { bad "could not extract the '# >>> harness suite run' block"; exit 1; }
# The real LIVE, cut from gates.sh: the transport the row rides on.
awk '/^LIVE\(\) \{/{f=1} f{print} f && /^\}/{exit}' "$GATES" > "$T/live.sh"
grep -q 'job_event' "$T/live.sh" && ok || { bad "could not cut LIVE from bin/lib/rb/gates.sh"; exit 1; }
mkdir -p "$T/h" "$T/fakebin"
scratch_install_closure bin/lib/suite-progress.sh "$T/h" >/dev/null 2>&1
[ -r "$T/h/bin/lib/suite-progress.sh" ] && ok || { bad "suite-progress.sh did not install"; exit 1; }

# ── G1-G8: the function ─────────────────────────────────────────────────────
# fn <JOB_ID> <job_event-rc> <phase> <rc> <outfile-lines> — one gate_run_row
# call; the events land in $T/ev.txt, one line per job_event call.
fn() {
  local jid="$1" jrc="$2" ph="$3" rc="$4"
  printf '%s' "$5" > "$T/fn-out.txt"
  : > "$T/ev.txt"
  ( export EV="$T/ev.txt" JRC="$jrc"
    [ -n "$jid" ] && export JOB_ID="$jid"
    bash -c 'set -uo pipefail
      STAMP() { echo TS; }
      job_event() { printf "%s|%s|%s|%s\n" "$1" "$2" "$3" "$4" >> "$EV"; return "$JRC"; }
      . "$1"; . "$2"
      SGP_DONE=7 SGP_TOTAL=9 SGP_SECS=42
      gate_run_row "$3" "$4" "$5"; echo "rc=$?"' _ "$T/suite-run.sh" "$T/live.sh" "$ph" "$rc" "$T/fn-out.txt" )
}
outcome_of() { sed -n 's/.*outcome=\([^ ]*\).*/\1/p' "$T/ev.txt" | tail -1; }
evs() { grep -c . "$T/ev.txt"; }

R=$(fn job-1 0 prepr 0 $'HARNESS_EXIT: 0\n')
[ "$R" = rc=0 ] && [ "$(evs)" = 1 ] && [ "$(outcome_of)" = green ] && ok || bad "G1: rc 0 must write 1 event, outcome=green (got $R, $(cat "$T/ev.txt"))"
grep -q '^job-1|gate|GATE_RUN|' "$T/ev.txt" && ok || bad "G1: the event must be job JOB_ID, stage gate, verdict GATE_RUN (got $(cat "$T/ev.txt"))"
fn job-1 0 prepr could-not-run $'HARNESS_EXIT: could-not-run\n' >/dev/null
[ "$(evs)" = 1 ] && [ "$(outcome_of)" = could-not-run ] && ok || bad "G2: could-not-run must be outcome=could-not-run (got $(cat "$T/ev.txt"))"
fn job-1 0 prepr "" $'HARNESS_EXIT: could-not-run: node_modules\n' >/dev/null
[ "$(outcome_of)" = could-not-run ] && grep -q 'rc=could-not-run:_node_modules$' "$T/ev.txt" && ok || bad "G2b: a could-not-run with a reason must be could-not-run, with no space in rc (got $(cat "$T/ev.txt"))"
fn job-1 0 head 0 $'HARNESS_EXIT: no-test-script\n' >/dev/null
[ "$(evs)" = 1 ] && [ "$(outcome_of)" = no-suite ] && ok || bad "G3: no-test-script must be outcome=no-suite (got $(cat "$T/ev.txt"))"
for r in 1 124 2 00; do
  fn job-1 0 fix "$r" "HARNESS_EXIT: $r"$'\n' >/dev/null
  [ "$(outcome_of)" = red ] && grep -q "rc=$r\$" "$T/ev.txt" && ok || bad "G4: rc $r must be outcome=red rc=$r (got $(cat "$T/ev.txt"))"
done
fn job-1 0 prepr 0 $'HARNESS_EXIT: 0\nHARNESS_EXIT: could-not-run\n' >/dev/null
[ "$(outcome_of)" = could-not-run ] && ok || bad "G5: the last HARNESS_EXIT line must win over rc 0 (got $(cat "$T/ev.txt"))"
fn job-1 0 prepr "" "" >/dev/null
[ "$(outcome_of)" = unknown ] && grep -q 'rc=?$' "$T/ev.txt" && ok || bad "G6: no HARNESS_EXIT line and no rc must be outcome=unknown rc=?, never red or green (got $(cat "$T/ev.txt"))"
R=$(fn "" 0 prepr 0 $'HARNESS_EXIT: 0\n')
[ "$R" = rc=0 ] && [ "$(evs)" = 0 ] && ok || bad "G7: no JOB_ID must write 0 events, rc 0 (got $R, $(evs) events)"
R=$(fn job-1 7 prepr 0 $'HARNESS_EXIT: 0\n')
[ "$R" = rc=0 ] && ok || bad "G7: a failing job_event must still return 0 (got $R)"
fn job-1 0 prepr 1 $'HARNESS_EXIT: 1\n' >/dev/null
DET=$(cut -d'|' -f4 "$T/ev.txt")
P=$(sed -n 's/^phase=\([^ ]*\) files=\([^/ ]*\)\/\([^ ]*\) secs=\([^ ]*\) outcome=\([^ ]*\) rc=\([^ ]*\)$/\1 \2 \3 \4 \5 \6/p' <<<"$DET")
[ "$P" = "prepr 7 9 42 red 1" ] && ok || bad "G8: the detail must parse back to 'prepr 7 9 42 red 1' (got '$P' from '$DET')"

# ── D1-D5: driven through HARNESS_SUITE_RUN ─────────────────────────────────
cat > "$T/fakebin/npm" <<'EOF'
#!/bin/bash
[ "${1:-}" = run ] || exit 0
echo " ✓ src/f1.test.ts (3 tests) 5ms"; echo " ❯ src/f2.test.ts (2 tests | 1 failed) 9ms"; exit 1
EOF
chmod +x "$T/fakebin/npm"
# case_dir <name> <npm|impact|none> — a checkout with one suite shape.
case_dir() {
  local d="$T/c-$1"
  mkdir -p "$d/wt/bin" "$d/b"
  case "$2" in
    npm) echo '{"scripts":{"test":"vitest run"}}' > "$d/wt/package.json" ;;
    impact)
      cat > "$d/wt/bin/test-impact-gate.sh" <<'EOF'
#!/bin/bash
echo "impact-gate: running up to 3 of 3 selected suites (cap 80)"
echo "impact-gate: done tests/s1-test.sh rc=0"
echo "impact-gate: done tests/s2-test.sh rc=0"
echo "impact-gate: done tests/s3-test.sh rc=${GATE_RC:-0}"
exit "${GATE_RC:-0}"
EOF
      chmod +x "$d/wt/bin/test-impact-gate.sh"
      # TEST-CHANGE (BH-11957): the gate and the rules pack run from $HARNESS/bin, never from the checkout, so the stub is installed there too.
      cp "$d/wt/bin/test-impact-gate.sh" "$T/h/bin/" ;;
  esac
  : > "$d/settings"; : > "$d/ev.txt"
  echo "$d"
}
# run_suite <dir> <outfile> [VAR=value ...] — HARNESS_SUITE_RUN in <dir>/wt, JOB_ID set.
run_suite() {
  local d="$1" out="$2"; shift 2
  : >> "$d/b/pipeline.log"
  ( cd "$d/wt" || exit 99
    export HARNESS="$T/h" PROJECT=p KEY=BH-1 BUILD="$d/b" BASE=main TEST_SELECT=0 CASE_DIR="$d" PATH="$T/fakebin:$PATH" JOB_ID=job-d EV="$d/ev.txt"
    for kv in "$@"; do export "${kv?}"; done
    bash -c 'set -uo pipefail
      STAMP() { echo TS; }
      setting_get() { local v; v=$(grep -m1 "^$1=" "$CASE_DIR/settings") || return 2; printf "%s" "${v#*=}"; }
      job_event() { printf "%s|%s|%s|%s\n" "$1" "$2" "$3" "$4" >> "$EV"; return 0; }
      . "$1"; . "$2"
      [ -n "${PRE_SGP_DONE:-}" ] && SGP_DONE="$PRE_SGP_DONE" SGP_TOTAL="$PRE_SGP_DONE" SGP_SECS="$PRE_SGP_DONE"
      HARNESS_SUITE_RUN "$3" prepr' _ "$T/suite-run.sh" "$T/live.sh" "$out" ) > "$d/run.out" 2>&1
}
gate_evs() { grep -c '|gate|GATE_RUN|' "$1/ev.txt"; }
gate_det() { grep '|gate|GATE_RUN|' "$1/ev.txt" | tail -1 | cut -d'|' -f4; }

D=$(case_dir d1 impact); run_suite "$D" d1.txt GATE_RC=0
[ "$(gate_evs "$D")" = 1 ] && ok || bad "D1: a green impact gate run must write exactly 1 GATE_RUN event (got $(gate_evs "$D"): $(cat "$D/ev.txt"); run: $(tail -3 "$D/run.out" | tr '\n' '|'))"
case "$(gate_det "$D")" in "phase=prepr files=3/3 secs="*" outcome=green rc=0") ok ;; *) bad "D1: want phase=prepr files=3/3 secs=<n> outcome=green rc=0 (got '$(gate_det "$D")')" ;; esac
D=$(case_dir d2 impact); run_suite "$D" d2.txt GATE_RC=1
[ "$(gate_evs "$D")" = 1 ] && case "$(gate_det "$D")" in *" outcome=red rc=1") true ;; *) false ;; esac && ok || bad "D2: a red gate must write 1 event outcome=red rc=1 (got '$(gate_det "$D")')"
D=$(case_dir d3 impact); run_suite "$D" d3.txt GATE_RC=125
[ "$(gate_evs "$D")" = 1 ] && case "$(gate_det "$D")" in *" outcome=could-not-run rc=could-not-run") true ;; *) false ;; esac && ok || bad "D3: a gate that cannot start must write 1 event outcome=could-not-run (got '$(gate_det "$D")')"
D=$(case_dir d4 none); run_suite "$D" d4.txt PRE_SGP_DONE=55
[ "$(gate_evs "$D")" = 1 ] && [ "$(gate_det "$D")" = "phase=prepr files=?/? secs=? outcome=no-suite rc=no-test-script" ] && ok \
  || bad "D4: no test script must write 1 event 'files=?/? secs=? outcome=no-suite' (a value of an earlier run is never reported) (got '$(gate_det "$D")')"
D=$(case_dir d5 npm); run_suite "$D" d5.txt
[ "$(gate_evs "$D")" = 1 ] && case "$(gate_det "$D")" in "phase=prepr files="*" outcome=red rc=1") true ;; *) false ;; esac && ok || bad "D5: a red npm suite must write 1 event outcome=red rc=1 (got '$(gate_det "$D")'; record: $(tail -3 "$D/b/d5.txt" | tr '\n' '|'))"

# ── G9: every HARNESS_EXIT write in the runners has its row ─────────────────
body_of() { awk -v f="$1() {" 'index($0,f)==1{p=1} p{print} p && /^\}/{exit}' "$T/suite-run.sh"; }
for fnn in HARNESS_SUITE_RUN HARNESS_IMPACT_GATE_RUN; do
  B=$(body_of "$fnn")
  [ -n "$B" ] || { bad "G9: $fnn not found in the block"; continue; }
  NX=$(grep -c 'echo "HARNESS_EXIT:' <<<"$B"); NR=$(grep -c 'gate_run_row ' <<<"$B")
  [ "$NX" -ge 1 ] && [ "$NR" -ge "$NX" ] && ok || bad "G9: $fnn writes $NX HARNESS_EXIT line(s) and calls gate_run_row $NR time(s)"
  grep -q 'SGP_DONE=; SGP_TOTAL=; SGP_SECS=' <<<"$B" && ok || bad "G9: $fnn must reset SGP_DONE, SGP_TOTAL and SGP_SECS at its start"
done

echo "gate-run-row.bh-11674: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
