#!/bin/bash
# tests/ci-plan-nightly-full-cap.bh-11683-test.sh — the nightly whole-corpus
# plan (`--tier nightly-full`, mode=nightly-full) uses the full-corpus shard
# cap CI_FULL_MAX_SHARDS, as a mode=full Harness CI plan does (BH-11683).
#
# WHY. BH-11491 gave a full plan the cap CI_FULL_MAX_SHARDS (48), but only for
# MODE=full. The nightly plans the same corpus as MODE=nightly-full and kept
# CI_MAX_SHARDS (24). Run 48738896635 (main e6091a70c) planned `24 shard(s),
# slowest est 3020s of budget 1200s, cap 24; cap reached`, and shards 4, 15, 17
# and 19 were cancelled at the 60-minute job timeout with no verdict.
#
#   N1  CI_EVENT=schedule --tier nightly-full, 200 suites x 400 s, CI_MAX_SHARDS=24,
#       budget 1200, no CI_FULL_MAX_SHARDS: mode=nightly-full, n=48, `cap 48`,
#       slowest est <= 2400 s, outputs full_max_shards=48 and max_shards=24
#       (the reproduction: main says n=24, `cap 24; cap reached`)
#   N2  CI_FULL_MAX_SHARDS=30: n=30, `cap 30`
#   N3  the shard re-plan: --expect-n 48 with the same knob is rc 0;
#       with CI_FULL_MAX_SHARDS=30 it is rc 1 and says `the plan job said 48`
#   N4  --tier nightly (mode=nightly, the tier subset) with
#       CI_FULL_MAX_SHARDS=64 keeps `cap 24`
#   W1  .github/workflows/harness-nightly.yml: the plan step env reads the
#       repo variable, the plan job outputs full_max_shards, the shard re-plan
#       env reads that output
#
# bin/test-impact.sh and bin/test-tiers.sh are local fakes; the planner is the
# real bin/ci-plan.sh with the real bin/lib/suite-runner.sh.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/ci-plan-nightly-full-cap.bh-11683-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PLAN="$DIR/bin/ci-plan.sh"
WFILE="$DIR/.github/workflows/harness-nightly.yml"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
has() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
command -v python3 >/dev/null || { echo "FAIL: python3 missing"; exit 1; }

