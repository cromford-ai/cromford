#!/bin/bash
# tests/merge-record-specialists.bh-12097-test.sh — BH-12097: the gate `specialists` of
# the merge record (bin/lib/merge-record.sh). High risk adds the specialist reviews of
# #8811 and never a person.
#   G*      the decision table of the gate: pass, fail, could-not-run
#   GR*     risk.rule names the mode of the specialists for a high head only
#   D       the same evidence, the same bytes
#   C1      round trip: a plan in the REAL jobs worker (node:sqlite), read through
#           mr_collect and mr_build. SKIP of this case only when node:sqlite is missing
#   C2      the route answers 500, 404 or text that is not JSON: no file, could-not-run
#   C3      a settle after the lens stands turns a pending row into agree-merge
#   T1      mc_mrec_gate: enforce holds an owed head and names the gate; shadow does not
#   P       nothing is written but the ledger row, and nobody is asked
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/merge-record-specialists.bh-12097-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3], got [$2]"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
. "$REPO/tests/lib/merge-record-evidence.sh" || exit 1
export HARNESS="$REPO"
mc_log() { printf '%s\n' "$*" >> "$T/mclog"; }
. "$REPO/bin/lib/merge-record.sh" || { echo "FAIL: setup: bin/lib/merge-record.sh does not load"; exit 1; }
R=example-org/cromford; N=41
HD=$(printf 'c%.0s' {1..40}); OLD=$(printf 'd%.0s' {1..40})
E="$T/ev"; C="$T/col"
ed() { jq -c "$2" "$E/$1" > "$E/.n" && mv "$E/.n" "$E/$1"; } # <file> <jq>

# fresh <tier> [jq on the readiness answer] — green evidence of a head of that tier;
# the answer starts as enforce, with nothing planned and nothing owed
fresh() {
  scratch_rm "$E"; mre_green "$E" "$R" "$N" "$HD"; ed risk.json ".rows[0].tier=\"$1\""
  jq -nc --arg h "$HD" --arg t "$MRE_AT" '{mode:"enforce", ready:true, why:"", owed:[], lenses:[], at:$t, head:$h}' \
    | jq -c "${2:-.}" > "$E/specialists.json"
}
gate() { mr_build "$E" 2>&1 | jq -r '.gates[] | select(.id == "specialists") | .result' 2>/dev/null; }
rule() { mr_build "$E" 2>&1 | jq -r '.gates[] | select(.id == "specialists") | .rule' 2>/dev/null; }
dec()  { mr_build "$E" 2>&1 | jq -r '"\(.decision) \(.blockers | join(","))"' 2>/dev/null; }
# is <case> <pass|fail|could-not-run> [text of the rule]. A gate that is no pass is a blocker.
is() {
  eq "$1" "$(gate)" "$2"
  [ -z "${3:-}" ] || { [[ "$(rule)" == *"$3"* ]] && ok || bad "$1: the rule '$(rule)' has no '$3'"; }
  [ "$2" = pass ] || { [[ "$(dec)" =~ ^no-merge\ (.*,)?specialists$ ]] && ok || bad "$1: the decision is '$(dec)'"; }
}
# The shapes of owedOf (worker/jobs/src/routes/review-plan.js), with `why` as the route joins it.
ACC='.lenses+=[{lens:"access", vendor_required:0}]'
HACC='.lenses+=[{lens:"access", vendor_required:1}]'
MON='.lenses+=[{lens:"money", vendor_required:0}]'
owe() { printf '.ready=false|.owed+=[{lens:"%s", status:%s, verdict:%s, why:"%s"}]|.why=(.owed|map(.why)|join("; "))' "$1" "$2" "$3" "$4"; }
BLK=$(owe access '"done"' '"BLOCK"' 'access BLOCK')
MPL=$(owe money '"planned"' null 'money planned')
SAME='same-vendor: a high-risk head needs a lens of another vendor than its author'
# block <stopping> [head] — a lead BLOCK stands, with its findings row
block() {
  ed verdict.json '.verdict="BLOCK"'
  mre_ledger "$R@${2:-$HD}:findings" fail "$(jq -nc --argjson s "$1" '{v:1, verdict:"BLOCK", count:1, stopping:$s, first:[{class:"auth-bypass", severity:"high", loc:"a.ts:9"}]}')" > "$E/findings.json"
}

