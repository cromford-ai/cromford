#!/bin/bash
# tests/merge-record.bh-11926-test.sh — BH-11926: the merge record of one head
# (bin/lib/merge-record.sh), its catalog, its knobs and bin/merge-record.sh.
#
#   T1      one evidence directory gives the same bytes at any time of day
#   T2      every gate of catalog/merge-gates.tsv: no evidence -> no-merge, and
#           the gate is a blocker. A catalog row with no case here fails
#   T3      every gate at could-not-run, and every prequeue text that is
#           `success` today but proves nothing: never merge
#   T8      evidence of an older head only: every gate could-not-run
#   G*      the pass, fail and n/a side of each gate
#   U1-U4   an unknown gate id, an empty catalog, a short head, a result word
#   K1      the fail-open list: each row has a disposition and a reason
#   S1-S8   the row status (mr_status) and the write (mr_put)
#   C1-C4   round trip: mr_collect on real writer output, and no call twice
#   M1-M9   mr_mode, the knob fallbacks and the seed rows
#   R1-R9   bin/merge-record.sh show, report, explain and arm
# hub-load: the R cases run bin/merge-record.sh with a file-backed fake of bin/jobs-client.sh
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/merge-record.bh-11926-test.sh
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
. "$REPO/bin/lib/merge-record.sh" 2>/dev/null || echo "FAIL: setup: bin/lib/merge-record.sh does not load"
R=example-org/cromford; N=41
HD=$(printf 'c%.0s' {1..40}); OLD=$(printf 'd%.0s' {1..40})
CAT="$REPO/catalog/merge-gates.tsv"
gate_ids() { awk -F'\t' '!/^#/ && $1=="gate" {print $2}' "$CAT" 2>/dev/null; }
E="$T/ev"; C="$T/col"; mkdir -p "$T/gone"
fresh() { scratch_rm "$E"; mre_green "$E" "$R" "$N" "$HD"; }
drop() { mv -f "$E/$1" "$T/gone/" 2>/dev/null; return 0; }
ed() { jq -c "$2" "$E/$1" > "$E/.n" && mv "$E/.n" "$E/$1"; }         # <file> <jq>
rec() { mr_build "$E" 2>&1; }
dec() { rec | jq -r '.decision + " " + (.blockers|join(","))' 2>/dev/null; }
gres() { rec | jq -r --arg i "$1" '.gates[]|select(.id==$i)|.result' 2>/dev/null; }
grule() { rec | jq -r --arg i "$1" '.gates[]|select(.id==$i)|.rule' 2>/dev/null; }

# ── the record ──
fresh
eq "R0 all the evidence is green" "$(dec)" "merge "
eq "R1 the head, repo, pr, version" "$(rec | jq -rc '[.v,.repo,.pr,.head,.live]' 2>/dev/null)" "[1,\"$R\",41,\"$HD\",\"merge\"]"
eq "R2 the risk and the verdict" "$(rec | jq -rc '[.risk.level,.risk.rule,.verdict.word,.verdict.source,.verdict.id]' 2>/dev/null)" '["medium","rule 4","MERGE","lead","lv-9"]'
eq "R3 the gates are the catalog, in its order" "$(rec | jq -r '.gates[].id' 2>/dev/null)" "$(gate_ids)"
[ -n "$(gate_ids)" ] && ok || bad "R3b the catalog has no gate"
eq "R4 each gate has a result, a rule, evidence and a time" \
  "$(rec | jq -r '[.gates[]|select((.result=="pass" or .result=="fail" or .result=="could-not-run") and (.rule|length>0) and (.ev|length>0) and (.at|length>0))]|length' 2>/dev/null)" "$(gate_ids | wc -l)"

# T1: two builds, two clocks
mkdir -p "$T/d1" "$T/d2"
printf '#!/bin/bash\necho 2026-01-01T00:00:00Z\n' > "$T/d1/date"; printf '#!/bin/bash\necho 2031-06-06T06:06:06Z\n' > "$T/d2/date"; chmod +x "$T/d1/date" "$T/d2/date"
( PATH="$T/d1:$PATH"; mr_build "$E" ) > "$T/a1" 2>&1; ( PATH="$T/d2:$PATH"; mr_build "$E" ) > "$T/a2" 2>&1
cmp -s "$T/a1" "$T/a2" && [ "$(jq -r .v "$T/a1" 2>/dev/null)" = 1 ] && ok || bad "T1 the two builds differ or are no record"

