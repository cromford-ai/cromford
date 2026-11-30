#!/bin/bash
# tests/harness-verdict-dismiss.bh-10644-test.sh — BH-10644 gap 1: every
# clearance that posts harness-verdict=success (the conductor's rebind, its
# TTL republish, the review lane's rvs_publish) also dismisses the lead lane's
# OWN CHANGES_REQUESTED reviews on older heads, through lsr_dismiss_stale, and
# never a person's review. Driven through the REAL vs_publish
# (bin/lib/verdict-status.sh), the REAL lead-required.sh (which loads the hook)
# and the REAL rvs_publish, against a stub GitHub (gh) and a stub jobs worker
# (curl). No real vendor call.
#   D1  a harness-verdict success on S with a bot BLOCK on A: one PUT, after the
#       status POST; the message names S and the ref harness-verdict-clear
#   D2  a person's (User) review quoting the marker: no PUT
#   D3  a bot review AT S: no PUT
#   D4  a status POST answering 500: no review read
#   D5  a lead-verdict context publish: no review read
#   D6  LSR_AFTER_PUBLISH=0 (the enqueue's opt-out): no review read
#   D7  state failure / pending: no review read
#   D8  MC_DISMISS_STALE_LEAD=0: no review read
#   D9  vs_publish prints nothing on stdout or stderr and stays rc 0
#   D10 a second publish on S after a clean pass reads nothing (clean flag)
#   D11 GH_REST_STATUS after the hooked success is the status POST's 201
#   D12 rvs_publish APPROVE (builder clearance): one PUT, one lane-log line
#   D13 a refused PUT: rc 0, one NOT dismissed line, no clean flag
#   D14 r1 on page 2 of the reviews is dismissed
#   D15 a target url that is not this repo's PR url: no review read
# Each case has its own PR number and its own stub dir.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/harness-verdict-dismiss.bh-10644-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: harness-verdict-dismiss: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

SLUG=example-org/demo-os
A=aaaaaaaa11111111111111111111111111111111   # the BLOCKed (older) head
S=bbbbbbbb22222222222222222222222222222222   # the head being cleared
mkdir -p "$T/fakebin" "$T/tmp"
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr" || exit 1
chmod +x "$T/fakebin/restpr"

cat > "$T/fakebin/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GHD/calls"
case "$*" in
  *"api -i -X GET repos/"*"/pulls/"[0-9]*"/reviews?"*)
    p=$(printf '%s' "$*" | sed -n 's/.*[?&]page=\([0-9]*\).*/\1/p')
    if [ -f "$GHD/reviews-$p.json" ]; then restpr --raw 200 "$(cat "$GHD/reviews-$p.json")"; else restpr --raw 200 '[]'; fi ;;
  *"api -i -X PUT repos/"*"/dismissals"*)
    restpr --raw "$(cat "$GHD/put-code" 2>/dev/null || echo 200)" '{"id":1,"state":"DISMISSED"}' ;;
  *"api -i -X POST repos/"*"/statuses/"*)
    restpr --raw "$(cat "$GHD/status-code" 2>/dev/null || echo 201)" '{"id":1}' ;;
  *) echo "" ;;
esac
exit 0
EOF
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
printf '{"error":"unknown endpoint"}\n404\n'
EOF
chmod +x "$T/fakebin/gh" "$T/fakebin/curl"

H="$T/h"; mkdir -p "$H/logs" "$H/state"
( cd "$DIR" && scratch_install_closure bin/lib/review-verdict-status.sh "$H" >/dev/null ) \
  || { echo "closure install of bin/lib/review-verdict-status.sh failed"; exit 1; }
# The hook rides the closure of every lr_clear_context publisher: lead-required.sh
# must carry lead-stale-review.sh, or a box sync would ship the publish without it.
[ -r "$H/bin/lib/lead-stale-review.sh" ] && ok || bad "D0 the closure of bin/lib/review-verdict-status.sh carries bin/lib/lead-stale-review.sh"
export PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.test JOBS_RETRIES=0 \
  TMPDIR="$T/tmp" GH_APP_TOKENS=0 GH_ETAG=0
unset GH_TOKEN LEAD_VERDICT_CONTEXT MC_DISMISS_STALE_LEAD LEAD_REVIEW_BOT_LOGINS LSR_AFTER_PUBLISH

BOT='{"login":"cromford[bot]","type":"Bot"}'
MARK='<!-- lead-review:req-1 --> lead BLOCK findings'
rv() { jq -nc --arg id "$1" --argjson u "$2" --arg st "$3" --arg b "$4" --arg c "$5" \
  '{id:($id|tonumber), user:$u, state:$st, body:$b, commit_id:$c}'; }
