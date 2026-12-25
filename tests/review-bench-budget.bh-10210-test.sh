#!/bin/bash
# tests/review-bench-budget.bh-10210-test.sh — BH-10223 (BH-10210.0): the
# review-bench CLI makes 0 vendor calls on the PR path. PATH-front shims for
# curl, wget, claude and codex log and fail; --list, --dry-run and a run through
# the recording fake agent-call must log none of them.
#   B1 --list and --dry-run: 0 shim calls, 0 agent calls
#   B2 a fake run: 0 shim calls; the recorder is the only callee
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

export HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR" "$T/shim" "$T/h" "$T/fx"
# The 2 sample cases only: B2 pins their call count; the defect-*/clean-* set has its own suites (BH-10224).
cp -a "$DIR/catalog/fixtures/review-bench/README.md" "$DIR/catalog/fixtures/review-bench/"sample-* "$T/fx/"
for c in curl wget claude codex; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/shim.log"\nexit 1\n' "$c" "$T" > "$T/shim/$c"; chmod +x "$T/shim/$c"
done
cat > "$T/fake.sh" <<EOF
#!/bin/bash
echo "\$*" >> "$T/agent.log"
echo "VERDICT: APPROVE" >> "\$5"
EOF
chmod +x "$T/fake.sh"
run() {
  env PATH="$T/shim:$PATH" HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$T/fx" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
    "$DIR/bin/review-bench.sh" "$@" >"$T/o" 2>"$T/e"; RC=$?
}
shims() { [ -f "$T/shim.log" ] && grep -c . "$T/shim.log" || echo 0; }
agents() { [ -f "$T/agent.log" ] && grep -c . "$T/agent.log" || echo 0; }

# ---- B1
run --list
[ "$RC" -eq 0 ] && [ "$(shims)" = 0 ] && [ "$(agents)" = 0 ] && ok || bad "B1 --list rc=$RC shims=$(shims) agents=$(agents): $(cat "$T/shim.log" 2>/dev/null)"
run --model m@claude --lane review.trivial --dry-run
[ "$RC" -eq 0 ] && [ "$(shims)" = 0 ] && [ "$(agents)" = 0 ] && ok || bad "B1 --dry-run rc=$RC shims=$(shims) agents=$(agents): $(cat "$T/shim.log" 2>/dev/null)"
grep -q '0 calls' "$T/o" && ok || bad "B1 dry run does not say 0 calls"

# ---- B2
run --model m@claude --lane review.trivial
[ "$RC" -eq 0 ] && ok || bad "B2 run rc=$RC err=$(cat "$T/e")"
[ "$(shims)" = 0 ] && ok || bad "B2 shim calls: $(cat "$T/shim.log" 2>/dev/null)"
[ "$(agents)" = 2 ] && ok || bad "B2 recorder calls=$(agents), want 2"

echo "review-bench-budget: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