# T2 and T3: one case per catalog gate: the file to drop, and the edit that
# makes the gate could-not-run while its evidence is still there.
declare -A DROP=( [verdict]=verdict.json [risk]=risk.json [ci]=checkruns.json [prequeue]=status.json [iron-law]=ironlaw.json
  [test-proof]=check.json [weakened-tests]=check.json [preview-qa]=qa.json [specialists]=specialists.json )
declare -A CNR=(
  [verdict]='verdict.json .head="x"' [risk]='risk.json .rows[0].tier="unclassified"'
  [ci]='checkruns.json .check_runs[0].conclusion="cancelled"' [prequeue]='status.json .statuses[0].state="pending"'
  [iron-law]='ironlaw.json .ledger|=(.status="hold"|.detail="'"$HD"' diff-unread: HTTP 500")'
  [test-proof]='check.json .status="running"' [weakened-tests]='check.json .log_tail="no proof line"'
  [preview-qa]='qa.json .ledger.status="could-not-run"'
  [specialists]='specialists.json .why="access planned"|.owed=[{lens:"access",status:"planned",verdict:null,why:.why}]' )
state_of() { echo "$(gres "$1") $(rec | jq -r --arg i "$1" '"\(.decision) \(.blockers|index($i)!=null)"' 2>/dev/null)"; }
for g in $(gate_ids); do
  [ -n "${DROP[$g]:-}" ] && [ -n "${CNR[$g]:-}" ] || { bad "T2 the catalog gate '$g' has no case in this suite"; continue; }
  fresh; drop "${DROP[$g]}"
  eq "T2 $g with no evidence" "$(state_of "$g")" "could-not-run no-merge true"
  fresh; ed "${CNR[$g]%% *}" "${CNR[$g]#* }"
  eq "T3 $g at could-not-run" "$(state_of "$g")" "could-not-run no-merge true"
done
pq() { fresh; ed status.json ".statuses[0]|=(.state=\"$1\"|.description=\"$2\")"; }
for d in 'could-not-run (infra): enqueued without it' 'could-not-run (red without suites): enqueued without it' \
  'could-not-run (workflow probe unreadable): enqueued without it' 'no red pre-queue verdict on this head: ttl' \
  'proceed on main 111122223333' 'conflict on main 111122223333' '' 'greenish on main x' 'some new text'; do
  pq success "$d"; eq "T3 prequeue success with '$d'" "$(gres prequeue) $(dec)" "could-not-run no-merge prequeue"
done
# the texts are the ones the gate really writes
for d in 'could-not-run (${f3:-unknown}): enqueued without it' 'no red pre-queue verdict on this head:' 'proceed on main $m12' 'no pre-queue workflow' 'gate off' 'red only on quarantined suites ('; do
  grep -qF -- "$d" "$REPO/bin/lib/mc-prequeue.d/status.sh" && ok || bad "T3 setup: status.sh does not write '$d' any more"
done
for d in 'green on main 111122223333' 'no-selection on main 111122223333' 'green on main 111122223333, carried to main 444455556666' \
  'red only on quarantined suites (a, red on main): proceed on main 111122223333'; do
  pq success "$d"; eq "G prequeue '$d'" "$(gres prequeue) $(dec)" "pass merge "
done
for d in 'gate off' 'no pre-queue workflow' 'skipped (fix-main-red: the hotfix queue runs this head alone)'; do
  pq success "$d"; eq "G prequeue n/a '$d'" "$(gres prequeue) $(grule prequeue)" "pass n/a: $d"
done
pq failure 'suites: a'; eq "G prequeue failure" "$(gres prequeue)" fail

# T8: everything is green, for another head
scratch_rm "$E"; mre_green "$E" "$R" "$N" "$OLD"; ed meta.json ".head=\"$HD\""
eq "T8 the evidence of an older head" "$(rec | jq -r '[.gates[].result]|unique|join(",")' 2>/dev/null) $(rec | jq -r .decision 2>/dev/null)" "could-not-run no-merge"

