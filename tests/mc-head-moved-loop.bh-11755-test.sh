#!/bin/bash
# tests/mc-head-moved-loop.bh-11755-test.sh — BH-11755: the conductor looped
# HEAD_MOVED -> WAIT_REVIEW on a PR whose head == reviewed.
# hub-load: W1-W2 drive two whole ticks of bin/merge-conductor.sh; the loop is between the verdict read in pr_worker and hb_approve_bind, not in one library function
#
# THE CASE (project-1 #903, 2026-12-11..12). No build record and no
# jobs-ledger row. Each tick mc_verdict read `-`, mc_classify answered
# `HEAD_MOVED no verdict bound to head`, headbound_review consumed the lead
# MERGE-WITH-NOTES (BOUND_VERDICT consumed) and hb_approve_bind moved the row to
# WAIT_REVIEW. The approval was stored nowhere the next tick reads, so the loop
# repeated 24 times.
#
#   B1-B11  mc_bva_bound (bin/merge-conductor.d/bh-11755-bound-approve.sh): the
#           bind / no-bind decision table, and one BOUND_APPROVE line per head
#   L1-L10  mc_stl_note: the same-transition loop guard, its knob, and the hook
#           in the real mc_transition (bin/lib/mc/settle.sh)
#   K1      the knob row SAME_TRANSITION_MAX: catalog entry and code fallback
#   W1      THE REPRODUCTION, two whole bin/merge-conductor.sh ticks: tick 1
#           consumes the lead MERGE-WITH-NOTES, tick 2 is READY
#   W2      a push after the consume: tick 2 on the new head is not bound
#   W3      hb_approve_bind writes `bvapprove` even when the row write is refused
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-head-moved-loop.bh-11755-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/gh-list-bridge.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
# shellcheck source=tests/lib/verdict-fixture.sh
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
PASS=0; FAIL=0
pass() { PASS=$((PASS+1)); echo "PASS: $1"; }
fail() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
FRAG="$DIR/bin/merge-conductor.d/bh-11755-bound-approve.sh"
[ -f "$DIR/bin/merge-conductor.sh" ] && [ -f "$DIR/bin/lib/mc/classify.sh" ] || exit 1   # impact: bin/merge-conductor.sh bin/lib/mc/classify.sh bin/lib/mc/settle.sh bin/merge-conductor.d/bh-11755-bound-approve.sh

export HARNESS="$T/h"
mkdir -p "$T/h/bin/lib" "$T/h/logs" "$T/h/state" "$T/h/flags" "$T/h/locks" "$T/h/builds" "$T/h/env" "$T/h/tmp" "$T/fakebin"
scratch_install_closure bin/merge-conductor.sh "$T/h" >/dev/null || { echo "FAIL: closure of bin/merge-conductor.sh"; exit 1; }
for s in bin/merge-sweep.sh bin/fleet-conf.sh bin/jobs-client.sh; do
  scratch_install_closure "$s" "$T/h" >/dev/null || { echo "FAIL: closure of $s"; exit 1; }
done
# The fragment under test, where the driver sources it (absent on the merge base).
mkdir -p "$T/h/bin/merge-conductor.d"
[ -f "$FRAG" ] && cp "$FRAG" "$T/h/bin/merge-conductor.d/"
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
: > "$T/h/env/global.env"
printf 'loop example-org/loop-os - - 2 box-n\n' > "$T/h/fleet.conf"
export FLEET_CONF="$T/h/fleet.conf"
printf '#!/bin/bash\necho "" > "$4"; exit 0\n' > "$T/h/bin/agent-call.sh"; chmod +x "$T/h/bin/agent-call.sh"
for s in beat deploy-request pre-arm-guards codegraph-ensure; do
  printf '#!/bin/bash\nexit 0\n' > "$T/h/bin/$s.sh"; chmod +x "$T/h/bin/$s.sh"
done
# The jobs API: every read is a 404 (no ledger row: ledger-verdict rc 2).
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
URL="${!#}"
case "$URL" in
  */api/ledger) printf '{"ok":true}\n200\n' ;;
  */api/verdicts\?*) printf '{"standing":null,"rows":[],"truncated":false}\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/curl"
export PATH="$T/fakebin:$PATH"

