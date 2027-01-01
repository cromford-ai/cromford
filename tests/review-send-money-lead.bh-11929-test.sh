#!/bin/bash
# tests/review-send-money-lead.bh-11929-test.sh — BH-11929: the send-money lens beside
# the access lens in the lead review lane. Each case is real ticks of bin/lead-review.sh
# on a request row of example-org/demo-os#1; the jobs worker behind /api/review-plan is the
# real one on node:sqlite, and only bin/agent-call.sh, GitHub and the other routes are stubs.
#   C1  shadow: each lens has one call and one done row, and the lead verdict stays MERGE
#   C2  enforce: the send-money BLOCK is posted beside the access finding, and a second
#       request on the head reads the stored BLOCK with no call
#   C3  the day cap adds the spend of both lenses, and a spend that cannot be read makes
#       no call
#   C4  an empty paid answer is failed, and the access row is still done
#   C5  a call that ends and writes no file takes nothing from the lens before it: no
#       verdict, finding, model or cost of access is in the send-money row
#   C6  an answer with no cost file has an unknown cost, not the cost of access
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/review-send-money-lead.bh-11929-test.sh
# With arguments it runs only those cases (C1 C2 C3 C4 C5 C6). With none it runs them all at the
# same time, each in its own process, scratch tree and worker; a case with no summary
# line is a failure.
# hub-load: every case drives the real lead review tick, the only caller of rs_settle
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/lead-worklist-fixture.bh-4956.sh" || exit 1
. "$(dirname "$0")/lib/lead-gates-fixture.bh-5875.sh" || exit 1
. "$(dirname "$0")/lib/review-specialists-fixture.bh-11928.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got '$2', want '$3'"; }
has() { grep -qF -- "$2" <<<"$3" && ok || bad "$1: '$2' is not in: $3"; }
hasnt() { grep -qF -- "$2" <<<"$3" && bad "$1: '$2' is in: $3" || ok; }
for c in jq flock node curl setsid; do command -v "$c" >/dev/null || { echo "SKIP: $c missing"; exit 0; }; done
if [ $# -eq 0 ]; then
  # The jobs worker imports catalogs that are git-ignored and composed: once, before the cases.
  bash "$(dirname "$0")/../bin/compose-test-catalogs.sh" >/dev/null || { echo "FAIL: setup: compose-test-catalogs"; exit 1; }
  mkdir -p "$T/groups"
  printf '%s\n' C1 C2 C3 C4 C5 C6 | xargs -P 4 -I{} bash -c 'bash "$1" "$2" > "$3/$2" 2>&1; echo "case $2: rc $?" >> "$3/$2"' _ "$0" {} "$T/groups"
  for g in "$T/groups"/*; do
    if grep -q '^SKIP: ' "$g"; then grep '^SKIP: ' "$g"; continue; fi
    p=""; f=""; read -r p f < <(sed -nE 's/^review-send-money-lead\.bh-11929: ([0-9]+) passed, ([0-9]+) failed$/\1 \2/p' "$g")
    PASS=$((PASS + ${p:-0})); FAIL=$((FAIL + ${f:-1}))
    grep -q ': rc 0$' "$g" || cat "$g"
  done
  [ "$(find "$T/groups" -type f | wc -l | tr -d ' ')" = 6 ] || bad "not every case ran"
  echo "review-send-money-lead.bh-11929: $PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ]; exit
fi
RSF_CURL=$(command -v curl)
lwf_setup
lgf_setup
src=0; rsf_setup || src=$?
[ "$src" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
[ -n "${RSF_URL:-}" ] || { echo "setup: the worker did not start: $(cat "$T/rp.err")"; exit 1; }
trap 'rsf_stop; __scratch_exit_trap' EXIT
cp -r "$LWF_SRC/prompts/lead-review.md" "$LWF_SRC/prompts/lead-review.d" "$H/prompts/"; cp "$LWF_SRC"/catalog/review-*.tsv "$H/catalog/" # rl_cap reads its class lists there
# $FX/<stage>.{answer,json}. A lens with no answer file answers nothing. With
# $FX/<stage>.dead the call ends with rc 1 before it writes or empties any file.
cat > "$H/bin/agent-call.sh" <<EOS
#!/bin/bash
st="\$1"; out="\$5"
( flock 9; printf '%s %s\n' "\$st" "\${AGENT_CALL_FP:-}" >> "$T/log/calls" ) 9>"$T/agent.lock"
[ ! -e "$FX/\$st.dead" ] || exit 1
: > "\$out"
if [ -r "$FX/\$st.answer" ]; then cat "$FX/\$st.answer" > "\$out"
elif [ "\$st" = lead-review ]; then printf 'Findings\n- none\n\nVERDICT: MERGE\n' > "\$out"; fi
printf '%s\n' "\$3" > "\$out.model"; printf '%s\n' "\${AGENT_CALL_RUNNERS:-claude}" > "\$out.runner"
[ ! -r "$FX/\$st.json" ] || cp "$FX/\$st.json" "\$out.json"
EOS
chmod +x "$H/bin/agent-call.sh"

KEY="lr-1-${SHA:0:12}"; REP="$H/state/lead-reviews/$KEY.md"
FINDM='- [BLOCK money] src/lib/access/send-email.ts:9: two runs send the same mail, because no row is read before the send. severity: critical; proof: a.ts:9 has no check'
FINDA='- [BLOCK auth-bypass] src/lib/reports/totals.ts:9: a member with no deal access reads the total. severity: critical; proof: totals.ts:9 has no check'
block() { printf 'Findings\n\n%s\n\nVERDICT: BLOCK\n' "$1"; }
CLEAN=$'Findings\n\n- none\n\nVERDICT: MERGE'
calls() { lwf_cnt "^$1 " "$T/log/calls"; }
both() { echo "$(calls review-access)/$(calls review-send-money)"; }
col() { rsf_row "$SHA" "$1" "$2"; } # col <lens> <column>
result() { sed -n 's#^POST /api/lead-reviews/r-1/result ##p' "$T/log/worker" | tail -n 1 | jq -r "$1"; }
# fresh <mode> — PR 1 at $SHA, one file that matches a rule of each lens, one request
fresh() {
  rsf_reset; rsf_rule review.specialists_mode "$1"
  lwf_rows requested 1; rsf_pr 1 "$SHA" 55; jq -nc '{number:55, title:"A plain ticket", body:"Nothing here."}' > "$FX/issue.55"
  lgf_cmp "$SHA" '[["src/lib/access/send-email.ts","modified",1,1,"@@ -1,2 +1,2 @@\n context\n-old\n+new"]]'
  printf 'stub-model claude\n' > "$FX/ladder.review-access"; printf 'money-model claude\n' > "$FX/ladder.review-send-money"
}
lens() { printf '%s\n' "$2" > "$FX/review-$1.answer"; } # lens <lens> <answer>

case_C1() {
  fresh shadow; lens access "$CLEAN"; lens send-money "$(block "$FINDM")"
  echo '{"total_cost_usd":0.11}' > "$FX/review-access.json"; echo '{"total_cost_usd":0.42}' > "$FX/review-send-money.json"; lwf_tick
  eq "C1 calls: access/send-money, lead" "$(both) $(calls lead-review)" "1/1 1"
  has "C1 the guard key of the lens" "~lenssendmoneyr1g1" "$(grep '^review-send-money ' "$T/log/calls")"
  eq "C1 the access row" "$(col access "status || ' ' || verdict || ' ' || cost_usd")" "done MERGE 0.11"
  eq "C1 the send-money row" "$(col send-money "status || ' ' || verdict || ' ' || block_class || ' ' || cost_usd")" "done BLOCK money 0.42"
  eq "C1 the send-money row: who answered" "$(col send-money "reviewer_model || ' ' || reviewer_vendor")" "money-model anthropic"
  eq "C1 the lead verdict" "$(result '"\(.outcome) \(.verdict)"')" "done MERGE"
  has "C1 the whole answer is kept" "$FINDM" "$(jq -r '.detail | fromjson | .body' "$T/art/job-$KEY.lens_send-money")"
  eq "C1 the row names its artifact" "$(col send-money verdict_ref)" "artifact:job-$KEY/lens_send-money"
  has "C1 the report line" "send-money BLOCK (money) by money-model (anthropic), cost \$0.42" "$(grep '^- specialists' "$REP")"
  hasnt "C1 the report has no lens finding" "[BLOCK" "$(cat "$REP")"
}

case_C2() {
  fresh enforce; lens access "$(block "$FINDA")"; lens send-money "$(block "$FINDM")"; lwf_tick
  eq "C2 calls" "$(both)" 1/1
  eq "C2 the posted verdict" "$(result '"\(.outcome) \(.verdict)"')" "done BLOCK"
  has "C2 the finding under its heading" "$FINDM" "$(sed -n '/^## Send-money review$/,$p' "$REP")"
  has "C2 the access finding stays" "$FINDA" "$(sed -n '/^## Access review$/,/^## Send-money review$/p' "$REP")"
  eq "C2 one VERDICT line, the last" "$(grep -c '^VERDICT: ' "$REP")/$(tail -n 1 "$REP")" "1/VERDICT: BLOCK"
  # A new request on the same head, where a lead MERGE stands: the stored findings, no call.
  rm -f "$T/log"/* "$REP"; scratch_rm "$T/jobs"; mkdir -p "$T/jobs"
  jq -nc --arg h "$SHA" '{id:7, repo:"example-org/demo-os", pr:1, head_sha:$h, source:"lead", verdict:"MERGE", reviewer:"stub-model", created_at:"2026-12-28T00:00:00Z"}
    | {standing:., rows:[.], truncated:false}' > "$FX/verdicts.json"
  lwf_tick
  eq "C2 again: calls" "$(both) $(calls lead-review)" "0/0 0"
  eq "C2 again: the posted verdict" "$(result '"\(.outcome) \(.verdict)"')" "done BLOCK"
  has "C2 again: the finding" "$FINDM" "$(cat "$REP")"
}

case_C3() {
  two() { fresh enforce; lens access "$CLEAN"; lens send-money "$CLEAN"; echo "$1" > "$FX/spend.usd"; echo "$2" > "$FX/spend.review-send-money"; }
  two 10 7.5; lwf_tick
  eq "C3 10 + 7.5 + 3 passes 20: calls" "$(both)" 0/0
  has "C3 10 + 7.5 + 3: the report says it" "send-money not finished: the day cap: \$17.5" "$(grep '^- specialists' "$REP")"
  eq "C3 10 + 7.5 + 3: the rows" "$(col access "status || ' ' || attempts") $(col send-money "status || ' ' || attempts")" "planned 0 planned 0"
  two 10 7; lwf_tick
  eq "C3 10 + 7 + 3 is 20: calls" "$(both)" 1/1
  two 0 FAIL; lwf_tick
  eq "C3 one spend cannot be read: calls" "$(both)" 0/0
  eq "C3 one spend cannot be read: the row" "$(col send-money "status || ' ' || attempts")" "planned 0"
  has "C3 one spend cannot be read: said" "the spend of today could not be read" "$(grep '^- specialists' "$REP")"
}

case_C4() {
  fresh enforce; lens access "$CLEAN"; lwf_tick
  eq "C4 calls" "$(both)" 1/1
  eq "C4 the send-money row" "$(col send-money "status || ' ' || attempts") $(col send-money cost_usd) $(col send-money verdict)" "failed 1 null null"
  eq "C4 the access row" "$(col access "status || ' ' || verdict")" "done MERGE"
  has "C4 the report says it" "send-money not finished: the answer is empty" "$(grep '^- specialists' "$REP")"
  eq "C4 the lead verdict" "$(result .verdict)" MERGE
}

case_C5() {
  local a
  for a in MERGE BLOCK; do
    fresh enforce; lens access "$CLEAN"; [ "$a" = MERGE ] || lens access "$(block "$FINDA")"
    echo '{"total_cost_usd":0.11}' > "$FX/review-access.json"; : > "$FX/review-send-money.dead"; lwf_tick
    eq "C5 access $a: calls" "$(both)" 1/1
    eq "C5 access $a: the access row" "$(col access "status || ' ' || verdict || ' ' || cost_usd")" "done $a 0.11"
    eq "C5 access $a: the send-money row" "$(col send-money "status || ' ' || attempts") $(col send-money verdict) $(col send-money block_class) $(col send-money cost_usd)" "failed 1 null null null"
    eq "C5 access $a: the model of the send-money row" "$(col send-money reviewer_model)" "money-model"
    has "C5 access $a: the report says it" "send-money not finished: the answer is empty (agent-call rc 1)" "$(grep '^- specialists' "$REP")"
    hasnt "C5 access $a: the report has no send-money section" "## Send-money review" "$(cat "$REP")"
    eq "C5 access $a: the lead verdict" "$(result .verdict)" "$a"
  done
}

case_C6() {
  fresh shadow; lens access "$CLEAN"; lens send-money "$CLEAN"
  echo '{"total_cost_usd":0.11}' > "$FX/review-access.json"; printf 'gpt-fixture codex\n' > "$FX/ladder.review-send-money"; lwf_tick
  eq "C6 calls" "$(both)" 1/1
  eq "C6 the access row" "$(col access "status || ' ' || cost_usd")" "done 0.11"
  eq "C6 the send-money row" "$(col send-money "status || ' ' || verdict || ' ' || reviewer_model") $(col send-money cost_usd)" "done MERGE gpt-fixture null"
  has "C6 the report line" "send-money MERGE by gpt-fixture (openai), cost unknown" "$(grep '^- specialists' "$REP")"
}

for c in "$@"; do "case_$c"; done
echo "review-send-money-lead.bh-11929: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