fixture() { # r1 bot on A (stale, own); r2 person quoting the marker; r3 bot AT S
  printf '[%s,%s,%s]' "$(rv 9001 "$BOT" CHANGES_REQUESTED "$MARK" "$A")" \
    "$(rv 9002 '{"login":"operator","type":"User"}' CHANGES_REQUESTED "quoting: $MARK" "$A")" \
    "$(rv 9003 "$BOT" CHANGES_REQUESTED "$MARK" "$S")"
}
newcase() { GHD="$T/case-$1"; export GHD; mkdir -p "$GHD"; : > "$GHD/calls"; }
puts()  { grep -c -- '-X PUT .*/dismissals' "$GHD/calls"; }
reads() { grep -c -- '-X GET .*/reviews?' "$GHD/calls"; }
flagof() { printf '%s/state/lead-stale-review/clean-%s-%s-%s' "$H" "$(printf '%s' "$SLUG" | tr 'A-Z/' 'a-z_')" "$1" "$2"; }

# pub <pr> [state] [ctx] [url]: the real vs_publish, as the conductor's rebind
# calls it (lr_clear_context's harness-verdict). Writes rc / GH_REST_STATUS to
# $GHD/res, stdout to $GHD/out, stderr to $GHD/err; conductor log to $GHD/mclog.
pub() { (
  . "$H/bin/lib/verdict-status.sh" >/dev/null 2>&1
  . "$H/bin/lib/lead-required.sh" >/dev/null 2>&1
  gh_auth_for() { export GH_TOKEN=app-token-fixture; return 0; }
  mc_log() { printf '%s\n' "$*" >> "$GHD/mclog"; }
  rc=0
  LEAD_VERDICT_CONTEXT="${3:-harness-verdict}" vs_publish "$SLUG" "$S" "${2:-success}" "harness verdict rebound" \
    "${4:-https://github.com/$SLUG/pull/$1}" > "$GHD/out" 2> "$GHD/err" || rc=$?
  printf '%s %s\n' "$rc" "${GH_REST_STATUS:-}" > "$GHD/res"
) ; }

# ---- D1-D3, D9, D11: the fixture PR ----
newcase d1; fixture > "$GHD/reviews-1.json"
pub 201
read -r RC ST < "$GHD/res"
[ "$RC" = 0 ] && ok || bad "D9 vs_publish stays rc 0 (rc $RC)"
[ ! -s "$GHD/out" ] && [ ! -s "$GHD/err" ] && ok || bad "D9 nothing on stdout/stderr (out: $(cat "$GHD/out"); err: $(cat "$GHD/err"))"
[ "$ST" = 201 ] && ok || bad "D11 GH_REST_STATUS is the status POST's 201 after the hook (got '$ST')"
[ "$(puts)" = 1 ] && grep -q -- "-X PUT repos/$SLUG/pulls/201/reviews/9001/dismissals" "$GHD/calls" && ok \
  || bad "D1 exactly one dismissal PUT, for r1 (9001): $(grep -- '-X PUT' "$GHD/calls")"
SP=$(grep -n -- "-X POST repos/$SLUG/statuses/$S" "$GHD/calls" | head -1 | cut -d: -f1)
PP=$(grep -n -- '/reviews/9001/dismissals' "$GHD/calls" | head -1 | cut -d: -f1)
[ -n "$SP" ] && [ -n "$PP" ] && [ "$SP" -lt "$PP" ] && ok || bad "D1 the PUT (line ${PP:-none}) comes after the status POST (line ${SP:-none})"
L=$(grep -- '/reviews/9001/dismissals' "$GHD/calls")
grep -q -- "${S:0:12}" <<<"$L" && grep -q -- 'harness-verdict-clear' <<<"$L" && ok \
  || bad "D1 the message names S and the ref harness-verdict-clear: $L"
grep -q "$SLUG#201 dismissed 9001 ${A:0:12}" "$GHD/mclog" 2>/dev/null && ok || bad "D1 one conductor log line names the dismissal ($(cat "$GHD/mclog" 2>/dev/null))"
grep -q -- '/reviews/9002/dismissals' "$GHD/calls" && bad "D2 a person's review was dismissed" || ok
grep -q -- '/reviews/9003/dismissals' "$GHD/calls" && bad "D3 a bot review AT S was dismissed" || ok
[ -e "$(flagof 201 "$S")" ] && ok || bad "D10 a clean pass writes the clean flag"
# ---- D10: the second publish on S reads nothing ----
: > "$GHD/calls"; pub 201
[ "$(reads)" = 0 ] && [ "$(puts)" = 0 ] && ok || bad "D10 second publish on S after a clean pass: 0 reads (reads $(reads))"

# ---- D4: a refused status POST reads nothing ----
newcase d4; fixture > "$GHD/reviews-1.json"; echo 500 > "$GHD/status-code"
pub 204
read -r RC _ < "$GHD/res"
[ "$RC" = 1 ] && [ "$(reads)" = 0 ] && ok || bad "D4 POST 500: rc 1 and 0 review reads (rc $RC, reads $(reads))"