# review_bought: the real lib with only review_bought replaced. The default
# answer is the #903 shape: a lead MERGE-WITH-NOTES on this exact head.
{ cat "$DIR/bin/lib/review-bought.sh"
  cat <<EOF
review_bought() {
  RB_SOURCE=""; RB_WORD=""; RB_CLASS=""; RB_SERVED=""
  printf '%s\n' "\$*" >> "$T/rb-calls.txt"
  [ -f "$T/rb-miss" ] && return 2
  RB_SOURCE=lead; RB_WORD=MERGE-WITH-NOTES; RB_CLASS=approve; RB_SERVED=claude
  printf '%s\t%s\n' "\$RB_SOURCE" "\$RB_WORD"
  return 0
}
EOF
} > "$T/h/bin/lib/review-bought.sh"

KEY='example-org/loop-os#903'
URL=https://github.com/example-org/loop-os/pull/903
HA=a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1a1
HB=b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2b2
MCD="$T/h/state/merge-conductor"
ATT="$MCD/attempts.txt"
CLOG="$T/h/logs/merge-conductor.log"
reset_att() { mkdir -p "${ATT%/*}"; : > "$ATT"; }

# lib — the conductor lib, mc_init, and the fragment under test (absent on the
# merge base: every B and L case is then red).
LIB=". '$T/h/bin/lib/merge-conductor-lib.sh' >/dev/null 2>&1; mc_init >/dev/null 2>&1; [ -r '$FRAG' ] && . '$FRAG'"

# ============================================================================
# B1-B11: mc_bva_bound.
# ============================================================================
# b <verdict> <reviewed> [headbound] [head] — rc of mc_bva_bound, then the
#   VERDICT and REVIEWED the caller holds after it (the function must not set them).
b() {
  bash -c "$LIB
    KEY='$KEY'; HEAD='${4:-$HA}'; VERDICT='$1'; REVIEWED='$2'; HEADBOUND='${3:-}'
    mc_bva_bound; echo \"rc=\$? v=\$VERDICT r=\$REVIEWED\"" 2>/dev/null
}
bva_lines() { grep -c "BOUND_APPROVE on ${1:-${HA:0:8}}" "$CLOG" 2>/dev/null || true; }
reset_bva() { reset_att; : > "$CLOG"; scratch_rm "$MCD/bound-approve"; }

reset_bva; echo "bvapprove $KEY $HA" > "$ATT"
O=$(b - "$HA")
[ "$O" = "rc=0 v=- r=$HA" ] && pass "B1: bvapprove on HEAD, verdict -, reviewed == head (#903 shape): bind" || fail "B1: got '$O'"
[ "$(bva_lines)" = 1 ] && grep -q "$KEY BOUND_APPROVE on ${HA:0:8}: an approval bound to this head on an earlier tick (bvapprove) stands; builder verdict - on ${HA:0:8}" "$CLOG" \
  && pass "B1: one BOUND_APPROVE line naming the PR and the head" || fail "B1 log: $(tail -2 "$CLOG" | tr '\n' '|')"
reset_bva; echo "bvapprove $KEY $HA" > "$ATT"
O=$(b - -)
[ "${O%% *}" = rc=0 ] && pass "B2: bvapprove on HEAD, no record at all (reviewed -): bind" || fail "B2: got '$O'"
reset_bva; echo "bvapprove $KEY $HA" > "$ATT"
O=$(b APPROVE "$HB")
[ "${O%% *}" = rc=0 ] && pass "B3: bvapprove on HEAD, builder APPROVE on an older head: bind" || fail "B3: got '$O'"
reset_bva
O=$(b - "$HA")
[ "${O%% *}" = rc=1 ] && [ "$(bva_lines)" = 0 ] && pass "B4: no bvapprove line: no bind, no line" || fail "B4: got '$O'"
reset_bva; echo "bvapprove $KEY $HB" > "$ATT"
O=$(b - "$HB")
[ "${O%% *}" = rc=1 ] && pass "B5: bvapprove for an older head (a push after the consume): no bind" || fail "B5: got '$O'"
reset_bva; echo "bvapprove ${KEY}0 $HA" > "$ATT"
O=$(b - "$HA")
[ "${O%% *}" = rc=1 ] && pass "B6: bvapprove of #9030 does not bind #903 (exact line)" || fail "B6: got '$O'"
reset_bva; echo "rbverdict $KEY $HA" > "$ATT"
O=$(b - "$HA")
[ "${O%% *}" = rc=1 ] && pass "B7: only the consume mark rbverdict: no bind" || fail "B7: got '$O'"
reset_bva; echo "bvapprove $KEY $HA" > "$ATT"
O=$(b BLOCK "$HA"); O2=$(b CONTRADICTION "$HA")
[ "${O%% *}" = rc=1 ] && [ "${O2%% *}" = rc=1 ] && [ "$(bva_lines)" = 0 ] \
  && pass "B8: a builder BLOCK or CONTRADICTION is never overridden" || fail "B8: got '$O' / '$O2'"
