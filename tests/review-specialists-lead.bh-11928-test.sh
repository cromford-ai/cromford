#!/bin/bash
# tests/review-specialists-lead.bh-11928-test.sh — BH-11928: a specialist lens in the
# lead review lane. Each case is one real tick of bin/lead-review.sh on a request row
# of example-org/demo-os#1; the jobs worker behind /api/review-plan is the real one on
# node:sqlite, and only bin/agent-call.sh, GitHub and the other routes are stubs.
#   L1  shadow, lens BLOCK: the lead verdict stays MERGE, the row has the BLOCK
#   L2  enforce, lens BLOCK: the report is a BLOCK that the real land lane posts, with
#       CHANGES_REQUESTED; a lead BLOCK keeps its own findings beside the lens's; a
#       lens MERGE changes nothing; the review level cap applies to a lens finding
#   L3  a standing lead MERGE and an owed lens: 1 lens call, 0 lead calls; the same for
#       a stored BLOCK (0 calls); an unfinished lens ends the request with no verdict;
#       L3c a request that asks for the lenses only never buys a second lead review
#   L4  a lost claim makes 0 calls     L5 rc 75 and a rate limit return the row to
#       planned with attempts unchanged; rc 124 on the same path is failed with 1
#   L6  an empty paid answer and a call that hit its time limit (rc 124) are failed,
#       attempts 1, and an unknown cost is null
#   L10 the walk through the route: a row that refuses with nothing billed (rc 78) gives
#       way to the next one in the same claim; any other end stops the walk
#   L7  a moved head, L8 the day cap, no time left or an unreadable spend: 0 calls
#   L9  SIGTERM leaves running, claimable after the window
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/review-specialists-lead.bh-11928-test.sh
# With arguments it runs only those cases (L1 L2 L2b L3 L3b L3c L4 L5 L6 L7 L8 V L9 L10). With
# none it runs them all, four groups at a time: each group is its own process with its
# own scratch tree and worker, and a group with no summary line is a failure.
# hub-load: every case drives the real lead review tick, and L2 the real land lane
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
  mkdir -p "$T/groups"
  printf '%s\n' L2b L3b L3c L2 "L3 V" L5 L6 L8 "L1 L4 L7" L9 L10 | xargs -P 4 -I{} bash -c 'bash "$1" $2 > "$3/${2// /-}" 2>&1; echo "group $2: rc $?" >> "$3/${2// /-}"' _ "$0" {} "$T/groups"
  for g in "$T/groups"/*; do
    if grep -q '^SKIP: ' "$g"; then grep '^SKIP: ' "$g"; continue; fi
    read -r p f < <(sed -nE 's/^review-specialists-lead\.bh-11928: ([0-9]+) passed, ([0-9]+) failed$/\1 \2/p' "$g")
    PASS=$((PASS + ${p:-0})); FAIL=$((FAIL + ${f:-1})); p=""; f=""
    grep -q ': rc 0$' "$g" || cat "$g"
  done
  [ "$(find "$T/groups" -type f | wc -l | tr -d ' ')" = 11 ] || bad "not every group ran"
  echo "review-specialists-lead.bh-11928: $PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ]; exit
fi
RSF_CURL=$(command -v curl)
lwf_setup
lgf_setup
src=0; rsf_setup || src=$?
[ "$src" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
[ -n "${RSF_URL:-}" ] || { echo "setup: the worker did not start: $(cat "$T/rp.err")"; exit 1; }
trap 'rsf_stop; __scratch_exit_trap' EXIT
cp -r "$LWF_SRC/prompts" "$H/"; cp "$LWF_SRC"/catalog/review-*.tsv "$H/catalog/" # rl_cap reads its class lists there
[ -r "$H/bin/lib/review-specialists.sh" ] && ok || bad "setup: the lead-review closure has no bin/lib/review-specialists.sh"

# One stage at a time: $FX/<stage>.{answer,rc,json,hook,block}. A lens with no answer
# file answers nothing (the output file stays empty).
cat > "$H/bin/agent-call.sh" <<EOF
#!/bin/bash
st="\$1"; out="\$5"
( flock 9; printf '%s %s\n' "\$st" "\${AGENT_CALL_FP:-}" >> "$T/log/calls" ) 9>"$T/agent.lock"
[ ! -r "$FX/\$st.hook" ] || . "$FX/\$st.hook"
while [ -e "$FX/\$st.block" ]; do sleep 0.05; done   # soak-ok: polls for the file that the case removes
: > "\$out"
if [ -r "$FX/\$st.answer" ]; then cat "$FX/\$st.answer" > "\$out"
elif [ "\$st" = lead-review ]; then printf 'Findings\n- none\n\nVERDICT: MERGE\n' > "\$out"; fi
printf '%s\n' "\$3" > "\$out.model"; printf '%s\n' "\${AGENT_CALL_RUNNERS:-claude}" > "\$out.runner"
[ ! -r "$FX/\$st.json" ] || cp "$FX/\$st.json" "\$out.json"
exit "\$(cat "$FX/\$st.rc" 2>/dev/null || echo 0)"
EOF
chmod +x "$H/bin/agent-call.sh"

DEMO=example-org/demo-os; KEY="lr-1-${SHA:0:12}"; REP="$H/state/lead-reviews/$KEY.md"
FIND='- [BLOCK auth-bypass] src/lib/reports/totals.ts:9: a member with no deal access reads the total through /api/totals'
BLOCKA=$(printf 'PATH: src/lib/reports/totals.ts:9 | aggregate | NOT REFUSED | no test\n\nFindings\n\n%s\n- [NOTE] a.txt:2: no test\n\nVERDICT: BLOCK' "$FIND")
CLEANA=$'PATH: a.txt:2 | page | requireViewer | tests/a.test.ts\n\nFindings\n\n- none\n\nVERDICT: MERGE'
calls() { lwf_cnt "^$1 " "$T/log/calls"; }
col() { rsf_row "$SHA" access "$1"; }
report() { cat "$REP" 2>/dev/null; }
# result <jq filter> — of the last result this tick posted for the request
result() { sed -n 's#^POST /api/lead-reviews/r-1/result ##p' "$T/log/worker" | tail -n 1 | jq -r "$1"; }
# fresh <mode> [tier] — PR 1 at $SHA, a permission file in its compare, one request
fresh() {
  rsf_reset; rsf_rule review.specialists_mode "$1"
  lwf_rows requested 1; rsf_pr 1 "$SHA" 55; jq -nc '{number:55, title:"A plain ticket", body:"Nothing here."}' > "$FX/issue.55"
  lgf_cmp "$SHA" '[["src/lib/access/x.ts","modified",1,1,"@@ -1,2 +1,2 @@\n context\n-old\n+new"]]'
  [ -z "${2:-}" ] || rsf_sql "INSERT INTO risk_tiers (repo,pr,head_sha,tier,mode,created_at) VALUES ('$DEMO',1,'$SHA','$2','shadow','2026-12-28T00:00:00Z')"
}
lens() { printf '%s\n' "$1" > "$FX/review-access.answer"; } # lens <answer>
standing() { # standing <verdict> — a lead verdict stands on this head
  jq -nc --arg v "$1" --arg h "$SHA" --arg r "$DEMO" '{id:7, repo:$r, pr:1, head_sha:$h, source:"lead", verdict:$v, reviewer:"stub-model", created_at:"2026-12-28T00:00:00Z"}
    | {standing:., rows:[.], truncated:false}' > "$FX/verdicts.json"
}
again() { rm -f "$T/log"/*; scratch_rm "$T/jobs"; mkdir -p "$T/jobs"; } # a new request on the same head
setrow() { rsf_sql "UPDATE review_plan SET $1 WHERE lens='access'"; }

# ── L1: shadow ──
case_L1() {
fresh shadow; lens "$BLOCKA"; echo '{"total_cost_usd":0.42}' > "$FX/review-access.json"; lwf_tick
eq "L1 lead calls" "$(calls lead-review)" 1
eq "L1 lens calls" "$(calls review-access)" 1
has "L1 the guard key names the claim" "review-access lead:$DEMO#1@$SHA~lensaccessr1g1" "$(cat "$T/log/calls")"
eq "L1 the lead verdict" "$(result '"\(.outcome) \(.verdict) \(.reviewer_model)"')" "done MERGE stub-model"
eq "L1 row: status" "$(col status)" done
eq "L1 row: verdict" "$(col verdict)" BLOCK
eq "L1 row: class" "$(col block_class)" auth-bypass
eq "L1 row: cost" "$(col cost_usd)" 0.42
eq "L1 row: who answered" "$(col "reviewer_model || ' ' || reviewer_runner || ' ' || reviewer_vendor")" "stub-model claude anthropic"
eq "L1 row: ref" "$(col verdict_ref)" "artifact:job-$KEY/lens_access"
has "L1 the whole answer is kept" "PATH: src/lib/reports/totals.ts:9" "$(jq -r '.detail | fromjson | .body' "$T/art/job-$KEY.lens_access")"
has "L1 the report line" "- specialists (BH-11928): mode shadow; access BLOCK (auth-bypass) by stub-model (anthropic), cost \$0.42" "$(report)"
hasnt "L1 the report has no lens finding" "[BLOCK" "$(report)"
eq "L1 the report header" "$(grep -c '^- verdict: MERGE$' <<<"$(report)")" 1
eq "L1 the report's last line" "$(tail -n 1 "$REP")" "VERDICT: MERGE"
eq "L1 '- pr body:' stays the last header line" "$(awk 'NR > 2 && /^$/ { print l; exit } { l = $0 }' "$REP" | cut -c1-10)" "- pr body:"
}

# ── L2: enforce ──
case_L2() {
fresh enforce; lens "$BLOCKA"; lwf_tick
eq "L2 the posted verdict" "$(result '"\(.outcome) \(.verdict)"')" "done BLOCK"
has "L2 the finding under its heading" "$FIND" "$(sed -n '/^## Access review$/,$p' "$REP")"
eq "L2 the report header" "$(grep -c '^- verdict: BLOCK$' "$REP")/$(grep -c '^- verdict: ' "$REP")" 1/1
eq "L2 one VERDICT line, the last" "$(grep -c '^VERDICT: ' "$REP")/$(tail -n 1 "$REP")" "1/VERDICT: BLOCK"
eq "L2 row: class" "$(col block_class)" auth-bypass
eq "L2 an unknown cost is null" "$(col cost_usd)" null
has "L2 an unknown cost is said" "cost unknown" "$(grep '^- specialists' "$REP")"
# The real land lane reads that report and that result.
H2="$T/h2"; mkdir -p "$H2/bin" "$H2/state" "$H2/logs"
for s in bin/lead-review-land.sh bin/lead-verdict.sh bin/jobs-client.sh; do
  cp "$LWF_SRC/$s" "$H2/bin/"; scratch_install_closure "$s" "$H2" >/dev/null || bad "setup: no closure of $s"
done
cp "$H/bin/lane-alert.sh" "$H/bin/alert-line.sh" "$H2/bin/"; cp "$H/fleet.conf" "$H2/"; echo box-hub > "$H2/state/box-name"
printf 'lead-token-fixture\n' > "$FX/lead-token"; chmod 600 "$FX/lead-token"; : > "$FX/art.report"
RES=$(result .)
jq -c --argjson r "$RES" '.[0] += {status:"done", verdict:$r.verdict, reviewer_model:$r.reviewer_model, report_ref:$r.report_ref, job_id:$r.job_id,
  promoted_verdict_at:null, box:"box-demo", detail:null, updated_at:"2026-10-10T03:01:00Z"}' "$FX/rows.json" > "$FX/rows.new" && mv "$FX/rows.new" "$FX/rows.json"
: > "$T/log/worker"
( cd "$T" && HARNESS="$H2" FLEET_CONF="$H2/fleet.conf" bash "$H2/bin/lead-review-land.sh" ) > "$T/land.out" 2>&1; eq "L2 land: rc" "$?" 0
eq "L2 land: the verdict row" "$(sed -n 's#^POST /api/verdicts ##p' "$T/log/worker" | jq -r '"\(.verdict) \(.source) \(.head_sha)"')" "BLOCK lead $SHA"
eq "L2 land: the review" "$(cat "$T/log/reviews" 2>/dev/null)" "1 REQUEST_CHANGES"
has "L2 land: the review holds the lens finding" "$FIND" "$(cat "$T/log/review-body" 2>/dev/null)"
}

# ── L2b: the lens beside the lead verdict ──
case_L2b() {
# A lead BLOCK keeps its findings, so one fix round gets both lists.
fresh enforce; lens "$BLOCKA"; printf 'Findings\n- [BLOCK wrong-data] a.txt:2: the total is wrong\n\nVERDICT: BLOCK\n' > "$FX/lead-review.answer"; lwf_tick
eq "L2 both: lens calls" "$(calls review-access)" 1
eq "L2 both: the findings" "$(grep -c '^- \[BLOCK' "$REP")" 2
eq "L2 both: the posted verdict" "$(result .verdict)" BLOCK
# A clean lens changes no verdict.
fresh enforce; lens "$CLEANA"; lwf_tick
eq "L2 clean: the posted verdict" "$(result .verdict)" MERGE
eq "L2 clean: the row" "$(col "status || ' ' || verdict")" "done MERGE"
hasnt "L2 clean: no section" "## Access review" "$(report)"
has "L2 clean: the report line" "mode enforce; access MERGE by stub-model" "$(report)"
# The prompt's contract: a BLOCK finding makes the verdict BLOCK, whatever word follows it.
fresh enforce; lens "${BLOCKA/VERDICT: BLOCK/VERDICT: MERGE}"; lwf_tick
eq "L2 a BLOCK finding under a MERGE word" "$(result .verdict)/$(col verdict)" BLOCK/BLOCK
# rl_cap reads review.mode for a lens as for the lead: a known nit is a NOTE.
fresh enforce; lens "$(printf 'Findings\n- [BLOCK] a.txt:2: a missing sort indicator\n\nVERDICT: BLOCK')"; lwf_tick
eq "L2 the level cap" "$(result .verdict)/$(col verdict)" MERGE/MERGE-WITH-NOTES
# A BLOCK that names no finding tells a fix round nothing.
fresh enforce; lens "VERDICT: BLOCK"; lwf_tick
eq "L2 a BLOCK with no finding" "$(result .verdict)/$(col status)" MERGE/failed
# Off, no matching rule, or no worker: the review is as before.
fresh off; lens "$BLOCKA"; lwf_tick
eq "L2 off: lens calls, verdict" "$(calls review-access)/$(result .verdict)" 0/MERGE
hasnt "L2 off: no report line" "specialists" "$(report)"
fresh enforce; lens "$BLOCKA"; : > "$FX/rp.fail"; lwf_tick
eq "L2 worker down: lens calls, verdict" "$(calls review-access)/$(result .verdict)" 0/MERGE
}

# ── L3: the lead MERGE stands ──
case_L3() {
fresh enforce; standing MERGE-WITH-NOTES; lens "$CLEANA"; lwf_tick
eq "L3 lead calls" "$(calls lead-review)" 0
eq "L3 lens calls" "$(calls review-access)" 1
eq "L3 the result" "$(result '"\(.outcome) \(.verdict) \(.reviewer_model)"')" "done MERGE-WITH-NOTES lens-only"
eq "L3 the row" "$(col verdict)" MERGE
eq "L3 the word is not kept for a ticket replay" "$(lwf_cnt '^POST /api/lead-ticket-verdicts' "$T/log/worker")" 0
eq "L3 the worktree is gone" "$(find "$H/tmp" -maxdepth 1 -name 'lead-review-lr-*' | wc -l | tr -d ' ')" 0
fresh enforce; standing MERGE; lens "$BLOCKA"; lwf_tick
eq "L3 block: lead calls" "$(calls lead-review)" 0
eq "L3 block: the result" "$(result '"\(.outcome) \(.verdict) \(.reviewer_model)"')" "done BLOCK lens-only"
has "L3 block: the finding" "$FIND" "$(report)"
eq "L3 block: the report title" "$(head -n 1 "$REP")" "# Lead review $KEY ($DEMO#1 at $SHA)"
}

# ── L3b: a stored lens, an unfinished one, and none owed ──
case_L3b() {
# Shadow stored the BLOCK, then the mode changed: no call, and the finding is read back.
fresh shadow; lens "$BLOCKA"; lwf_tick
again; rsf_rule review.specialists_mode enforce; standing MERGE; lwf_tick
eq "L3 stored: calls" "$(calls lead-review)/$(calls review-access)" 0/0
eq "L3 stored: the result" "$(result '"\(.outcome) \(.verdict)"')" "done BLOCK"
has "L3 stored: the finding" "$FIND" "$(report)"
# The same diff on a newer head: the worker carries the BLOCK, and its text comes from
# the run on the older head. When that text is gone, a line for the class says so.
for k in kept lost; do
  fresh shadow; lens "$BLOCKA"; lwf_tick
  rsf_sql "UPDATE review_plan SET head_sha='$(printf '%040d' 5)'"; [ "$k" = kept ] || rm -f "$T/art"/*
  again; rm -f "$REP"; rsf_rule review.specialists_mode enforce; standing MERGE; lwf_tick
  eq "L3 carried, $k: calls, the result" "$(calls lead-review)/$(calls review-access)/$(result .verdict)" 0/0/BLOCK
  if [ "$k" = kept ]; then has "L3 carried: the finding" "$FIND" "$(report)"
  else has "L3 carried, text lost" "- [BLOCK auth-bypass] the access review of this change found this; the text of the finding could not be read" "$(report)"; fi
done
# Not finished: no second MERGE row, no person alerted, and the row is still owed.
fresh enforce; standing MERGE; echo 75 > "$FX/review-access.rc"; lwf_tick
eq "L3 unfinished: the result" "$(result '"\(.outcome) \(.verdict)"')" "superseded null"
has "L3 unfinished: why" "access" "$(result .detail)"
eq "L3 unfinished: the row, lead calls" "$(col status)/$(calls lead-review)" planned/0
# Nothing owed, a standing BLOCK, or shadow: the request gets the review it asked for.
for k in "enforce MERGE done" "enforce BLOCK planned" "shadow MERGE planned"; do
  read -r m w s <<<"$k"; fresh "$m"; lens "$CLEANA"
  if [ "$s" = done ]; then lwf_tick; again; rm -f "$REP"; fi
  standing "$w"; lwf_tick
  eq "L3 $k: lead calls" "$(calls lead-review)" 1
done
}

# ── L3c: a request that asks for the lenses (RS_ASK_NOTE) buys no second lead review ──
case_L3c() {
note() { jq -c '.[0].scope_notes = "auto: builder APPROVE\nauto: specialist-lenses on x"' "$FX/rows.json" > "$FX/rows.new" && mv "$FX/rows.new" "$FX/rows.json"; }
# No rule matches: the plan is stored, nothing is owed, and the standing word is posted again.
fresh enforce; note; standing MERGE; lgf_cmp "$SHA" '[["docs/x.md","modified",1,1,"@@ -1,2 +1,2 @@\n context\n-old\n+new"]]'; lwf_tick
eq "L3c nothing planned: calls" "$(calls lead-review)/$(calls review-access)" 0/0
eq "L3c nothing planned: the router row" "$(rsf_row "$SHA" router status)" done
eq "L3c nothing planned: the result" "$(result '"\(.outcome) \(.verdict) \(.reviewer_model)"')" "done MERGE lens-only"
# The plan cannot be stored: no lead review, no result, the request stays for a later tick.
fresh enforce; note; standing MERGE; : > "$FX/rp.fail"; lwf_tick
eq "L3c worker down: lead calls, results" "$(calls lead-review)/$(lwf_cnt '^POST /api/lead-reviews/r-1/result' "$T/log/worker")" 0/0
has "L3c worker down: the log" "is not stored; left for a later tick" "$(cat "$L")"
# The mode went back to shadow meanwhile: still no second lead review.
fresh shadow; note; standing MERGE; lens "$BLOCKA"; lwf_tick
eq "L3c shadow: calls, the result" "$(calls lead-review)/$(calls review-access)/$(result .verdict)" 0/1/MERGE
# No lead verdict stands: the head needs its lead review, with the lens.
fresh enforce; note; lens "$CLEANA"; lwf_tick
eq "L3c no verdict: calls" "$(calls lead-review)/$(calls review-access)" 1/1
}

# ── L4: a lost claim ──
case_L4() {
fresh enforce; lens "$BLOCKA"
rsf_sql "INSERT INTO review_plan (repo,pr,head_sha,lens,reason,requested_at,status,attempts,runs,mode,updated_at) VALUES ('$DEMO',1,'$SHA','access','x','2026-12-28T00:00:00Z','running',1,1,'enforce','2099-01-01T00:00:00Z')"
lwf_tick
eq "L4 lens calls" "$(calls review-access)" 0
eq "L4 the row is the other run's" "$(col "status || ' ' || runs || ' ' || attempts")" "running 1 1"
eq "L4 the lead verdict" "$(result .verdict)" MERGE
has "L4 the report says it" "access not finished: the row is running" "$(report)"
}

# ── L5: nothing bought ──
case_L5() {
for k in "75 refused" "1 429-too-many-requests"; do
  fresh enforce; echo "${k%% *}" > "$FX/review-access.rc"; lens "$(tr - ' ' <<<"${k#* }")"; lwf_tick
  eq "L5 rc $k: calls" "$(calls review-access)" 1
  eq "L5 rc $k: the row" "$(col "status || ' ' || attempts || ' ' || runs")" "planned 0 1"
  eq "L5 rc $k: the lead verdict" "$(result .verdict)" MERGE
done
has "L5 the row keeps why" "run 1:" "$(col detail)"
# TEST-CHANGE (BH-11928): rc 124 was a transient case here. A time limit can be billed.
fresh enforce; echo 124 > "$FX/review-access.rc"; lens "timeout"; lwf_tick
eq "L5 rc 124: the row" "$(col "status || ' ' || attempts || ' ' || runs")" "failed 1 1"
}

# ── L6: paid, and nothing to read ──
case_L6() {
fresh enforce; lwf_tick
eq "L6 the row" "$(col "status || ' ' || attempts")" "failed 1"
eq "L6 the cost is null" "$(col cost_usd)" null
eq "L6 the verdict is null" "$(col verdict)" null
eq "L6 the lead verdict" "$(result .verdict)" MERGE
# TEST-CHANGE (BH-11928): rc 124 was an L5 case, "nothing bought". A time limit can be
# billed, so it keeps its attempt, and attempts_max ends a head that always times out.
fresh enforce; echo 124 > "$FX/review-access.rc"; lens "timeout"; lwf_tick
eq "L6 rc 124: calls" "$(calls review-access)" 1
eq "L6 rc 124: the row" "$(col "status || ' ' || attempts || ' ' || runs")" "failed 1 1"
eq "L6 rc 124: the lead verdict" "$(result .verdict)" MERGE
has "L6 rc 124: why" "time limit" "$(col detail)"
rm -f "$FX/review-access.rc"
fresh enforce; lens "I could not finish."; echo '{"total_cost_usd":1.25}' > "$FX/review-access.json"; lwf_tick
eq "L6 no verdict line: the row, the cost" "$(col "status || ' ' || cost_usd")" "failed 1.25"
fresh enforce; lens "$BLOCKA"; echo 1 > "$FX/review-access.rc"; lwf_tick
eq "L6 a whole answer counts whatever the rc" "$(col "status || ' ' || verdict")" "done BLOCK"
}

# ── L7: the head moved while the lead model ran ──
case_L7() {
fresh enforce; lens "$BLOCKA"; echo "printf '%040d' 9 > '$FX/head.1'" > "$FX/lead-review.hook"; lwf_tick
eq "L7 calls" "$(calls lead-review)/$(calls review-access)" 1/0
eq "L7 the row" "$(col "status || ' ' || runs")" "planned 0"
}

# ── L8: the money and the time ──
case_L8() {
fresh enforce; lens "$CLEANA"; echo 17.5 > "$FX/spend.usd"; lwf_tick
eq "L8 17.5 + 3 passes 20: lens calls" "$(calls review-access)" 0
eq "L8 the row" "$(col "status || ' ' || runs")" "planned 0"
has "L8 the report says it" "access not finished: the day cap" "$(report)"
fresh enforce; lens "$CLEANA"; echo 17 > "$FX/spend.usd"; lwf_tick
eq "L8 17 + 3 is 20: lens calls" "$(calls review-access)" 1
fresh enforce; lens "$CLEANA"; echo 17.5 > "$FX/spend.usd"; echo 30 > "$FX/settings/review.specialists.usd_cap_day"; lwf_tick
eq "L8 the cap row: lens calls" "$(calls review-access)" 1
fresh enforce; lens "$CLEANA"; echo ": > '$FX/spend.fail'" > "$FX/lead-review.hook"; lwf_tick
eq "L8 an unreadable spend: lens calls" "$(calls review-access)" 0
fresh enforce; lens "$CLEANA"; echo 86400 > "$FX/settings/review.specialists.min_left_s"; lwf_tick
eq "L8 no time left: lens calls" "$(calls review-access)" 0
eq "L8 no time left: the row" "$(col "status || ' ' || runs")" "planned 0"
}

# ── V: the vendor of a high head ──
case_V() {
fresh enforce high; lens "$CLEANA"; lwf_tick
eq "R8 one vendor: the real one is stored" "$(col "vendor_required || ' ' || reviewer_vendor || ' ' || author_vendor")" "1 anthropic anthropic"
has "R8 one vendor: the report says it" "same-vendor" "$(grep '^- specialists' "$REP")"
fresh enforce high; lens "$CLEANA"; printf 'stub-model claude\nopenai/gpt-fixture codex\n' > "$FX/ladder.review-access"; lwf_tick
eq "R8 another vendor answers" "$(col "reviewer_model || ' ' || reviewer_vendor")" "openai/gpt-fixture openai"
hasnt "R8 another vendor: not said" "same-vendor" "$(grep '^- specialists' "$REP")"
}

# ── L9: SIGTERM in the lens call ──
case_L9() {
fresh enforce; lens "$CLEANA"; : > "$FX/review-access.block"
( cd "$T" && HARNESS="$H" FLEET_CONF="$H/fleet.conf" exec setsid bash "$H/bin/lead-review.sh" tick ) > "$T/out" 2>&1 & TP=$!
called() { [ "$(calls review-access)" = 1 ]; }
lwf_wait 60 called && ok || bad "L9 the lens call did not start: $(cat "$L")"
kill -TERM -- "-$TP" 2>/dev/null; wait "$TP" 2>/dev/null
eq "L9 the row" "$(col "status || ' ' || runs || ' ' || attempts")" "running 1 1"
eq "L9 the paid lead review is on disk" "$(tail -n 1 "$REP")" "VERDICT: MERGE"
rm -f "$FX/review-access.block"; standing MERGE
again; setrow "updated_at='2099-01-01T00:00:00Z'"; lwf_tick
eq "L9 inside the window: calls" "$(calls lead-review)/$(calls review-access)" 0/0
again; setrow "updated_at='2026-12-28T00:00:00Z'"; rsf_sql "UPDATE settings SET value='60' WHERE key='review.specialists.retry_after_s'"; lwf_tick
eq "L9 after the window: calls" "$(calls lead-review)/$(calls review-access)" 0/1
has "L9 the new claim has its own guard key" "~lensaccessr2g1" "$(cat "$T/log/calls")"
eq "L9 the row at the end" "$(col "status || ' ' || verdict || ' ' || runs")" "done MERGE 2"
}

# ── L10: the walk through the route, inside one claim ──
# walk <codex 78|ok|rc> <claude 78|ok|rc> — what the call on each runner does
walk() {
  local r v
  : > "$FX/review-access.hook"
  for r in codex claude; do
    v="$1"; shift
    case "$v" in
      78) echo "[ \"\$AGENT_CALL_RUNNERS\" != $r ] || { echo 'AGENT_CALL_REFUSED no-tools: $r fixture reason' > \"\$out\"; exit 78; }" ;;
      ok) ;;
      *) echo "[ \"\$AGENT_CALL_RUNNERS\" != $r ] || { : > \"\$out\"; exit $v; }" ;;
    esac >> "$FX/review-access.hook"
  done
}
rowof() { col "status || ' ' || attempts || ' ' || runs || ' ' || COALESCE(reviewer_runner,'-')"; }
keys() { sed -nE 's/^review-access .*~lensaccess(.*)$/\1/p' "$T/log/calls" | xargs; }
case_L10() {
two() { fresh enforce "${1:-}"; lens "$CLEANA"; printf 'gpt-fixture codex\nstub-model claude\n' > "$FX/ladder.review-access"; }
two; walk 78 ok; lwf_tick
eq "L10 row 1 refuses, row 2 answers: calls" "$(keys)" "r1g1 r1g2"
eq "L10 row 1 refuses, row 2 answers: the row" "$(rowof)" "done 1 1 claude"
has "L10 row 1 refuses, row 2 answers: detail" "codex gpt-fixture: codex fixture reason" "$(col detail)"
two; walk ok ok; lwf_tick
eq "L10 row 1 answers: calls, the row" "$(keys) / $(rowof)" "r1g1 / done 1 1 codex"
two; walk 124 ok; lwf_tick
eq "L10 row 1 hits its time limit: calls, the row" "$(keys) / $(col "status || ' ' || attempts")" "r1g1 / failed 1"
has "L10 row 1 hits its time limit: detail" "time limit" "$(col detail)"
two; walk 75 ok; lwf_tick
eq "L10 row 1 is rc 75: calls, the row" "$(keys) / $(col "status || ' ' || attempts")" "r1g1 / planned 0"
two; walk ok ok; echo 1 > "$FX/review-access.rc"; lens "429 too many requests"; lwf_tick
eq "L10 row 1 is rate limited: calls, the row" "$(keys) / $(col "status || ' ' || attempts")" "r1g1 / planned 0"
two; walk 78 78; lwf_tick
eq "L10 every row refuses: calls, the row" "$(keys) / $(rowof)" "r1g1 r1g2 / failed 1 1 -"
has "L10 every row refuses: the first reason" "codex gpt-fixture: codex fixture reason" "$(col detail)"
has "L10 every row refuses: the second reason" "claude stub-model: claude fixture reason" "$(col detail)"
eq "L10 every row refuses: the cost is null, no alert" "$(col cost_usd) $(cat "$H/logs/ALERTS.log" 2>/dev/null | wc -l | tr -d ' ')" "null 0"
two high; walk 78 ok; lwf_tick
eq "L10 another vendor is needed and refuses: the same vendor is not bought" "$(keys) / $(rowof)" "r1g1 / failed 1 1 -"
}

for c in "$@"; do "case_$c"; done
echo "review-specialists-lead.bh-11928: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
