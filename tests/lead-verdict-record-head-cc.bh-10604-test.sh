#!/bin/bash
# tests/lead-verdict-record-head-cc.bh-10604-test.sh — BH-10604: the BH-8334
# record head meets the BH-9929 contract-change label hold. Since BH-9929,
# la_decide reads pulls/<n> once more (cc_la_gate -> cc_needs_human), so under a
# FULL rate limit the label read fails too, and the hold is fail-closed: the row
# is recorded on the record head as advice, the status is withheld, exit 5.
# Driven through the real `bin/lead-verdict.sh post` and, in C6, the real
# bin/lead-review-land.sh tick. Stubs only: gh (GitHub) and curl (jobs worker).
#
# The stub gh: $G/pull picks the answer of every pulls/<n> read:
#   ratelimit  403 rate limit on every read      secondary  429 on every read
#   head       403 on the first read (the head read of lv_head_check), then
#              200 with the labels in $G/labels and the body in $G/body
#
#   C1  403 on every read, record age 30 s: rc 5, one row on the review sha
#       with authority:human-required, the record-head line AND the
#       contract-change label line, 0 status POSTs
#   C2  429 on every read: rc 5, one row, 0 status POSTs
#   C3  head read refused, label read 200 WITH contract-change:human: rc 5,
#       0 status POSTs, "needs a --source human verdict"
#   C4  head read refused, body line CONTRACT-HUMAN-VERDICT: required, no
#       label: rc 5, 0 status POSTs
#   C5  near miss: label contract-change:humanish, body line
#       CONTRACT-HUMAN-VERDICT: optional: rc 0, 1 status POST
#   C6  the land lane under a full rate limit: tick rc 0, one row, "recorded as
#       advice; lead-verdict status withheld", no "posted as a source=lead row"
#   C7  quota-reserve (moved from T3 of the BH-8334 suite): rc 5, one row,
#       0 status POSTs, no pulls/<n> read reaches gh
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/lead-verdict-record-head-cc.bh-10604-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/lpp-stub.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null || { echo "SKIP: jq missing"; exit 0; }

SLUG=example-org/demo-os
SHA=aaaaaaaa11111111111111111111111111111111
G="$T/gh"; W="$T/worker"; mkdir -p "$G" "$W" "$T/fakebin" "$T/tmp" "$T/tok"
cp "$REPO/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
LPPF="$T/lpp.json"; DOWNF="$T/lpp-down"
lpp_install "$T/fakebin" "$LPPF" "$DOWNF"

cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$G/calls"
case "\$*" in
  *"api -i -X GET repos/"*"/pulls/"[0-9]*"/reviews"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls/"[0-9]*)
    N=\$(( \$(cat "$G/pulls-n" 2>/dev/null || echo 0) + 1 )); echo "\$N" > "$G/pulls-n"
    case "\$(cat "$G/pull" 2>/dev/null)" in
      ratelimit) restpr --raw 403 '{"message":"API rate limit exceeded for installation ID 1."}' ;;
      secondary) restpr --raw 429 '{"message":"You have exceeded a secondary rate limit."}' ;;
      head)
        if [ "\$N" -le 1 ]; then restpr --raw 403 '{"message":"API rate limit exceeded for installation ID 1."}'
        else restpr OPEN "$SHA" ticket/x main "\$(cat "$G/labels" 2>/dev/null)" MERGEABLE CLEAN app/cromford '' "\$(cat "$G/body" 2>/dev/null)"; fi ;;
      *) restpr OPEN "$SHA" ticket/x main ;;
    esac ;;
  *"api -i -X POST repos/"*"/statuses/"*) restpr --raw 201 '{"id":1}' ;;
  *) echo "" ;;
esac
exit 0
EOF
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
URL="\${!#}"; M=GET; D=""
while [ \$# -gt 0 ]; do case "\$1" in -X) M="\$2"; shift 2 ;; --data-binary|-d|--data) D="\$2"; shift 2 ;; *) shift ;; esac; done
case "\$M \$URL" in
$(lpp_curl_case M URL D)
  "POST "*/api/verdicts)
    printf '%s\n' "\$D" >> "$W/posted"
    printf '%s\n201\n' "\$(jq -c '{verdict:(. + {id:21,created_at:"2026-10-25T10:00:00Z"})}' <<<"\$D")" ;;
  "GET "*"/api/verdicts?"*) printf '{"standing":null,"rows":[],"truncated":false}\n200\n' ;;
  "GET "*"/api/lead-reviews"*) printf '%s\n200\n' "\$(cat "$W/requests.json" 2>/dev/null || echo '{"requests":[],"truncated":false}')" ;;
  "POST "*"/api/lead-reviews/"*/promoted) printf '{"request":{"promoted_verdict_at":"2026-10-26T00:00:00Z"}}\n200\n' ;;
  "GET "*"/api/pr-records?"*)
    printf '%s\n' "\$URL" >> "$W/rec-reads"
    n=\${URL##*number=}; n=\${n%%&*}
    case "\$URL" in
      *"repo=example-org/demo-os&"*) if [ -f "$W/rec-\$n.json" ]; then printf '%s\n200\n' "\$(cat "$W/rec-\$n.json")"; else printf '{"row":null,"age_s":null}\n200\n'; fi ;;
      *) printf '{"row":null,"age_s":null}\n200\n' ;;
    esac ;;
  *) printf '{"error":"unknown endpoint"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"
