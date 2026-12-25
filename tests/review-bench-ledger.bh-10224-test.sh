#!/bin/bash
# tests/review-bench-ledger.bh-10224-test.sh — BH-10224 (BH-10210.4): the
# review-bench cell ledger, driven through the real bin/review-bench.sh with a
# scratch harness ($T/h), the 2 sample cases and a counting fake agent-call.
#   L1 two runs: 2 calls then 0, same scores, 2 cell files
#   L2 --fresh buys again (2 calls) and rewrites the cell files
#   L3 a billed answer with no VERDICT line is stored null and not bought again
#   L4 a cell 40 days old is pruned at the start of a run (count line printed),
#      a cell 1 day old is kept
#   L5 REVIEW_BENCH_REUSE_DAYS=0 prunes nothing
# 0 vendor calls: PATH shims for curl, wget, claude and codex record any call.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

unset COST_KEY HARNESS_TICKET RUNNER_REVIEWBENCH RUNNER_REVIEWBENCH_FALLBACK AGENT_CALL_NO_TOOLS \
      EVAL_STAGE REVIEW_BENCH_JUDGE_TIMEOUT REVIEW_BENCH_REUSE_DAYS REVIEW_BENCH_CALL_TIMEOUT \
      REVIEW_BENCH_BASELINE REVIEW_BENCH_COST_CSV REVIEW_BENCH_BEAT RB_STATE _RB_PRUNED
export HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR"

mkdir -p "$T/shim"
for c in curl wget claude codex; do
  printf '#!/bin/bash\necho %s >> "%s/shim.log"\nexit 1\n' "$c" "$T" > "$T/shim/$c"; chmod +x "$T/shim/$c"
done
export PATH="$T/shim:$PATH"

