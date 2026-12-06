#!/bin/bash
# tests/ci-plan-full-cap.bh-11491-test.sh — a FULL-mode Harness CI plan has
# its own, higher shard cap, CI_FULL_MAX_SHARDS (BH-11491).
#
# WHY. One cap (CI_MAX_SHARDS, 24) bound every mode. The full corpus is about
# 77,800 s of suite time, so at 24 shards each shard was over the 2,400 s
# trace budget: run 47580495351 (workflow_dispatch on main) planned `24
# shard(s), slowest est 2829s of budget 1200s, cap 24; cap reached`, and every
# traced shard was red with 0 failed suites. The main-red freeze thaws only on
# a green full run, so it could not thaw.
#
#   F1  workflow_dispatch, 200 suites x 400 s = 80,000 s, CI_MAX_SHARDS=24,
#       budget 1200, no CI_FULL_MAX_SHARDS: n=48, sizing `cap 48`, outputs
#       full_max_shards=48 and max_shards=24 (the reproduction: main says 24)
#   F2  CI_FULL_MAX_SHARDS=64: n=64 (est 1250 s > 1200, `cap reached`);
#       CI_FULL_MAX_SHARDS=30: n=30
#   F3  a merge-queue batch whose selection is below the total: mode
#       batch-selected, cap 24, n 24
#   F4  workflow_dispatch scope=impact with a selection below the total:
#       mode selected, cap 24
#   F4b an ordinary PR whose selection is every suite (ci-select's full answer,
#       the `full` label): mode full, cap 48
#   F5  the shard re-plan: --expect-n 48 with the same knob is rc 0;
#       --expect-n 48 with CI_FULL_MAX_SHARDS=30 is rc 1
#   F6  CI_FULL_MAX_SHARDS=10 (below CI_MAX_SHARDS=24): cap 24;
#       CI_FULL_MAX_SHARDS=abc: a warning and 48
#   P1  bin/ci-plan-settings.sh with a fake gh: 48 and a 404 is one POST, the
#       tick has ` fullcap=set prepush=`
#   P2  the same value: `fullcap=same`, no write; 99: `fullcap=refused`, no
#       call, one warn alert ci-plan-settings-fullcap:<slug>; a failed PATCH is
#       `fullcap=failed` and one warn alert
#   P3  unset: `fullcap=unset`, no call and no alert call; the registry default
#       is 48 (lane_env_apply exports it)
#   W1  the rendered harness-ci.yml: the plan env reads the repo variable, the
#       plan job outputs full_max_shards, the shard re-plan env reads that output
#
# bin/test-impact.sh is a recording fake (the seam tests/ci-plan-test.sh uses);
# the planner is the real bin/ci-plan.sh with the real bin/lib/suite-runner.sh.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/ci-plan-full-cap.bh-11491-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PLAN="$DIR/bin/ci-plan.sh"
WFILE="$DIR/.github/workflows/harness-ci.yml"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
has() { case "$2" in *"$1"*) return 0 ;; esac; return 1; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
command -v flock >/dev/null || { echo "FAIL: flock missing"; exit 1; }

# The fake selector. ci-select on a pull_request and select print
# $FAKE_SELECT with a `selected` reason; ci-select on any other event prints
# $FAKE_ALL with a `full` reason. The total is always $FAKE_ALL's count.
cat > "$T/fake-impact.sh" <<'FAKE'
#!/bin/bash
OUT=""; CMD=""
while [ $# -gt 0 ]; do case "$1" in --out) OUT="$2"; shift ;; --changed) shift ;; *) [ -n "$CMD" ] || CMD="$1" ;; esac; shift; done
TOT=$(grep -c . "$FAKE_ALL")
case "$CMD" in
  always) SRC="$FAKE_ALWAYS" ;;
  ci-select)
    case "${TI_EVENT:-}" in
      pull_request) SRC="$FAKE_SELECT"; echo "impact: $(grep -c . "$SRC") of $TOT suites (selected: 1 changed path(s))" >&2 ;;
      *) SRC="$FAKE_ALL"; echo "impact: $TOT of $TOT suites (full: ${TI_EVENT:-} run)" >&2 ;;
    esac ;;
  select) SRC="$FAKE_SELECT"; echo "impact: $(grep -c . "$SRC") of $TOT suites (selected: 1 changed path(s))" >&2 ;;
  *) SRC="$FAKE_SELECT" ;;