# ── G: pass ──
fresh high "$HACC"; is "G1 high, access stands, planned by the high tier" pass "each planned lens stands: access"
eq "G1b high merges with no verdict of a person" "$(dec) $(jq -r .source "$E/verdict.json")" "merge  lead"
fresh medium; is "G2 medium, no lens planned" pass "n/a: no trigger matched"
fresh low "$ACC"; is "G3 low, access stands by its path rule" pass "each planned lens stands: access"
fresh low "$ACC|$MON"; is "G3b two lenses stand" pass "each planned lens stands: access, money"
fresh high "$HACC|$BLK|.mode=\"shadow\""; is "G4 shadow, access BLOCK" pass "n/a: review.specialists_mode is shadow; owed: access BLOCK"
fresh high ".mode=\"off\"|$(owe router null null 'plan missing')"; is "G5 off, no plan" pass "n/a: review.specialists_mode is off; owed: plan missing"
fresh high '.mode="shadow"'; eq "G5b shadow, nothing owed" "$(rule)" "n/a: review.specialists_mode is shadow"
for w in MERGE MERGE-WITH-NOTES; do
  fresh high "$HACC|$(owe access '"failed"' null 'access failed')"; ed verdict.json ".verdict=\"$w\"|.source=\"human\""
  is "G6 a person's $w, access failed" pass "a person's $w stands"
done
fresh high "$HACC|$BLK"; block 0; is "G7 BLOCK with no stopping finding" pass "access BLOCK with no proven critical or high finding"

# ── G: fail ──
fresh high "$HACC|$BLK"; block 1; is "G8 BLOCK with a stopping finding" fail "access BLOCK: auth-bypass a.ts:9"
fresh high "$HACC|$MON|$BLK|$MPL"; block 1; is "G9 the same, and a second lens is planned" fail "access BLOCK"

# ── G: could-not-run ──
fresh high "$HACC|$MON|$BLK|$MPL"; block 0; is "G10 no stopping finding, and a second lens is planned" could-not-run "money planned"
fresh high "$HACC|$BLK"; is "G11 BLOCK under a lead MERGE" could-not-run "the BLOCK of access is not in the findings of the standing verdict"
fresh high "$HACC|$BLK"; block 1; ed verdict.json '.verdict="MERGE"'; is "G11b a findings row left under a MERGE" could-not-run "is not in the findings"
fresh high "$HACC|$BLK"; block 1 "$OLD"; is "G12 the findings row of another head" could-not-run "is not in the findings"
fresh high "$HACC|$BLK"; block 1; ed findings.json '.ledger.detail|=.[0:20]'; is "G12b a cut findings row" could-not-run "is not in the findings"
fresh medium "$(owe router null null 'plan missing')"; is "G13 plan missing" could-not-run "plan missing"
fresh medium "$(owe router '"failed"' null 'plan failed: compare unreadable')"; is "G13b plan failed" could-not-run "plan failed"
for s in planned running failed superseded; do
  fresh medium "$ACC|$(owe access "\"$s\"" null "access $s")"; is "G14 access $s" could-not-run "access $s"
done
fresh medium "$ACC|$(owe access '"done"' null 'access has no verdict')"; is "G14b done with no verdict" could-not-run "access has no verdict"
fresh high "$HACC|$(owe access '"done"' '"MERGE"' "$SAME")"; is "G15 same vendor" could-not-run "same-vendor"
fresh high "$HACC|$(owe access '"done"' '"BLOCK"' "$SAME")"; block 0; is "G15b same vendor, BLOCK in that item" could-not-run "same-vendor"
fresh high; is "G16 high, no lens at all" could-not-run "no specialist is planned for this high-risk head"
fresh high "$ACC"; is "G16b high, access planned before the tier" could-not-run "no specialist is planned for this high-risk head"
fresh high 'del(.lenses,.at)'; is "G16c high, an older worker" could-not-run "no specialist is planned for this high-risk head"
fresh medium 'del(.lenses,.at)'; is "G16d medium, an older worker with nothing owed" pass "nothing is owed"
for q in '.mode="loud"' 'del(.mode)' '.owed="none"' ".head=\"$OLD\"" '[.]'; do
  fresh high "$HACC|$q"; is "G17 an answer that is not usable: ${q:0:16}" could-not-run "the review plan was not read"
done
fresh high; rm -f "$E/specialists.json"; is "G17b no answer" could-not-run "the review plan was not read"

# ── GR: risk.rule ──
rr() { mr_build "$E" 2>&1 | jq -r .risk.rule 2>/dev/null; }
fresh high "$HACC"; eq "GR1 enforce" "$(rr)" "rule 4; specialists: enforce"
fresh high "$HACC|.mode=\"shadow\""; eq "GR2 shadow" "$(rr)" "rule 4; specialists: shadow"
rm -f "$E/specialists.json"; eq "GR3 not read" "$(rr)" "rule 4; specialists: not read"
fresh medium "$ACC"; eq "GR4 a medium head" "$(rr)" "rule 4"

# ── D ──
fresh high "$HACC"; mr_build "$E" > "$T/a1" 2>&1; mr_build "$E" > "$T/a2" 2>&1
cmp -s "$T/a1" "$T/a2" && [ "$(jq -r .decision "$T/a1")" = merge ] && ok || bad "D the two builds differ or are no merge"

