#!/bin/bash
# tests/review-bench-selfcheck.bh-10224-test.sh — BH-10224 (BH-10210.3): the
# review-bench scorer, report and criterion, checked with fake reviewers.
# Drives the real bin/review-bench.sh against a scratch harness ($T/h), a
# scratch fixture root of 4 defect + 4 clean cases (renamed copies of the 2
# sample cases) and one fake agent-call whose answer depends on the model:
#   approve = always "VERDICT: APPROVE"
#   block   = always "VERDICT: BLOCK", naming no file
#   right   = the answer the case's judge/expect.json wants
# The fake appends one cost row per call to the scratch cost.csv (the rows
# agent-call.sh writes), so usd/s/timeouts are read the real way.
#   S1 always-APPROVE: recall 0, false_block_rate 0
#   S2 always-BLOCK: false_block_rate 1, recall 0
#   S3 always-right: recall 1, fbr 0, precision 1, f1 1; nulls excluded
#   S4 the 7 metrics on every state row; usd/s/timeouts from the csv; null
#      when the csv is unreadable
#   S5 the criterion table (plan "Failure modes")
#   S6 exactly 1 beat per run
#   S7 mutation: a lib that counts a null cell as a pass makes the S3 null check red
# 0 vendor calls: PATH shims for curl, wget, claude and codex record any call.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
CL="$DIR/bin/lib/review-bench-cells.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

unset COST_KEY HARNESS_TICKET RUNNER_REVIEWBENCH RUNNER_REVIEWBENCH_FALLBACK AGENT_CALL_NO_TOOLS \
      EVAL_STAGE REVIEW_BENCH_JUDGE_TIMEOUT REVIEW_BENCH_REUSE_DAYS REVIEW_BENCH_CALL_TIMEOUT \
      REVIEW_BENCH_BASELINE REVIEW_BENCH_RECALL_MARGIN_PTS REVIEW_BENCH_MIN_DEFECT_CASES \
      REVIEW_BENCH_COST_CSV REVIEW_BENCH_BEAT
export HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR"

# ---- vendor shims: any call is a line in $T/shim.log
mkdir -p "$T/shim"
for c in curl wget claude codex; do
  printf '#!/bin/bash\necho %s >> "%s/shim.log"\nexit 1\n' "$c" "$T" > "$T/shim/$c"; chmod +x "$T/shim/$c"
done
export PATH="$T/shim:$PATH"

# ---- the fixture root: 4 defect + 4 clean cases, each with a unique ticket line
FX="$T/fx"; mkdir -p "$FX"
SRC="$DIR/catalog/fixtures/review-bench"
for i in 1 2 3 4; do
  cp -a "$SRC/sample-defect-model-id" "$FX/defect-s$i"; printf '\ncase defect-s%s\n' "$i" >> "$FX/defect-s$i/ticket.md"
  cp -a "$SRC/sample-clean" "$FX/clean-s$i";            printf '\ncase clean-s%s\n' "$i" >> "$FX/clean-s$i/ticket.md"
done

# ---- the fake agent-call: argv = stage lane model timeout out @prompt
cat > "$T/fake.sh" <<EOF
#!/bin/bash
out="\$5"; p="\${6#@}"; model="\$3"
case_name=\$(basename "\$(dirname "\$p")"); case_name=\${case_name##*--}
ex="$FX/\$case_name/judge/expect.json"
case "\$model" in
  approve) echo "VERDICT: APPROVE" >> "\$out" ;;
  block)   echo "VERDICT: BLOCK" >> "\$out" ;;
  right)
    if [ "\$(jq -r .kind "\$ex")" = defect ]; then
      printf -- '- [BLOCK %s] %s: the defect\nVERDICT: BLOCK\n' "\$(jq -r .class "\$ex")" "\$(jq -r .file "\$ex")" >> "\$out"
    else
      echo "VERDICT: APPROVE" >> "\$out"
    fi ;;
