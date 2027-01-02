#!/bin/bash
# tests/lead-review-ci-local-log.bh-12121-test.sh — BH-12121: a red ci-local in
# the lead review leaves its output beside the report, and the report names it.
# The ci-local block is cut from bin/lead-review.sh between its markers and run
# with the real bin/lib/ci-local-verify.sh.
#
#   L1  red with a 500-line step log: <report stem>.ci-local.log has the step's
#       last lines, also a FAIL line that findings.txt does not have; the report
#       names that file; still BLOCK, no agent call
#   L2  cl_keep_log: which step logs are kept, how many lines, the knob
#   L3  the log cannot be written: `not kept`, still BLOCK, no temp file
#   L4  clean, could-not-run and knob-off runs leave no log
#   L5  the real bin/ci-local.sh on a one-step workflow
#   L6  LEAD_REVIEW_EPHEMERAL=1: the line says the disk goes with the machine
#   M1  a block that names the path but keeps nothing fails L1's check
# hub-load: the block under test is the inline ci-local block of bin/lead-review.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset CI_LOCAL_GATE CI_LOCAL_BUDGET_S CI_LOCAL_LOG_LINES CL_BUDGET_CAP LEAD_REVIEW_EPHEMERAL HOST_SUITE
export GIT_AUTHOR_DATE="2026-12-31T12:00:00Z" GIT_COMMITTER_DATE="2026-12-31T12:00:00Z"
export TMPDIR="$T/tmp"; mkdir -p "$TMPDIR"
LR="$DIR/bin/lead-review.sh"

H="$T/h"; mkdir -p "$H/catalog/lanes.d"
scratch_install_closure bin/lib/ci-local-verify.sh "$H" >/dev/null || exit 1
scratch_install_closure bin/lib/lane-gate.sh "$H" >/dev/null || exit 1
cp -r "$DIR/catalog/lanes.d/_lib.ci-local.json" "$DIR/catalog/lanes.d/_lib.ci-local.knobs.d" "$H/catalog/lanes.d/"
# The one lib entry the knob reader needs, composed as bin/lanes-build.sh does.
jq -n --slurpfile l "$DIR/catalog/lanes.d/_lib.ci-local.json" --slurpfile k <(cat "$DIR/catalog/lanes.d/_lib.ci-local.knobs.d/"*.json) \
  '$l[0] | .libs[0].knobs += $k' > "$T/lanes.json" 2>"$T/lanes.err" \
  && [ -s "$T/lanes.json" ] && ok || bad "could not compose the lanes registry: $(head -3 "$T/lanes.err")"
export LANE_REGISTRY="$T/lanes.json"
LIB="$H/bin/lib/ci-local-verify.sh"

# The stub ci-local: rc from $C/rc. Red has two RED-able facts: the step log's
# first FAIL line (the one findings.txt has) and a later one that only the log has.
mkdir -p "$T/stub/bin"
cat > "$T/stub/bin/ci-local.sh" <<'SH'
#!/bin/bash
out=""
while [ $# -gt 0 ]; do [ "$1" = --out ] && out="$2"; shift; done
rc=$(cat "$C/rc")
: > "$out/findings.txt"
echo "ci-local: stub stdout"; echo "stub stderr" >&2
if [ "$rc" = 1 ]; then
  { for i in $(seq 1 500); do
      case "$i" in 5) echo "FAIL: the first one" ;; 450) echo "FAIL: the real cause" ;; *) echo "step line $i" ;; esac
    done; } > "$out/step-3.log"
  printf '3\tlint\tthe suite\tRED\t1\t9\n' > "$out/steps.tsv"
  echo "CI-LOCAL lint / the suite: FAIL: the first one" > "$out/findings.txt"
fi
exit "$rc"
SH
chmod +x "$T/stub/bin/ci-local.sh"