# ── C1: the real route ──
# The jobs worker imports catalogs that are git-ignored and composed.
. "$REPO/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$REPO" || exit 1
"$REPO/bin/context-budgets-build.sh" --compose --repo "$REPO" >/dev/null || { echo "FAIL: cannot compose catalog/context-budgets.json"; exit 1; }
sp() { mr_build "$C" 2>/dev/null | jq -r '.gates[] | select(.id == "specialists") | "\(.result) \(.at | length > 0)"' 2>/dev/null; }
mre_store "$T/s1"; mre_store_green "$R" "$N" "$HD"
jq -c '.rows[0].tier="high"' "$MRE/risk.json" > "$T/risk" && mv "$T/risk" "$MRE/risk.json"
node "$REPO/tests/lib/review-plan-worker.bh-11928.mjs" "$T/rp.log" > "$T/rp.port" 2> "$T/rp.err" & WP=$!
trap 'kill "$WP" 2>/dev/null; __scratch_exit_trap' EXIT
for _ in $(seq 1 200); do [ -s "$T/rp.port" ] && break; kill -0 "$WP" 2>/dev/null || break; sleep 0.1; done # soak-ok: polls for the port the worker prints
if [ -s "$T/rp.port" ]; then
  U="http://127.0.0.1:$(cat "$T/rp.port")"
  eval "$(declare -f _jobs_req | sed '1s/_jobs_req/_mre_req/')"
  _jobs_req() { # the review plan goes to the real worker, the rest to the store
    case "$2" in /api/review-plan*) ;; *) _mre_req "$@"; return ;; esac
    curl -sS -o "$T/rp.out" -w '%{http_code}' -X "$1" -H 'authorization: Bearer test-secret-fixture' -H 'content-type: application/json' \
      ${3:+--data-binary "$3"} "$U$2" > "$T/rp.code" 2>/dev/null
    cat "$T/rp.out"; JOBS_HTTP=$(cat "$T/rp.code"); [ "$JOBS_HTTP" = 200 ]
  }
  sql() { curl -sS -X POST --data-binary "$1" "$U/__sql" > /dev/null; }
  collect() { scratch_rm "$C"; mr_collect "$C" "$R" "$N" "$HD" merge 101; }
  K="{\"repo\":\"$R\",\"pr\":$N,\"head_sha\":\"$HD\",\"lens\":\"access\""
  # Only the row of the project says enforce, so the read must name the project.
  sql "INSERT INTO settings (key,value,note,actor,updated_at) VALUES ('review.specialists_mode.cromford','enforce','fixture','test','2026-12-28T00:00:00Z')"
  collect; eq "C1 no plan in the worker" "$(sp)" "could-not-run false"
  eq "C1b the mode of the project was read" "$(jq -r '"\(.mode) \(.head)"' "$C/specialists.json" 2>/dev/null)" "enforce $HD"
  _jobs_req POST /api/review-plan "$(jq -nc --arg r "$R" --argjson n "$N" --arg h "$HD" '{repo:$r, pr:$n, head_sha:$h, project:"", mode:"enforce", diff_fp:"",
    author_vendor:"anthropic", vendor_required:1, router:{status:"done", reason:"1 lens planned"}, lenses:[{lens:"access", trigger_rule:"tier-high", reason:"risk tier high"}]}')" > "$T/planned"
  eq "C1c the plan is stored" "$(jq -r '.rows | length' "$T/planned" 2>/dev/null)" 2
  collect; eq "C1d planned and not read yet" "$(mr_build "$C" | jq -r '"\(.decision) \(.blockers | join(","))"')" "no-merge specialists"
  _jobs_req POST /api/review-plan/claim "$K}" > /dev/null
  _jobs_req POST /api/review-plan/result "$K,\"runs\":1,\"outcome\":\"done\",\"verdict\":\"MERGE\",\"reviewer_vendor\":\"openai\"}" > /dev/null
  collect; eq "C1e access done by another vendor: pass, with a time" "$(sp)" "pass true"
  eq "C1f the high head merges" "$(mr_build "$C" | jq -r '"\(.decision) \(.risk.rule)"')" "merge rule 4; specialists: enforce"
else
  RC=0; wait "$WP" || RC=$?
  if [ "$RC" = 3 ]; then echo "SKIP: C1 node:sqlite unavailable in this runtime"; else bad "C1 the worker did not start: $(cat "$T/rp.err")"; fi
fi