O=$(b - "$HA" "blocked@$HA")
[ "${O%% *}" = rc=1 ] && pass "B9: HEADBOUND blocked@HEAD: no bind" || fail "B9: got '$O'"
O=$(b APPROVE "$HA")
[ "${O%% *}" = rc=1 ] && [ "$(bva_lines)" = 0 ] && pass "B10: APPROVE on HEAD already: no-op, no line" || fail "B10: got '$O'"
O=$(b - "$HA" "" "not-a-sha")
[ "${O%% *}" = rc=1 ] && pass "B10: a head that is not 40 hex: no bind" || fail "B10 head: got '$O'"
reset_bva; echo "bvapprove $KEY $HA" > "$ATT"
b - "$HA" >/dev/null; O=$(b - "$HA")
[ "${O%% *}" = rc=0 ] && [ "$(bva_lines)" = 1 ] && pass "B11: two binds on one head: one BOUND_APPROVE line" || fail "B11: got '$O', lines $(bva_lines)"
grep -q "BOUND_APPROVE" "$ATT" && fail "B11: the log dedupe wrote to the attempts ledger" || pass "B11: the log dedupe is not in the attempts ledger"

# ============================================================================
# L1-L10: mc_stl_note.
# ============================================================================
ALOG="$T/alerts.txt"
SD="$MCD/same-transition"
SF="$SD/example-org_loop-os_903"
# l <from> <to> [head] — one mc_stl_note call, mc_alert stubbed to a file.
l() {
  bash -c "$LIB
    lane_knob() { [ \"\$2\" = SAME_TRANSITION_MAX ] && [ -n \"\${KNOB:-}\" ] && echo \"\$KNOB\"; return 0; }
    mc_alert() { printf '%s|%s|%s\n' \"\$1\" \"\$2\" \"\$3\" >> '$ALOG'; }
    ${STL_DIR:+MC_STATE_DIR='$STL_DIR'}
    mc_stl_note '$KEY' '$1' '$2' '${3:-$HA}' '$URL'; echo rc=\$?" 2>/dev/null
}
alerts() { [ -f "$ALOG" ] && wc -l < "$ALOG" | tr -d ' ' || echo 0; }
reset_l() { scratch_rm "$SD"; scratch_rm "$ALOG"; : > "$CLOG"; }

reset_l
O=$(l HEAD_MOVED WAIT_REVIEW)
[ "$O" = rc=0 ] && grep -qxP "$HA\tHEAD_MOVED\tWAIT_REVIEW\t1" "$SF" 2>/dev/null && [ "$(alerts)" = 0 ] \
  && pass "L1: first transition: count 1 in the per-PR file, no alert" || fail "L1: got '$O', file: $(tr '\n' '|' < "$SF" 2>/dev/null)"
l HEAD_MOVED WAIT_REVIEW >/dev/null
grep -qxP "$HA\tHEAD_MOVED\tWAIT_REVIEW\t2" "$SF" 2>/dev/null && [ "$(alerts)" = 0 ] \
  && pass "L2: second same transition: count 2, no alert" || fail "L2: alerts $(alerts), file: $(tr '\n' '|' < "$SF" 2>/dev/null)"
l HEAD_MOVED WAIT_REVIEW >/dev/null
[ "$(alerts)" = 1 ] && pass "L3: third same transition on one head: one alert" || fail "L3: alerts $(alerts)"
grep -q "^$KEY|WAIT_REVIEW|SAME_TRANSITION_LOOP: HEAD_MOVED -> WAIT_REVIEW 3 times on head ${HA:0:8}; the conductor is not making progress on this PR: $URL$" "$ALOG" 2>/dev/null \
  && grep -q "$KEY SAME_TRANSITION_LOOP" "$CLOG" \
  && pass "L4: the alert names the PR, the pair, the count and the head; one log line" || fail "L4: alert '$(cat "$ALOG" 2>/dev/null)'"
l HEAD_MOVED WAIT_REVIEW >/dev/null; l HEAD_MOVED WAIT_REVIEW >/dev/null
[ "$(alerts)" = 1 ] && pass "L5: 4th and 5th transitions: no new alert" || fail "L5: alerts $(alerts)"
l WAIT_REVIEW HEAD_MOVED >/dev/null; l WAIT_REVIEW HEAD_MOVED >/dev/null; l WAIT_REVIEW HEAD_MOVED >/dev/null
[ "$(alerts)" = 1 ] && pass "L6: the reverse pair 3 times on the same head after the alert: no second alert" || fail "L6: alerts $(alerts)"
l HEAD_MOVED WAIT_REVIEW "$HB" >/dev/null
grep -qxP "$HB\tHEAD_MOVED\tWAIT_REVIEW\t1" "$SF" 2>/dev/null && ! grep -q "$HA" "$SF" \
  && pass "L6: a new head resets the counts" || fail "L6 reset: file: $(tr '\n' '|' < "$SF" 2>/dev/null)"
reset_l
l A B >/dev/null; l A B >/dev/null; l C D >/dev/null; l C D >/dev/null
[ "$(alerts)" = 0 ] && pass "L6: two different pairs at count 2 each: no alert" || fail "L6 pairs: alerts $(alerts)"
reset_l
for _ in 1 2 3 4; do KNOB=0 l HEAD_MOVED WAIT_REVIEW >/dev/null; done
[ ! -e "$SF" ] && [ "$(alerts)" = 0 ] && pass "L7: knob 0: off, no file, no alert" || fail "L7: alerts $(alerts), file $( [ -e "$SF" ] && echo present)"
reset_l
for _ in 1 2; do KNOB=2 l HEAD_MOVED WAIT_REVIEW >/dev/null; done
[ "$(alerts)" = 1 ] && pass "L7: knob 2 (a settings row): the alert at the 2nd transition" || fail "L7 knob 2: alerts $(alerts)"
reset_l; : > "$T/afile"
O=$(STL_DIR="$T/afile/x" l HEAD_MOVED WAIT_REVIEW)
O2=$(STL_DIR="$T/afile/x" l HEAD_MOVED WAIT_REVIEW); O3=$(STL_DIR="$T/afile/x" l HEAD_MOVED WAIT_REVIEW)
[ "$O" = rc=0 ] && [ "$O2" = rc=0 ] && [ "$O3" = rc=0 ] && [ "$(alerts)" = 0 ] \
  && pass "L8: an unwritable state dir: rc 0, no alert" || fail "L8: got '$O' '$O2' '$O3', alerts $(alerts)"
for k in abc 101; do
  reset_l
  KNOB=$k l X Y >/dev/null; KNOB=$k l X Y >/dev/null; a2=$(alerts); KNOB=$k l X Y >/dev/null
  [ "$a2" = 0 ] && [ "$(alerts)" = 1 ] && pass "L9: knob '$k': the fallback 3 applies" || fail "L9 knob '$k': after 2: $a2, after 3: $(alerts)"
done
# L10 — the hook in the real mc_transition: a state change is counted, a
#   same-state refresh is not.
reset_l
O=$(bash -c "$LIB
  mc_alert() { printf '%s|%s|%s\n' \"\$1\" \"\$2\" \"\$3\" >> '$ALOG'; }
  for i in 1 2 3; do
    mc_transition '$KEY' HEAD_MOVED 'no verdict bound' '$HA' '$HA' '$URL' - CLEAN - >/dev/null
    mc_transition '$KEY' HEAD_MOVED 'no verdict bound' '$HA' '$HA' '$URL' - CLEAN - >/dev/null
    mc_transition '$KEY' WAIT_REVIEW 're-approved' '$HA' '$HA' '$URL' APPROVE CLEAN - >/dev/null
  done; echo done" 2>"$T/l10.err")
[ "$O" = done ] && [ "$(alerts)" = 1 ] && grep -q "SAME_TRANSITION_LOOP: .* 3 times on head ${HA:0:8}" "$ALOG" \
  && pass "L10: three HEAD_MOVED <-> WAIT_REVIEW loops through the real mc_transition: one alert" \
  || fail "L10: got '$O', alerts $(alerts): $(cat "$ALOG" 2>/dev/null); err $(tail -2 "$T/l10.err")"
grep -q "^$HA	HEAD_MOVED	HEAD_MOVED	" "$SF" 2>/dev/null && fail "L10: a same-state refresh was counted" || pass "L10: a same-state refresh is not counted"

# ============================================================================
# K1: the knob row.
# ============================================================================
KJ="$DIR/catalog/lanes.d/merge-conductor.knobs.d/SAME_TRANSITION_MAX.json"
K=$(jq -r '"\(.env)=\(.default):\(.min)-\(.max):\(.zero_means):\(.read_in)"' "$KJ" 2>/dev/null)
[ "$K" = "SAME_TRANSITION_MAX=3:0-100:off:bin/merge-conductor.d/bh-11755-bound-approve.sh" ] \
  && grep -q 'lane.merge-conductor.same_transition_max' "$KJ" \
  && pass "K1: the catalog row: default 3, 0..100, 0 = off, read in the fragment" || fail "K1: got '$K'"
grep -q '_mc_bva_knob SAME_TRANSITION_MAX 3)' "$FRAG" 2>/dev/null && pass "K1: the code fallback is 3" || fail "K1: the code fallback is missing or differs"

# ============================================================================
# W1-W2: whole ticks. #903 has no build record and no ledger row.
# ============================================================================
M=cccccccccccccccccccccccccccccccccccccccc
{ printf '#!/bin/bash\nT=%s\nM=%s\n' "$T" "$M"; cat <<'SHIM'
printf '%s\n' "$*" >> "$T/gh-calls.txt"
case "$*" in
  *"api -i -X GET repos/example-org/loop-os/pulls?state=open"*|*"api -i -X GET repos/example-org/loop-os/pulls -f state=open"*)
    restpr --raw 200 "$(jq -c '[.[] | {number, state:"open", draft:false, html_url:.url, head:{sha:.headRefOid, ref:.headRefName, repo:{full_name:"example-org/loop-os"}}, base:{ref:.baseRefName, repo:{full_name:"example-org/loop-os"}}, labels, user:{login:"operator", type:"User"}, mergeable_state:(.mergeStateStatus | ascii_downcase)}]' "$T/list.json" 2>/dev/null || echo '[]')" ;;
  *"api -i -X GET repos/example-org/loop-os/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/contents/.mergify.yml"*) restpr --raw 404 '{"message":"Not Found"}' ;;
  *"api -i -X GET repos/"*"/check-runs"*) restpr --raw 200 '{"check_runs":[]}' ;;
  *"api -i -X GET repos/example-org/loop-os/commits/main"*) restpr --raw 200 "{\"sha\":\"$M\"}" ;;
  *"api -i -X GET repos/example-org/loop-os/commits/"*) restpr --raw 200 '{"commit":{"committer":{"date":"2026-12-11T18:00:00Z"}}}' ;;
  *"api -X POST repos/"*"/comments"*|*"api -i -X POST repos/"*"/comments"*) printf '%s\n' "$*" >> "$T/comments.txt"; restpr --raw 201 '{"id":901}' ;;
  *"pr merge"*) printf '%s\n' "$*" >> "$T/merges.txt"; exit 0 ;;
  *"v3.diff"*) restpr --diff '+++ b/src/x.ts
