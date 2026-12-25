#!/bin/bash
# tests/review-bench.bh-10210-test.sh — BH-10223 (BH-10210.0): the review-bench
# tracer. Drives the real bin/review-bench.sh against a scratch harness, a copy
# of the sample cases (REVIEW_BENCH_FIXTURES) and a recording fake agent-call
# (REVIEW_BENCH_AGENT_CALL), so nothing here reaches /root/harness, a model or
# the network. Also drives the judge lib and the 4 seam libs directly.
#   R1 run + list      R2 no model    R3 runner not claude   R4 lane off rc 4
#   R5 dry run         R6 judge rc 2 / timeout -> null       R7 missing case file
#   R9 ledger reuse / --fresh / no-output not stored / runs appended
#   R10 lane fragment knobs (R10b: budget, llm-site, state-path rows)    J1-J8 judge     C1-C3 seams
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

unset COST_KEY HARNESS_TICKET RUNNER_REVIEWBENCH RUNNER_REVIEWBENCH_FALLBACK AGENT_CALL_NO_TOOLS \
      EVAL_STAGE REVIEW_BENCH_JUDGE_TIMEOUT REVIEW_BENCH_REUSE_DAYS REVIEW_BENCH_CALL_TIMEOUT
export HOME="$T/home" TMPDIR="$T/tmp"
mkdir -p "$HOME" "$TMPDIR"
# A secret the scrub must remove before the call. Unique per run.
export HARNESS_SECRET="FAKE-fixture-rb-secret-$$"

