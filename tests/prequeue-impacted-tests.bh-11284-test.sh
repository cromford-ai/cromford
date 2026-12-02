#!/bin/bash
# tests/prequeue-impacted-tests.bh-11284-test.sh — BH-11284 item 1: the
# pre-queue gate runs the PR's impacted suites the suite ledger cannot prove,
# plus the CI lint set, on PR head merged onto main, before the queue.
#
#   P1  an unverified impacted suite red on the merged tree: --run-cap rc 1,
#       --failed names it; the workflow verdict is red ... why=ledger-red
#   P2  the same PR with the fix: green, ran=2
#   P3  more unverified suites than the cap: none runs, run=over-cap, green
#   P4  a CI lint red: red, named; the lint runs over the cap too
#   P5  a suite the budget cuts (rc 124) stays unverified, not red
#   P6  hub: knob unset sends impact=ledger-run-12-480; knob 0 and a hub
#       script without --run-cap send impact=ledger (today's argv)
#   P7  a (head, main) pair already green proceeds with no dispatch
#   P8  the workflow takes ledger-run-3-60 and refuses ledger-run-x and
#       ledger-run-1234-1 (bad-impact, no fetch)
#
# The REAL bin/prequeue-ledger.sh in a committed scratch repo; stub gate,
# helper, invariants runner and bin/test-suite-run.sh. The workflow's verdict
# step is extracted with PyYAML and run as the runner runs it. 0 network calls.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/prequeue-impacted-tests.bh-11284-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
WF="$DIR/.github/workflows/prequeue-gate.yml"
NOW=2026-12-01T00:00:00Z
PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }
finish() { echo "prequeue-impacted-tests.bh-11284: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit; }
has() { case "$1" in *"$2"*) return 0 ;; *) return 1 ;; esac; }

if ! command -v jq > /dev/null 2>&1 || ! command -v git > /dev/null 2>&1 || ! command -v flock > /dev/null 2>&1; then
  echo "prequeue-impacted-tests.bh-11284: SKIPPED — needs git, jq and flock"; finish
fi
unset SUITE_LEDGER_TOKEN SUITE_LEDGER_TOKEN_FD MC_PREQUEUE_IMPACTED_TESTS MC_PREQUEUE_IMPACTED_TESTS_CAP \
  MC_PREQUEUE_IMPACTED_TESTS_BUDGET_S MC_PREQUEUE_IMPACT_LEDGER MC_PREQUEUE_GATE

# ── the scratch tree: the real script, stub helpers ─────────────────────────
SG="$T/sg"; mkdir -p "$SG/bin" "$SG/tests" "$SG/catalog"
scratch_install_closure bin/prequeue-ledger.sh "$SG" > /dev/null || bad "setup: install bin/prequeue-ledger.sh"
# The plan runner lists STUB_LIST (default: a and b).
cat > "$SG/bin/test-impact-gate.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$MARK_DIR/gate.argv"
l=""
while [ $# -gt 0 ]; do case "$1" in --list) l=$2; shift ;; esac; shift; done
[ -n "$l" ] && printf '%s\n' ${STUB_LIST:-tests/a-test.sh tests/b-test.sh} > "$l"
exit 0
SH
# The ledger knows nothing: every suite is unverified.
cat > "$SG/bin/suite-reuse.sh" <<'SH'
#!/bin/bash
shift
while [ $# -gt 0 ]; do
  case "$1" in --suites) in=$2; shift ;; --run) run=$2; shift ;; --reused) re=$2; shift ;; --fingerprints) fp=$2; shift ;;
    --reds) reds=$2; shift ;; *) shift ;; esac
  shift