# ── each gate ──
fresh; ed verdict.json '.verdict="MERGE-WITH-NOTES"'; eq "G1 MERGE-WITH-NOTES" "$(dec)" "merge "
fresh; ed verdict.json '.verdict="BLOCK"|.source="human"'; eq "G1b a person's BLOCK" "$(gres verdict)" fail
fnd() { mre_ledger "$R@$1:findings" pass "$2" > "$E/findings.json"; }
fnd "$HD" '{"v":1,"verdict":"BLOCK","count":1,"stopping":0,"first":[]}'
eq "G1c a person's BLOCK with no stopping finding" "$(gres verdict)" fail
ed verdict.json '.source="lead"'; eq "G1d a lead BLOCK with no stopping finding" "$(gres verdict)" pass
fnd "$HD" '{"v":1,"verdict":"BLOCK","count":2,"stopping":1,"first":[]}'; eq "G1e a lead BLOCK with one" "$(gres verdict)" fail
fnd "$HD" '{"v":1,"verdict":"BLOCK","count":2,"stop'; eq "G1f a truncated findings row" "$(gres verdict)" could-not-run
fnd "$OLD" '{"v":1,"verdict":"BLOCK","count":1,"stopping":0,"first":[]}'; eq "G1g the findings of another head" "$(gres verdict)" could-not-run
fnd "$HD" '{"v":1,"verdict":"MERGE","count":0,"stopping":0,"first":[]}'; eq "G1h the findings row of a MERGE does not excuse a BLOCK" "$(gres verdict)" could-not-run
fresh; ed verdict.json '.verdict="MAYBE"'; eq "G1i an unknown verdict word" "$(gres verdict)" could-not-run

fresh; ed risk.json '.rows[0].tier="high"'
eq "G2 high risk merges when every gate passes, and names the specialists" "$(dec)|$(rec | jq -r '"\(.risk.level) \(.risk.rule|contains("specialists: enforce"))"' 2>/dev/null)" "merge |high true"
fresh; ed risk.json ".rows=[{head_sha:\"$HD\",tier:\"low\",reasons:\"new\",created_at:\"2026-12-27T13:00:00Z\"}]+.rows"; eq "G2b the newest row of the head" "$(rec | jq -r .risk.level 2>/dev/null)" low

for c in failure timed_out startup_failure action_required; do fresh; ed checkruns.json ".check_runs[1].conclusion=\"$c\""; eq "G3 ci $c" "$(gres ci)" fail; done
for c in cancelled neutral skipped; do fresh; ed checkruns.json ".check_runs[1].conclusion=\"$c\""; eq "G3b ci $c" "$(gres ci)" could-not-run; done
fresh; ed checkruns.json 'del(.check_runs[1])|.total_count=1'; eq "G3c a required check is absent" "$(gres ci)" could-not-run
fresh; ed checkruns.json '.total_count=200'; eq "G3d a short page" "$(gres ci)" could-not-run
fresh; ed checkruns.json '.check_runs[1]|=(.status="in_progress"|.conclusion=null|.completed_at=null)'; eq "G3e pending" "$(gres ci)" could-not-run
fresh; : > "$E/required.txt"; eq "G3f no required name is known" "$(gres ci)" could-not-run
fresh; ed checkruns.json '.check_runs+=[(.check_runs[1]|.conclusion="failure"|.started_at="2026-12-26T00:00:00Z")]|.total_count=3'; eq "G3g an older red run of the same name" "$(gres ci)" pass
fresh; ed status.json '.statuses=[]'; eq "G4 no prequeue status" "$(gres prequeue)" could-not-run

fresh; ed ironlaw.json ".ledger|=(.status=\"hold\"|.detail=\"$HD iron-law: 2 hit(s)\")"; eq "G5 an iron-law hit" "$(gres iron-law)" fail
fresh; ed ironlaw.json ".ledger.detail=\"$OLD iron-law scan clean\""; eq "G5b the scan of another head" "$(gres iron-law)" could-not-run