esac
if [ -n "$OUT" ]; then cat "$SRC" > "$OUT"; else cat "$SRC"; fi
FAKE
chmod +x "$T/fake-impact.sh"

# The corpus: 200 suites of 400 s each (80,000 s), in the format
# bin/ci-durations.sh writes (`<suite>\t<seconds %.1f>\t<run>\t<values>`).
: > "$T/all.list"; printf '# source: api\n' > "$T/all.dur"
for ((i = 1; i <= 200; i++)); do
  printf 'tests/t%03d-test.sh\n' "$i" >> "$T/all.list"
  printf 'tests/t%03d-test.sh\t400.0\t9001\t400.0\n' "$i" >> "$T/all.dur"
done
head -150 "$T/all.list" > "$T/sel150.list"
: > "$T/always.list"
printf 'bin/x.sh\n' > "$T/changed.txt"

# plan <event> [VAR=value ...] [-- args] — the real planner; sets RC OUT GO
plan() {
  local ev="$1" vars=() args=(); shift
  while [ $# -gt 0 ] && [ "$1" != -- ]; do vars+=("$1"); shift; done
  [ "${1:-}" = -- ] && shift; args=("$@")
  rm -f "$T/go" "$T/list"
  OUT=$(env -u CI_SUITES_PER_SHARD -u CI_MAX_SHARDS -u CI_FULL_MAX_SHARDS -u CI_SHARD_BUDGET_S \
          -u GITHUB_ACTIONS -u GITHUB_STEP_SUMMARY -u CI_BASE_REF -u CI_DISPATCH_SCOPE -u CI_PLAN_REUSE \
          -u CI_PLAN_REUSED_FILE -u CI_PLAN_MEMBER_REACH -u CI_QUARANTINE -u TI_PR_HEAD_REF -u TI_PR_LABELS \
          CI_EVENT="$ev" TI_BASE=deadbeef CI_PLAN_IMPACT="$T/fake-impact.sh" \
          FAKE_ALL="$T/all.list" FAKE_SELECT="$T/all.list" FAKE_ALWAYS="$T/always.list" \
          CI_PLAN_CHANGED_FILE="$T/changed.txt" CI_PLAN_DURATIONS_FILE="$T/all.dur" \
          CI_MAX_SHARDS=24 CI_SHARD_BUDGET_S=1200 GITHUB_OUTPUT="$T/go" ${vars[@]+"${vars[@]}"} \
          "$PLAN" --out "$T/list" ${args[@]+"${args[@]}"} 2>&1); RC=$?
  GO=$(cat "$T/go" 2>/dev/null)
}
out() { printf '%s\n' "$GO" | sed -n "s/^$1=//p" | tail -1; }
sizing() { printf '%s\n' "$OUT" | sed -n 's/^ci-plan: sizing: //p' | tail -1; }

# ── F1. the reproduction: a full dispatch of 80,000 s gets the full cap, 48.
plan workflow_dispatch
check "F1 rc 0 (rc=$RC) [$OUT]" '[ "$RC" = 0 ]'
check "F1 mode=full, got '$(out mode)'" '[ "$(out mode)" = full ]'
check "F1 n=48 (80,000 s needs 67 at 1200 s; the full cap is 48), got '$(out n)' [$(sizing)]" '[ "$(out n)" = 48 ]'
check "F1 the sizing line says cap 48: '$(sizing)'" 'has "48 shard(s)" "$(sizing)" && has "cap 48" "$(sizing)"'
check "F1 every planned shard is under the 2400 s trace budget: '$(sizing)'" '[ "$(sizing | sed -n "s/.*slowest est \([0-9]*\)s.*/\1/p")" -le 2400 ] 2>/dev/null'
check "F1 outputs full_max_shards=48 and max_shards=24, got '$(out full_max_shards)' '$(out max_shards)'" '[ "$(out full_max_shards)" = 48 ] && [ "$(out max_shards)" = 24 ]'
check "F1 the shards list holds 48 entries" '[ "$(out shards | tr "," "\n" | grep -c .)" = 48 ]'

# ── F2. the knob moves it.
plan workflow_dispatch CI_FULL_MAX_SHARDS=64
check "F2 (64) n=64, cap reached (est 1250 s > 1200): '$(sizing)' n='$(out n)'" '[ "$RC" = 0 ] && [ "$(out n)" = 64 ] && has "cap 64; cap reached" "$(sizing)"'
plan workflow_dispatch CI_FULL_MAX_SHARDS=30
check "F2 (30) n=30, full_max_shards=30: '$(sizing)' n='$(out n)'" '[ "$RC" = 0 ] && [ "$(out n)" = 30 ] && has "cap 30" "$(sizing)" && [ "$(out full_max_shards)" = 30 ]'

# ── F3. a merge-queue batch below the total keeps the base cap.
plan pull_request TI_PR_HEAD_REF=mergify/merge-queue/0a1b2c3d CI_PLAN_ESCALATION=- FAKE_SELECT="$T/sel150.list" CI_FULL_MAX_SHARDS=64
check "F3 rc 0, mode=batch-selected, got rc=$RC mode='$(out mode)' [$OUT]" '[ "$RC" = 0 ] && [ "$(out mode)" = batch-selected ]'
check "F3 n=24 and cap 24 (the batch is not full): '$(sizing)' n='$(out n)'" '[ "$(out n)" = 24 ] && has "cap 24" "$(sizing)"'

# ── F4. an impact dispatch below the total keeps the base cap.
plan workflow_dispatch CI_DISPATCH_SCOPE=impact TI_BASE= CI_PLAN_MAIN_REF=refs/no/such-ref FAKE_SELECT="$T/sel150.list"
check "F4 rc 0, mode=selected, got rc=$RC mode='$(out mode)' [$OUT]" '[ "$RC" = 0 ] && [ "$(out mode)" = selected ]'
check "F4 n=24 and cap 24: '$(sizing)' n='$(out n)'" '[ "$(out n)" = 24 ] && has "cap 24" "$(sizing)"'

# F4b. an ordinary PR whose ci-select answers every suite is a full run.
plan pull_request TI_PR_HEAD_REF=ticket/bh-11491-fixture
check "F4b rc 0, mode=full, n=48, cap 48: rc=$RC mode='$(out mode)' n='$(out n)' '$(sizing)'" '[ "$RC" = 0 ] && [ "$(out mode)" = full ] && [ "$(out n)" = 48 ] && has "cap 48" "$(sizing)"'

# ── F5. the shard re-plan agrees only with the plan job's cap.
plan workflow_dispatch CI_FULL_MAX_SHARDS=48 -- --expect-n 48
check "F5 --expect-n 48 with the same knob is rc 0 (rc=$RC) [$OUT]" '[ "$RC" = 0 ]'
plan workflow_dispatch CI_FULL_MAX_SHARDS=30 -- --expect-n 48
check "F5 --expect-n 48 with CI_FULL_MAX_SHARDS=30 is rc 1 (rc=$RC)" '[ "$RC" = 1 ] && has "the plan job said 48" "$OUT"'

# ── F6. a full cap below the base cap, and a bad value.
plan workflow_dispatch CI_FULL_MAX_SHARDS=10
check "F6 (10) the larger base cap stays: n=24, cap 24: '$(sizing)' n='$(out n)'" '[ "$RC" = 0 ] && [ "$(out n)" = 24 ] && has "cap 24" "$(sizing)"'
plan workflow_dispatch CI_FULL_MAX_SHARDS=abc
check "F6 (abc) a warning and the fallback 48: n='$(out n)'" '[ "$RC" = 0 ] && [ "$(out n)" = 48 ] && has "CI_FULL_MAX_SHARDS='"'"'abc'"'"' is not a positive integer" "$OUT"'

# ── P. bin/ci-plan-settings.sh projects the row (stub world of the BH-7289 suite).
LANE="$DIR/bin/ci-plan-settings.sh"
SLUG=fixture-org/fixture-repo
TOKEN=ghp_fixture_admin_token
H="$T/h"; FX="$T/fx"; CALLS="$T/calls.log"; LOG="$H/logs/ci-plan-settings.log"
mkdir -p "$H/env" "$H/flags" "$T/stubbin"
( cd "$DIR" && scratch_install_closure bin/ci-plan-settings.sh "$H" ) >/dev/null \
  || { echo "FAIL: setup: could not install the bin/ci-plan-settings.sh closure"; exit 1; }
cat > "$H/bin/lane-alert.sh" <<EOF
#!/bin/bash
echo "ALERT \$*" >> "$CALLS"
EOF
cat > "$T/stubbin/gh" <<EOF
#!/bin/bash
# gh api -i -X <M> <path> [args...]
shift; M=; P=
while [ \$# -gt 0 ]; do case "\$1" in -i) shift ;; -X) M="\$2"; shift 2 ;; *) P="\$1"; shift; break ;; esac; done
echo "GH \$M \$P | \$*" >> "$CALLS"
val=; name=
for a in "\$@"; do case "\$a" in value=*) val="\${a#value=}" ;; name=*) name="\${a#name=}" ;; esac; done
reply() { printf 'HTTP/2 %s X\r\n\r\n%s\n' "\$1" "\${2:-}"; }
V="repos/$SLUG/actions/variables"
case "\$M \$P" in
  "GET \$V/"*)
    n="\${P#\$V/}"
    if [ -f "$FX/var.\$n" ]; then reply 200 "\$(jq -cn --arg n "\$n" --rawfile v "$FX/var.\$n" '{name: \$n, value: \$v}')"
    else reply 404 '{"message":"Not Found"}'; fi ;;
  "POST \$V")
    [ -f "$FX/write.fail.\$name" ] && { reply 500 '{}'; exit 0; }
    printf '%s' "\$val" > "$FX/var.\$name"; reply 201 '{}' ;;
  "PATCH \$V/"*)
    n="\${P#\$V/}"
    [ -f "$FX/write.fail.\$n" ] && { reply 500 '{"message":"fixture server error"}'; exit 0; }
    printf '%s' "\$val" > "$FX/var.\$n"; reply 204 '' ;;
  *) reply 500 '{}' ;;
