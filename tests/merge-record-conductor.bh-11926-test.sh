#!/bin/bash
# tests/merge-record-conductor.bh-11926-test.sh — BH-11926: the merge record in
# the merge conductor (bin/merge-conductor.d/bh-11926-merge-record.sh).
#
# A real bin/merge-conductor.sh tick over the Mergify stub repo of
# tests/lib/nhv-conductor-fixture.sh; the jobs worker and GitHub are the
# file-backed fake of tests/lib/merge-record-evidence.sh.
#   K1  off and shadow make the same label POST; off writes no record
#   K2  shadow: one record (pending), one check with the exact command
#   K3  a pending row settles when its check finishes
#   K4  a finished could-not-run sends try 2 and 3, never 4, then the row is final
#   K5  enforce with a missing proof enqueues nothing; a proven one enqueues
#   K6  enforce with all tries spent: 3 ticks, 1 alert, 0 label POSTs
#   K7  settings unreadable: a cached enforce holds; a cached shadow or no cache
#       enqueues
#   K8  a block-gate refusal is recorded with live=hold, and the PR stays held
#   K9  a merge budget is not taken by a hold
#   K12 the attempts marks as rows (flag pr-state-rows): the worker cuts a sha at
#       64 characters, and the proof is still read back and the tries still count
#   K13 the comment path (bin/lib/autoenqueue.sh): shadow posts, enforce with no
#       proof posts no `@mergifyio queue`, a proven head posts
#   A*  mc_mrec_ae_gate alone: a conductor row takes its worker's answer, an
#       external row is always asked, a held row takes no send
#   U*  mc_mrec_gate and mc_mrec_settle alone: once per (head, live word), a
#       failed write leaves no mark, a refused check uses no try
#   Q*  T11: the QA block of bin/lib/rb/pr.sh writes the preview-qa row with the
#       sha it drove, and the record reads it back
# hub-load: the fixture runs the real conductor from a scratch root
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/merge-record-conductor.bh-11926-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want [$3], got [$2]"; }
for c in jq flock git; do command -v "$c" >/dev/null || { echo "FAIL: $c missing"; exit 1; }; done
. "$DIR/tests/lib/merge-record-evidence.sh" || exit 1
FRAG="$DIR/bin/merge-conductor.d/bh-11926-merge-record.sh"
R=example-org/mgfy-os
H61=dddddddddddddddddddddddddddddddddddd0061
BASE=$(printf 'b%.0s' {1..40})

