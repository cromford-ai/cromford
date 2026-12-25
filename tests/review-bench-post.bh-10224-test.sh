#!/bin/bash
# hub-load: drives the real bin/review-bench.sh end to end with a stub bin/jobs-client.sh written into a scratch harness; the real jobs client never runs
# tests/review-bench-post.bh-10224-test.sh — BH-10224 (BH-10210.5): rb_post_results
# (bin/lib/review-bench-post.sh) records a run's scores on the jobs worker.
# Driven through the real bin/review-bench.sh with a scratch harness ($T/h),
# the 2 sample cases and a fake agent-call. $T/h/bin/jobs-client.sh is a stub:
# its _jobs_req appends each review-bench body to $T/req.log and answers the HTTP code in
# $T/http. No real worker is reached.
#   P1 200 -> rc 0, the recorded line, one row per score, complete 1
#   P2 a --case run -> complete 0
#   P3 a 500 -> rc 5 and the "not recorded (HTTP 500)" line
#   P4 not configured (no client; client but no JOBS_URL; no secret) -> rc 0,
#      the "not configured" line, 0 requests
#   P5 --dry-run and --list -> 0 requests
#   P6 more rows than REVIEW_BENCH_POST_ROWS -> one POST per chunk
# 0 vendor calls: PATH shims for curl, wget, claude and codex record any call.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

unset COST_KEY HARNESS_TICKET RUNNER_REVIEWBENCH RUNNER_REVIEWBENCH_FALLBACK AGENT_CALL_NO_TOOLS \
      EVAL_STAGE REVIEW_BENCH_JUDGE_TIMEOUT REVIEW_BENCH_REUSE_DAYS REVIEW_BENCH_CALL_TIMEOUT \
      REVIEW_BENCH_BASELINE REVIEW_BENCH_COST_CSV REVIEW_BENCH_BEAT RB_STATE _RB_PRUNED \
      REVIEW_BENCH_POST_ROWS JOBS_URL HARNESS_SECRET HARNESS_SECRET_FILE JOBS_HTTP
export HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR"

mkdir -p "$T/shim"
for c in curl wget claude codex; do
  printf '#!/bin/bash\necho %s >> "%s/shim.log"\nexit 1\n' "$c" "$T" > "$T/shim/$c"; chmod +x "$T/shim/$c"
done
export PATH="$T/shim:$PATH"

cat > "$T/fake.sh" <<EOF
#!/bin/bash
echo "VERDICT: APPROVE" >> "\$5"
exit 0
EOF
chmod +x "$T/fake.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/beat.sh"; chmod +x "$T/beat.sh"