esac
EOF
chmod +x "$H/bin/lane-alert.sh" "$T/stubbin/gh"
reset() {
  local d; for d in "$FX" "$H/logs" "$H/locks" "$H/flags" "$H/state"; do scratch_rm "$d" || exit 1; done
  mkdir -p "$FX" "$H/flags"; : > "$CALLS"
  printf 'GH_ADMIN_TOKEN=%s\n' "$TOKEN" > "$H/env/github-admin.env"
  printf -- '-' > "$FX/var.CI_FULL_TRIGGERS"
}
run() {
  env -u GH_ADMIN_TOKEN -u GH_TOKEN -u HARNESS_ENV_DIR -u CI_FULL_TRIGGERS -u CI_MAX_SHARDS -u CI_SHARD_BUDGET_S \
    -u CI_ALWAYS_PREPUSH_SKIP -u CI_FULL_MAX_SHARDS \
    HARNESS="$H" PATH="$T/stubbin:$PATH" LANE_GATE_DISABLE=1 HARNESS_REPO="$SLUG" "$@" \
    bash "$LANE" > "$T/out" 2>&1
  RC=$?
}
cnt() { grep -c -- "$1" "$CALLS" 2>/dev/null || true; }
fwrites() { grep -cE '^GH (POST|PATCH) .*CI_FULL_MAX_SHARDS' "$CALLS" 2>/dev/null || true; }
freads() { grep -cE '^GH GET .*/CI_FULL_MAX_SHARDS ' "$CALLS" 2>/dev/null || true; }
lastlog() { tail -n 1 "$LOG" 2>/dev/null; }
FID="ci-plan-settings-fullcap:$SLUG"
NM=CI_FULL_MAX_SHARDS