# ── U: the two functions alone ──────────────────────────────────────────────
(
  export HARNESS="$DIR"; MC_H="$DIR"; MC_STATE_DIR="$T/u/mc"; mkdir -p "$MC_STATE_DIR" "$T/u/state"
  ATT="$T/u/att"; : > "$ATT"; : > "$T/u/log"; : > "$T/u/why"
  mc_log() { printf '%s\n' "$*" >> "$T/u/log"; }; mc_step() { :; }; mc_now() { echo "${UNOW:-1798372800}"; }
  mc_attempt_has() { grep -qxF -- "$1" "$ATT"; }; mc_attempt_put() { printf '%s\n' "$1" >> "$ATT"; }
  mc_attempt_count() { awk -v k="$1" -v key="$2" -v h="$3" '$1==k && $2==key && $3==h{c++} END{print c+0}' "$ATT"; }
  mc_attempt_tail() { awk -v k="$1" -v key="$2" -v h="$3" '$1==k && $2==key && $3==h{sub(/^[^ ]+ [^ ]+ [^ ]+ ?/,""); l=$0} END{if(l!="")print l}' "$ATT"; }
  mc_ready_why() { printf '%s|%s\n' "$3" "$4" >> "$T/u/why"; }
  . "$DIR/bin/lib/merge-record.sh" 2>/dev/null; . "$FRAG" 2>/dev/null
  command -v mc_mrec_gate >/dev/null 2>&1 && command -v mc_mrec_settle >/dev/null 2>&1 && ok || bad "U0 the fragment does not define mc_mrec_gate and mc_mrec_settle"
  mre_store "$T/u/store"; mre_store_green "$R" 61 "$H61"; mv "$MRE/checks/101" "$T/u/check101"
  KEY="$R#61"; HEAD="$H61"; SLUG="$R"; NUM=61; P=mgfy; URL=https://example.com/61
  LR="$MRE/ledger/merge_record/$(_mre_f "$KEY@$HEAD")"
  puts() { grep -c '^PUT /api/ledger .*merge_record' "$MRE/calls"; }
  posts() { grep -c '^POST /api/checks' "$MRE/calls"; }
  mset() { echo "$1" > "$MRE/settings/merge_record.mode.example-org.mgfy-os"; }
  mc_mrec_gate merge 2>/dev/null; eq "U1 off: rc, writes, checks" "$? $(puts) $(posts)" "0 0 0"
  eq "U1b off reads nothing of GitHub" "$(grep -c '^GH' "$MRE/calls")" 0
  mset shadow
  touch "$MRE/checkfail"; mc_mrec_gate merge 2>/dev/null; eq "U2 a refused check uses no try" "$? $(grep -c mrproof "$ATT")" "0 0"
  rm -f "$MRE/checkfail"; : > "$ATT"; : > "$MRE/calls"
  touch "$MRE/putfail"; mc_mrec_gate merge 2>/dev/null; eq "U3 a failed write leaves no mark" "$? $(grep -c '^mrrec ' "$ATT")" "0 0"
  rm -f "$MRE/putfail"; : > "$MRE/calls"
  mc_mrec_gate merge; mc_mrec_gate merge; eq "U4 once per head and live word" "$? $(puts) $(grep -c '^mrproof ' "$ATT")" "0 1 1"
  mc_mrec_gate hold; eq "U4b the other live word writes again" "$? $(puts) $(jq -r .ledger.detail "$LR" 2>/dev/null | jq -r .live)" "0 2 hold"
  eq "U5 the mark holds the try and the check, the record holds the base" "$(grep '^mrproof ' "$ATT") $(jq -r .ledger.detail "$LR" | jq -r .base)" "mrproof $KEY $H61 1 101 $BASE"
  eq "U5b no mark is longer than the 64 characters of a row" "$(awk '/^mr(rec|proof|spent) / {sub(/^[^ ]+ [^ ]+ /, ""); if (length($0) > 64) print}' "$ATT")" ""
  # the budget of GitHub reads: a pending row whose check still runs costs none
  : > "$MRE/calls"; mc_mrec_settle "$R"; eq "U6 a running check costs no GitHub read" "$(grep -c '^GH' "$MRE/calls") $(puts)" "0 0"
  # evidence that only comes later: after settle_every_s the row is built again
  UNOW=$(( $(date -u -d "$MRE_AT" +%s) + 1801 )); mc_mrec_settle "$R"
  [ "$(grep -c '^GH' "$MRE/calls")" -gt 0 ] && ok || bad "U6b a row older than settle_every_s is not built again"
  UNOW=$(( $(date -u -d "$MRE_AT" +%s) + 25*3600 )); mc_mrec_settle "$R"
  eq "U7 after settle_max_h the row is final" "$(jq -r .ledger.status "$LR" 2>/dev/null)" agree-hold
  # the compare of a settle uses the stored base, not a main that has the merge
  grep -qF "compare/$BASE...$H61" "$MRE/calls" && ok || bad "U8 settle compares from the stored base: $(grep compare "$MRE/calls" | sort -u)"
  # the gate asks again while the compare fails: the base of the record stays
  mv "$MRE/gh/compare.json" "$T/u/compare.json"; : > "$ATT"; echo "mrproof $KEY $H61 1 101" > "$ATT"; mc_mrec_gate merge
  eq "U8b a failed compare does not lose the base" "$(jq -r .ledger.detail "$LR" | jq -r .base)" "$BASE"
  mv "$T/u/compare.json" "$MRE/gh/compare.json"
  # rows of another repo in the same list are left alone
  MRE_T=2026-12-20T00:00:00Z job_ledger_put merge_record "example-org/project-3#5@$H61" pending '{"live":"merge"}'
  mc_mrec_settle "$R"; eq "U9 a row of another repo is not settled here" "$(jq -r .ledger.status "$MRE/ledger/merge_record/$(_mre_f "example-org/project-3#5@$H61")")" pending
  touch "$MRE/down" "$MRE/gh-down"; mc_mrec_settle "$R"; eq "U10 settle in an outage" "$?" 0
  # A: the comment path. The gates before MR and the send are stubs.
  rm -f "$MRE/down" "$MRE/gh-down"; export MC_TICK_DIR="$T/u/tick" MC_TICK_ID=t1; H="$T/u/none"
  . "$DIR/bin/lib/autoenqueue.sh"
  ae_mergify_admit_checks() { cat "$MRE/required.txt"; }   # the lib has the real one
  _ae_gates() { AE_NUM=61; AE_URL="$URL"; AE_HEAD="$H61"; AE_KEY="$R#61"; }; _ae_burst_count() { :; }
  _ae_send_locked() { echo sent >> "$T/u/sent"; }; _ae_log() { :; }
  AE_P=mgfy; AE_SLUG="$R"; AE_PBASE=main; AE_CAP=9; AE_DEFERRED=0; MODE=merge; MERGES=1
  offer() { : > "$T/u/sent"; : > "$MRE/calls"; AE_POSTED=0; AE_EXTERNAL="$1" _ae_offer row; echo "$(grep -c . "$T/u/sent") $AE_POSTED"; }
  fresh() { mset "$1"; : > "$ATT"; scratch_rm "$MC_TICK_DIR";rm -f "$LR" "$MRE/posts" "$MRE"/checks/*; }
  fresh enforce; eq "A1 enforce, an external row with no proof" "$(offer 1)" "0 0"
  eq "A1b its record says hold" "$(jq -r .ledger.detail "$LR" | jq -r '"\(.decision) \(.live)"')" "no-merge hold"
  cp "$T/u/check101" "$MRE/checks/101"; eq "A2 enforce, an external row with a proof" "$(offer 1)" "1 1"
  fresh enforce; eq "A3 enforce, a conductor row whose worker did not ask" "$(offer 0)" "0 0"
  fresh enforce; mc_mrec_gate merge; eq "A4 a held conductor row" "$(offer 0) $(grep -c '^GH' "$MRE/calls")" "0 0 0"
  fresh enforce; echo "mrproof $KEY $H61 1 101" > "$ATT"; cp "$T/u/check101" "$MRE/checks/101"; mc_mrec_gate merge
  eq "A5 a conductor row that passed is not read again" "$(offer 0) $(grep -c '^GH' "$MRE/calls")" "1 1 0"
  fresh shadow; eq "A6 shadow, an external row is recorded and posted" "$(offer 1) $(jq -r .ledger.status "$LR")" "1 1 pending"
  fresh off; eq "A7 off posts and records nothing" "$(offer 1) $([ -e "$LR" ] && echo row)" "1 1 "
  echo "$PASS $FAIL" > "$T/u/tally"
)
read -r a b < "$T/u/tally" 2>/dev/null || { a=0; b=1; echo "FAIL: U the block did not finish"; }
PASS=$((PASS+a)); FAIL=$((FAIL+b))

# ── K: real ticks ───────────────────────────────────────────────────────────
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
. "$DIR/tests/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
. "$DIR/tests/lib/nhv-conductor-fixture.sh" || exit 1
nhvf_setup || { echo "FAIL: fixture setup"; exit 1; }
printf 'mgfy example-org/mgfy-os https://mgfy.example.com - 2 box-m\n' > "$T/h/fleet.conf"
mkdir -p "$T/h/bin/merge-conductor.d" "$T/h/catalog"
cp "$FRAG" "$T/h/bin/merge-conductor.d/" 2>/dev/null; cp "$DIR/catalog/merge-gates.tsv" "$T/h/catalog/" 2>/dev/null
for f in bin/lib/merge-record.sh bin/lib/verdicts.sh; do
  ( cd "$DIR" && scratch_install_closure "$f" "$T/h" ) >/dev/null 2>&1 || bad "K setup: closure of $f"
done
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\n' "$T" > "$T/h/bin/lane-alert.sh"; chmod +x "$T/h/bin/lane-alert.sh"
cat >> "$T/h/bin/lib/verdict-status.sh" <<EOF
ae_mergify_admit_checks() { cat "$T/ks/required.txt"; }
if [ -e "$T/bg-block" ]; then bg_scan() { printf 'operator\t2026-12-27T12:00:00Z\tBLOCK\t9\n'; return 1; }; fi
EOF
# GitHub: the four reads of the record come from the store, the rest is the fixture's.
mv "$T/fakebin/gh" "$T/fakebin/gh.nhv"
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
a="\$*"; s="$T/ks/gh"
case "\$a" in
  *"-X GET repos/"*"/compare/"*) printf '%s\n' "\$a" >> "$T/compares"; restpr --raw 200 "\$(cat "\$s/compare.json")"; exit 0 ;;
  *"api -i -X GET repos/"*"/commits/"*"/status"*) restpr --raw 200 "\$(cat "\$s/status.json")"; exit 0 ;;
  *"api -i -X GET repos/"*"/check-runs"*)
    if [ "\$(cat "$T/checkmode" 2>/dev/null)" = running ]; then
      restpr --raw 200 "\$(jq -c '.total_count+=1|.check_runs+=[{name:"Mergify Merge Queue",status:"in_progress",conclusion:null,output:{title:""},started_at:"2026-12-27T00:00:00Z"}]' "\$s/checkruns.json")"
    else restpr --raw 200 "\$(cat "\$s/checkruns.json")"; fi; exit 0 ;;
esac
exec "$T/fakebin/gh.nhv" "\$@"
EOF
# The jobs worker: the store.
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
URL="\${!#}"; M=GET; B=""
for ((i=1; i<=\$#; i++)); do
  a="\${!i}"; j=\$((i+1))
  case "\$a" in -X) M="\${!j}" ;; --data-binary) B="\${!j}" ;; esac
done
T="$T"; . "$DIR/tests/lib/merge-record-evidence.sh"; MRE_KEEP=1 mre_store "$T/ks"; [ -s "$T/mre-t" ] && MRE_T=\$(cat "$T/mre-t")
p="/\${URL#*://*/}"; O=\$(mktemp "$T/curl.XXXXXX")
case "\$M \$p" in
  "GET /api/settings/"*) k=\${p##*/}
    if [ -e "$T/ks/settings-down" ]; then printf '{"error":"boom"}\n500\n'
    elif [ -s "$T/ks/settings/\$k" ]; then jq -nc --arg v "\$(cat "$T/ks/settings/\$k")" '{setting:{value:\$v}}'; echo 200
    else printf '{"error":"not found"}\n404\n'; fi ;;
  "GET /api/verdicts"*) jq -nc '{standing:{verdict:"MERGE",source:"lead",id:"lv-9",created_at:"2026-12-27T12:00:00Z"}}'; echo 200 ;;
  *) _jobs_req "\$M" "\$p" "\$B" > "\$O" || true; [ -s "\$O" ] || echo '{"error":"not found"}' > "\$O"; cat "\$O"; printf '\n%s\n' "\$JOBS_HTTP" ;;