pr() { fresh; mre_check "$HD" "$1" "$2" "${3:-.}" "${4-}" > "$E/check.json"; }
pr n/a 0 '.why="every path is exempt"'; eq "G6 proof n/a" "$(gres test-proof) $(grule test-proof)" "pass n/a: every path is exempt"
pr fail 1; eq "G6b proof fail" "$(gres test-proof)" fail
pr could-not-run 3; eq "G6c proof could-not-run" "$(gres test-proof)" could-not-run
pr x 0 . 'all good'; eq "G6d rc 0 with no proof line" "$(gres test-proof)" could-not-run
pr x 0 . "MERGE_PROOF $(mre_proof "$OLD" proven)"; eq "G6e the proof line of another head" "$(gres test-proof)" could-not-run
pr x 0 . "MERGE_PROOF $(mre_proof "$HD" proven)"$'\nmore'; eq "G6f the proof line is not the last line" "$(gres test-proof)" could-not-run
pr proven 1; eq "G6g proven with a red exit code" "$(gres test-proof)" could-not-run
pr fail 1 '.noassert=["tests/e-test.sh"]'; eq "G6h a new test with no assertion" "$(gres test-proof) $(grule test-proof | grep -c tests/e-test.sh)" "fail 1"
fresh; ed check.json '.status="timeout"|.rc=124'; eq "G6i a timeout" "$(gres test-proof) $(gres weakened-tests)" "could-not-run could-not-run"
fresh; ed check.json ".sha=\"$OLD\""; eq "G6j a check that ran another sha" "$(gres test-proof)" could-not-run
pr proven 0 '.base=("e"*40)'; eq "G6k the proof of another base" "$(gres test-proof)" could-not-run

W='.weakened=["removed-assertion tests/a-test.sh"]'
pr proven 0 "$W"; eq "G7 weakened with no reason" "$(gres weakened-tests) $(dec)" "fail no-merge weakened-tests"
ed pull.json '.body="Text.\nTEST-CHANGE: tests/a-test.sh — b is gone"'; eq "G7c a reason in the PR body" "$(gres weakened-tests)" pass
ed pull.json '.body="See TEST-CHANGE: in the docs"'; eq "G7d the words inside a sentence are no reason" "$(gres weakened-tests)" fail
ed pull.json '.body="TEST-CHANGE:  "'; eq "G7e the words with no reason" "$(gres weakened-tests)" fail
pr proven 0 "$W|.commit_reason=true"; eq "G7b a reason in a commit" "$(gres weakened-tests)" pass
pr could-not-run 3 "$W"; eq "G7f found in a run whose proof did not finish" "$(gres weakened-tests)" fail

fresh; ed qa.json '.ledger|=(.status="fail"|.detail="{\"v\":1,\"why\":\"QA: FAIL\"}")'; eq "G8 QA: FAIL" "$(gres preview-qa)" fail
fresh; drop qa.json; ed compare.json '.files=[{filename:"bin/a.sh"}]'; eq "G8b no UI file" "$(gres preview-qa) $(grule preview-qa)" "pass n/a: no UI file changed"
ed compare.json '.truncated=true'; eq "G8c the file list is not whole" "$(gres preview-qa)" could-not-run
fresh; drop qa.json; ed meta.json '.previews=false'; eq "G8d a project with no previews" "$(gres preview-qa) $(grule preview-qa)" "pass n/a: the project has no previews"
ed meta.json '.previews=null'; eq "G8e previews unknown" "$(gres preview-qa)" could-not-run
fresh; drop compare.json; drop qa.json; eq "G8f no compare and no row" "$(gres preview-qa)" could-not-run

# ── refusals ──
fresh; cp "$CAT" "$T/gates.tsv" 2>/dev/null; printf 'gate\tnew-gate\tsomebody\tx\tno reader yet\n' >> "$T/gates.tsv"
eq "U1 a gate id with no reader" "$(MR_GATES="$T/gates.tsv" mr_build "$E" 2>/dev/null | jq -r '.decision+" "+(.blockers|join(","))' 2>/dev/null)" "no-merge new-gate"
: > "$T/empty.tsv"; O=$(MR_GATES="$T/empty.tsv" mr_build "$E" 2>/dev/null); RC=$?
[ "$RC" != 0 ] || [ "$(jq -r .decision <<<"$O" 2>/dev/null)" = no-merge ] && ok || bad "U2 an empty gate list merges: rc $RC $O"
ed meta.json '.head="cccccccc"'; mr_build "$E" >/dev/null 2>&1; [ $? = 1 ] && ok || bad "U3 a short head builds a record"
d3() { printf '%s' "$1" | mr_decide 2>/dev/null | jq -r '.decision+" "+(.blockers|join(","))' 2>/dev/null; }
eq "U4 a word that is no result" "$(d3 '[{"id":"a","result":"pass"},{"id":"b","result":"warn"}]')" "no-merge b"
eq "U4b no gate at all" "$(d3 '[]')" "no-merge "
eq "U4c all pass" "$(d3 '[{"id":"a","result":"pass"}]')" "merge "