# P1. 48, no variable: one POST.
reset
run CI_FULL_MAX_SHARDS=48
check "P1 rc 0 (rc=$RC)" '[ "$RC" = 0 ]'
check "P1 one POST of $NM=48" '[ "$(grep -c "^GH POST repos/$SLUG/actions/variables .*name=$NM" "$CALLS")" = 1 ] && [ "$(cat "$FX/var.$NM" 2>/dev/null)" = 48 ]'
check "P1 the tick has fullcap=set before prepush=: $(lastlog)" 'lastlog | grep -qE " fullcap=set prepush=unset sizing=CI_MAX_SHARDS:unset,CI_SHARD_BUDGET_S:unset$"'
check "P1 the fullcap alert is resolved" '[ "$(cnt "^ALERT --resolve --id $FID ")" = 1 ]'

# P2. the same value; a refused value; a failed write.
reset; printf 48 > "$FX/var.$NM"
run CI_FULL_MAX_SHARDS=48
check "P2 same: no write, one read: $(lastlog)" '[ "$(fwrites)" = 0 ] && [ "$(freads)" = 1 ] && lastlog | grep -q " fullcap=same "'
for v in 99 0 x; do
  reset; printf 48 > "$FX/var.$NM"
  run CI_FULL_MAX_SHARDS="$v"
  check "P2 ($v) rc 0, fullcap=refused, no call: $(lastlog)" '[ "$RC" = 0 ] && lastlog | grep -q " fullcap=refused " && [ "$(freads)" = 0 ] && [ "$(fwrites)" = 0 ] && [ "$(cat "$FX/var.$NM")" = 48 ]'
  check "P2 ($v) one warn alert $FID" '[ "$(cnt "^ALERT --id $FID --severity warn ")" = 1 ] && [ "$(cnt "--id $FID")" = 1 ]'