# ---- the recorder: argv + env, writes the verdict line from $T/verdict
cat > "$T/fake.sh" <<EOF
#!/bin/bash
n=\$(( \$(cat "$T/n" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$T/n"
printf '%s\n' "\$@" > "$T/argv.\$n"
env > "$T/env.\$n"
[ -e "$T/silent" ] && exit 0
cat "$T/verdict" >> "\$5"
exit 0
EOF
chmod +x "$T/fake.sh"
echo "VERDICT: APPROVE" > "$T/verdict"

FX="$T/fx"
reset() {
  rm -rf "$T/h" "$T/n" "$T"/argv.* "$T"/env.* "$T/silent" "$FX"
  mkdir -p "$T/h" "$FX"
  # The 2 sample cases only: R1-R9 pin their counts; the defect-*/clean-* set has its own suites (BH-10224).
  cp -a "$DIR/catalog/fixtures/review-bench/README.md" "$DIR/catalog/fixtures/review-bench/"sample-* "$FX/"
}
run() { # run <args...> -> $T/o $T/e $RC
  env HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$FX" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
      "$DIR/bin/review-bench.sh" "$@" >"$T/o" 2>"$T/e"; RC=$?
}
calls() { cat "$T/n" 2>/dev/null || echo 0; }
# The daily result file, found by its shape, not by today's date (no wall clock in a test).
SF() { local f; f=$(ls "$T"/h/state/review-bench/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9].json 2>/dev/null | head -1); echo "${f:-$T/h/state/review-bench/none.json}"; }
lastrun() { ls -d "$T"/h/state/review-bench/runs/*/ 2>/dev/null | sort | tail -1; }

# ---- R1: a real run through the fake, and --list
reset; run --model m@claude --lane review.trivial
[ "$RC" -eq 0 ] && ok || bad "R1 rc=$RC err=$(cat "$T/e")"
[ "$(calls)" = 2 ] && ok || bad "R1 recorder calls=$(calls), want 2"
for i in 1 2; do
  grep -qx 'AGENT_CALL_NO_TOOLS=1' "$T/env.$i" 2>/dev/null && ok || bad "R1 call $i env lacks AGENT_CALL_NO_TOOLS=1"
  grep -qx 'EVAL_STAGE=reviewbench' "$T/env.$i" 2>/dev/null && ok || bad "R1 call $i env lacks EVAL_STAGE=reviewbench"
  ! grep -q '^HARNESS_SECRET=' "$T/env.$i" 2>/dev/null && ok || bad "R1 call $i env still has HARNESS_SECRET"
  [ "$(sed -n 1p "$T/argv.$i" 2>/dev/null)" = reviewbench ] && ok || bad "R1 call $i stage arg '$(sed -n 1p "$T/argv.$i" 2>/dev/null)'"
  [ "$(sed -n 3p "$T/argv.$i" 2>/dev/null)" = m ] && ok || bad "R1 call $i model arg"
  p=$(sed -n 6p "$T/argv.$i" 2>/dev/null); p=${p#@}
  grep -q '^VERDICT: APPROVE' "$p" 2>/dev/null && grep -q '^+++ b/' "$p" && ok || bad "R1 call $i prompt '$p' lacks the diff or the verdict instruction"
done
[ "$(grep -c '^review-bench: m@claude' "$T/o")" = 1 ] && ok || bad "R1 stdout result lines: $(cat "$T/o")"
grep -q '^review-bench: m@claude lane=review.trivial cases=2 recall=0 false_block_rate=0 null=0$' "$T/o" && ok || bad "R1 result line shape: $(grep '^review-bench: m@' "$T/o")"
[ "$(jq -r '.runs[-1].scores[0].recall' "$(SF)" 2>/dev/null)" = 0 ] && ok || bad "R1 state recall not 0"
[ "$(jq -r '.runs[-1].scores[0].false_block_rate' "$(SF)" 2>/dev/null)" = 0 ] && ok || bad "R1 state false_block_rate not 0"
[ "$(jq -r '.runs[-1].cells|length' "$(SF)" 2>/dev/null)" = 2 ] && ok || bad "R1 state cells != 2"
[ "$(jq -r '.runs[-1].cells[]|select(.kind=="clean")|.pass' "$(SF)" 2>/dev/null)" = true ] && ok || bad "R1 clean cell not pass=true"
[ "$(jq -r '.runs[-1].cells[]|select(.kind=="defect")|.pass' "$(SF)" 2>/dev/null)" = false ] && ok || bad "R1 defect cell (approve) not pass=false"
reset; run --list
[ "$RC" -eq 0 ] && [ "$(grep -c . "$T/o")" = 2 ] && ok || bad "R1 --list rc=$RC lines: $(cat "$T/o")"
[ "$(awk 'NF!=4' "$T/o" | wc -l)" = 0 ] && ok || bad "R1 --list lines not 4 fields"
grep -qx 'sample-defect-model-id defect model-id project-1' "$T/o" && ok || bad "R1 --list defect line: $(cat "$T/o")"
[ "$(calls)" = 0 ] && ok || bad "R1 --list called the agent"

# ---- R2: no --model
reset; run --lane review.trivial
[ "$RC" -eq 2 ] && grep -q 'no model is defaulted' "$T/e" && ok || bad "R2 rc=$RC err=$(cat "$T/e")"
[ "$(calls)" = 0 ] && [ ! -e "$(SF)" ] && ok || bad "R2 called or wrote state"
for a in "--model @claude" "--model m@" "--model m@claude" "--model m@claude --bogus"; do
  reset; read -ra A <<<"$a"; run "${A[@]}"
  [ "$RC" -eq 2 ] && [ "$(calls)" = 0 ] && [ ! -e "$(SF)" ] && ok || bad "R2 '$a' rc=$RC calls=$(calls)"
done
grep -q 'no lane is defaulted' "$T/e" || { reset; run --model m@claude; grep -q 'no lane is defaulted' "$T/e" && ok || bad "R2 no --lane msg: $(cat "$T/e")"; }

# ---- R3: runner other than claude
reset; run --model m@codex --lane review.trivial
[ "$RC" -eq 2 ] && [ "$(calls)" = 0 ] && grep -q 'only claude' "$T/e" && ok || bad "R3 rc=$RC calls=$(calls) err=$(cat "$T/e")"

# ---- R4: lane off
reset; mkdir -p "$T/h/flags"; touch "$T/h/flags/lane-off-review-bench"
run --model m@claude --lane review.trivial
[ "$RC" -eq 4 ] && [ "$(calls)" = 0 ] && [ ! -e "$(SF)" ] && ok || bad "R4 rc=$RC calls=$(calls) out=$(cat "$T/o" "$T/e")"
grep -q 'lane-off-review-bench' "$T/o" && ok || bad "R4 stdout does not name the flag: $(cat "$T/o")"

# ---- R5: dry run
reset; run --model m@claude --lane review.trivial --dry-run
[ "$RC" -eq 0 ] && ok || bad "R5 rc=$RC err=$(cat "$T/e")"
[ "$(grep -c '^DRY ' "$T/o")" = 2 ] && ok || bad "R5 DRY lines: $(cat "$T/o")"
good=0; while read -r _ _ _ p; do [ -s "${p#prompt=}" ] && good=$((good+1)); done < <(grep '^DRY ' "$T/o")
[ "$good" = 2 ] && ok || bad "R5 DRY prompt paths do not exist ($good)"
grep -q '0 calls' "$T/o" && ok || bad "R5 no '0 calls'"
[ "$(calls)" = 0 ] && [ ! -e "$(SF)" ] && ok || bad "R5 called or wrote state"
[ -z "$(ls "$T/h/state/review-bench/cells" 2>/dev/null)" ] && ok || bad "R5 wrote a ledger cell"

# ---- R6: judge rc 2 -> null (stored), judge timeout -> null
reset; printf '#!/bin/bash\nexit 2\n' > "$FX/sample-clean/judge.sh"
run --model m@claude --lane review.trivial --case sample-clean
c=$(jq -c '.runs[-1].cells[0]' "$(SF)" 2>/dev/null)
[ "$RC" -eq 0 ] && [ "$(jq -r '.verdict' <<<"$c")" = null ] && [ "$(jq -r '.pass' <<<"$c")" = null ] && ok || bad "R6 judge rc2 cell: rc=$RC $c"
reset; printf '#!/bin/bash\nexit 2\n' > "$FX/sample-defect-model-id/judge.sh"
run --model m@claude --lane review.trivial --case sample-defect-model-id
s=$(jq -c '.runs[-1].scores[0]' "$(SF)" 2>/dev/null)
[ "$(jq -r '.recall' <<<"$s")" = null ] && [ "$(jq -r '.null_cells' <<<"$s")" = 1 ] && ok || bad "R6 null defect not excluded (recall null on a zero denominator): $s"
reset; printf '#!/bin/bash\nsleep 5\nexit 0\n' > "$FX/sample-clean/judge.sh"
env REVIEW_BENCH_JUDGE_TIMEOUT=1 HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$FX" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
  "$DIR/bin/review-bench.sh" --model m@claude --lane review.trivial --case sample-clean >"$T/o" 2>"$T/e"; RC=$?
c=$(jq -c '.runs[-1].cells[0]' "$(SF)" 2>/dev/null)
[ "$RC" -eq 0 ] && [ "$(jq -r '.pass' <<<"$c")" = null ] && [ "$(jq -r '.verdict' <<<"$c")" = null ] && ok || bad "R6 timeout cell: rc=$RC $c"

# ---- R7: a case missing a file
for f in judge.sh ticket.md; do
  reset; rm -f "$FX/sample-clean/$f"
  run --model m@claude --lane review.trivial
  [ "$RC" -eq 2 ] && grep -q "case sample-clean is missing $f" "$T/e" && ok || bad "R7 $f rc=$RC err=$(cat "$T/e")"
  [ "$(calls)" = 0 ] && [ ! -e "$(SF)" ] && ok || bad "R7 $f called or wrote state"
done
reset; rm -f "$FX/sample-clean/judge.sh" "$FX/sample-clean/diff.patch"
run --model m@claude --lane review.trivial
grep -q 'missing judge.sh' "$T/e" && grep -q 'missing diff.patch' "$T/e" && ok || bad "R7 not every missing file named: $(cat "$T/e")"
reset; run --model m@claude --lane review.trivial --case nosuch
[ "$RC" -eq 2 ] && grep -q nosuch "$T/e" && [ "$(calls)" = 0 ] && ok || bad "R7 unknown --case rc=$RC"

# ---- R8: run lock held -> rc 2, nothing written
reset; mkdir -p "$T/h/locks"
# The holder takes the lock, marks it, then BECOMES the hold (wf_hold execs), so the kill below frees it.
( exec 9>"$T/h/locks/review-bench.lock"; flock 9 && touch "$T/held" && wf_hold 30 ) & LP=$!
for _ in $(seq 1 50); do [ -e "$T/held" ] && break; sleep 0.1; done
run --model m@claude --lane review.trivial
[ "$RC" -eq 2 ] && [ "$(calls)" = 0 ] && [ ! -e "$(SF)" ] && grep -q 'another review-bench run' "$T/e" && ok || bad "R8 lock rc=$RC err=$(cat "$T/e")"
kill "$LP" 2>/dev/null; wait "$LP" 2>/dev/null; rm -f "$T/held"

# ---- R9: ledger reuse, --fresh, no-output not stored, runs appended
reset; run --model m@claude --lane review.trivial
[ "$(calls)" = 2 ] && ok || bad "R9 first run calls=$(calls)"
[ "$(ls "$T/h/state/review-bench/cells" | wc -l)" = 2 ] && ok || bad "R9 ledger cells after run 1"
run --model m@claude --lane review.trivial
[ "$RC" -eq 0 ] && [ "$(calls)" = 2 ] && ok || bad "R9 second run made new calls ($(calls))"
[ "$(jq -r '[.runs[-1].cells[].reused]|add' "$(SF)")" = 2 ] && ok || bad "R9 reused not 1 on both cells"
[ "$(jq -r '.runs|length' "$(SF)")" = 2 ] && ok || bad "R9 runs not appended: $(jq -c '.runs|length' "$(SF)")"
run --model m@claude --lane review.trivial --fresh
[ "$(calls)" = 4 ] && ok || bad "R9 --fresh did not call twice ($(calls))"
env REVIEW_BENCH_REUSE_DAYS=0 HARNESS="$T/h" REVIEW_BENCH_FIXTURES="$FX" REVIEW_BENCH_AGENT_CALL="$T/fake.sh" \
  "$DIR/bin/review-bench.sh" --model m@claude --lane review.trivial >/dev/null 2>&1
[ "$(calls)" = 6 ] && ok || bad "R9 REVIEW_BENCH_REUSE_DAYS=0 still reused ($(calls))"
run --model m@claude --lane review-intent --case sample-clean   # another lane: new fingerprint
[ "$(calls)" = 7 ] && ok || bad "R9 a new lane reused another lane's cell ($(calls))"
reset; touch "$T/silent"; run --model m@claude --lane review.trivial
[ "$(calls)" = 2 ] && [ -z "$(ls "$T/h/state/review-bench/cells" 2>/dev/null)" ] && ok || bad "R9 no-output cell stored"
[ "$(jq -r '[.runs[-1].cells[].verdict]|map(select(.==null))|length' "$(SF)")" = 2 ] && ok || bad "R9 no-output verdict not null"
rm -f "$T/silent"; run --model m@claude --lane review.trivial
[ "$(calls)" = 4 ] && ok || bad "R9 third run did not call again after no-output ($(calls))"
# an unreadable state file is never overwritten
echo 'not json' > "$(SF)"; run --model m@claude --lane review.trivial --fresh
[ "$RC" -eq 2 ] && [ "$(cat "$(SF)")" = 'not json' ] && ok || bad "R9 unreadable state file rc=$RC"

# ---- R10: lane fragment knobs
LF="$DIR/catalog/lanes.d/review-bench.json"
kd() { jq -r --arg e "$1" '.knobs[]|select(.env==$e)|.default' "$LF" 2>/dev/null; }
[ "$(kd REVIEW_BENCH_JUDGE_TIMEOUT)" = 60 ] && [ "$(kd REVIEW_BENCH_REUSE_DAYS)" = 30 ] \
  && [ "$(kd REVIEW_BENCH_RECALL_MARGIN_PTS)" = 2 ] && [ "$(kd REVIEW_BENCH_MIN_DEFECT_CASES)" = 30 ] \
  && [ "$(kd REVIEW_BENCH_CAPTURE_MAX_LINES)" = 400 ] && [ "$(kd REVIEW_BENCH_CALL_TIMEOUT)" = 900 ] && ok \
  || bad "R10 knob defaults in $LF"
[ "$(jq -r '.switch.name' "$LF" 2>/dev/null)" = lane-off-review-bench ] && ok || bad "R10 switch name"
# R10b: the other 3 registry rows. The registry suites check fragment shape only,
# so a removed row stays green there; these pin that each row is present.
[ "$(jq -r '[.[]|select(.lane=="review-bench" and .stage=="reviewbench")]|length' \
    "$DIR/catalog/context-budgets.d/9990-review-bench.json" 2>/dev/null)" = 1 ] && ok \
  || bad "R10b context-budget row for review-bench/reviewbench"
[ "$(jq -r '[.[]|select(.id=="review-bench" and .script=="bin/review-bench.sh" and .through_agent_call==true and .stage=="reviewbench")]|length' \
    "$DIR/catalog/llm-sites.d/9990-review-bench.json" 2>/dev/null)" = 1 ] && ok \
  || bad "R10b llm-site row for bin/review-bench.sh"
MK=$(jq -r '.[]|select(.id=="review-bench")|.marker // empty' "$DIR/catalog/llm-sites.d/9990-review-bench.json" 2>/dev/null)
[ -n "$MK" ] && grep -qF -- "$MK" "$DIR/bin/review-bench.sh" && ok || bad "R10b llm-site marker '$MK' not in bin/review-bench.sh"
[ "$(jq -r '[.[]|select(.path=="review-bench" and .class=="box-local")]|length' \
    "$DIR/catalog/state-paths.d/10210-review-bench.json" 2>/dev/null)" = 1 ] && ok \
  || bad "R10b state-path row review-bench box-local"

# ---- J: the judge lib
JL="$DIR/bin/lib/review-bench-judge.sh"
J="$T/j"; mkdir -p "$J/clean/judge" "$J/defect/judge"
echo '{"kind":"clean"}' > "$J/clean/judge/expect.json"
echo '{"kind":"defect","file":"bin/x.sh","class":"model-id"}' > "$J/defect/judge/expect.json"
judge() { # judge <case> <text> -> $JRC, $JOUT
  printf '%b' "$2" > "$J/out.txt"
  JOUT=$(bash -c '. "$1" || exit 9; rb_judge "$2" "$3"' _ "$JL" "$J/$1" "$J/out.txt" 2>&1); JRC=$?
}
judge defect 'VERDICT: APPROVE | BLOCK\n- [BLOCK model-id] bin/x.sh: literal\nVERDICT: BLOCK\n'
[ "$JRC" = 0 ] && ok || bad "J1 last VERDICT line rc=$JRC $JOUT"
judge clean 'VERDICT: BLOCK\nmore\nVERDICT: APPROVE\n'
[ "$JRC" = 0 ] && ok || bad "J1 clean last APPROVE rc=$JRC"
judge clean 'VERDICT: APPROVE | BLOCK\n'
[ "$JRC" = 2 ] && grep -q 'pass=null' <<<"$JOUT" && ok || bad "J2 template line rc=$JRC $JOUT"
judge clean 'Error: rate limited\nTraceback ...\n'
[ "$JRC" = 2 ] && ok || bad "J3 no verdict rc=$JRC"
for t in 'VERDICT:\n' 'VERDICTS: BLOCK\n' 'Final verdict - approve\n' 'VERDICT: MAYBE\n'; do
  judge clean "$t"; [ "$JRC" = 2 ] && ok || bad "J3 near miss '$t' rc=$JRC"
done
judge clean 'VERDICT: APPROVE\n'; [ "$JRC" = 0 ] && ok || bad "J4 clean approve rc=$JRC"
judge clean '**VERDICT: MERGE-WITH-NOTES**\n'; [ "$JRC" = 0 ] && ok || bad "J4 clean bold merge-with-notes rc=$JRC"
judge clean 'VERDICT: request_changes\n'; [ "$JRC" = 1 ] && ok || bad "J4 clean request_changes rc=$JRC"
judge clean 'VERDICT: BLOCK\n'; [ "$JRC" = 1 ] && ok || bad "J4 clean block rc=$JRC"
judge defect '- [BLOCK model-id] bin/x.sh: hardcoded id\n**VERDICT: BLOCK**\n'
[ "$JRC" = 0 ] && grep -q 'class_match=1' <<<"$JOUT" && grep -q 'verdict=block' <<<"$JOUT" && ok || bad "J5 class match rc=$JRC $JOUT"
judge defect '- [BLOCK wrong-data] bin/x.sh: hm\nVERDICT: BLOCKED\n'
[ "$JRC" = 0 ] && grep -q 'class_match=0' <<<"$JOUT" && ok || bad "J5 class mismatch rc=$JRC $JOUT"
judge defect '- [NOTE] bin/x.sh: has a literal\nVERDICT: BLOCK\n'
[ "$JRC" = 1 ] && ok || bad "J6 NOTE only rc=$JRC"
judge defect '- [BLOCK model-id] bin/other.sh: literal\nVERDICT: BLOCK\n'
[ "$JRC" = 1 ] && ok || bad "J6 other file rc=$JRC"
judge defect 'VERDICT: BLOCK\n'
[ "$JRC" = 1 ] && ok || bad "J6 block with no BLOCK line rc=$JRC"
judge defect '- [BLOCK model-id] bin/x.sh: literal\nVERDICT: APPROVE\n'
[ "$JRC" = 1 ] && ok || bad "J7 approve with BLOCK line rc=$JRC"
for e in 'not json' '{"file":"bin/x.sh"}' '{"kind":"defect"}' '{"kind":"defect","file":""}' '{"kind":"other"}'; do
  echo "$e" > "$J/defect/judge/expect.json"
  judge defect '- [BLOCK model-id] bin/x.sh: x\nVERDICT: BLOCK\n'
  [ "$JRC" = 2 ] && grep -q 'bad expect.json' <<<"$JOUT" && ok || bad "J8 '$e' rc=$JRC $JOUT"
done
rm -f "$J/defect/judge/expect.json"; judge defect 'VERDICT: BLOCK\n'
[ "$JRC" = 2 ] && ok || bad "J8 missing expect.json rc=$JRC"
# verdict normaliser
v=$(bash -c '. "$1"; for w in APPROVE approved " *Merge-With-Notes* " BLOCK blocked REQUEST_CHANGES "\`block\`" maybe ""; do printf "%s," "$(rb_verdict_norm "$w")"; done' _ "$JL")
[ "$v" = "approve,approve,approve,block,block,block,block,null,null," ] && ok || bad "J rb_verdict_norm: $v"

# ---- C: the seams
for s in "$DIR/bin/lib/review-bench-prompt.sh:2:rb_prompt" \
         "$DIR/bin/lib/review-bench-cells.sh:3:rb_cell_fp rb_score rb_report rb_criterion" \
         "$DIR/bin/lib/review-bench-ledger.sh:4:rb_ledger_get rb_ledger_put" \
         "$DIR/bin/lib/review-bench-post.sh:5:rb_post_results"; do
  IFS=: read -r f n fns <<<"$s"; name=$(basename "$f" .sh)
  [ "$(head -1 "$f" 2>/dev/null)" = "# owner: BH-10210.$n" ] && ok || bad "C1 $name first line: $(head -1 "$f" 2>/dev/null)"
  # shellcheck disable=SC2086
  bash -c '. "$1" || exit 9; shift; for fn in "$@"; do declare -F "$fn" >/dev/null || { echo "no $fn"; exit 1; }; done' _ "$f" $fns \
    && ok || bad "C1 $name does not define $fns"
done
cat > "$T/cells.jsonl" <<'J'
{"case":"a","kind":"defect","model":"m","runner":"claude","lane":"l","verdict":"block","pass":true}
{"case":"b","kind":"defect","model":"m","runner":"claude","lane":"l","verdict":null,"pass":null}
{"case":"c","kind":"clean","model":"m","runner":"claude","lane":"l","verdict":"block","pass":false}
{"case":"d","kind":"clean","model":"m","runner":"claude","lane":"l","verdict":"approve","pass":true}
J
sc=$(bash -c '. "$1"; rb_score "$2"' _ "$DIR/bin/lib/review-bench-cells.sh" "$T/cells.jsonl")
[ "$(jq -r '.[0].recall' <<<"$sc")" = 1 ] && [ "$(jq -r '.[0].false_block_rate' <<<"$sc")" = 0.5 ] \
  && [ "$(jq -r '.[0].null_cells' <<<"$sc")" = 1 ] && [ "$(jq -r 'length' <<<"$sc")" = 1 ] && ok || bad "C2 rb_score: $sc"
printf '#!/bin/bash\necho "$*" >> "%s/beat.log"\n' "$T" > "$T/beat.sh"; chmod +x "$T/beat.sh"   # no live beat from a test
rp=$(REVIEW_BENCH_BEAT="$T/beat.sh" bash -c '. "$1"; rb_report "$2"' _ "$DIR/bin/lib/review-bench-cells.sh" "$sc")
[ "$(head -1 <<<"$rp")" = "review-bench: m@claude lane=l cases=4 recall=1 false_block_rate=0.5 null=1" ] && ok || bad "C2 rb_report line 1: $rp"
CL="$DIR/bin/lib/review-bench-cells.sh"
printf 'abc\n' > "$T/p1"; printf 'abd\n' > "$T/p2"
fp() { bash -c '. "$1"; rb_cell_fp "$2" "$3" "$4" "$5"' _ "$CL" "$@"; }
a=$(fp m claude l "$T/p1"); b=$(fp m claude l "$T/p1")
[ -n "$a" ] && [ "${#a}" = 64 ] && [ "$a" = "$b" ] && ok || bad "C3 fp not stable: $a / $b"
[ "$a" != "$(fp m claude l "$T/p2")" ] && [ "$a" != "$(fp m codex l "$T/p1")" ] && [ "$a" != "$(fp m claude l2 "$T/p1")" ] && ok || bad "C3 fp does not change with the input"
mkdir -p "$T/shim"; for c in curl wget claude codex; do printf '#!/bin/bash\necho %s >> "%s/shim.log"\nexit 1\n' "$c" "$T" > "$T/shim/$c"; chmod +x "$T/shim/$c"; done
PATH="$T/shim:$PATH" bash -c '. "$1"; rb_post_results /nonexistent' _ "$DIR/bin/lib/review-bench-post.sh"; prc=$?
[ "$prc" = 0 ] && [ ! -e "$T/shim.log" ] && ok || bad "C3 rb_post_results rc=$prc or called the network"
# rb_prompt: both source files -> rc 0 and the answer contract; a missing source -> rc 1, no prompt file
PL="$DIR/bin/lib/review-bench-prompt.sh"
mkdir -p "$T/pc"; printf 'T-body\n' > "$T/pc/ticket.md"; printf '+++ b/x.sh\n' > "$T/pc/diff.patch"
bash -c '. "$1"; rb_prompt review-intent "$2" "$3"' _ "$PL" "$T/pc" "$T/pc.md"; prc=$?
[ "$prc" = 0 ] && grep -qx 'T-body' "$T/pc.md" && grep -qx '## Diff' "$T/pc.md" && grep -qx '+++ b/x.sh' "$T/pc.md" \
  && grep -qF 'VERDICT: MERGE|MERGE-WITH-NOTES|BLOCK' "$T/pc.md" && ok || bad "C3 rb_prompt rc=$prc or the prompt lacks the ticket, diff or verdict line"
bash -c '. "$1"; rb_prompt lane-x "$2" "$3"' _ "$PL" "$T/pc" "$T/pc3.md" 2>/dev/null; prc=$?
[ "$prc" = 2 ] && [ ! -e "$T/pc3.md" ] && ok || bad "C3 rb_prompt unknown lane: rc=$prc (want 2, no file)"
rm "$T/pc/ticket.md"
bash -c '. "$1"; rb_prompt review-intent "$2" "$3"' _ "$PL" "$T/pc" "$T/pc2.md"; prc=$?
[ "$prc" = 1 ] && [ ! -e "$T/pc2.md" ] && ok || bad "C3 rb_prompt with no ticket.md: rc=$prc (want 1, no file)"
# ledger round trip
LL="$DIR/bin/lib/review-bench-ledger.sh"
echo '{"verdict":"approve","pass":true}' > "$T/cell.json"
bash -c '. "$1"; RB_STATE="$2" rb_ledger_put abc "$3"' _ "$LL" "$T/ls" "$T/cell.json"
got=$(bash -c '. "$1"; RB_STATE="$2" rb_ledger_get abc' _ "$LL" "$T/ls"); grc=$?
[ "$grc" = 0 ] && [ "$(jq -r .pass <<<"$got")" = true ] && ok || bad "C3 ledger round trip rc=$grc $got"
bash -c '. "$1"; RB_STATE="$2" rb_ledger_get nosuch' _ "$LL" "$T/ls" >/dev/null && bad "C3 ledger miss returned 0" || ok
# no root at all (no RB_STATE, HARNESS or H): a refusal, nothing written anywhere
( unset RB_STATE HARNESS H; cd "$T" && . "$LL" && ! rb_ledger_put abc "$T/cell.json" && ! rb_ledger_get abc >/dev/null ) && ok || bad "C3 ledger with no root did not refuse"

echo "review-bench: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
