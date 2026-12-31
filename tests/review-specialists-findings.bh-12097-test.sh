#!/bin/bash
# tests/review-specialists-findings.bh-12097-test.sh — BH-12097: a lens-only run
# (rs_only, bin/lib/review-specialists.sh) that ends BLOCK writes the findings row of
# its head, so the merge record can read which finding stops the merge. Each case is
# one real tick of bin/lead-review.sh on the BH-11928 fixtures; the review_plan worker
# is the real one, and only bin/agent-call.sh, GitHub and the other routes are stubs.
#   F1  a lead MERGE stands and the lens answers BLOCK with a severity and a proof: one
#       PUT of ledger row merge_gate `<repo>@<head>:findings`, and mr_build reads `fail`
#       from that row and from the readiness answer of the real worker
#   F2  the lens answers MERGE: no findings row (the first review wrote that one)
#   F3  the ledger write fails: the result is still `done BLOCK lens-only`
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/review-specialists-findings.bh-12097-test.sh
# hub-load: every case drives the real lead review tick, the only caller of rs_only
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/lead-worklist-fixture.bh-4956.sh" || exit 1
. "$(dirname "$0")/lib/lead-gates-fixture.bh-5875.sh" || exit 1
. "$(dirname "$0")/lib/review-specialists-fixture.bh-11928.sh" || exit 1
. "$(dirname "$0")/lib/merge-record-evidence.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got '$2', want '$3'"; }
for c in jq flock node curl setsid; do command -v "$c" >/dev/null || { echo "SKIP: $c missing"; exit 0; }; done
# The jobs worker imports catalogs that are git-ignored and composed.
bash "$(dirname "$0")/../bin/compose-test-catalogs.sh" >/dev/null || { echo "FAIL: setup: compose-test-catalogs"; exit 1; }
RSF_CURL=$(command -v curl)
lwf_setup
lgf_setup
src=0; rsf_setup || src=$?
[ "$src" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
[ -n "${RSF_URL:-}" ] || { echo "FAIL: setup: the worker did not start: $(cat "$T/rp.err")"; exit 1; }
trap 'rsf_stop; __scratch_exit_trap' EXIT
cp -r "$LWF_SRC/prompts" "$H/"; cp "$LWF_SRC"/catalog/review-*.tsv "$H/catalog/"

# $FX/ledger.fail: each PUT /api/ledger answers 500 and is one line of ledger-refused.
mv "$T/fakebin/curl" "$T/fakebin/curl.rsf"
cat > "$T/fakebin/curl" <<EOS
#!/bin/bash
if [ -e "$FX/ledger.fail" ] && [[ " \$* " == *" https://jobs.test/api/ledger "* ]]; then
  echo refused >> "$T/log/ledger-refused"; printf '{"error":"fixture outage"}\n500'; exit 0
fi
exec "$T/fakebin/curl.rsf" "\$@"
EOS
cat > "$H/bin/agent-call.sh" <<EOF
#!/bin/bash
st="\$1"; out="\$5"
( flock 9; printf '%s\n' "\$st" >> "$T/log/calls" ) 9>"$T/agent.lock"
cat "$FX/\$st.answer" > "\$out" 2>/dev/null
printf '%s\n' "\$3" > "\$out.model"; printf '%s\n' "\${AGENT_CALL_RUNNERS:-claude}" > "\$out.runner"
EOF
chmod +x "$T/fakebin/curl" "$H/bin/agent-call.sh"

DEMO=example-org/demo-os
result() { sed -n 's#^POST /api/lead-reviews/r-1/result ##p' "$T/log/worker" | tail -n 1 | jq -r '"\(.outcome) \(.verdict) \(.reviewer_model)"'; }
finds() { sed -n 's#^PUT /api/ledger ##p' "$T/log/worker" | jq -c 'select(.kind == "merge_gate")'; }
# tick <case> <lens answer> [ledger-down] — PR 1 at $SHA changes a permission file, a
# lead MERGE stands on it and the lenses are in enforce
tick() {
  rsf_reset; rsf_rule review.specialists_mode enforce
  [ -z "${3:-}" ] || touch "$FX/ledger.fail"
  lwf_rows requested 1; rsf_pr 1 "$SHA" 55; jq -nc '{number:55, title:"A plain ticket", body:"Nothing here."}' > "$FX/issue.55"
  lgf_cmp "$SHA" '[["src/lib/access/x.ts","modified",1,1,"@@ -1,2 +1,2 @@\n context\n-old\n+new"]]'
  jq -nc --arg h "$SHA" --arg r "$DEMO" '{id:7, repo:$r, pr:1, head_sha:$h, source:"lead", verdict:"MERGE", reviewer:"stub-model", created_at:"2026-12-28T00:00:00Z"}
    | {standing:., rows:[.], truncated:false}' > "$FX/verdicts.json"
  printf '%s\n' "$2" > "$FX/review-access.answer"
  lwf_tick
  eq "$1 only the lens ran" "$(lwf_cnt '^lead-review$' "$T/log/calls")/$(lwf_cnt '^review-access$' "$T/log/calls")" 0/1
}
BLOCKA=$'PATH: a.txt:2 | page | NOT REFUSED | no test\n\nFindings\n\n- [BLOCK auth-bypass] src/lib/access/x.ts:9: a member with no deal access reads the total. severity: high; proof: GET /api/totals as a member answers 200\n\nVERDICT: BLOCK'
CLEANA=$'PATH: a.txt:2 | page | requireViewer | tests/a.test.ts\n\nFindings\n\n- none\n\nVERDICT: MERGE'

# ── F1 ──
tick F1 "$BLOCKA"
eq "F1 the result" "$(result)" "done BLOCK lens-only"
eq "F1 one findings row" "$(finds | grep -c .)" 1
eq "F1 its key and status" "$(finds | jq -r '"\(.key) \(.status)"')" "$DEMO@$SHA:findings fail"
eq "F1 its verdict, counts and first finding" "$(finds | jq -r '.detail | fromjson | "\(.verdict) \(.count) \(.stopping) \(.first[0].class) \(.first[0].loc)"')" \
  "BLOCK 1 1 auth-bypass src/lib/access/x.ts:9"
# The merge record of that head, from the row above and the answer of the real worker.
E="$T/ev"; mre_green "$E" "$DEMO" 1 "$SHA"
jq -c '.verdict="BLOCK"' "$E/verdict.json" > "$E/.n" && mv "$E/.n" "$E/verdict.json"
mre_ledger "$(finds | jq -r .key)" "$(finds | jq -r .status)" "$(finds | jq -r .detail)" > "$E/findings.json"
"$RSF_CURL" -sS -H 'authorization: Bearer test-secret-fixture' "$RSF_URL/api/review-plan/ready?repo=$DEMO&head=$SHA&pr=1&project=demo-os" \
  | jq -c --arg h "$SHA" '. + {head:$h}' > "$E/specialists.json"
( export HARNESS="$LWF_SRC"; . "$LWF_SRC/bin/lib/merge-record.sh"; mr_build "$E" ) > "$T/rec.json" 2>&1
eq "F1 the record: the gate fails and names the finding" \
  "$(jq -r '.gates[] | select(.id == "specialists") | "\(.result) \(.rule | contains("access") and contains("auth-bypass src/lib/access/x.ts:9"))"' "$T/rec.json" 2>/dev/null)" "fail true"

# ── F2 ──
tick F2 "$CLEANA"
eq "F2 the result" "$(result)" "done MERGE lens-only"
eq "F2 no findings row" "$(finds | grep -c .)" 0

# ── F3 ──
tick F3 "$BLOCKA" ledger-down
eq "F3 the write was tried and refused" "$([ -s "$T/log/ledger-refused" ] && echo yes)" yes
eq "F3 the result" "$(result)" "done BLOCK lens-only"

echo "review-specialists-findings.bh-12097: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