# The fake: counts calls, answers the text in $T/answer.
cat > "$T/fake.sh" <<EOF
#!/bin/bash
n=\$(( \$(cat "$T/n" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$T/n"
cat "$T/answer" >> "\$5"
exit 0
EOF
chmod +x "$T/fake.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/beat.sh"; chmod +x "$T/beat.sh"

FX="$T/fx"
reset() {
  rm -rf "$T/h" "$T/n" "$FX"
  mkdir -p "$T/h/logs" "$FX"
  cp -a "$DIR/catalog/fixtures/review-bench/sample-clean" "$DIR/catalog/fixtures/review-bench/sample-defect-model-id" "$FX/"
  echo "VERDICT: APPROVE" > "$T/answer"
}
run() { # run [VAR=value ...] -- <args...> -> $T/o $T/e $RC
  local ev=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do ev+=("$1"); shift; done
  shift
  env HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$FX" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
      REVIEW_BENCH_BEAT="$T/beat.sh" REVIEW_BENCH_COST_CSV="$T/h/logs/cost.csv" "${ev[@]}" \
      "$DIR/bin/review-bench.sh" "$@" >"$T/o" 2>"$T/e"; RC=$?
}
calls() { cat "$T/n" 2>/dev/null || echo 0; }
CD() { echo "$T/h/state/review-bench/cells"; }
SF() { local f; f=$(ls "$T"/h/state/review-bench/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].json 2>/dev/null | head -1); echo "${f:-$T/h/state/review-bench/none.json}"; }
scores() { jq -c --argjson i "$1" '.runs[$i].scores | map(del(.usd_per_review, .s_per_review, .timeouts))' "$(SF)" 2>/dev/null; }

# ---- L1: reuse with 0 calls
reset; run -- --model m@claude --lane review.trivial
[ "$RC" -eq 0 ] && [ "$(calls)" = 2 ] && ok || bad "L1 first run rc=$RC calls=$(calls) err=$(cat "$T/e")"
[ "$(ls "$(CD)" 2>/dev/null | wc -l)" = 2 ] && ok || bad "L1 cell files after run 1: $(ls "$(CD)" 2>/dev/null | wc -l)"
run -- --model m@claude --lane review.trivial
[ "$RC" -eq 0 ] && [ "$(calls)" = 2 ] && ok || bad "L1 second run made calls: rc=$RC calls=$(calls)"
[ "$(jq -r '[.runs[-1].cells[].reused]|add' "$(SF)" 2>/dev/null)" = 2 ] && ok || bad "L1 second run reused != 2"
[ -n "$(scores 0)" ] && [ "$(scores 0)" = "$(scores 1)" ] && ok || bad "L1 scores differ: $(scores 0) vs $(scores 1)"
grep -q 'ledger prune' "$T/e" && bad "L1 printed a prune line with nothing old: $(cat "$T/e")" || ok

# ---- L2: --fresh bypasses the read, not the write
echo "VERDICT: BLOCK" > "$T/answer"
before=$(cat "$(CD)"/*.json | md5sum)
run -- --model m@claude --lane review.trivial --fresh
[ "$RC" -eq 0 ] && [ "$(calls)" = 4 ] && ok || bad "L2 --fresh calls=$(calls) rc=$RC"
[ "$(ls "$(CD)" | wc -l)" = 2 ] && ok || bad "L2 cell files: $(ls "$(CD)" | wc -l)"
[ "$(cat "$(CD)"/*.json | md5sum)" != "$before" ] && ok || bad "L2 --fresh did not rewrite the cells"
[ "$(jq -r '[.verdict]|.[0]' "$(CD)"/*.json | sort -u)" = block ] && ok || bad "L2 rewritten cells do not hold the new verdict"
[ "$(jq -r '[.runs[-1].cells[].reused]|add' "$(SF)")" = 0 ] && ok || bad "L2 --fresh cells marked reused"

# ---- L3: billed, no verdict -> stored null, not bought again
reset; echo "I looked at the diff and have no opinion." > "$T/answer"
run -- --model m@claude --lane review.trivial
[ "$RC" -eq 0 ] && [ "$(calls)" = 2 ] && ok || bad "L3 first run rc=$RC calls=$(calls)"
[ "$(ls "$(CD)" 2>/dev/null | wc -l)" = 2 ] && ok || bad "L3 no-verdict cells not stored"
[ "$(jq -r '.verdict' "$(CD)"/*.json 2>/dev/null | sort -u)" = null ] && [ "$(jq -r '.pass' "$(CD)"/*.json 2>/dev/null | sort -u)" = null ] \
  && ok || bad "L3 stored cell not null: $(cat "$(CD)"/*.json 2>/dev/null)"
run -- --model m@claude --lane review.trivial
[ "$(calls)" = 2 ] && ok || bad "L3 a billed null was bought again (calls=$(calls))"
[ "$(jq -r '.runs[-1].scores[0].null_cells' "$(SF)")" = 2 ] && ok || bad "L3 reused null cells not counted null"

# ---- L4: prune at the start of a run
reset; mkdir -p "$(CD)"
echo '{"verdict":"approve","pass":true}' > "$(CD)/old40.json"; touch -d '40 days ago' "$(CD)/old40.json"
echo '{"verdict":"approve","pass":true}' > "$(CD)/young1.json"; touch -d '1 day ago' "$(CD)/young1.json"
run -- --model m@claude --lane review.trivial
[ "$RC" -eq 0 ] && ok || bad "L4 rc=$RC err=$(cat "$T/e")"
[ ! -e "$(CD)/old40.json" ] && ok || bad "L4 the 40-day cell was not pruned"
[ -e "$(CD)/young1.json" ] && ok || bad "L4 the 1-day cell was pruned"
[ "$(grep -c '^review-bench: ledger prune: 1 cell(s) older than 30 day(s)$' "$T/e")" = 1 ] \
  && ok || bad "L4 prune line (want exactly 1): $(grep 'prune' "$T/e")"
[ "$(ls "$(CD)" | wc -l)" = 3 ] && ok || bad "L4 cells after run: $(ls "$(CD)")"
# the prune happens before the first spend: a cell pruned is never reused
grep -n 'ledger prune' "$T/e" >/dev/null && ok || bad "L4 no prune line on stderr"
# a custom window: 10 days prunes a 20-day cell, the line names 10
touch -d '20 days ago' "$(CD)/young1.json"
run REVIEW_BENCH_REUSE_DAYS=10 -- --model m@claude --lane review.trivial
[ ! -e "$(CD)/young1.json" ] && grep -q '^review-bench: ledger prune: 1 cell(s) older than 10 day(s)$' "$T/e" \
  && ok || bad "L4 10-day window: $(ls "$(CD)") $(grep prune "$T/e")"
# a dry run reads no ledger and prunes nothing
touch -d '40 days ago' "$(CD)"/*.json
run -- --model m@claude --lane review.trivial --dry-run
[ "$(ls "$(CD)" | wc -l)" = 2 ] && ok || bad "L4 a dry run pruned: $(ls "$(CD)")"

# ---- L5: window 0 = no reuse and no prune
reset; mkdir -p "$(CD)"
echo '{"verdict":"approve","pass":true}' > "$(CD)/old40.json"; touch -d '40 days ago' "$(CD)/old40.json"
run REVIEW_BENCH_REUSE_DAYS=0 -- --model m@claude --lane review.trivial
[ "$RC" -eq 0 ] && [ -e "$(CD)/old40.json" ] && ok || bad "L5 window 0 pruned (rc=$RC)"
grep -q 'ledger prune' "$T/e" && bad "L5 window 0 printed a prune line" || ok
[ "$(calls)" = 2 ] && ok || bad "L5 calls=$(calls)"
# a non-integer window uses the fallback (30): the 40-day cell goes
run REVIEW_BENCH_REUSE_DAYS=abc -- --model m@claude --lane review.trivial
[ ! -e "$(CD)/old40.json" ] && ok || bad "L5 non-integer window did not use the 30-day fallback"

# ---- direct: no ledger dir = nothing to prune, rc 0; prune never deletes a non-json file
mkdir -p "$T/st/review-bench/cells"; echo x > "$T/st/review-bench/cells/keep.txt"; touch -d '90 days ago' "$T/st/review-bench/cells/keep.txt"
out=$(RB_STATE="$T/none" bash -c '. "$1"; rb_ledger_get abc; echo "rc=$?"' _ "$DIR/bin/lib/review-bench-ledger.sh" 2>&1)
[ "$out" = "rc=1" ] && ok || bad "direct: no ledger dir: $out"
RB_STATE="$T/st" bash -c '. "$1"; rb_ledger_get abc' _ "$DIR/bin/lib/review-bench-ledger.sh" >/dev/null 2>&1
[ -e "$T/st/review-bench/cells/keep.txt" ] && ok || bad "direct: prune deleted a non-json file"

[ ! -s "$T/shim.log" ] && ok || bad "vendor shims were called: $(cat "$T/shim.log")"

echo "review-bench-ledger: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