# The stub client: the real one's verb and its JOBS_HTTP contract, no network.
STUB=$(cat <<EOF
# stub bin/jobs-client.sh (tests/review-bench-post.bh-10224-test.sh)
# The lane gate posts liveness through the same client: only review-bench
# requests are recorded and answer the fixture code.
_jobs_req() {
  case "\$2" in /api/review-bench/*) ;; *) JOBS_HTTP=200; echo '{}'; return 0 ;; esac
  printf '%s %s %s\n' "\$1" "\$2" "\${3:-}" >> "$T/req.log"
  JOBS_HTTP=\$(cat "$T/http")
  case "\$JOBS_HTTP" in 2*) echo '{"inserted":1,"deduped":0}'; return 0 ;; *) echo '{"error":"x"}'; return 1 ;; esac
}
EOF
)

FX="$T/fx"
reset() { # reset [noclient]
  rm -rf "$T/h" "$FX" "$T/req.log"
  mkdir -p "$T/h/logs" "$T/h/bin" "$FX"
  [ "${1:-}" = noclient ] || printf '%s\n' "$STUB" > "$T/h/bin/jobs-client.sh"
  cp -a "$DIR/catalog/fixtures/review-bench/sample-clean" "$DIR/catalog/fixtures/review-bench/sample-defect-model-id" "$FX/"
  echo 200 > "$T/http"
}
run() { # run [VAR=value ...] -- <args...> -> $T/o $T/e $RC
  local ev=()
  while [ $# -gt 0 ] && [ "$1" != -- ]; do ev+=("$1"); shift; done
  shift
  env HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$FX" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
      REVIEW_BENCH_BEAT="$T/beat.sh" REVIEW_BENCH_COST_CSV="$T/h/logs/cost.csv" "${ev[@]}" \
      "$DIR/bin/review-bench.sh" "$@" >"$T/o" 2>"$T/e"; RC=$?
}
CFG=(JOBS_URL=http://127.0.0.1:9 HARNESS_SECRET=test-secret)
reqs() { [ -f "$T/req.log" ] && wc -l < "$T/req.log" | tr -d ' ' || echo 0; }
body() { sed -n "${1:-1}p" "$T/req.log" | cut -d' ' -f3-; }
SF() { ls "$T"/h/state/review-bench/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].json 2>/dev/null | head -1; }

# ---- P1: 200 -> rc 0, one row per score, complete 1
reset; run "${CFG[@]}" -- --model m1@claude --model m2@claude --lane review.trivial
[ "$RC" -eq 0 ] && ok || bad "P1 rc=$RC err=$(cat "$T/e") out=$(cat "$T/o")"
[ "$(reqs)" = 1 ] && ok || bad "P1 requests=$(reqs)"
[ "$(cut -d' ' -f1-2 "$T/req.log" 2>/dev/null)" = "POST /api/review-bench/results" ] && ok || bad "P1 method/path: $(cut -d' ' -f1-2 "$T/req.log" 2>/dev/null)"
grep -qx 'review-bench: recorded 2 result row(s) on the jobs worker' "$T/o" && ok || bad "P1 recorded line missing: $(cat "$T/o")"
B=$(body 1)
nsc=$(jq '.runs[-1].scores | length' "$(SF)" 2>/dev/null)
[ "$(jq '.rows | length' <<<"$B" 2>/dev/null)" = 2 ] && [ "$nsc" = 2 ] && ok || bad "P1 rows=$(jq '.rows|length' <<<"$B" 2>/dev/null) scores=$nsc"
[ "$(jq -r '[.rows[].complete] | unique | join(",")' <<<"$B" 2>/dev/null)" = 1 ] && ok || bad "P1 complete != 1: $B"
[ "$(jq -r '[.rows[].model] | sort | join(",")' <<<"$B" 2>/dev/null)" = "m1,m2" ] && ok || bad "P1 models: $B"
rid=$(jq -r '.runs[-1].run_id' "$(SF)" 2>/dev/null)
[ "$(jq -r '[.rows[].run_id] | unique | join(",")' <<<"$B" 2>/dev/null)" = "$rid" ] && ok || bad "P1 run_id != $rid: $B"
# Every field the worker validates is present, with the value of the score.
[ "$(jq -r '.rows[0] | [has("run_id","model","runner","lane","complete","cases","defect_cases","clean_cases","null_cells","recall","false_block_rate","precision","f1","usd_per_review","s_per_review","timeouts","host","run_at")] | all' <<<"$B" 2>/dev/null)" = true ] \
  && ok || bad "P1 a field is missing: $B"
r0=$(jq -c '.rows | sort_by(.model) | .[0] | {model, runner, lane, cases, defect_cases, clean_cases, null_cells, recall, false_block_rate}' <<<"$B" 2>/dev/null)
s0=$(jq -c '.runs[-1].scores | sort_by(.model) | .[0] | {model, runner, lane, cases, defect_cases, clean_cases, null_cells, recall, false_block_rate}' "$(SF)" 2>/dev/null)
[ -n "$r0" ] && [ "$r0" = "$s0" ] && ok || bad "P1 row != score: $r0 vs $s0"
[ "$(jq -r '.rows[0].lane' <<<"$B" 2>/dev/null)" = review.trivial ] && ok || bad "P1 lane"
jq -r '.rows[0].run_at' <<<"$B" 2>/dev/null | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' && ok || bad "P1 run_at not ISO: $B"
grep -Eq '^[0-9A-Za-z_.-]{1,64}$' <<<"$rid" && ok || bad "P1 run_id '$rid' fails the worker's run_id pattern"

# ---- P2: a --case run is not complete
reset; run "${CFG[@]}" -- --model m1@claude --lane review.trivial --case sample-clean
[ "$RC" -eq 0 ] && [ "$(reqs)" = 1 ] && ok || bad "P2 rc=$RC requests=$(reqs) err=$(cat "$T/e")"
[ "$(jq -r '[.rows[].complete] | unique | join(",")' <<<"$(body 1)" 2>/dev/null)" = 0 ] && ok || bad "P2 complete != 0: $(body 1)"

# ---- P3: a 500 -> rc 5 and the line; the state file is still written
reset; echo 500 > "$T/http"
run "${CFG[@]}" -- --model m1@claude --lane review.trivial
[ "$RC" -eq 5 ] && ok || bad "P3 rc=$RC (want 5) out=$(cat "$T/o") err=$(cat "$T/e")"
grep -qF 'review-bench: result not recorded on the jobs worker (HTTP 500)' "$T/o" "$T/e" && ok || bad "P3 line missing: $(cat "$T/o" "$T/e")"
[ -n "$(SF)" ] && [ "$(jq '.runs | length' "$(SF)")" = 1 ] && ok || bad "P3 the state file was not written"
grep -q 'recorded .* result row' "$T/o" && bad "P3 printed the recorded line on a 500" || ok

# ---- P4: not configured -> rc 0, the line, 0 requests
NC='review-bench: result not recorded on the jobs worker (not configured)'
reset noclient; run "${CFG[@]}" -- --model m1@claude --lane review.trivial
[ "$RC" -eq 0 ] && [ "$(reqs)" = 0 ] && ok || bad "P4 no client: rc=$RC requests=$(reqs)"
grep -qxF "$NC" "$T/o" && ok || bad "P4 no client: line missing: $(cat "$T/o")"
reset; run HARNESS_SECRET=test-secret -- --model m1@claude --lane review.trivial
[ "$RC" -eq 0 ] && [ "$(reqs)" = 0 ] && grep -qxF "$NC" "$T/o" && ok || bad "P4 no JOBS_URL: rc=$RC requests=$(reqs) out=$(cat "$T/o")"
reset; run JOBS_URL=http://127.0.0.1:9 -- --model m1@claude --lane review.trivial
[ "$RC" -eq 0 ] && [ "$(reqs)" = 0 ] && grep -qxF "$NC" "$T/o" && ok || bad "P4 no secret: rc=$RC requests=$(reqs) out=$(cat "$T/o")"

# ---- P5: --dry-run and --list post nothing
reset; run "${CFG[@]}" -- --model m1@claude --lane review.trivial --dry-run
[ "$RC" -eq 0 ] && [ "$(reqs)" = 0 ] && ok || bad "P5 --dry-run rc=$RC requests=$(reqs)"
grep -q 'jobs worker' "$T/o" && bad "P5 --dry-run printed a post line: $(cat "$T/o")" || ok
run "${CFG[@]}" -- --list
[ "$RC" -eq 0 ] && [ "$(reqs)" = 0 ] && ok || bad "P5 --list rc=$RC requests=$(reqs)"

# ---- P6: one POST per chunk of REVIEW_BENCH_POST_ROWS rows (the lib, direct)
reset
jq -n '{runs:[{run_id:"20261219T000000Z-1", lane:"review.trivial", scores:[
  {model:"a",runner:"claude",lane:"review.trivial",cases:2,defect_cases:1,clean_cases:1,null_cells:0,recall:1,false_block_rate:0,precision:1,f1:1,usd_per_review:null,s_per_review:null,timeouts:null},
  {model:"b",runner:"claude",lane:"review.trivial",cases:2,defect_cases:1,clean_cases:1,null_cells:0,recall:0,false_block_rate:0,precision:null,f1:null,usd_per_review:0.1,s_per_review:3,timeouts:0},
  {model:"c",runner:"claude",lane:"review.trivial",cases:2,defect_cases:1,clean_cases:1,null_cells:1,recall:null,false_block_rate:1,precision:null,f1:null,usd_per_review:null,s_per_review:null,timeouts:0}]}]}' > "$T/state.json"
out=$(env HARNESS="$T/h" "${CFG[@]}" REVIEW_BENCH_POST_ROWS=2 bash -c '. "$1/bin/lib/review-bench-post.sh"; CASES=(); rb_post_results "$2"' _ "$DIR" "$T/state.json"); rc=$?
[ "$rc" -eq 0 ] && [ "$(reqs)" = 2 ] && ok || bad "P6 rc=$rc requests=$(reqs) out=$out"
[ "$(jq '.rows | length' <<<"$(body 1)")/$(jq '.rows | length' <<<"$(body 2)")" = "2/1" ] && ok || bad "P6 chunk sizes: $(body 1) / $(body 2)"
[ "$out" = 'review-bench: recorded 3 result row(s) on the jobs worker' ] && ok || bad "P6 line: $out"
[ "$(jq -r '.rows[0].run_at' <<<"$(body 1)")" = 2026-12-19T00:00:00Z ] && ok || bad "P6 run_at from run_id: $(body 1)"

[ ! -s "$T/shim.log" ] && ok || bad "vendor shims were called: $(cat "$T/shim.log")"

echo "review-bench-post: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