done
reset; printf 24 > "$FX/var.$NM"; : > "$FX/write.fail.$NM"
run CI_FULL_MAX_SHARDS=48
check "P2 a failed PATCH: fullcap=failed, one warn alert, the variable unchanged: $(lastlog)" '[ "$RC" = 0 ] && lastlog | grep -q " fullcap=failed " && [ "$(cnt "^ALERT --id $FID --severity warn ")" = 1 ] && [ "$(cat "$FX/var.$NM")" = 24 ]'

# P3. unset: no call, no alert call; the registry default is 48.
reset
run
check "P3 unset: no call, no alert call: $(lastlog)" '[ "$RC" = 0 ] && lastlog | grep -q " fullcap=unset " && [ "$(freads)" = 0 ] && [ "$(fwrites)" = 0 ] && [ "$(cnt "$FID")" = 0 ]'
check "P3 no admin token in output or log" '! grep -qF "$TOKEN" "$T/out" "$LOG" 2>/dev/null'
HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --root "$DIR" > "$T/lanes.json" 2> "$T/lanes.err" \
  || bad "P3 setup: bin/lanes-build.sh failed: $(head -c 300 "$T/lanes.err")"
P3=$(env -u CI_FULL_MAX_SHARDS -u JOBS_URL -u HARNESS_SECRET -u LANE_GATE_DISABLE \
       HARNESS="$H" LANE_REGISTRY="$T/lanes.json" bash -c '
  . "$1/bin/lib/lane-gate.sh" || exit 9
  lane_env_apply ci-plan-settings
  printf "%s\n" "${CI_FULL_MAX_SHARDS:-unset}"' _ "$DIR" 2>/dev/null | tail -1)
check "P3 lane_env_apply exports CI_FULL_MAX_SHARDS=48 with no row: '$P3'" '[ "$P3" = 48 ]'

# ── W1. the workflow carries the value from the variable to the plan, and
# from the plan job's output to every shard re-plan.
PLANJOB=$(awk '/^  plan:$/ { f = 1; print; next } f && /^  [a-z][a-z0-9_-]*:$/ { exit } f' "$WFILE")
check "W1 the plan job outputs full_max_shards" 'grep -qF "full_max_shards: \${{ steps.plan.outputs.full_max_shards }}" <<<"$PLANJOB"'
check "W1 the plan step reads the repo variable" 'grep -qF "CI_FULL_MAX_SHARDS: \${{ vars.CI_FULL_MAX_SHARDS }}" <<<"$PLANJOB"'
check "W1 a shard re-plan reads the plan job output" 'grep -qF "CI_FULL_MAX_SHARDS: \${{ needs.plan.outputs.full_max_shards }}" "$WFILE"'
check "W1 the repo variable is read only by the plan job" '[ "$(grep -cF "\${{ vars.CI_FULL_MAX_SHARDS }}" "$WFILE")" = 1 ]'

echo "ci-plan-full-cap.bh-11491: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