# ── the fail-open list ──
for w in prequeue repro tamper preview-qa migration-hold main-red person-hold intent scope size prequeue-fast-lints combined-typecheck; do
  awk -F'\t' -v w="$w" '$1=="fail-open" && $2==w && ($3=="changed" || $3=="left-alone") && length($4)>10 && length($5)>10 {f=1} END{exit !f}' "$CAT" 2>/dev/null && ok || bad "K1 $w has no fail-open row with a disposition and a reason"
done
eq "K2 every row is whole" "$(awk -F'\t' '!/^#/ && NF && (NF!=5 || $3=="" || $4=="" || $5=="" || ($1!="gate" && $1!="fail-open")) {print NR": "$0}' "$CAT" 2>&1)" ""

# ── the status word ──
st() { fresh; ed meta.json ".live=\"$1\""; [ -z "$3" ] || drop "$3"; [ -z "${4:-}" ] || ed status.json '.statuses[0].state="failure"'; rec > "$T/rec.json"; mr_status "$T/rec.json" "$2" 2>/dev/null; }
eq "S1" "$(st merge 0 '')" agree-merge; eq "S2" "$(st hold 0 '')" diff-merge
eq "S3 a gate is not known yet" "$(st merge 0 check.json)" pending
eq "S3b and never was" "$(st merge 1 check.json) $(st hold 1 check.json)" "diff-no-merge agree-hold"
eq "S4 a gate failed" "$(st merge 0 '' red) $(st hold 0 '' red)" "diff-no-merge agree-hold"
eq "S4b a fail decides, whatever is still open" "$(st merge 0 check.json red)" diff-no-merge

mre_store "$T/store"; : > "$T/mclog"
fresh; rec > "$T/rec.json"; mr_put "$T/rec.json" agree-merge; eq "S5 the write" "$?" 0
L="$T/store/ledger/merge_record/$(_mre_f "$R#$N@$HD")"
eq "S5b kind, key and detail" "$(jq -r '.ledger.key+" "+.ledger.status' "$L" 2>/dev/null) $(jq -r .ledger.detail "$L" 2>/dev/null | jq -r .decision)" "$R#$N@$HD agree-merge merge"
jq -c '.gates|=map(.rule=("r"*700))|.gates[0].result="fail"' "$T/rec.json" > "$T/big.json"; mr_put "$T/big.json" pending; eq "S6 a long record" "$?" 0
eq "S6b keeps the rule of the failed gate only" "$(jq -r .ledger.detail "$L" 2>/dev/null | jq -r '[.gates[]|(.rule//"")|length]|join(",")' 2>/dev/null)" "700$(for i in $(gate_ids | tail -n +2); do printf ',0'; done)"
B4=$(cat "$L" 2>/dev/null); jq -c '.gates|=map(.rule=("r"*700)|.result="fail")' "$T/rec.json" > "$T/big.json"; mr_put "$T/big.json" pending; RC=$?
[ "$RC" = 1 ] && [ "$(cat "$L")" = "$B4" ] && [ "$(grep -c MERGE_RECORD_TOO_LONG "$T/mclog")" = 1 ] && ok || bad "S7 a record that does not fit: rc $RC, log $(cat "$T/mclog")"
touch "$T/store/putfail"; mr_put "$T/rec.json" agree-merge; [ $? = 1 ] && ok || bad "S8 a failed write is not rc 1"; rm -f "$T/store/putfail"

