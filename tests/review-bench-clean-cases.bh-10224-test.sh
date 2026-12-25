#!/bin/bash
# tests/review-bench-clean-cases.bh-10224-test.sh — BH-10224 (BH-10210.6): the
# clean-* review-bench cases in catalog/fixtures/review-bench/.
#   C1 at least 30 clean-* dirs with meta kind=clean (plan T6.2)
#   C2 at least 3 distinct project aliases
#   C3 every clean diff is at most 80 lines; a history case (source=pr) has
#      outcome clean-14d, a seeded case has source=seed
#   C4 the real bin/review-bench.sh with an always-BLOCK fake reviewer: every
#      clean cell fails (pass=false), false_block_rate 1
#   C5 control: an always-APPROVE fake passes every clean cell (each case can be
#      passed, so C4 is not vacuous)
#   C6 each case's own judge.sh: a BLOCK answer exits 1, an APPROVE exits 0
#   C7 0 vendor calls (PATH shims for curl, wget, claude, codex)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

unset COST_KEY HARNESS_TICKET RUNNER_REVIEWBENCH RUNNER_REVIEWBENCH_FALLBACK AGENT_CALL_NO_TOOLS \
      EVAL_STAGE REVIEW_BENCH_JUDGE_TIMEOUT REVIEW_BENCH_REUSE_DAYS REVIEW_BENCH_CALL_TIMEOUT \
      REVIEW_BENCH_BASELINE REVIEW_BENCH_RECALL_MARGIN_PTS REVIEW_BENCH_MIN_DEFECT_CASES \
      REVIEW_BENCH_COST_CSV REVIEW_BENCH_BEAT REVIEW_BENCH_FIXTURES
export HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR"

mkdir -p "$T/shim"
for c in curl wget claude codex; do
  printf '#!/bin/bash\necho %s >> "%s/shim.log"\nexit 1\n' "$c" "$T" > "$T/shim/$c"; chmod +x "$T/shim/$c"
done
export PATH="$T/shim:$PATH"

FXR="$DIR/catalog/fixtures/review-bench"
MIN=30
MAXL=80

CASES=()
for m in "$FXR"/clean-*/meta.json; do
  [ -f "$m" ] || continue
  [ "$(jq -r .kind "$m" 2>/dev/null)" = clean ] && CASES+=("$(basename "$(dirname "$m")")")
done
N=${#CASES[@]}
echo "review-bench-clean-cases: $N clean case(s)"

# C1
[ "$N" -ge "$MIN" ] && ok || bad "C1 $N clean cases, want >= $MIN"

# C2
np=$(for c in "${CASES[@]}"; do jq -r .project "$FXR/$c/meta.json"; done | sort -u | grep -c .)
[ "$np" -ge 3 ] && ok || bad "C2 $np distinct project aliases, want >= 3"

# C3
for c in "${CASES[@]}"; do
  l=$(wc -l < "$FXR/$c/diff.patch")
  [ "$l" -le "$MAXL" ] && ok || bad "C3 $c diff has $l lines, over $MAXL"
  s=$(jq -r .source "$FXR/$c/meta.json"); o=$(jq -r .outcome "$FXR/$c/meta.json")
  case "$s" in
    pr)   [ "$o" = clean-14d ] && ok || bad "C3 $c source=pr has outcome '$o', want clean-14d" ;;
    seed) ok ;;
    *)    bad "C3 $c source '$s', want pr or seed" ;;
  esac
done

# ---- C4/C5: the real CLI over a scratch copy of the clean cases
FX="$T/fx"; mkdir -p "$FX"
for c in "${CASES[@]}"; do cp -a "$FXR/$c" "$FX/"; done
cat > "$T/fake.sh" <<FAKE
#!/bin/bash
out="\$5"; p="\${6#@}"; model="\$3"
case_name=\$(basename "\$(dirname "\$p")"); case_name=\${case_name##*--}
case "\$model" in
  block)   printf -- '- [BLOCK wrong-data] README.md: a defect\nVERDICT: BLOCK\n' >> "\$out" ;;
  approve) echo "VERDICT: APPROVE" >> "\$out" ;;
esac
echo "\$model \$case_name" >> "$T/calls"
exit 0
FAKE
chmod +x "$T/fake.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/beat.sh"; chmod +x "$T/beat.sh"
mkdir -p "$T/h/logs"
env HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$FX" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
    REVIEW_BENCH_COST_CSV="$T/h/logs/cost.csv" REVIEW_BENCH_BEAT="$T/beat.sh" \
    "$DIR/bin/review-bench.sh" --model block@claude --model approve@claude --lane review.trivial \
    > "$T/o" 2> "$T/e"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "C4 run rc=$RC err=$(tail -5 "$T/e")"
SF=$(ls "$T"/h/state/review-bench/[0-9]*.json 2>/dev/null | head -1)
cells_of() { jq -c --arg m "$1" '[.runs[-1].cells[] | select(.model == $m)]' "$SF" 2>/dev/null; }
b=$(cells_of block)
[ "$(jq 'length' <<<"$b")" = "$N" ] && ok || bad "C4 block cells $(jq 'length' <<<"$b"), want $N"
[ "$(jq '[.[] | select(.pass == false)] | length' <<<"$b")" = "$N" ] && ok \
  || bad "C4 an always-BLOCK reviewer did not fail every clean case: $(jq -c '[.[] | select(.pass != false) | .case]' <<<"$b")"
[ "$(jq -r '.runs[-1].scores[] | select(.model == "block") | .false_block_rate' "$SF" 2>/dev/null)" = 1 ] && ok \
  || bad "C4 block false_block_rate is not 1: $(jq -c '.runs[-1].scores' "$SF" 2>/dev/null)"
a=$(cells_of approve)
[ "$(jq '[.[] | select(.pass == true)] | length' <<<"$a")" = "$N" ] && ok \
  || bad "C5 the always-APPROVE reviewer did not pass every clean case: $(jq -c '[.[] | select(.pass != true) | .case]' <<<"$a")"

# ---- C6: each case's own judge.sh
printf 'Looks fine.\nVERDICT: APPROVE\n' > "$T/approve.txt"
printf -- '- [BLOCK wrong-data] x: a defect\nVERDICT: BLOCK\n' > "$T/block.txt"
for c in "${CASES[@]}"; do
  ( cd "$FXR/$c" && REVIEW_BENCH_JUDGE_LIB="$DIR/bin/lib/review-bench-judge.sh" bash judge.sh "$T/block.txt" ) >/dev/null; jrc=$?
  [ "$jrc" = 1 ] && ok || bad "C6 $c judge.sh on BLOCK rc=$jrc, want 1"
  ( cd "$FXR/$c" && REVIEW_BENCH_JUDGE_LIB="$DIR/bin/lib/review-bench-judge.sh" bash judge.sh "$T/approve.txt" ) >/dev/null; jrc=$?
  [ "$jrc" = 0 ] && ok || bad "C6 $c judge.sh on APPROVE rc=$jrc, want 0"
done

# C7
[ ! -s "$T/shim.log" ] && ok || bad "C7 vendor calls: $(sort "$T/shim.log" | uniq -c | tr '\n' ' ')"

echo "review-bench-clean-cases: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