+const a = 1;
' ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*|*"api -i -X GET repos/"*"/pulls/"*"/commits"*) echo "" ;;
  *"api -i -X GET repos/"*"/pulls -f"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls/"*)
    PN=$(sed -n "s|.*/pulls/\([0-9]*\).*|\1|p" <<<"$*")
    restpr OPEN "$(cat "$T/head-$PN" 2>/dev/null || echo unknown)" "ticket/loop-$PN" main "" MERGEABLE CLEAN operator ;;
  *"api repos/example-org/loop-os -q .id"*) echo 1 ;;
  *"pr list -R example-org/loop-os --state open"*) cat "$T/list.json" ;;
  *"pr list"*) echo "[]" ;;
  *"actions/runs?head_sha="*) restpr --runs 'completed|success' ;;
  *"pr diff"*) printf '+++ b/src/x.ts\n+const a = 1;\n' ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *) echo "" ;;
esac
exit 0
SHIM
} > "$T/fakebin/gh"
chmod +x "$T/fakebin/gh"
touch "$T/h/flags/merge-conductor-actions" "$T/h/flags/merge-conductor-merge"
set_head() {
  printf '[{"number":903,"url":"%s","headRefOid":"%s","headRefName":"ticket/loop-903","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","state":"OPEN","isInMergeQueue":false,"labels":[],"baseRefName":"main"}]' \
    "$URL" "$1" > "$T/list.json"
  echo "$1" > "$T/head-903"
}
run_tick() { ( cd "$T" && PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=x JOBS_URL=http://worker.test \
  MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGE_TREE=0 MC_DETACHED_REBASE=0 \
  bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ) || { echo "tick rc=$? stderr:"; tail -5 "$T/tick.err"; }; }
