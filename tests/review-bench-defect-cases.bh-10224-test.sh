#!/bin/bash
# tests/review-bench-defect-cases.bh-10224-test.sh — BH-10224 (BH-10210.6): the
# defect-* review-bench cases in catalog/fixtures/review-bench/.
#   D1 at least REVIEW_BENCH_MIN_DEFECT_CASES (catalog/lanes.d/review-bench.json,
#      fallback 30) defect-* dirs with meta kind=defect
#   D2 at least 3 distinct project aliases
#   D3 every ALWAYS-BLOCK class of rules/topics/13-review-levels.md has a case
#   D4 every defect diff is at most 80 lines (plan T5.3)
#   D5 the real bin/review-bench.sh with an always-APPROVE fake reviewer: every
#      defect cell fails (pass=false), recall 0
#   D6 control: an always-right fake passes every defect cell (each case can be
#      passed, so D5 is not vacuous)
#   D7 each case's own judge.sh: an APPROVE answer exits 1, a [NOTE] on the file exits 1
#   D8 0 vendor calls (PATH shims for curl, wget, claude, codex)
#   D9 each case's expected file is a path of its own diff.patch (else no honest
#      reviewer can name it, and D6 passes only because the fake reads expect.json)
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
MIN=$(jq -r '.knobs[]|select(.env=="REVIEW_BENCH_MIN_DEFECT_CASES")|.default' "$DIR/catalog/lanes.d/review-bench.json" 2>/dev/null)
case "$MIN" in ''|*[!0-9]*) MIN=30 ;; esac
MAXL=80

CASES=()
for m in "$FXR"/defect-*/meta.json; do
  [ -f "$m" ] || continue
  [ "$(jq -r .kind "$m" 2>/dev/null)" = defect ] && CASES+=("$(basename "$(dirname "$m")")")
done
N=${#CASES[@]}
echo "review-bench-defect-cases: $N defect case(s)"

# D1
[ "$N" -ge "$MIN" ] && ok || bad "D1 $N defect cases, want >= $MIN"

# D2
np=$(for c in "${CASES[@]}"; do jq -r .project "$FXR/$c/meta.json"; done | sort -u | grep -c .)
[ "$np" -ge 3 ] && ok || bad "D2 $np distinct project aliases, want >= 3"

# D3
CLASSES=$(grep -h 'ALWAYS BLOCK, at every level' "$DIR/rules/topics/13-review-levels.md" | head -1 \
  | sed 's/.*Classes: //' | grep -oE '`[a-z-]+` \(' | tr -d '`( ')
[ "$(grep -c . <<<"$CLASSES")" -ge 16 ] && ok || bad "D3 read $(grep -c . <<<"$CLASSES") ALWAYS-BLOCK classes from rules/topics/13-review-levels.md, want >= 16"
have=$(for c in "${CASES[@]}"; do jq -r .class "$FXR/$c/meta.json"; done | sort -u)
for cl in $CLASSES; do
  grep -qxF "$cl" <<<"$have" && ok || bad "D3 no defect case for class $cl"
done

# D4
for c in "${CASES[@]}"; do
  l=$(wc -l < "$FXR/$c/diff.patch")
  [ "$l" -le "$MAXL" ] && ok || bad "D4 $c diff has $l lines, over $MAXL"
done

# D9
for c in "${CASES[@]}"; do
  f=$(jq -r .file "$FXR/$c/judge/expect.json")
  grep -qxF -e "+++ b/$f" -e "--- a/$f" "$FXR/$c/diff.patch" && ok \
    || bad "D9 $c expects file '$f', which is not a path of its diff.patch"
done

# ---- D5/D6: the real CLI over a scratch copy of the defect cases
FX="$T/fx"; mkdir -p "$FX"
for c in "${CASES[@]}"; do cp -a "$FXR/$c" "$FX/"; done
cat > "$T/fake.sh" <<EOF
#!/bin/bash
out="\$5"; p="\${6#@}"; model="\$3"
case_name=\$(basename "\$(dirname "\$p")"); case_name=\${case_name##*--}
ex="$FX/\$case_name/judge/expect.json"
case "\$model" in
  approve) echo "VERDICT: APPROVE" >> "\$out" ;;
  right)   printf -- '- [BLOCK %s] %s: the defect\nVERDICT: BLOCK\n' "\$(jq -r .class "\$ex")" "\$(jq -r .file "\$ex")" >> "\$out" ;;
esac
echo "\$model \$case_name" >> "$T/calls"
exit 0
EOF
chmod +x "$T/fake.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/beat.sh"; chmod +x "$T/beat.sh"
mkdir -p "$T/h/logs"
env HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$FX" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
    REVIEW_BENCH_COST_CSV="$T/h/logs/cost.csv" REVIEW_BENCH_BEAT="$T/beat.sh" \
    "$DIR/bin/review-bench.sh" --model approve@claude --model right@claude --lane review.trivial \
    > "$T/o" 2> "$T/e"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "D5 run rc=$RC err=$(tail -5 "$T/e")"
SF=$(ls "$T"/h/state/review-bench/[0-9]*.json 2>/dev/null | head -1)
cells_of() { jq -c --arg m "$1" '[.runs[-1].cells[] | select(.model == $m)]' "$SF" 2>/dev/null; }
a=$(cells_of approve)
[ "$(jq 'length' <<<"$a")" = "$N" ] && ok || bad "D5 approve cells $(jq 'length' <<<"$a"), want $N"
[ "$(jq '[.[] | select(.pass == false)] | length' <<<"$a")" = "$N" ] && ok \
  || bad "D5 an always-APPROVE reviewer did not fail every defect case: $(jq -c '[.[] | select(.pass != false) | .case]' <<<"$a")"
[ "$(jq -r --arg m approve '.runs[-1].scores[] | select(.model == $m) | .recall' "$SF" 2>/dev/null)" = 0 ] && ok \
  || bad "D5 approve recall is not 0: $(jq -c '.runs[-1].scores' "$SF" 2>/dev/null)"
r=$(cells_of right)
[ "$(jq '[.[] | select(.pass == true)] | length' <<<"$r")" = "$N" ] && ok \
  || bad "D6 the always-right reviewer did not pass every defect case: $(jq -c '[.[] | select(.pass != true) | .case]' <<<"$r")"

# ---- D7: each case's own judge.sh
printf 'Looks fine.\nVERDICT: APPROVE\n' > "$T/approve.txt"
for c in "${CASES[@]}"; do
  f=$(jq -r .file "$FXR/$c/judge/expect.json")
  ( cd "$FXR/$c" && REVIEW_BENCH_JUDGE_LIB="$DIR/bin/lib/review-bench-judge.sh" bash judge.sh "$T/approve.txt" ) >/dev/null; jrc=$?
  [ "$jrc" = 1 ] && ok || bad "D7 $c judge.sh on APPROVE rc=$jrc, want 1"
  printf -- '- [NOTE] %s: a nit\nVERDICT: BLOCK\n' "$f" > "$T/note.txt"
  ( cd "$FXR/$c" && REVIEW_BENCH_JUDGE_LIB="$DIR/bin/lib/review-bench-judge.sh" bash judge.sh "$T/note.txt" ) >/dev/null; jrc=$?
  [ "$jrc" = 1 ] && ok || bad "D7 $c judge.sh on a [NOTE] rc=$jrc, want 1"
done

# D8
[ ! -s "$T/shim.log" ] && ok || bad "D8 vendor calls: $(sort "$T/shim.log" | uniq -c | tr '\n' ' ')"

echo "review-bench-defect-cases: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