# ---- D5: a lead-verdict context publish ----
newcase d5; fixture > "$GHD/reviews-1.json"
pub 205 success lead-verdict
[ "$(reads)" = 0 ] && ok || bad "D5 a lead-verdict publish reads no reviews (reads $(reads))"

# ---- D6: the enqueue's opt-out ----
newcase d6; fixture > "$GHD/reviews-1.json"
LSR_AFTER_PUBLISH=0 pub 206
[ "$(reads)" = 0 ] && grep -q -- '-X POST' "$GHD/calls" && ok || bad "D6 LSR_AFTER_PUBLISH=0: published, 0 reads (reads $(reads))"

# ---- D7: failure and pending ----
newcase d7; fixture > "$GHD/reviews-1.json"
pub 207 failure; pub 207 pending
[ "$(reads)" = 0 ] && [ "$(grep -c -- '-X POST' "$GHD/calls")" = 2 ] && ok || bad "D7 failure/pending: 0 reads (reads $(reads))"

# ---- D8: the kill switch ----
newcase d8; fixture > "$GHD/reviews-1.json"
MC_DISMISS_STALE_LEAD=0 pub 208
[ "$(reads)" = 0 ] && ok || bad "D8 MC_DISMISS_STALE_LEAD=0: 0 reads (reads $(reads))"

# ---- D13: a refused PUT ----
newcase d13; fixture > "$GHD/reviews-1.json"; echo 422 > "$GHD/put-code"
pub 213
read -r RC _ < "$GHD/res"
[ "$RC" = 0 ] && ok || bad "D13 a refused PUT keeps vs_publish rc 0 (rc $RC)"
grep -q "$SLUG#213 NOT dismissed 9001" "$GHD/mclog" 2>/dev/null && ok || bad "D13 one NOT dismissed line ($(cat "$GHD/mclog" 2>/dev/null))"
[ -e "$(flagof 213 "$S")" ] && bad "D13 a refused PUT wrote the clean flag" || ok

# ---- D14: r1 on page 2 ----
newcase d14
jq -nc --argjson u '{"login":"someone","type":"User"}' '[range(100)] | map({id:(.+1), user:$u, state:"COMMENTED", body:"x", commit_id:"c"})' > "$GHD/reviews-1.json"
printf '[%s]' "$(rv 9001 "$BOT" CHANGES_REQUESTED "$MARK" "$A")" > "$GHD/reviews-2.json"
pub 214
grep -q -- "-X PUT repos/$SLUG/pulls/214/reviews/9001/dismissals" "$GHD/calls" && ok || bad "D14 r1 on page 2 is dismissed ($(grep -c GET "$GHD/calls") GETs)"

# ---- D15: a url that is not this repo's PR ----
newcase d15; fixture > "$GHD/reviews-1.json"
pub 215 success harness-verdict "https://example.test/x"
[ "$(reads)" = 0 ] && ok || bad "D15 a non-PR url reads no reviews (reads $(reads))"

# ---- D12: the review lane's builder clearance, through the real rvs_publish ----
newcase d12; fixture > "$GHD/reviews-1.json"
( . "$H/bin/lib/review-verdict-status.sh" >/dev/null 2>&1
  gh_auth_for() { export GH_TOKEN=app-token-fixture; return 0; }
  rp_prov_is_claude() { return 0; }
  la_decide() { return 0; }
  _la_mode() { return 1; }
  # The review lane also loads the conductor lib, so mc_log is defined there
  # too: the line must still go to the lane's own log.
  mc_log() { printf '%s\n' "$*" >> "$GHD/mclog"; }
  SLUG="$SLUG" STATE="" LOG="$GHD/lane.log" PROJECT=demo
  rvs_publish 212 "$S" APPROVE someone-else claude > "$GHD/out" 2> "$GHD/err"
  echo "$?" > "$GHD/res" )
[ "$(cat "$GHD/res")" = 0 ] && ok || bad "D12 rvs_publish rc 0 (rc $(cat "$GHD/res"); err $(cat "$GHD/err"))"
grep -q -- "context=harness-verdict" "$GHD/calls" && ok || bad "D12 the review lane published harness-verdict ($(grep -- '-X POST' "$GHD/calls"))"
[ "$(puts)" = 1 ] && grep -q -- "/pulls/212/reviews/9001/dismissals" "$GHD/calls" && ok || bad "D12 one PUT for r1 ($(puts) PUTs)"
[ "$(grep -c "$SLUG#212 dismissed 9001" "$GHD/lane.log" 2>/dev/null)" = 1 ] && ok || bad "D12 one lane-log line names the dismissal ($(cat "$GHD/lane.log" 2>/dev/null))"
[ ! -s "$GHD/mclog" ] && ok || bad "D12 the review lane writes nothing to the conductor log ($(cat "$GHD/mclog"))"

echo "harness-verdict-dismiss: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