done
cp "$in" "$run"; : > "$re"; : > "$fp"; [ -n "${reds:-}" ] && : > "$reds"
echo "suite-reuse: ran $(grep -c . "$in") reused 0"
exit 0
SH
# One suite per call: rc 1 for a name in STUB_FAIL, rc 124 for STUB_CUT.
cat > "$SG/bin/test-suite-run.sh" <<'SH'
#!/bin/bash
[ "$1" = --only-file ] || exit 9
s=$(head -n1 "$2")
printf '%s\n' "$s" >> "$MARK_DIR/ran"
case ",${STUB_CUT:-}," in *",$s,"*) exit 124 ;; esac
case ",${STUB_FAIL:-}," in *",$s,"*) exit 1 ;; esac
exit 0
SH
cat > "$SG/bin/prequeue-invariants.sh" <<'SH'
#!/bin/bash
while [ $# -gt 0 ]; do case "$1" in --out) o=$2; shift ;; esac; shift; done
mkdir -p "$o/fail"; : > "$o/timings.tsv"; : > "$o/suites.txt"; : > "$o/failed.txt"
echo "prequeue-invariants: total 1 ran, 0 red"; exit 0
SH
printf 'inv1\tsuite\ttests/inv1.sh\t5\tx\n' > "$SG/catalog/prequeue-invariants.tsv"
printf '# the CI lint set\ntests/lint1-test.sh\n' > "$SG/catalog/prequeue-ci-lints.txt"
printf 'tests/lint1-test.sh\n' > "$T/lints"
chmod +x "$SG"/bin/*.sh
G() { GIT_COMMITTER_DATE="$NOW" GIT_AUTHOR_DATE="$NOW" git -C "$SG" -c user.email=t@example.com -c user.name=t "$@"; }
G init -q && G add -A && G commit -qm base && echo y > "$SG/y.txt" && G add -A && G commit -qm head || bad "setup: seed"
SM=$(git -C "$SG" rev-parse HEAD~1); SH_=$(git -C "$SG" rev-parse HEAD)

# pl <tag> [flags…] — the script in SG, base main, env from the caller.
pl() {
  local tag="$1"; shift
  mkdir -p "$T/m-$tag"
  ( cd "$SG" && MARK_DIR="$T/m-$tag" HARNESS_TEST_SANDBOX=1 bash bin/prequeue-ledger.sh --base "$SM" --head HEAD \
      --failed "$T/$tag.failed" --summary "$T/$tag.sum" "$@" ) > "$T/$tag.out" 2>&1
  PRC=$?
}
sum() { cat "$T/$1.sum" 2>/dev/null; }
ran() { paste -sd, "$T/m-$1/ran" 2>/dev/null; }

# ── P1-P5: bin/prequeue-ledger.sh --run-cap ─────────────────────────────────
STUB_FAIL=tests/b-test.sh pl p1 --run-cap 12 --run-budget-s 480 --lints "$T/lints"
{ [ "$PRC" = 1 ] && [ "$(cat "$T/p1.failed" 2>/dev/null)" = tests/b-test.sh ] && has "$(sum p1)" "red=1" \
  && has "$(sum p1)" "ran=3 run=on lints=1" && [ "$(ran p1)" = tests/lint1-test.sh,tests/a-test.sh,tests/b-test.sh ]; } \
  && ok "P1 an unverified impacted suite red on the merged tree: rc 1, --failed names it" \
  || bad "P1 rc=$PRC failed '$(cat "$T/p1.failed" 2>/dev/null)' sum '$(sum p1)' ran '$(ran p1)' out: $(tail -4 "$T/p1.out")"

pl p2 --run-cap 12 --run-budget-s 480 --lints "$T/lints"
{ [ "$PRC" = 0 ] && [ ! -s "$T/p2.failed" ] && has "$(sum p2)" "selected=2 green=2 red=0 unverified=0" && has "$(sum p2)" "ran=3 run=on"; } \
  && ok "P2 the fix: green, both suites proven, unverified=0" || bad "P2 rc=$PRC sum '$(sum p2)' out: $(tail -4 "$T/p2.out")"

STUB_LIST="tests/a-test.sh tests/b-test.sh tests/c-test.sh" STUB_FAIL=tests/b-test.sh pl p3 --run-cap 2 --run-budget-s 480 --lints "$T/lints"
{ [ "$PRC" = 0 ] && has "$(sum p3)" "unverified=3" && has "$(sum p3)" "run=over-cap" && [ "$(ran p3)" = tests/lint1-test.sh ]; } \
  && ok "P3 3 unverified over a cap of 2: no impacted suite runs (today's rule), the lint still runs" \
  || bad "P3 rc=$PRC sum '$(sum p3)' ran '$(ran p3)'"

STUB_LIST="tests/a-test.sh tests/b-test.sh tests/c-test.sh" STUB_FAIL=tests/lint1-test.sh pl p4 --run-cap 2 --run-budget-s 480 --lints "$T/lints"
{ [ "$PRC" = 1 ] && [ "$(cat "$T/p4.failed" 2>/dev/null)" = tests/lint1-test.sh ]; } \
  && ok "P4 a CI lint red: rc 1, named, also over the cap" || bad "P4 rc=$PRC failed '$(cat "$T/p4.failed" 2>/dev/null)' sum '$(sum p4)'"

STUB_CUT=tests/a-test.sh pl p5 --run-cap 12 --run-budget-s 480
{ [ "$PRC" = 0 ] && [ ! -s "$T/p5.failed" ] && has "$(sum p5)" "green=0 red=0 unverified=2" && [ "$(ran p5)" = tests/a-test.sh ]; } \
  && ok "P5 a suite the budget cuts stays unverified, and nothing runs after it" || bad "P5 rc=$PRC sum '$(sum p5)' ran '$(ran p5)'"

pl p5b
{ [ "$PRC" = 0 ] && [ ! -e "$T/m-p5b/ran" ] && has "$(sum p5b)" "unverified=2" && ! has "$(sum p5b)" "ran="; } \
  && ok "P5 no --run-cap: no suite runs, the summary line is today's" || bad "P5b rc=$PRC sum '$(sum p5b)'"

# ── P8 + P1 through the workflow's verdict step ─────────────────────────────
if ! python3 -c 'import yaml' 2>/dev/null; then
  [ -n "${CI:-}" ] && bad "PyYAML missing on a CI runner" || echo "  skip W: PyYAML missing on this dev machine"
else
  python3 - "$WF" "$T/w" > "$T/w.py.out" 2>&1 <<'PY'
import sys, os, yaml
wf = yaml.safe_load(open(sys.argv[1])); out = sys.argv[2]; os.makedirs(out, exist_ok=True)
steps = wf["jobs"]["gate"]["steps"]
open(out + "/run.sh", "w").write([s for s in steps if s.get("id") == "verdict"][0]["run"])
PY
  git init -q --bare "$SG.git" && git -C "$SG" push -q "$SG.git" "$SM:refs/heads/main" "$SH_:refs/pull/41/head" || bad "W setup: origin"
  dry() {
    local c="$1"; shift
    git clone -q "$SG.git" "$T/wd-$c" 2>/dev/null; git -C "$T/wd-$c" checkout -q "$SM" 2>/dev/null
    mkdir -p "$T/rt-$c" "$T/m-$c"; : > "$T/rt-$c/.suite-ledger"
    ( cd "$T/wd-$c" && env PQ_PR=41 PQ_HEAD="$SH_" PQ_MAIN="$SM" PQ_SUITES_IN="" PQ_INVARIANTS_IN="" PQ_LEARNED_IN="" PQ_TRACE_IN="" \
        RUNNER_TEMP="$T/rt-$c" MARK_DIR="$T/m-$c" "$@" bash "$T/w/run.sh" ) > "$T/out-$c" 2>&1
  }
  verdict() {
    awk '/^::stop-commands::/ { tok = substr($0, 18); off = 1; next }
         off && $0 == "::" tok "::" { off = 0; next }
         !off { print }' "$T/out-$1" | sed -n 's/^::notice title=prequeue-verdict:://p'
  }
  dry w1 PQ_IMPACT_IN=ledger-run-3-60 STUB_FAIL=tests/b-test.sh
  { [ "$(verdict w1)" = "red main=$SM head=$SH_ suites=tests/b-test.sh why=ledger-red" ] \
    && [ "$(paste -sd, "$T/m-w1/ran" 2>/dev/null)" = tests/lint1-test.sh,tests/a-test.sh,tests/b-test.sh ]; } \
    && ok "P1 workflow: impact=ledger-run-3-60 runs main's lint list and the unverified suites; red names the suite" \
    || bad "P1 workflow verdict '$(verdict w1)' ran '$(paste -sd, "$T/m-w1/ran" 2>/dev/null)' out: $(tail -6 "$T/out-w1")"
  W1P=$( mc_log() { :; }; . "$DIR/bin/lib/mc-prequeue.sh" >/dev/null 2>&1; pq_parse_verdict "$(verdict w1)" "$SH_" "$SM" )
  [ "$W1P" = "red tests/b-test.sh ledger-red" ] && ok "P1 pq_parse_verdict reads it: the prequeue-red hold names tests/b-test.sh" || bad "P1 parse '$W1P'"
  dry w2 PQ_IMPACT_IN=ledger-run-3-60
  [ "$(verdict w2)" = "green main=$SM head=$SH_ suites=" ] && ok "P2 workflow: the fixed PR is green" || bad "P2 workflow verdict '$(verdict w2)' out: $(tail -4 "$T/out-w2")"
  dry w3 PQ_IMPACT_IN=ledger
  { [ "$(verdict w3)" = "green main=$SM head=$SH_ suites=" ] && [ ! -e "$T/m-w3/ran" ]; } \
    && ok "P8 impact=ledger: today's rule, no suite runs" || bad "P8 ledger verdict '$(verdict w3)' ran '$(cat "$T/m-w3/ran" 2>/dev/null)'"
  for v in ledger-run-x ledger-run-1234-1 ledger-run-3 'ledger-run-3-60 '; do
    c="w8-${v// /_}"; dry "$c" PQ_IMPACT_IN="$v"
    [ "$(verdict "$c")" = "could-not-run main=$SM head=$SH_ suites= why=bad-impact" ] && [ ! -e "$T/m-$c/ran" ] \
      && ok "P8 impact '$v': bad-impact, nothing ran" || bad "P8 '$v' verdict '$(verdict "$c")'"
  done
fi

# ── P6, P7: the hub ─────────────────────────────────────────────────────────
PS_=example-org/demo-os; PH=$(printf 'a%.0s' $(seq 40)); M2=$(printf 'c%.0s' $(seq 40))
export PS_ PH M2 DIR
pq() {
  ( export MC_STATE_DIR="$T/pq-$1/state" GH_ARGV="$T/pq-$1/gh.argv" W="$T/pq-$1" MC_H="${PQ_H:-$T/pq-$1/h}"
    mkdir -p "$MC_STATE_DIR" "$W/bin" "$T/pq-$1/h/locks"
    printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$GH_ARGV"\n' > "$W/bin/gh"; chmod +x "$W/bin/gh"
    PATH="$W/bin:$PATH"
    mc_rest_var() { printf -v "$1" '{}'; return 0; }
    mc_log() { printf '%s\n' "$*" >> "$W/log"; }; mc_use_token() { :; }; mc_safe_name() { printf '%s' "${1//[^A-Za-z0-9._-]/_}"; }
    . "$DIR/bin/lib/mc-prequeue.sh" >/dev/null 2>&1 || exit 9
    eval "$2" ) > "$T/pq-$1.out" 2>&1
}
HR="$T/hr"; mkdir -p "$HR/bin" "$HR/locks"; cp "$DIR/bin/prequeue-ledger.sh" "$HR/bin/"
HO="$T/ho"; mkdir -p "$HO/bin" "$HO/locks"; : > "$HO/bin/prequeue-ledger.sh"
PQ_H="$HR" pq p6a 'pq_impact_args'
[ "$(cat "$T/pq-p6a.out")" = "-f impact=ledger-run-12-480" ] && ok "P6 knob unset: -f impact=ledger-run-12-480" || bad "P6a got '$(cat "$T/pq-p6a.out")'"
PQ_H="$HR" MC_PREQUEUE_IMPACTED_TESTS=0 pq p6b 'pq_impact_args'
[ "$(cat "$T/pq-p6b.out")" = "-f impact=ledger" ] && ok "P6 knob 0: -f impact=ledger, today's argv" || bad "P6b got '$(cat "$T/pq-p6b.out")'"
PQ_H="$HO" pq p6c 'pq_impact_args'
[ "$(cat "$T/pq-p6c.out")" = "-f impact=ledger" ] && ok "P6 a hub script without --run-cap: -f impact=ledger" || bad "P6c got '$(cat "$T/pq-p6c.out")'"
PQ_H="$HR" MC_PREQUEUE_IMPACTED_TESTS_CAP=5 MC_PREQUEUE_IMPACTED_TESTS_BUDGET_S=300 pq p6d 'pq_impact_args'
[ "$(cat "$T/pq-p6d.out")" = "-f impact=ledger-run-5-300" ] && ok "P6 the cap and budget knobs reach the word" || bad "P6d got '$(cat "$T/pq-p6d.out")'"
PQ_H="$HR" MC_PREQUEUE_IMPACT_LEDGER=0 pq p6e 'pq_impact_args; echo "rc=$?"'
[ "$(cat "$T/pq-p6e.out")" = rc=0 ] && ok "P6 the ledger knob 0: nothing, as before" || bad "P6e got '$(cat "$T/pq-p6e.out")'"
for k in MC_PREQUEUE_IMPACTED_TESTS MC_PREQUEUE_IMPACTED_TESTS_CAP MC_PREQUEUE_IMPACTED_TESTS_BUDGET_S; do
  KF="$DIR/catalog/lanes.d/merge-conductor.knobs.d/$k.json"
  [ "$(jq -r '.read_in' "$KF" 2>/dev/null)" = bin/lib/mc-prequeue.d/impact-ledger.sh ] && ok "P6 $k is registered" || bad "P6 $k fragment: $(cat "$KF" 2>/dev/null)"
done
# P7: a green (PR, head, main) entry; the gate reads it and dispatches nothing.
PQ_H="$HR" pq p7 '
  gh_rest() { case "$2" in */commits/main) printf "{\"sha\":\"%s\"}" "$M2" ;; */actions/workflows/*) printf "{}" ;; *) return 44 ;; esac; }
  mc_rest_var() { local _v=$1; shift; printf -v "$_v" "%s" "$("$@")"; }
  pq_status_gate() { :; }; pq_hotfix_skip() { return 1; }
  pq_cache_put "$(pq_key "$PS_" 7 "$PH" "$M2")" green 1 99 ""
  pq_gate "$PS_" 7 "https://github.com/$PS_/pull/7" "$PH" main'
{ [ "$(tail -n1 "$T/pq-p7.out")" = proceed ] && [ ! -s "$T/pq-p7/gh.argv" ]; } \
  && ok "P7 a (head, main) pair already green: proceed, no dispatch" || bad "P7 out '$(cat "$T/pq-p7.out")' gh '$(cat "$T/pq-p7/gh.argv" 2>/dev/null)'"

finish