awk '/^  # >>> ci-local \(BH-6897\)/{f=1} f{print} /^  # <<< ci-local$/{exit}' "$LR" > "$T/block.sh"
grep -q 'cl_run ' "$T/block.sh" && ok || bad "setup: no ci-local block in bin/lead-review.sh"
# fn <block> <out> — the block as the body of review(), so its `return` leaves it.
fn() {
  { printf '%s\n' 'review() {' '  local H="$1" WT="$C/wt" repo=example-org/cromford harness_repo=example-org/cromford' \
      '  local sha=0123456789abcdef0123 base=main key=lr-9-fixture-0123456789ab pr=9 id=1 job=j1 RVLINE="" bfp=fp' \
      '  local report="$C/reports/$key.md" RP_STATE=clean CL_STATE="" CL_TAIL="" left DEADLINE=$((SECONDS + 3600))'
    cat "$1"
    printf '%s\n' '  echo "AGENT_REACHED CL_STATE=$CL_STATE"' '}'; } > "$2"
}
fn "$T/block.sh" "$T/fn.sh"
# lr <case> <ci-local rc> [env...] — review() in $T/<case>, output in out.
lr() {
  export C="$T/$1"; mkdir -p "$C/reports" "$C/wt"; echo "$2" > "$C/rc"; shift 2
  env HARNESS="$H" "$@" bash -c '
    . "$0" || exit 9
    log() { printf "%s\n" "$*" >> "$C/log"; }
    job_update() { :; }
    finish_done() { printf "%s|" "$@" > "$C/finish"; }
    lr_ci_jobs_green() { return 1; }
    . "$2" || exit 9
    review "$1"' "$LIB" "${LR_H:-$T/stub}" "${LR_FN:-$T/fn.sh}" > "$C/out" 2>&1
}
S=lr-9-fixture-0123456789ab
# kept <case> — L1's check: the report names an existing file that has the cause.
kept() {
  local f
  f=$(sed -n 's/^- ci-local log: //p' "$T/$1/reports/$S.md" 2>/dev/null)
  [ "$f" = "$T/$1/reports/$S.ci-local.log" ] && [ -f "$f" ] && grep -qx 'FAIL: the real cause' "$f" && grep -qx 'step line 500' "$f"
}
# blocked <case> — a BLOCK report with the finding, handed on, no agent call.
blocked() {
  grep -qx 'VERDICT: BLOCK' "$T/$1/reports/$S.md" 2>/dev/null && grep -q '^- \[BLOCK\] CI-LOCAL ' "$T/$1/reports/$S.md" \
    && grep -q '|BLOCK|' "$T/$1/finish" && ! grep -q AGENT_REACHED "$T/$1/out"
}
show() { echo "report [$(cat "$T/$1/reports/$S.md" 2>/dev/null)] files [$(ls "$T/$1/reports" 2>/dev/null)] out [$(cat "$T/$1/out")]"; }

# ── L1 ──────────────────────────────────────────────────────────────────────
lr l1 1
kept l1 && ok || bad "L1: no named log with the cause: $(show l1)"
blocked l1 && ok || bad "L1: not a BLOCK: $(show l1)"
grep -q 'the real cause' "$T/l1/wt.cl/findings.txt" && bad "L1: the fixture's findings.txt has the second FAIL line" || ok
grep -qx 'ci-local: stub stdout' "$T/l1/reports/$S.ci-local.log" 2>/dev/null && grep -qx 'stub stderr' "$T/l1/reports/$S.ci-local.log" && ok \
  || bad "L1: the log lacks ci-local's own stdout or stderr"

# ── L2 ──────────────────────────────────────────────────────────────────────
O="$T/l2/run"; mkdir -p "$O"
echo "the stdout" > "$O.stdout"; : > "$O.stderr"
for n in 1 2 3 4 5 7; do for i in $(seq 1 300); do echo "s$n line $i"; done > "$O/step-$n.log"; done
echo "the base run" > "$O/step-1.base.log"
{ printf '1\tlint\tfirst red\tRED\t1\t2\n'; printf '2\tlint\tthe RED step\tPASS\t0\t2\n'
  printf '3\tlint\told\tPREEXISTING\t1\t2\n'; printf '4\tlint\tslow\tCOULD-NOT-RUN\t124\t2\n'
  printf '5\ttests\tsecond red\tRED\t1\t2\n'; printf '6\ttests\tno log\tRED\t1\t2\n'
  printf '7\ttests\tskipped\tSKIP\t-\t0\n'; } > "$O/steps.tsv"
# keep <dest> [env...] — cl_keep_log over $O; rc and stderr kept.
keep() {
  local d="$1"; shift
  env HARNESS="$H" "$@" bash -c '. "$0" || exit 9; cl_keep_log "$1" "$2"' "$LIB" "${KO:-$O}" "$d" 2>"$T/l2/err"
}
n() { grep -c "^s$1 line " "$2" 2>/dev/null; }
D1="$T/l2/a.log"; echo stale > "$D1"
keep "$D1"; RC=$?
[ "$RC" = 0 ] && [ ! -s "$T/l2/err" ] && ok || bad "L2: rc $RC, stderr [$(cat "$T/l2/err")]"
grep -qx stale "$D1" && bad "L2: the old log's text stayed" || ok
[ "$(n 1 "$D1")" = 200 ] && grep -qx 's1 line 300' "$D1" && grep -qx 's1 line 101' "$D1" && ok || bad "L2: RED step 1 has $(n 1 "$D1") lines, want the last 200"
[ "$(n 5 "$D1")" = 200 ] && ok || bad "L2: RED step 5 has $(n 5 "$D1") lines, want 200"
for s in 2 3 4 7; do [ "$(n "$s" "$D1")" = 0 ] && ok || bad "L2: step $s is not RED and was kept"; done
grep -q 'the base run' "$D1" && bad "L2: a base log was kept" || ok
grep -q '^== step 6' "$D1" && bad "L2: a heading for a RED step with no log" || ok
grep -q '^== step 1: lint / first red ' "$D1" && grep -qx 'the stdout' "$D1" && ok || bad "L2: heading or stdout missing: [$(grep '^==' "$D1")]"
grep -q '^== ci-local stderr' "$D1" && bad "L2: a heading for an empty stderr" || ok
for c in "20 20" "19 200" "5001 200" "99999999999999999999 200" "abc 200"; do
  keep "$T/l2/k.log" CI_LOCAL_LOG_LINES="${c% *}"
  [ "$(n 1 "$T/l2/k.log")" = "${c#* }" ] && ok || bad "L2: CI_LOCAL_LOG_LINES=${c% *} kept $(n 1 "$T/l2/k.log") lines, want ${c#* }"