row_of() { awk -F'\t' -v k="$KEY" '$1==k {print $2 "|" $5 "|" $7}' "$MCD/pr-state.tsv" 2>/dev/null; }
w_reset() {
  for _p in "$MCD/pr-state.tsv" "$MCD/bound-approve" "$MCD/same-transition" "$MCD/rereview" "$T/merges.txt" "$T/rb-miss" "$T/rb-calls.txt"; do scratch_rm "$_p"; done
  reset_att; : > "$CLOG"; set_head "$HA"
}
consumed() { grep -c "$KEY BOUND_VERDICT consumed" "$CLOG" 2>/dev/null || true; }

# ---- W1: head == reviewed after tick 1, the lead MERGE-WITH-NOTES, no Mergify.
w_reset
run_tick
W1A=$(row_of)
case "$W1A" in
  WAIT_REVIEW\|*) pass "W1a: tick 1 consumes the lead MERGE-WITH-NOTES: WAIT_REVIEW" ;;
  *) fail "W1a: tick 1 row '$W1A'; log: $(grep -o "$KEY.*" "$CLOG" | tail -4 | tr '\n' '|')" ;;
esac
grep -qx "bvapprove $KEY $HA" "$ATT" && pass "W1a: the line 'bvapprove $KEY <head>' exists after tick 1" \
  || fail "W1a: no bvapprove line: $(tr '\n' '|' < "$ATT")"