esac
rm -f "\$O"
EOF
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"
export JOBS_URL=https://jobs.example.test
nhvf_pr 61 "$H61"
SD="$T/h/state/merge-conductor"; ATT="$SD/attempts.txt"
LR="$T/ks/ledger/merge_record/$(_mre_f "$R#61@$H61")"
nadd() { local c; c=$(grep -c . "$T/label-adds.txt" 2>/dev/null); echo "${c:-0}"; }
nchk() { local c; c=$(grep -c '^POST /api/checks' "$T/ks/calls" 2>/dev/null); echo "${c:-0}"; }
kst() { jq -r .ledger.status "$LR" 2>/dev/null || echo none; }
kdet() { jq -r .ledger.detail "$LR" 2>/dev/null | jq -r "$1" 2>/dev/null; }
log_tail() { grep -F '#61' "$CLOG" | tail -5; }
# k_new <mode|-> — a fresh READY row, a green store with no check yet.
k_new() {
  scratch_rm "$T/ks"; mre_store "$T/ks"; mre_store_green "$R" 61 "$H61"; mv "$T/ks/checks/101" "$T/check101"
  rm -f "$T/bg-block" "$T/h/state/settings-cache.json"; : > "$T/alerts.txt"; : > "$T/compares"
  nhvf_reset; nhvf_la 0 "no protected path"
  [ "$1" = - ] || echo "$1" > "$T/ks/settings/merge_record.mode.example-org.mgfy-os"
  : > "$T/ks/calls"; nhvf_clear
  date -u +%FT%TZ > "$T/mre-t"   # determinism: ok the real conductor reads the real clock, and a row of now is always under settle_max_h
}
finish() { jq -c --argjson i "$1" --arg h "$H61" --arg t "$(date -u +%FT%TZ)" '.check_id=$i|.ref=$h|.sha=$h|.finished_at=$t' > "$T/ks/checks/$1"; }   # < check json. # determinism: ok a run that ends now is newer than its row on any date