printf 'lead-test-token-fixture\n' > "$T/tok/lead"; chmod 600 "$T/tok/lead"

H="$T/h"; mkdir -p "$H/bin" "$H/logs" "$H/state"
for L in bin/lead-verdict.sh bin/lead-review-land.sh bin/jobs-client.sh; do
  scratch_install_closure "$L" "$H" >/dev/null || { echo "FAIL: closure install of $L"; exit 1; }
done
[ -r "$H/bin/lib/contract-change-authority.sh" ] && ok "the closure of bin/lead-verdict.sh carries bin/lib/contract-change-authority.sh" \
  || bad "the closure of bin/lead-verdict.sh lacks bin/lib/contract-change-authority.sh"

export PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.test JOBS_RETRIES=0 \
  JOBS_BOX=mac-lead TMPDIR="$T/tmp" LEAD_VERDICT_TOKEN_FILE="$T/tok/lead" GH_APP_TOKENS=0 LV_DISMISS_STALE=0 \
  LANE_GATE_DISABLE=1
unset LEAD_VERDICT_CONTEXT GH_TOKEN PR_RECORD_HEAD_FALLBACK_MAX_AGE_S GH_REST_OPTIONAL BOX_NAME HUB_BOX_NAME

# rec <n> <age> — the record of demo-os#<n>, head $SHA.
rec() {
  printf '{"row":{"repo":"example-org/demo-os","number":%s,"state":"open","head_sha":"%s","refreshed_at":"2026-10-25T10:00:00Z"},"age_s":%s}\n' "$1" "$SHA" "$2" > "$W/rec-$1.json"
}
reset() { scratch_rm "$G"; scratch_rm "$W"; scratch_rm "$H/state/gh-rest-ledger"; mkdir -p "$G" "$W"; echo ok > "$G/pull"; }
rows() { [ -f "$W/posted" ] && grep -c . "$W/posted" || echo 0; }
statuses() { local n; n=$(grep -c -- '-X POST repos/.*/statuses/' "$G/calls" 2>/dev/null); echo "${n:-0}"; }
pullreads() { local n; n=$(grep -cE -- '-X GET repos/[^ ]*/pulls/[0-9]+$' "$G/calls" 2>/dev/null); echo "${n:-0}"; }
post() { bash "$H/bin/lead-verdict.sh" post "$@" 2>"$T/cli.err" >"$T/cli.out"; }
err() { tr '\n' ' ' < "$T/cli.err"; }
has() { grep -qF -- "$2" "$T/cli.err" && ok "$1" || bad "$1: stderr lacks '$2': $(err)"; }

# ---- C1/C2: a full rate limit: the record head is used, the status is held --
reset; echo ratelimit > "$G/pull"; rec 11 30
post "$SLUG" 11 "$SHA" MERGE; RC=$?
eq "C1 403 on every pulls/11 read: post rc 5 ($(err))" "$RC" 5
eq "C1 one POST /api/verdicts" "$(rows)" 1
eq "C1 the row binds the review sha" "$(jq -r '.head_sha' "$W/posted" 2>/dev/null)" "$SHA"
jq -e '(.note // "") | split(" ") | index("authority:human-required") != null' "$W/posted" >/dev/null 2>&1 \
  && ok "C1 the row note carries authority:human-required" || bad "C1 the row note: $(jq -c '.note' "$W/posted" 2>/dev/null)"
has "C1 the record-head line" "using the PR record's head ${SHA:0:12} (age 30s)"
has "C1 the contract-change label line" "the labels of $SLUG#11 could not be read (contract-change:human check)"
eq "C1 two pulls/11 reads (head, labels)" "$(pullreads)" 2
eq "C1 0 status POSTs" "$(statuses)" 0

reset; echo secondary > "$G/pull"; rec 12 899
post "$SLUG" 12 "$SHA" MERGE; RC=$?
eq "C2 429 on every pulls/12 read: rc 5 ($(err))" "$RC" 5
eq "C2 one row" "$(rows)" 1
has "C2 the contract-change label line" "the labels of $SLUG#12 could not be read (contract-change:human check)"
eq "C2 0 status POSTs" "$(statuses)" 0