esac
# the cost row agent-call.sh writes: defect cells cost 0.02 and take 4 s,
# clean cells 0.01 and 2 s; clean-s4 timed out (rc 124)
csv="$T/h/logs/cost.csv"
[ -s "\$csv" ] || echo "ts,host,project,stage,runner,model,rc,duration_s,cost_usd,ticket,note" > "\$csv"
c=0.01; d=2; rc=0
case "\$case_name" in defect-*) c=0.02; d=4 ;; esac
[ "\$case_name" = clean-s4 ] && rc=124
echo "2026-12-19T00:00:00Z,box,cromford,reviewbench,claude,\$model,\$rc,\$d,\$c,\$HARNESS_TICKET,n" >> "\$csv"
echo "\$model" >> "$T/calls"
exit 0
EOF
chmod +x "$T/fake.sh"
cat > "$T/beat.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$1" >> "$T/beats"
EOF
chmod +x "$T/beat.sh"

SF() { ls "$T"/h/state/review-bench/[0-9]*.json 2>/dev/null | head -1; }
score_of() { jq -c --arg m "$1" '.runs[-1].scores[] | select(.model == $m)' "$(SF)" 2>/dev/null; }
num() { jq -r ".$2" <<<"$1"; }

# ---- one run, 3 fake reviewers
rm -rf "$T/h" "$T/beats" "$T/calls"; mkdir -p "$T/h/logs"
env HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$FX" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
    REVIEW_BENCH_COST_CSV="$T/h/logs/cost.csv" REVIEW_BENCH_BEAT="$T/beat.sh" \
    "$DIR/bin/review-bench.sh" --model approve@claude --model block@claude --model right@claude \
    --lane review.trivial > "$T/o" 2> "$T/e"; RC=$?
[ "$RC" -eq 0 ] && ok || bad "run rc=$RC err=$(cat "$T/e")"
[ "$(wc -l < "$T/calls" 2>/dev/null)" = 24 ] && ok || bad "run calls=$(wc -l < "$T/calls" 2>/dev/null), want 24"

# S1 always-APPROVE
s=$(score_of approve)
[ "$(num "$s" recall)" = 0 ] && [ "$(num "$s" false_block_rate)" = 0 ] && ok || bad "S1 approve: $s"
[ "$(num "$s" tp)/$(num "$s" fn)/$(num "$s" fp)/$(num "$s" tn)" = 0/4/0/4 ] && ok || bad "S1 tp/fn/fp/tn: $s"
[ "$(num "$s" precision)" = null ] && [ "$(num "$s" f1)" = null ] && ok || bad "S1 precision/f1 not null on a zero denominator: $s"

# S2 always-BLOCK (names no file: every defect is a miss)
s=$(score_of block)
[ "$(num "$s" false_block_rate)" = 1 ] && [ "$(num "$s" recall)" = 0 ] && ok || bad "S2 block: $s"
[ "$(num "$s" tp)/$(num "$s" fn)/$(num "$s" fp)/$(num "$s" tn)" = 0/4/4/0 ] && ok || bad "S2 tp/fn/fp/tn: $s"
[ "$(num "$s" precision)" = 0 ] && [ "$(num "$s" f1)" = null ] && ok || bad "S2 precision 0, f1 null: $s"

# S3 always-right
s=$(score_of right)
[ "$(num "$s" recall)" = 1 ] && [ "$(num "$s" false_block_rate)" = 0 ] && [ "$(num "$s" precision)" = 1 ] \
  && [ "$(num "$s" f1)" = 1 ] && ok || bad "S3 right: $s"