# The fake selector: every command prints the whole corpus.
cat > "$T/fake-impact.sh" <<'FAKE'
#!/bin/bash
OUT=""
while [ $# -gt 0 ]; do case "$1" in --out) OUT="$2"; shift ;; --changed) shift ;; esac; shift; done
TOT=$(grep -c . "$FAKE_ALL")
echo "impact: $TOT of $TOT suites (full: ${TI_EVENT:-} run)" >&2
if [ -n "$OUT" ]; then cat "$FAKE_ALL" > "$OUT"; else cat "$FAKE_ALL"; fi
FAKE
# The fake tier step (--tier nightly only): it keeps every suite.
cat > "$T/fake-tiers.sh" <<'FAKE'
#!/bin/bash
cat
echo "tiers: nightly — fixture keeps every suite" >&2
FAKE
chmod +x "$T/fake-impact.sh" "$T/fake-tiers.sh"

# The corpus: 200 suites of 400 s each (80,000 s), in the format
# bin/ci-durations.sh writes (`<suite>\t<seconds %.1f>\t<run>\t<values>`).
: > "$T/all.list"; printf '# source: api\n' > "$T/all.dur"
for ((i = 1; i <= 200; i++)); do
  printf 'tests/t%03d-test.sh\n' "$i" >> "$T/all.list"
  printf 'tests/t%03d-test.sh\t400.0\t9001\t400.0\n' "$i" >> "$T/all.dur"
done
printf 'bin/x.sh\n' > "$T/changed.txt"

# plan <tier> [VAR=value ...] [-- args] — the real planner; sets RC OUT GO
plan() {
  local tier="$1" vars=() args=(); shift
  while [ $# -gt 0 ] && [ "$1" != -- ]; do vars+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift; args=("$@")
  rm -f "$T/go" "$T/list"
  OUT=$(env -u CI_SUITES_PER_SHARD -u CI_MAX_SHARDS -u CI_FULL_MAX_SHARDS -u CI_SHARD_BUDGET_S \
          -u GITHUB_ACTIONS -u GITHUB_STEP_SUMMARY -u CI_BASE_REF -u CI_DISPATCH_SCOPE -u CI_PLAN_REUSE \
          -u CI_PLAN_REUSED_FILE -u CI_PLAN_MEMBER_REACH -u CI_QUARANTINE -u TI_PR_HEAD_REF -u TI_PR_LABELS \
          -u CI_PLAN_TIER_FILE \
          CI_EVENT=schedule TI_BASE=deadbeef CI_PLAN_IMPACT="$T/fake-impact.sh" CI_PLAN_TIERS="$T/fake-tiers.sh" \
          FAKE_ALL="$T/all.list" CI_QUARANTINE= \
          CI_PLAN_CHANGED_FILE="$T/changed.txt" CI_PLAN_DURATIONS_FILE="$T/all.dur" \
          CI_MAX_SHARDS=24 CI_SHARD_BUDGET_S=1200 GITHUB_OUTPUT="$T/go" ${vars[@]+"${vars[@]}"} \
          "$PLAN" --tier "$tier" --out "$T/list" ${args[@]+"${args[@]}"} 2>&1); RC=$?
  GO=$(cat "$T/go" 2>/dev/null)
}
out() { printf '%s\n' "$GO" | sed -n "s/^$1=//p" | tail -1; }
sizing() { printf '%s\n' "$OUT" | sed -n 's/^ci-plan: sizing: //p' | tail -1; }

# ── N1. the reproduction: the nightly full corpus gets the full cap, 48.
plan nightly-full
check "N1 rc 0 (rc=$RC) [$OUT]" '[ "$RC" = 0 ]'
check "N1 mode=nightly-full, got '$(out mode)'" '[ "$(out mode)" = nightly-full ]'
check "N1 n=48 (the full cap), got '$(out n)' [$(sizing)]" '[ "$(out n)" = 48 ]'
check "N1 the sizing line says 48 shards, cap 48: '$(sizing)'" 'has "48 shard(s)" "$(sizing)" && has "cap 48" "$(sizing)"'
check "N1 the slowest shard is under 2400 s: '$(sizing)'" '[ "$(sizing | sed -n "s/.*slowest est \([0-9]*\)s.*/\1/p")" -le 2400 ] 2>/dev/null'
check "N1 outputs full_max_shards=48 and max_shards=24, got '$(out full_max_shards)' '$(out max_shards)'" '[ "$(out full_max_shards)" = 48 ] && [ "$(out max_shards)" = 24 ]'
N1_FULL=$(out full_max_shards); N1_N=$(out n)

# ── N2. the knob moves it.
plan nightly-full CI_FULL_MAX_SHARDS=30
check "N2 (30) n=30, cap 30: '$(sizing)' n='$(out n)'" '[ "$RC" = 0 ] && [ "$(out n)" = 30 ] && has "cap 30" "$(sizing)"'

# ── N3. the shard re-plan with the plan job's output agrees; another cap does not.
plan nightly-full CI_FULL_MAX_SHARDS="$N1_FULL" -- --expect-n "$N1_N"
check "N3 --expect-n $N1_N with CI_FULL_MAX_SHARDS=$N1_FULL (the plan output) is rc 0 (rc=$RC) [$OUT]" '[ "$RC" = 0 ] && [ "$N1_N" = 48 ]'
plan nightly-full CI_FULL_MAX_SHARDS=30 -- --expect-n 48
check "N3 --expect-n 48 with CI_FULL_MAX_SHARDS=30 is rc 1 (rc=$RC) [$OUT]" '[ "$RC" = 1 ] && has "the plan job said 48" "$OUT"'

# ── N4. the nightly tier subset is not the whole corpus: base cap.
plan nightly CI_FULL_MAX_SHARDS=64
check "N4 rc 0, mode=nightly, cap 24: rc=$RC mode='$(out mode)' '$(sizing)' [$OUT]" '[ "$RC" = 0 ] && [ "$(out mode)" = nightly ] && has "cap 24" "$(sizing)" && [ "$(out n)" = 24 ]'

# ── W1. the nightly workflow carries the knob to the plan and to every shard.
W1=$(python3 - "$WFILE" <<'PY'
import sys, yaml
wf = yaml.safe_load(open(sys.argv[1]))
jobs = wf["jobs"]
plan, shard = jobs["plan"], jobs["shard"]
def step(job, needle):
    for s in job.get("steps", []):
        if needle in str(s.get("run", "")):
            return s
    return {}
ps = step(plan, "--tier nightly-full")
ss = step(shard, "--expect-n")
print("plan_env=%s" % ps.get("env", {}).get("CI_FULL_MAX_SHARDS", ""))
print("plan_out=%s" % plan.get("outputs", {}).get("full_max_shards", ""))
print("shard_env=%s" % ss.get("env", {}).get("CI_FULL_MAX_SHARDS", ""))
PY
)
w() { printf '%s\n' "$W1" | sed -n "s/^$1=//p"; }
check "W1 the plan step env reads the repo variable: '$(w plan_env)'" '[ "$(w plan_env)" = "\${{ vars.CI_FULL_MAX_SHARDS }}" ]'
check "W1 the plan job outputs full_max_shards: '$(w plan_out)'" '[ "$(w plan_out)" = "\${{ steps.plan.outputs.full_max_shards }}" ]'
check "W1 the shard re-plan env reads the plan output: '$(w shard_env)'" '[ "$(w shard_env)" = "\${{ needs.plan.outputs.full_max_shards }}" ]'

echo "ci-plan-nightly-full-cap.bh-11683: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