k_new -; nhvf_tick
eq "K1 off: one label POST, no record, no check" "$(nadd) $(kst) $(nchk)" "1 none 0"
cp "$T/label-adds.txt" "$T/adds.off"
k_new shadow; nhvf_tick
cmp -s "$T/label-adds.txt" "$T/adds.off" && ok || bad "K1b shadow and off make other label calls: $(cat "$T/label-adds.txt"); $(log_tail)"
eq "K2 one pending record" "$(kst) $(kdet '"\(.decision) \(.live) \(.blockers|join(","))"')" "pending no-merge merge test-proof,weakened-tests"
eq "K2b one check" "$(nchk)" 1
eq "K2c its body" "$(jq -r '"\(.project) \(.ref) \(.timeout_s)"' "$T/ks/posts" 2>/dev/null)" "mgfy $H61 3600"
eq "K2d its command" "$(jq -r .command "$T/ks/posts" 2>/dev/null)" "git worktree add -q --detach /tmp/tp $BASE && bash /tmp/tp/bin/test-proof.sh --base $BASE --head $H61 --file-timeout 600 --try 1"   # soak-ok: the text of the command that a pool box runs in its own container, this suite does not run it
eq "K2e no alert in shadow" "$(grep merge-record "$T/alerts.txt")" ""