# ── the round trip ──
mre_store "$T/s2"; mre_store_green "$R" "$N" "$HD"; : > "$T/s2/calls"
mr_collect "$C" "$R" "$N" "$HD" merge 101; eq "C1 rc" "$?" 0
eq "C1 the collected evidence" "$(mr_build "$C" 2>&1 | jq -r '.decision+" "+(.blockers|join(","))' 2>/dev/null)" "merge "
eq "C1b no unknown request" "$(cat "$T/s2/unknown" 2>/dev/null)" ""
[ "$(wc -l < "$T/s2/calls")" -ge 6 ] && ok || bad "C1c the requests were not made: $(cat "$T/s2/calls")"
eq "C1c no request twice" "$(sort "$T/s2/calls" | uniq -d)" ""
eq "C1d reads only" "$(grep -cvE '^(GET|GH GET) ' "$T/s2/calls")" 0
printf 'QA: PASS\n' > "$T/qa.md"; printf 'preview unavailable\n' > "$T/noqa.md"; printf 'x\nQA: FAIL\n' > "$T/failqa.md"
qa() { mr_qa_record "$R" "$HD" "$1" "$2" "$3"; scratch_rm "$C"; mr_collect "$C" "$R" "$N" "$HD" merge 101; jq -r '.ledger.status' "$C/qa.json" 2>/dev/null; }
eq "C2 QA pass" "$(qa 1 0 "$T/qa.md")" pass; eq "C2b QA fail" "$(qa 1 0 "$T/failqa.md")" fail
eq "C2c no preview" "$(qa 1 1 "$T/noqa.md")" could-not-run; eq "C2d no UI file" "$(qa 0 "" "$T/none.md")" n/a
scratch_rm "$C"; touch "$T/s2/down" "$T/s2/gh-down"; mr_collect "$C" "$R" "$N" "$HD" merge 101
eq "C3 an outage is could-not-run, not a crash" "$(mr_build "$C" 2>/dev/null | jq -r '"\(.decision) \([.gates[]|select(.id!="preview-qa").result]|unique|join(","))"' 2>/dev/null)" "no-merge could-not-run"
rm -f "$T/s2/down" "$T/s2/gh-down"
O=$(grep -hoE '^MERGE_PROOF_KEYS=.*' "$REPO/bin/test-proof.sh" 2>/dev/null)
for k in head base proof why files weakened noassert commit_reason; do [[ "$O" == *"$k"* ]] && ok || bad "C4 bin/test-proof.sh does not list the MERGE_PROOF key $k"; done