done
# nothing to keep, and a missing directory: rc 1, no file, no noise
KO="$T/l2/none" keep "$T/l2/b.log" && bad "L2: an absent run answers 0" || ok
[ ! -e "$T/l2/b.log" ] && [ ! -s "$T/l2/err" ] && ok || bad "L2: an absent run left a file or noise [$(cat "$T/l2/err")]"
keep "$T/l2/nodir/b.log" && bad "L2: a missing directory answers 0" || ok
[ ! -s "$T/l2/err" ] && ok || bad "L2: a missing directory made noise: [$(cat "$T/l2/err")]"
[ -z "$(find "$T/l2" -name '*.tmp.*')" ] && ok || bad "L2: a temp file stayed"

# ── L3 ──────────────────────────────────────────────────────────────────────
mkdir -p "$T/l3/reports/$S.ci-local.log"; echo keep > "$T/l3/reports/$S.ci-local.log/f"
lr l3 1 LEAD_REVIEW_EPHEMERAL=1
grep -qx -- '- ci-local log: not kept (the output could not be written)' "$T/l3/reports/$S.md" 2>/dev/null && ok || bad "L3: $(show l3)"
blocked l3 && ok || bad "L3: a failed keep changed the BLOCK: $(show l3)"
[ "$(ls "$T/l3/reports/$S.ci-local.log")" = f ] && [ -z "$(find "$T/l3" -name '*.tmp.*')" ] && ok || bad "L3: a file stayed: $(find "$T/l3/reports")"

# ── L4 ──────────────────────────────────────────────────────────────────────
lr l4a 0; lr l4b 2; lr l4c 1 CI_LOCAL_GATE=0
for c in "l4a clean" "l4b could not run" "l4c off"; do
  k="${c%% *}"
  grep -qx "AGENT_REACHED CL_STATE=${c#* }" "$T/$k/out" && [ -z "$(ls "$T/$k/reports")" ] && ok || bad "L4 ${c#* }: $(show "$k")"
done

# ── L5 ──────────────────────────────────────────────────────────────────────
scratch_install_closure bin/ci-local.sh "$T/real" >/dev/null || exit 1
mkdir -p "$T/real/catalog"; cp "$DIR/bin/ci-local-plan.py" "$T/real/bin/"; cp -r "$DIR/catalog/ci-local-skip.d" "$T/real/catalog/"
W="$T/l5/wt"; mkdir -p "$W/bin" "$W/.github/workflows"
cat > "$W/.github/workflows/harness-ci.yml" <<'YML'
name: Fixture CI
on: pull_request
jobs:
  lint:
    name: Syntax + shellcheck + config integrity
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
      - name: the fixture lint
        run: |
          if [ -f bin/y.sh ]; then echo "FAIL: the first one"; echo "FAIL: the real cause"; echo "step line 500"; exit 1; fi
  determinism:
    name: Test determinism lint
    runs-on: ubuntu-latest
    steps:
      - name: warn only
        run: "true"
YML
( cd "$W" && git init -q -b main && git config user.email t@example.com && git config user.name t && git config commit.gpgsign false \
  && git add -A && git commit -qm base && git update-ref refs/remotes/origin/main main && git checkout -qb x \
  && echo y > bin/y.sh && git add -A && git commit -qm build ) >/dev/null 2>&1 || bad "setup: the L5 repo"
LR_H="$T/real" lr l5 0
kept l5 && ok || bad "L5: the real ci-local's step output is not in the log: $(show l5) steps [$(cat "$T/l5/wt.cl/steps.tsv" 2>/dev/null)]"
blocked l5 && ok || bad "L5: not a BLOCK: $(show l5)"

# ── L6 ──────────────────────────────────────────────────────────────────────
lr l6 1 LEAD_REVIEW_EPHEMERAL=1
grep -qxF -- "- ci-local log: $T/l6/reports/$S.ci-local.log (on the pool machine's disk, removed with it)" "$T/l6/reports/$S.md" 2>/dev/null \
  && [ -s "$T/l6/reports/$S.ci-local.log" ] && ok || bad "L6: $(show l6)"

# ── M1 ──────────────────────────────────────────────────────────────────────
sed 's/"\$(cl_keep_log_note "\$WT\.cl" \("[^"]*"\))"/\1/' "$T/block.sh" > "$T/block.mut.sh"
cmp -s "$T/block.sh" "$T/block.mut.sh" && bad "M1: the mutation changed nothing" || ok
fn "$T/block.mut.sh" "$T/fn.mut.sh"
LR_FN="$T/fn.mut.sh" lr m1 1
blocked m1 && ! kept m1 && ok || bad "M1: L1 still passes with no cl_keep_log_note call: $(show m1)"

echo "lead-review-ci-local-log.bh-12121: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