# S3 nulls: 1 tp, 1 fn, 1 null defect; 1 tn, 1 null clean -> recall 0.5, fbr 0, null 2
cat > "$T/nulls.jsonl" <<'J'
{"case":"a","kind":"defect","model":"m","runner":"claude","lane":"l","verdict":"block","pass":true,"fp":"aaaaaaaaaaaa1"}
{"case":"b","kind":"defect","model":"m","runner":"claude","lane":"l","verdict":"approve","pass":false,"fp":"aaaaaaaaaaaa2"}
{"case":"c","kind":"defect","model":"m","runner":"claude","lane":"l","verdict":null,"pass":null,"fp":"aaaaaaaaaaaa3"}
{"case":"d","kind":"clean","model":"m","runner":"claude","lane":"l","verdict":"approve","pass":true,"fp":"aaaaaaaaaaaa4"}
{"case":"e","kind":"clean","model":"m","runner":"claude","lane":"l","verdict":null,"pass":null,"fp":"aaaaaaaaaaaa5"}
J
s3null() { # s3null <lib> -> rc 0 when nulls are excluded from every rate
  local sc
  sc=$(REVIEW_BENCH_COST_CSV=/nonexistent bash -c '. "$1"; rb_score "$2"' _ "$1" "$T/nulls.jsonl" 2>/dev/null) || return 1
  [ "$(jq -r '.[0].recall' <<<"$sc")" = 0.5 ] && [ "$(jq -r '.[0].false_block_rate' <<<"$sc")" = 0 ] \
    && [ "$(jq -r '.[0].null_cells' <<<"$sc")" = 2 ] && [ "$(jq -r '.[0].tp + .[0].fn' <<<"$sc")" = 2 ]
}
s3null "$CL" && ok || bad "S3 nulls not excluded: $(REVIEW_BENCH_COST_CSV=/nonexistent bash -c '. "$1"; rb_score "$2"' _ "$CL" "$T/nulls.jsonl")"
# all-null cells: every rate null, never 0
head -1 "$T/nulls.jsonl" | sed 's/"pass":true/"pass":null/; s/"verdict":"block"/"verdict":null/' > "$T/allnull.jsonl"
sc=$(REVIEW_BENCH_COST_CSV=/nonexistent bash -c '. "$1"; rb_score "$2"' _ "$CL" "$T/allnull.jsonl")
[ "$(jq -r '.[0] | [.recall, .false_block_rate, .precision, .f1] | map(tostring) | join(",")' <<<"$sc")" = null,null,null,null ] \
  && ok || bad "S3 all-null rates not null: $sc"

# S4 the 7 metrics on every state row, and the costs
n=$(jq '[.runs[-1].scores[] | select(has("recall") and has("false_block_rate") and has("precision") and has("f1")
        and has("usd_per_review") and has("s_per_review") and has("timeouts"))] | length' "$(SF)" 2>/dev/null)