# ── the mode and the knobs ──
mode() { : > "$T/mclog"; mr_mode "$1"; }
export HARNESS="$T/h"; mkdir -p "$T/h/state"; mre_store "$T/s3"; S="$T/s3/settings"
eq "M1 no row" "$(mode "$R")" off
echo shadow > "$S/merge_record.mode.example-org.cromford"; eq "M2 the row of the repo, in lower case" "$(mode "$R")" shadow
eq "M2b another repo" "$(mode example-org/project-3)" off
echo enforce > "$S/merge_record.mode"; eq "M3 the repo row wins" "$(mode "$R") $(mode example-org/project-3)" "shadow enforce"
echo ' Enforce ' > "$S/merge_record.mode.example-org.cromford"; eq "M3b case and spaces" "$(mode "$R")" enforce
echo maybe > "$S/merge_record.mode.example-org.cromford"; eq "M4 a bad value" "$(mode "$R")" off
touch "$T/s3/settings-down"
sc() { jq -nc --arg v "$1" '{fetched_at:1, values:{"merge_record.mode.example-org.cromford":$v}, seeded:{}}' > "$T/h/state/settings-cache.json"; }
sc enforce; eq "M5 unreadable, the last copy says enforce" "$(mode "$R")" hold
sc shadow; eq "M5b the last copy says shadow" "$(mode "$R")" off
rm -f "$T/h/state/settings-cache.json"; eq "M5c no copy" "$(mode "$R")" off
rm -f "$T/s3/settings-down"
SEED=$(ls "$REPO"/worker/jobs/schema.d/*-bh-11926-merge-record-knobs.sql 2>/dev/null)
[ -n "$SEED" ] && ok || { bad "M6 no settings fragment"; SEED=/dev/null; }
grep -qF "('merge_record.mode.example-org.cromford', 'shadow'" "$SEED" && ok || bad "M6b the seed mode is not shadow"
for kv in proof_tries_max:3 settle_batch:20 settle_max_h:24 shadow_days:7 proof_file_timeout_s:600 proof_timeout_s:3600 settle_every_s:1800; do
  k=${kv%:*}; v=${kv#*:}
  eq "M7 the fallback of $k" "$(mr_knob "$k")" "$v"
  grep -qF "('merge_record.$k', '$v'" "$SEED" && ok || bad "M7b the seed of $k is not $v"
done
echo 5 > "$S/merge_record.proof_tries_max"; eq "M8 a row wins" "$(mr_knob proof_tries_max)" 5
echo x > "$S/merge_record.proof_tries_max"; eq "M8b a bad row" "$(mr_knob proof_tries_max)" 3
grep -qi 'create table' "$SEED" && bad "M9 the fragment creates a table" || ok

# ── bin/merge-record.sh ──
W="$T/w"; mkdir -p "$W/state" "$W/bin"
( cd "$REPO" && scratch_install_closure bin/merge-record.sh "$W" ) >/dev/null 2>&1 || bad "R setup: closure of bin/merge-record.sh"
printf '. "%s/tests/lib/merge-record-evidence.sh"\nMRE_KEEP=1 mre_store "%s/s4"\n' "$REPO" "$T" > "$W/bin/jobs-client.sh"
mre_store "$T/s4"; S="$T/s4/settings"
NOW=$(date -u -d 2026-12-30T00:00:00Z +%s)
cli() { HARNESS="$W" MR_NOW=$NOW bash "$W/bin/merge-record.sh" "$@" > "$T/cli" 2>&1; echo $?; }
row() { MRE_T="$3" job_ledger_put merge_record "$R#$1@$HD" "$2" "$(jq -nc --arg r "$R" --argjson n "$1" --arg h "$HD" '{v:1,repo:$r,pr:$n,head:$h,risk:{level:"low",rule:"x"},gates:[{id:"test-proof",result:"fail",rule:"no changed test fails on the base",ev:"check:101",at:""}],verdict:{word:"MERGE",source:"lead",id:"1"},decision:"no-merge",blockers:["test-proof"],live:"merge"}')"; }
arm_mode() { cat "$S/merge_record.mode.example-org.cromford" 2>/dev/null; }
r3() { jq -r "$1" "$T/s4/ledger/merge_record/$(_mre_f "$R#3@$HD")"; }
eq "R1 arm with no row" "$(cli arm "$R") $(arm_mode)" "1 "
row 1 agree-merge 2026-12-24T00:00:00Z; eq "R2 arm after 6 days" "$(cli arm "$R") $(arm_mode)" "1 "
row 2 agree-hold 2026-12-22T00:00:00Z; row 3 diff-no-merge 2026-12-28T00:00:00Z
eq "R3 arm with an open difference" "$(cli arm "$R") $(arm_mode)" "1 "; grep -qF "$R#3@" "$T/cli" && ok || bad "R3b the open row is not listed: $(cat "$T/cli")"
eq "R4 report" "$(cli report "$R" --days 7)" 0
{ grep -qF "$R#3@" "$T/cli" && grep -q test-proof "$T/cli"; } && ok || bad "R4b the difference and its blocker: $(cat "$T/cli")"
[ "$(grep -cF "$R#1@" "$T/cli")" = 0 ] && ok || bad "R4c an agreement is listed as a difference"
eq "R5 explain needs a reason" "$(cli explain "$R#3@$HD")" 2
eq "R5b explain" "$(cli explain "$R#3@$HD" 'the PR has new files only')" 0
eq "R5c the row" "$(r3 .ledger.status) $(r3 .ledger.detail | jq -r '.explained+"|"+.decision')" "explained-diff-no-merge the PR has new files only|no-merge"
eq "R5d explain on a row that agrees" "$(cli explain "$R#1@$HD" x)" 1
row 4 pending 2026-12-29T00:00:00Z; eq "R6 arm with a pending row" "$(cli arm "$R") $(arm_mode)" "1 "
row 4 agree-merge 2026-12-29T00:00:00Z; touch "$T/s4/down"; eq "R7 arm in an outage" "$(cli arm "$R") $(arm_mode)" "1 "; rm -f "$T/s4/down"
eq "R8 arm" "$(cli arm "$R") $(arm_mode)" "0 enforce"
eq "R9 show" "$(cli show "$R#3@$HD") $(grep -c 'check:101' "$T/cli")" "0 1"
eq "R9b show of a row that is not there" "$(cli show "$R#9@$HD")" 1
eq "R9c no verb" "$(cli)" 2

echo "merge-record.bh-11926: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
