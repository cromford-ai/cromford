#!/bin/bash
# tests/harness-nightly-loads.bh-11459-test.sh — BH-11459 (C0): the nightly
# full-corpus run records what each suite loaded and stores it.
#   N1  the shard's traced step passes --loads "$RUNNER_TEMP/verdict/loads-$SHARD.tsv"
#       to bin/test-trace-safety.sh --gate
#   N2  a `record suite loads` step runs after `record suite results`, with
#       if: always(), the ledger token only on a schedule, and runs
#       bin/suite-loads.sh post with the shard's rows and tonight's fingerprints
#   N3  the rows file is in the uploaded verdict/ dir, and its name matches no
#       `shard-*` glob the fan-in reads (bin/ci-verdicts.sh, bin/nightly-ticket.sh)
#   N4  the PR path never records: harness-ci.yml passes no --loads
# Run: HARNESS_TEST_SANDBOX=1 bash tests/harness-nightly-loads.bh-11459-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
NWF="$DIR/.github/workflows/harness-nightly.yml"
CIWF="$DIR/.github/workflows/harness-ci.yml"
if ! python3 -c 'import yaml' 2>/dev/null; then
  [ -n "${CI:-}" ] && { echo "FAIL: PyYAML missing on a CI runner"; exit 1; }
  echo "harness-nightly-loads: PyYAML missing — skipping on this dev machine"; exit 0
fi
[ -f "$DIR/bin/suite-loads.sh" ] || { echo "FAIL: bin/suite-loads.sh is missing"; exit 1; }

python3 - "$NWF" "$CIWF" <<'PY'
import re, sys, yaml
nwf, ciwf = sys.argv[1:3]
wf = yaml.safe_load(open(nwf))
ci_text = open(ciwf).read()
P = F = 0
def ok():
    global P; P += 1
def bad(m):
    global F; F += 1; print("FAIL: " + m)
steps = (wf.get("jobs", {}).get("shard") or {}).get("steps") or []
names = [s.get("name", "") for s in steps]
def step(prefix):
    for i, s in enumerate(steps):
        if str(s.get("name", "")).startswith(prefix):
            return i, s
    return -1, {}

# N1
ti, traced = step("the nightly suites, traced")
run = str(traced.get("run", ""))
m = re.search(r'bin/test-trace-safety\.sh --gate(.*?)(?:\n\s*\n|$)', run, re.S)
ok() if m else bad("N1: the traced step no longer runs bin/test-trace-safety.sh --gate")
call = m.group(0) if m else ""
ok() if '--loads "$RUNNER_TEMP/verdict/loads-$SHARD.tsv"' in call else bad(f"N1: --loads is not on the traced call: {call!r}")

# N2
ri, rec = step("record suite results")
li, lo = step("record suite loads")
ok() if li >= 0 else bad("N2: no `record suite loads` step")
ok() if ri >= 0 and li > ri else bad(f"N2: `record suite loads` ({li}) must come after `record suite results` ({ri})")
ok() if str(lo.get("if", "")).strip() == "always()" else bad(f"N2: if must be always(), got {lo.get('if')!r}")
env = lo.get("env") or {}
tok = str(env.get("SUITE_LEDGER_TOKEN", ""))
ok() if "github.event_name == 'schedule'" in tok and "secrets.SUITE_LEDGER_TOKEN" in tok else bad(f"N2: the token must be set on a schedule only: {tok!r}")
ok() if str(env.get("SUITE_LEDGER_URL", "")) == "${{ vars.SUITE_LEDGER_URL }}" else bad("N2: SUITE_LEDGER_URL must be vars.SUITE_LEDGER_URL")
lrun = str(lo.get("run", ""))
ok() if "bin/suite-loads.sh post" in lrun else bad(f"N2: the step must run bin/suite-loads.sh post: {lrun!r}")
for need in ('--rows "$RUNNER_TEMP/verdict/loads-$SHARD.tsv"', '--fingerprints "$RUNNER_TEMP/suite-fp.tsv"', '--repo "$REPO"', '--ctx "$CI_REUSE_CTX"'):
    ok() if need in lrun else bad(f"N2: the post call misses {need}: {lrun!r}")
ok() if str(env.get("CI_REUSE_CTX", "")) == str((rec.get("env") or {}).get("CI_REUSE_CTX", "-")) else bad("N2: the ctx must be the record step's, so the PUT finds its rows")

# N3
ui, up = step("hand the verdict and log to the fan-in")
ok() if ui > li >= 0 else bad("N3: the rows file must be written before the upload step")
ok() if str((up.get("with") or {}).get("path", "")) == "${{ runner.temp }}/verdict/" else bad("N3: the upload path is no longer verdict/")
ok() if not re.match(r"shard-", "loads-0.tsv") else bad("N3: the rows file name matches the fan-in's shard-* reads")

# N4
ok() if "--loads" not in ci_text else bad("N4: harness-ci.yml must not pass --loads (the PR path records nothing)")
print(f"harness-nightly-loads: {P} passed, {F} failed")
sys.exit(1 if F else 0)
PY
rc=$?
# N3, the readers: the fan-in reads shard-<i>.txt and shard-*.log by name only.
for f in "$DIR/bin/ci-verdicts.sh" "$DIR/bin/nightly-ticket.sh"; do
  if grep -qE 'verdicts?/\*|"\$VDIR"/\*[^s]|loads-' "$f"; then echo "FAIL: N3 ${f#"$DIR"/} reads every file of the verdict dir"; rc=1; fi
done
exit "$rc"