[ "$n" = 3 ] && ok || bad "S4 rows with the 7 metrics: $n of 3"
for m in approve block right; do
  s=$(score_of "$m")
  [ "$(num "$s" usd_per_review)" = 0.015 ] && [ "$(num "$s" s_per_review)" = 3 ] && [ "$(num "$s" timeouts)" = 1 ] \
    && ok || bad "S4 $m usd/s/timeouts from the csv: $s"
  for k in cases defect_cases clean_cases defect_pass clean_block null_cells; do
    [ "$(jq -r "has(\"$k\")" <<<"$s")" = true ] || { bad "S4 $m lost the key $k"; break; }
  done
done
cells=$(jq -c '.runs[-1].cells[]' "$(SF)" > "$T/run.jsonl"; echo "$T/run.jsonl")
sc=$(REVIEW_BENCH_COST_CSV="$T/nosuch.csv" bash -c '. "$1"; rb_score "$2"' _ "$CL" "$cells")
[ "$(jq -r '[.[] | .usd_per_review, .s_per_review, .timeouts] | unique | map(tostring) | join(",")' <<<"$sc")" = null ] \
  && ok || bad "S4 unreadable csv must make usd/s/timeouts null: $(jq -c '[.[]|[.usd_per_review,.s_per_review,.timeouts]]' <<<"$sc")"
printf 'just,a,bad,header\n1,2,3,4\n' > "$T/badhdr.csv"
sc=$(REVIEW_BENCH_COST_CSV="$T/badhdr.csv" bash -c '. "$1"; rb_score "$2"' _ "$CL" "$cells")
[ "$(jq -r '.[0].usd_per_review' <<<"$sc")" = null ] && ok || bad "S4 csv with no needed columns not null: $sc"
# report: line 1 shape per score, then the table header
grep -q '^review-bench: right@claude lane=review.trivial cases=8 recall=1 false_block_rate=0 null=0$' "$T/o" && ok \
  || bad "S4 line 1 shape: $(grep '^review-bench: right@' "$T/o")"
grep -qE '^model@runner +lane +recall +false_block_rate +precision +f1 +usd_per_review +s_per_review +timeouts$' "$T/o" && ok \
  || bad "S4 no table header: $(cat "$T/o")"
grep -qE '^right@claude +review\.trivial +1 +0 +1 +1 +0\.015 +3 +1$' "$T/o" && ok || bad "S4 no table row for right: $(cat "$T/o")"

# S6 one beat per run
[ "$(wc -l < "$T/beats" 2>/dev/null)" = 1 ] && ok || bad "S6 beats: $(cat "$T/beats" 2>/dev/null)"
b=$(head -1 "$T/beats" 2>/dev/null)
[ "$(jq -r '.type' <<<"$b" 2>/dev/null)" = review_bench ] && [ "$(jq -r '.rows' <<<"$b")" = 3 ] \
  && [ "$(jq -r '.best_f1' <<<"$b")" = 1 ] && [ "$(jq -r '.lane' <<<"$b")" = review.trivial ] && ok || bad "S6 beat body: $b"
# the default beat is $HARNESS/bin/beat.sh: absent in a scratch harness -> no call, no error
out=$(HARNESS="$T/h" bash -c '. "$1"; rb_report "$2"' _ "$CL" "$(jq -c '.runs[-1].scores' "$(SF)")" 2>&1); brc=$?
[ "$brc" = 0 ] && ! grep -qi 'no such file\|not found' <<<"$out" && ok || bad "S6 default beat absent: rc=$brc $out"
# a beat that fails never fails the report
printf '#!/bin/bash\nexit 7\n' > "$T/badbeat.sh"; chmod +x "$T/badbeat.sh"
REVIEW_BENCH_BEAT="$T/badbeat.sh" bash -c '. "$1"; rb_report "$2"' _ "$CL" '[]' >/dev/null 2>&1 && ok || bad "S6 a failed beat failed the report"

# S5 the criterion. The run above: approve and block are not cheaper than the baseline (equal cost).
grep -q '^criterion: block@claude vs approve@claude lane=review.trivial: not recommended' "$T/o" && ok \
  || bad "S5 run criterion line: $(grep '^criterion' "$T/o")"
mk() { # mk <model> <recall> <fbr> <usd> <tp+fn>
  jq -nc --arg m "$1" --argjson r "$2" --argjson f "$3" --argjson u "$4" --argjson d "$5" \
    '{model:$m, runner:"claude", lane:"l", recall:$r, false_block_rate:$f, usd_per_review:$u, tp:0, fn:$d}'
}
crit() { # crit <models> <score objects...> -> stdout of rb_criterion
  local models="$1"; shift
  local js; js=$(printf '%s\n' "$@" | jq -sc .)
  bash -c '. "$1"; read -ra MODELS <<<"$2"; rb_criterion "$3"' _ "$CL" "$models" "$js"
}
BASE=$(mk base 0.9 0.1 0.10 30)
want() { # want <recommend|not> <label> <output>
  if [ "$1" = recommend ]; then grep -q ': recommend' <<<"$3" && ! grep -q 'not recommended' <<<"$3" && ok || bad "S5 $2 want recommend: $3"
  else grep -q 'not recommended' <<<"$3" && ok || bad "S5 $2 want not recommended: $3"; fi
}
want recommend "recall exactly base-0.02" "$(crit 'base' "$BASE" "$(mk c 0.88 0.1 0.05 30)")"
want not       "recall base-0.0201"      "$(crit 'base' "$BASE" "$(mk c 0.8799 0.1 0.05 30)")"
want recommend "fbr equal"               "$(crit 'base' "$BASE" "$(mk c 0.9 0.1 0.05 30)")"
want not       "fbr +0.01"               "$(crit 'base' "$BASE" "$(mk c 0.9 0.11 0.05 30)")"
want not       "29 scored defect"        "$(crit 'base' "$BASE" "$(mk c 0.9 0.1 0.05 29)")"
want recommend "30 scored defect"        "$(crit 'base' "$BASE" "$(mk c 0.9 0.1 0.05 30)")"
want not       "equal cost"              "$(crit 'base' "$BASE" "$(mk c 0.9 0.1 0.10 30)")"
o=$(crit 'base' "$BASE" "$(mk c null 0.1 0.05 30)"); want not "null recall" "$o"
grep -q 'null recall' <<<"$o" && ok || bad "S5 null recall reason: $o"
want not       "null usd"                "$(crit 'base' "$BASE" "$(mk c 0.9 0.1 null 30)")"
want not       "null baseline usd"       "$(crit 'base' "$(mk base 0.9 0.1 null 30)" "$(mk c 0.9 0.1 0.05 30)")"
o=$(crit 'base@claude' "$BASE" "$(mk c 0.88 0.1 0.05 30)")
grep -qx 'criterion: c@claude vs base@claude lane=l: recommend.*' <<<"$o" && ok || bad "S5 line shape: $o"
# baseline: the first --model, or REVIEW_BENCH_BASELINE
o=$(crit 'c base' "$BASE" "$(mk c 0.88 0.1 0.05 30)")
grep -q '^criterion: base@claude vs c@claude' <<<"$o" && ok || bad "S5 baseline = first --model: $o"
o=$(REVIEW_BENCH_BASELINE=base@claude crit 'c base' "$BASE" "$(mk c 0.88 0.1 0.05 30)")
grep -q '^criterion: c@claude vs base@claude' <<<"$o" && want recommend "REVIEW_BENCH_BASELINE" "$o" || bad "S5 REVIEW_BENCH_BASELINE: $o"
# knobs: margin 0 refuses 0.88; min 40 refuses 30; a non-integer knob uses its fallback
want not       "margin 0"   "$(REVIEW_BENCH_RECALL_MARGIN_PTS=0 crit 'base' "$BASE" "$(mk c 0.88 0.1 0.05 30)")"
want not       "min 40"     "$(REVIEW_BENCH_MIN_DEFECT_CASES=40 crit 'base' "$BASE" "$(mk c 0.9 0.1 0.05 30)")"
want recommend "bad knobs"  "$(REVIEW_BENCH_RECALL_MARGIN_PTS=x REVIEW_BENCH_MIN_DEFECT_CASES=1.5 crit 'base' "$BASE" "$(mk c 0.88 0.1 0.05 30)")"
o=$(crit 'base' "$BASE"); [ "$o" = "criterion: one model, no comparison" ] && ok || bad "S5 one model: $o"

# S7 mutation: count a null cell as a pass, and the S3 null check goes red
sed 's/select(\.pass == true)/select(.pass != false)/' "$CL" > "$T/mut.sh"
! cmp -s "$CL" "$T/mut.sh" && ok || bad "S7 the mutation did not apply"
s3null "$T/mut.sh" && bad "S7 the null check stayed green on a lib that counts null as pass" || ok

# 0 vendor calls
[ ! -e "$T/shim.log" ] && ok || bad "vendor shims were called: $(cat "$T/shim.log")"

echo "review-bench-selfcheck: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