nhvf_tick; eq "K3 the check still runs" "$(kst)" pending
finish 101 < "$T/check101"; nhvf_tick; eq "K3b the row settles" "$(kst) $(kdet .decision) $(nadd)" "agree-merge merge 1"

k_new shadow; nhvf_tick
for try in 1 2 3; do
  id=$((100 + try)); mre_check "$H61" could-not-run 3 | finish "$id"; nhvf_tick
done
nhvf_tick
eq "K4 three tries, never four" "$(nchk) $(jq -rs 'map(.command|sub(".*--try ";""))|join(",")' "$T/ks/posts" 2>/dev/null)" "3 1,2,3"
eq "K4b the row is final" "$(kst)" diff-no-merge

k_new enforce; nhvf_tick
eq "K5 enforce with no proof enqueues nothing" "$(nadd) $(nhvf_field 61 2)" "0 READY"
W=$(cut -f3,4 "$SD/ready-why/"* 2>/dev/null); [[ "$W" == merge-record* && "$W" == *test-proof* ]] && ok || bad "K5b the reason of the hold: $W; $(log_tail)"
[ "$(kst)" = pending ] && ok || bad "K5c the record is $(kst)"
eq "K9 the hold took no merge budget" "$(grep -c "$H61" "$SD"/merge-budget* "$SD"/*budget* 2>/dev/null | awk -F: '{s+=$NF} END{print s+0}')" 0
finish 101 < "$T/check101"; nhvf_tick; eq "K5d a proven head enqueues" "$(nadd)" 1

k_new enforce; echo 1 > "$T/ks/settings/merge_record.proof_tries_max"; nhvf_tick
mre_check "$H61" could-not-run 3 | finish 101; nhvf_tick; nhvf_tick; nhvf_tick
eq "K6 the tries are spent: one alert, no enqueue" "$(grep -c "merge-record" "$T/alerts.txt") $(nadd) $(nchk)" "1 0 1"

# The same as K2-K4 with the marks in rows. The file is only a cache, so it is
# removed before each tick: the rows alone must give the check back.
rows_tick() { rm -f "$ATT"; nhvf_tick; }
k_new shadow; touch "$T/h/flags/pr-state-rows"; rows_tick
[ "$(grep -c $'\tmrproof\t' "$T/ks/attempts" 2>/dev/null)" = 1 ] && ok || bad "K12 no mrproof row: $(cat "$T/ks/attempts" 2>/dev/null)"
finish 101 < "$T/check101"; rows_tick
eq "K12b a proof whose mark is a row settles the record" "$(kst) $(kdet .decision) $(nchk)" "agree-merge merge 1"
k_new shadow; rows_tick
for try in 1 2 3; do mre_check "$H61" could-not-run 3 | finish "$((100 + try))"; rows_tick; done
eq "K12c the tries count from the rows" "$(jq -rs 'map(.command|sub(".*--try ";""))|join(",")' "$T/ks/posts" 2>/dev/null) $(kst)" "1,2,3 diff-no-merge"
rm -f "$T/h/flags/pr-state-rows"