run_tick
W1B=$(row_of)
case "$W1B" in
  READY\|*|QUEUED\|*|MERGED\|*) pass "W1b: tick 2 is ${W1B%%|*}, not HEAD_MOVED" ;;
  *) [ -s "$T/merges.txt" ] && pass "W1b: tick 2 merged (pr merge called)" \
       || fail "W1b: tick 2 row '$W1B'; log: $(grep -o "$KEY.*" "$CLOG" | tail -5 | tr '\n' '|')" ;;
esac
grep -q "$KEY.*no verdict bound to head" <(tail -n +1 "$MCD/pr-state.tsv" 2>/dev/null) \
  && fail "W1b: the row reason is still 'no verdict bound'" || pass "W1b: the row reason is not 'no verdict bound'"
[ "$(consumed)" = 1 ] && pass "W1b: exactly one BOUND_VERDICT consumed line over two ticks" \
  || fail "W1b: BOUND_VERDICT consumed lines: $(consumed)"
[ "$(grep -c "$KEY BOUND_APPROVE on ${HA:0:8}" "$CLOG")" = 1 ] && pass "W1b: one BOUND_APPROVE line" \
  || fail "W1b: BOUND_APPROVE lines: $(grep -c "BOUND_APPROVE" "$CLOG")"

# ---- W2: a push after the consume. The new head buys its own read (miss here).
w_reset
run_tick
set_head "$HB"; touch "$T/rb-miss"
run_tick
W2=$(row_of)
case "$W2" in
  HEAD_MOVED\|*) pass "W2: a push after the consume: tick 2 on the new head is HEAD_MOVED" ;;
  *) fail "W2: tick 2 row '$W2'; log: $(grep -o "$KEY.*" "$CLOG" | tail -4 | tr '\n' '|')" ;;
esac
grep -q "BOUND_APPROVE on ${HB:0:8}" "$CLOG" && fail "W2: the old head's approval bound the new head" || pass "W2: no BOUND_APPROVE on the new head"
[ ! -s "$T/merges.txt" ] && pass "W2: nothing merged" || fail "W2: a merge was called"

# ============================================================================
# W3: hb_approve_bind with the row write refused.
# ============================================================================
reset_att
O=$(bash -c "$LIB
  mc_row_put() { return 75; }
  mc_patch_id_remember() { return 0; }
  hb_post() { return 0; }
  hb_approve_bind moved '$KEY' example-org/loop-os loop 903 '$URL' '' '$HA' CLEAN ''; echo rc=\$?" 2>"$T/w3.err")
[ "$O" = rc=1 ] && grep -qx "bvapprove $KEY $HA" "$ATT" \
  && pass "W3: the row write is refused, the bvapprove line is still written" || fail "W3: got '$O', attempts: $(tr '\n' '|' < "$ATT"); err $(tail -2 "$T/w3.err")"

echo "mc-head-moved-loop.bh-11755: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