# ── C2: a read that fails leaves no file ──
mre_store "$T/s2"; mre_store_green "$R" "$N" "$HD"
eval "$(declare -f _jobs_req | sed '1s/_jobs_req/_mre_req/')"
_jobs_req() {
  case "$2" in /api/review-plan/ready*) ;; *) _mre_req "$@"; return ;; esac
  case "$BADREAD" in
    500) echo '{"error":"boom"}'; JOBS_HTTP=500; return 1 ;;
    404) echo '{"error":"unknown endpoint"}'; JOBS_HTTP=404; return 2 ;;
    *) printf '%s' "$BADREAD"; JOBS_HTTP=200 ;;
  esac
}
for BADREAD in 500 404 '<html>oops</html>' '' '{"mode":"enforce"}' '{"mode":"loud","owed":[]}' '["x"]'; do
  scratch_rm "$C"; mr_collect "$C" "$R" "$N" "$HD" merge 101
  eq "C2 the route answers '$BADREAD'" "$([ -e "$C/specialists.json" ] && echo file) $(sp)" " could-not-run false"
  eq "C2b '$BADREAD' leaves no part file" "$(find "$C" -name '*.part' | wc -l | tr -d ' ')" 0
done

# ── C3, T1, P: the conductor's gate and its settle ──
(
  PASS=0; FAIL=0; H=""; MC_H="$REPO"; ATT="$T/att"
  mc_step() { :; }; mc_now() { date -u -d "$MRE_AT" +%s; } # determinism: ok a fixed instant, not the clock
  mc_attempt_has() { grep -qxF -- "$1" "$ATT"; }; mc_attempt_put() { printf '%s\n' "$1" >> "$ATT"; }
  mc_attempt_tail() { awk -v k="$1" -v key="$2" -v h="$3" '$1==k && $2==key && $3==h{sub(/^[^ ]+ [^ ]+ [^ ]+ ?/,""); l=$0} END{if(l!="")print l}' "$ATT"; }
  mc_ready_why() { printf '%s|%s\n' "$3" "$4" >> "$T/why"; }
  mre_store "$T/s3"; mre_store_green "$R" "$N" "$HD"
  vd_standing() { cat "$MRE/verdict.tsv"; }
  . "$REPO/bin/merge-conductor.d/bh-11926-merge-record.sh" || bad "T1 setup: the fragment does not load"
  jq -c '.rows[0].tier="high"' "$MRE/risk.json" > "$T/risk" && mv "$T/risk" "$MRE/risk.json"
  KEY="$R#$N"; HEAD="$HD"; SLUG="$R"; NUM=$N; P=cromford; URL=https://example.com/41
  LR="$MRE/ledger/merge_record/$(_mre_f "$KEY@$HD")"
  mset() { echo "$1" > "$MRE/settings/merge_record.mode.example-org.cromford"; }
  start() { echo "mrproof $KEY $HD 1 101" > "$ATT"; printf '' > "$T/why"; rm -f "$LR"; mset "$1"; }
  cp "$MRE/specialists.json" "$T/stands"
  jq -c '.ready=false|.why="access planned"|.owed=[{lens:"access",status:"planned",verdict:null,why:"access planned"}]' "$T/stands" > "$T/owed"
  cp "$T/owed" "$MRE/specialists.json"
  start shadow; mc_mrec_gate merge; eq "T1 shadow does not hold" "$? $(cat "$T/why")" "0 "
  eq "T1b its row is pending" "$(jq -r .ledger.status "$LR")" pending
  start enforce; mc_mrec_gate merge; eq "T1c enforce holds an owed head" "$?" 1
  eq "T1d the READY note names the gate" "$(cat "$T/why")" "merge-record|the merge record says no-merge: specialists"
  cp "$T/stands" "$MRE/specialists.json"; start enforce; mc_mrec_gate merge; eq "T1e enforce lets it go when the lens stands" "$? $(cat "$T/why")" "0 "
  # C3: shadow recorded the head while the lens was open; the settle reads it again.
  cp "$T/owed" "$MRE/specialists.json"; start shadow; MRE_T=2026-12-27T11:00:00Z mc_mrec_gate merge
  eq "C3 pending first" "$(jq -r .ledger.status "$LR")" pending
  cp "$T/stands" "$MRE/specialists.json"; mc_mrec_settle "$R"
  eq "C3b the settle after the lens stands" "$(jq -r .ledger.status "$LR")" agree-merge
  # P: over all the calls above
  eq "P the only write is the merge_record row" "$(grep -vE '^(GET|GH GET) ' "$MRE/calls" | grep -cv '^PUT /api/ledger .*"kind":"merge_record"')" 0
  [ "$(grep -c '^PUT /api/ledger ' "$MRE/calls")" -ge 5 ] && ok || bad "P setup: the calls were not logged"
  eq "P2 no request that the store does not know" "$(cat "$MRE/unknown" 2>/dev/null)" ""
  echo "$PASS $FAIL" > "$T/tally"
)
read -r a b < "$T/tally" 2>/dev/null || { a=0; b=1; echo "FAIL: C3/T1 the block did not finish"; }
PASS=$((PASS+a)); FAIL=$((FAIL+b))

echo "merge-record-specialists.bh-12097: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