# ---- C3/C4/C5: the head read refused, the label read answers ---------------
reset; echo head > "$G/pull"; echo 'contract-change:human' > "$G/labels"; rec 13 30
post "$SLUG" 13 "$SHA" MERGE; RC=$?
eq "C3 the label contract-change:human: rc 5 ($(err))" "$RC" 5
eq "C3 one row" "$(rows)" 1
has "C3 the line names the human verdict" "needs a --source human verdict"
eq "C3 0 status POSTs" "$(statuses)" 0

reset; echo head > "$G/pull"; printf 'Contract step.\nCONTRACT-HUMAN-VERDICT: required\n' > "$G/body"; rec 14 30
post "$SLUG" 14 "$SHA" MERGE; RC=$?
eq "C4 the body line CONTRACT-HUMAN-VERDICT: required, no label: rc 5 ($(err))" "$RC" 5
has "C4 the line names the human verdict" "needs a --source human verdict"
eq "C4 0 status POSTs" "$(statuses)" 0

reset; echo head > "$G/pull"; echo 'contract-change:humanish' > "$G/labels"
printf 'Contract step.\nCONTRACT-HUMAN-VERDICT: optional\n' > "$G/body"; rec 15 30
post "$SLUG" 15 "$SHA" MERGE; RC=$?
eq "C5 near miss (contract-change:humanish, optional): rc 0 ($(err))" "$RC" 0
eq "C5 one row" "$(rows)" 1
has "C5 the record-head line" "using the PR record's head ${SHA:0:12} (age 30s)"
eq "C5 one status POST" "$(statuses)" 1

# ---- C6: the land lane under a full rate limit -----------------------------
reset; echo ratelimit > "$G/pull"; rec 16 30
echo box-hub > "$H/state/box-name"
jq -nc --arg h "$SHA" --arg c "$(date -u -d '-30 minutes' +%Y-%m-%dT%H:%M:%SZ)" \
  '{requests:[{id:"lr-16", repo:"example-org/demo-os", pr:16, head_sha:$h, status:"done", verdict:"MERGE",
     reviewer_model:"stub-model", report_ref:"state/lead-reviews/lr-16.md", promoted_verdict_at:null,
     detail:null, created_at:$c, updated_at:$c}], truncated:false}' > "$W/requests.json"
: > "$H/logs/lead-review-land.log"
( cd "$T" && bash "$H/bin/lead-review-land.sh" ) > "$T/land.out" 2>&1; RC=$?
LOG="$H/logs/lead-review-land.log"
eq "C6 the land tick rc 0 ($(tr '\n' ' ' < "$T/land.out" | head -c 300))" "$RC" 0
eq "C6 one POST /api/verdicts" "$(rows)" 1
grep -q 'lead review lr-16: MERGE recorded as advice; lead-verdict status withheld' "$LOG" 2>/dev/null \
  && ok "C6 the land log says recorded as advice; status withheld" || bad "C6 the land log lacks the advice line: $(tail -5 "$LOG" 2>/dev/null)"
grep -q 'lr-16: MERGE posted as a source=lead row' "$LOG" 2>/dev/null \
  && bad "C6 the land log must not say posted as a source=lead row" || ok "C6 no posted-as-lead line"
grep -q 'rung=0' "$LOG" 2>/dev/null && ok "C6 the summary has rung=0" || bad "C6 summary: $(tail -1 "$LOG" 2>/dev/null)"
eq "C6 0 status POSTs" "$(statuses)" 0

# ---- C7: quota-reserve (the exit code moved here from BH-8334 T3) ----------
reset; rec 17 30
BUCKET=$(HARNESS="$H" bash -c '. "$1/bin/lib/gh-rest.sh"; gh_quota_bucket' _ "$H" 2>/dev/null)
mkdir -p "$H/state/gh-rest-ledger"
printf '0 7000 %s %s\n' "$(( $(date -u +%s) + 1800 ))" "$(date -u +%s)" > "$H/state/gh-rest-ledger/.quota-${BUCKET:-none}"
# GH_REST_OPTIONAL=1 is process-wide: the ledger refuses the head read AND the
# contract-change label read before either reaches gh, so the hold is rc 5.
GH_REST_OPTIONAL=1 post "$SLUG" 17 "$SHA" MERGE; RC=$?
eq "C7 quota-reserve + a 30 s record: rc 5, the row is recorded ($(err))" "$RC" 5
eq "C7 one row" "$(rows)" 1
has "C7 the line names quota-reserve" "(quota-reserve); using the PR record"
has "C7 the contract-change label line" "the labels of $SLUG#17 could not be read (contract-change:human check)"
eq "C7 no pulls/17 read reached gh" "$(pullreads)" 0
eq "C7 0 status POSTs" "$(statuses)" 0

echo "lead-verdict-record-head-cc.bh-10604: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