cache() { jq -nc --arg v "$1" '{fetched_at:1, values:{"merge_record.mode.example-org.mgfy-os":$v}, seeded:{}}' > "$T/h/state/settings-cache.json"; }
k_new -; touch "$T/ks/settings-down"; cache enforce; nhvf_tick; eq "K7 unreadable, a cached enforce" "$(nadd) $(nhvf_field 61 2)" "0 READY"
k_new -; touch "$T/ks/settings-down"; cache shadow; nhvf_tick; eq "K7b unreadable, a cached shadow" "$(nadd)" 1
k_new -; touch "$T/ks/settings-down"; nhvf_tick; eq "K7c unreadable, no cache" "$(nadd)" 1

k_new shadow; touch "$T/bg-block"; nhvf_tick
eq "K8 a refusal of the block gate" "$(nadd) $(kdet .live)" "0 hold"
rm -f "$T/bg-block"

# K13: with the comment path installed and a queue that acknowledges nothing.
( cd "$DIR" && scratch_install_closure bin/lib/autoenqueue.sh "$T/h" ) >/dev/null 2>&1 || bad "K13 setup: closure of bin/lib/autoenqueue.sh"
# the lib is sourced after the stub of the check names, so the stub comes again
# The PR thread has no HOLD, and the send is one line in a file.
cat > "$T/h/bin/merge-conductor.d/zz-fixture.sh" <<EOF
ae_mergify_admit_checks() { cat "$T/ks/required.txt"; }
_ae_pr_hold() { return 0; }
_ae_send_locked() { echo "\$AE_KEY \$AE_HEAD" >> "$T/ae-sends.txt"; }
EOF
aeposts() { grep -cxF "$R#61 $H61" "$T/ae-sends.txt"; }
qposts() { nhvf_count 'mergifyio queue' queue-cmds.txt; }
k_ae() { k_new "$1"; echo none > "$T/checkmode"; : > "$T/ae-sends.txt"; }
k_ae shadow; nhvf_tick
eq "K13 shadow: the comment path posts" "$(aeposts)" 1; [ "$(aeposts)" = 1 ] || grep AUTOENQUEUE "$CLOG" | tail -5
k_ae enforce; nhvf_tick; nhvf_tick
eq "K13b enforce with no proof: no label and no queue comment from any path" "$(nadd) $(qposts) $(aeposts) $(nhvf_field 61 2)" "0 0 0 READY"
grep -q '#61 not enqueued at .*: merge-record' "$CLOG" && ok || bad "K13c the comment path did not reach the record: $(grep AUTOENQUEUE "$CLOG" | tail -5)"
finish 101 < "$T/check101"; nhvf_tick
[ "$(qposts)" -ge 1 ] && [ "$(aeposts)" = 1 ] && ok || bad "K13d a proven head is not asked for: $(qposts) $(aeposts) $(log_tail)"

eq "K10 the record asked for nothing the worker does not know" "$(grep -E 'ledger|checks|risk' "$T/ks/unknown" 2>/dev/null)" ""

# the driver is the render of the fragments, with the three hooks
for s in 'mc_mrec_gate merge' 'mc_mrec_gate hold' 'mc_mrec_settle "$SLUG"'; do
  [ "$(grep -v '^ *#' "$DIR/bin/merge-conductor.sh" | grep -cF "$s")" = 1 ] && ok || bad "K11 bin/merge-conductor.sh does not call '$s' once"
done

# ── Q: T11, the QA block of the build ───────────────────────────────────────
. "$DIR/tests/lib/rb-all.sh" || exit 1
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh") || exit 1
awk '/^T_QA=\$\(STAGE_START\)/{f=1} f{print} f && /^STAGE_END qa /{exit}' "$RB_ALL" > "$T/qa-block.sh"
[ "$(wc -l < "$T/qa-block.sh")" -gt 60 ] && ok || bad "Q0 the QA block was not cut from the pipeline"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.com GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.com
G="$T/qg"; mkdir -p "$G/app" "$G/bin"; echo a > "$G/app/x.txt"; echo a > "$G/bin/y.sh"
git -C "$G" init -q -b main; git -C "$G" add -A; git -C "$G" commit -qm base; git -C "$G" remote add origin "https://github.com/$R.git"
QH="$T/qh"; mkdir -p "$QH/bin/lib"
printf '#!/bin/bash\nif [ -e "%s/no-preview" ]; then echo "no preview" >&2; exit 1; fi\necho https://preview.example.com\n' "$T" > "$QH/bin/wait-preview.sh"; chmod +x "$QH/bin/wait-preview.sh"
for f in bin/lib/merge-record.sh bin/lib/stage-prompt.sh; do
  ( cd "$DIR" && scratch_install_closure "$f" "$QH" ) >/dev/null 2>&1 || bad "Q setup: closure of $f"
done
mkdir -p "$QH/catalog" "$QH/prompts/stages"; cp "$DIR/prompts/stages/qa.md" "$QH/prompts/stages/"; cp "$DIR/catalog/merge-gates.tsv" "$QH/catalog/" 2>/dev/null
# q <changed file> <first QA word> <second QA word> -> "<status> <sha is the driven head>|<gate result and rule>"
q() {
  scratch_rm "$T/qs"; mre_store "$T/qs"; QB="$T/qb"; scratch_rm "$QB"; mkdir -p "$QB"
  git -C "$G" checkout -q -B work main; echo "$1$2" >> "$G/$1"; git -C "$G" commit -qam change
  (
    cd "$G" || exit 1
    set +u; HARNESS="$QH"; BUILD="$QB"; BASE=main; BRANCH=work; PROJECT=mgfy; KEY=MG-61; TIER=1; ALERTS="$QB/alerts"; PR_URL=https://github.com/$R/pull/61
    PRR_SLUG="$R"; PRR_NUM=61; QA_MODEL=fixture-model; FIX_MODEL=fixture-model; W1="$2"; W2="$3"
    STAGE_START() { echo 0; }; STAGE_END() { :; }; STAMP() { echo t; }; BB() { :; }; GH_LIVE() { :; }; prr_now() { echo 0; }
    RB_PUSH() { :; }; track_pushed() { :; }; prr_note_push() { :; }; prr_write() { :; }; gh() { :; }
    CC() { case "$1" in qa) printf 'drove it\nQA: %s\n' "$W1" >> "$BUILD/qa.md"; W1="$W2" ;; fix) echo fixed >> "$G/bin/y.sh"; git -C "$G" commit -qam fix ;; esac; }
    . "$T/qa-block.sh"
  ) >"$T/q.out" 2>&1
  local h f; h=$(git -C "$G" rev-parse HEAD); f="$MRE/ledger/merge_gate/$(_mre_f "$R@$h:preview-qa")"
  [ -s "$f" ] || { echo "no row for $h: $(ls "$MRE/ledger/merge_gate" 2>/dev/null) $(tail -2 "$T/q.out")"; return; }
  mre_green "$T/qe" "$R" 61 "$h"; cp "$f" "$T/qe/qa.json"
  echo "$(jq -r .ledger.status "$f")|$(HARNESS="$QH" bash -c '. "$1"; mr_build "$2"' _ "$QH/bin/lib/merge-record.sh" "$T/qe" 2>/dev/null | jq -r '.gates[]|select(.id=="preview-qa")|"\(.result) \(.rule)"')"
}
eq "Q1 QA: PASS" "$(q app/x.txt PASS PASS)" "pass|pass QA: PASS"
O=$(q app/x.txt FAIL FAIL); [[ "$O" == "fail|fail "* ]] && ok || bad "Q2 QA: FAIL after the fix round: $O"
eq "Q2b a fix round that passes, on the new sha" "$(q app/x.txt FAIL PASS)" "pass|pass QA: PASS"
touch "$T/no-preview"; O=$(q app/x.txt PASS PASS); [[ "$O" == "could-not-run|could-not-run "* ]] && ok || bad "Q3 no preview: $O"; rm -f "$T/no-preview"
eq "Q4 no UI file" "$(q bin/y.sh PASS PASS)" "n/a|pass n/a: no UI file changed"

echo "merge-record-conductor.bh-11926: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
