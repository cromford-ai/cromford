#!/bin/bash
# tests/moved-head-requeue.bh-10644-test.sh — BH-10644 gap 2: an open PR with
# a lead MERGE on an older head and no verdict status on its live head gets,
# in the same conductor tick, a patch-same rebind (lead_carry) that the caller
# binds as APPROVE on HEAD, else exactly ONE lead re-review request per head.
# Knob MC_MOVED_HEAD_MIN=0 is today's behaviour (nothing read, nothing written).
# The REAL conductor lib (mc_log, the attempts ledger, mc_classify) and the REAL
# bin/merge-conductor.d/bh-10644-moved-head.sh; stubbed seams: _vd_get (the
# verdict history), pr_record_statuses (the PR record, read first), gh_rest
# (the head's combined status on a record miss), lead_carry, and
# $H/bin/lead-verdict.sh (the request). No real vendor call.
#   M1   lead MERGE on G, patch same (carry rc 0): rc 0, one rebound line, 0 requests
#   M1a  the same with MERGE-WITH-NOTES
#   M1b  the rendered bin/merge-conductor.sh carries the call line once, after
#        MC_MEMO_FP= and before MC_CI_READ_HELD=0; run with the stubs it turns a
#        HEAD_MOVED row into READY (mc_classify) in the same tick
#   M2   patch changed (carry refused): exactly 1 request; a later tick: 0 more
#   M2b  a new head H2: exactly 1 more request
#   M3   knob 0: rc 1, 0 stub calls, no moved-head dir. M3b knob unset -> 20
#   M4.. the decision cases (d)-(u) of the plan, one PR each
#   M11  request 409: one already-requested line, mhdone written
# Run: HARNESS_TEST_SANDBOX=1 bash tests/moved-head-requeue.bh-10644-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: moved-head-requeue: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

SLUG=example-org/demo-os
G=aaaaaaaa11111111111111111111111111111111    # the head the lead approved
G2=cccccccc33333333333333333333333333333333   # a later lead-reviewed head
HD=bbbbbbbb22222222222222222222222222222222   # the live head
HD2=dddddddd44444444444444444444444444444444  # a newer live head
T0=1795000000
mkdir -p "$T/fakebin" "$T/tmp"
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
printf '{"error":"unknown endpoint"}\n404\n'
EOF
cat > "$T/fakebin/gh" <<'EOF'
#!/bin/bash
echo "unexpected gh $*" >> "${GHD:-/dev/null}/unexpected"
exit 1
EOF
chmod +x "$T/fakebin/curl" "$T/fakebin/gh"

H="$T/h"; mkdir -p "$H/logs" "$H/state/merge-conductor" "$H/bin"
( cd "$DIR" && scratch_install_closure bin/lib/merge-conductor-lib.sh "$H" >/dev/null ) || { echo "closure install of merge-conductor-lib failed"; exit 1; }
FRAG=bin/merge-conductor.d/bh-10644-moved-head.sh
if [ -r "$DIR/$FRAG" ]; then
  ( cd "$DIR" && scratch_install_closure "$FRAG" "$H" >/dev/null ) || { echo "closure install of $FRAG failed"; exit 1; }
fi
# The request stub: records its args; answers per $GHD/req-rc and req-out.
cat > "$H/bin/lead-verdict.sh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >> "$GHD/req-calls"
cat "$GHD/req-out" 2>/dev/null || echo "requested lead review #77 on x (queued)"
exit "$(cat "$GHD/req-rc" 2>/dev/null || echo 0)"
EOF
chmod +x "$H/bin/lead-verdict.sh"
export PATH="$T/fakebin:$PATH" HARNESS="$H" HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.test JOBS_RETRIES=0 \
  TMPDIR="$T/tmp" GH_APP_TOKENS=0 GH_ETAG=0
unset GH_TOKEN MC_MOVED_HEAD_MIN MC_LEAD_CARRY
MCLOG="$H/logs/merge-conductor.log"
ATT="$H/state/merge-conductor/attempts.txt"
: > "$MCLOG"; : > "$ATT"

row() { # row <id> <head> <verdict> <source> [retracted] [note]
  jq -nc --argjson id "$1" --arg h "$2" --arg v "$3" --arg s "$4" --arg r "${5:-}" --arg n "${6:-}" \
    '{id:$id, head_sha:$h, verdict:$v, source:$s, retracted_at:(if $r == "" then null else $r end), note:$n}'
}
hist() { # hist [--truncated] <row>...
  local tr=false; [ "${1:-}" = --truncated ] && { tr=true; shift; }
  printf '%s\n' "$@" | jq -sc --argjson tr "$tr" '{rows: ., truncated: $tr}'
}
status() { # status [<context> <state>]...
  local out='[]'
  while [ $# -ge 2 ]; do out=$(jq -c --arg c "$1" --arg s "$2" '. + [{context:$c, state:$s, updated_at:"2026-11-28T10:00:00Z"}]' <<<"$out"); shift 2; done
  jq -nc --argjson s "$out" '{statuses: $s}'
}
newcase() { # newcase <name> -> fresh stub dir; defaults: lead MERGE on G, no status, carry refused
  GHD="$T/case-$1"; export GHD; mkdir -p "$GHD"
  : > "$GHD/vd-calls"; : > "$GHD/gh-calls"; : > "$GHD/carry-calls"; : > "$GHD/req-calls"; : > "$GHD/rec-calls"
  hist "$(row 5 "$G" MERGE lead)" > "$GHD/hist.json"
  status > "$GHD/status.json"
  echo 1 > "$GHD/carry-rc"; echo refused > "$GHD/carry-result"
}
cnt() { local n; n=$(grep -c . "$GHD/$1" 2>/dev/null); echo "${n:-0}"; }

# mh <pr> <head> <now> [VAR=value...]: one real mc_mh_moved_head call in its own
# shell, as pr_worker makes it. Writes "<rc> <VERDICT> <REVIEWED>" to $GHD/res.
mh() { local pr="$1" head="$2" MH_NOW="$3"; shift 3; (
  . "$H/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
  [ -r "$H/$FRAG" ] && . "$H/$FRAG" >/dev/null 2>&1
  mc_now() { echo "$MH_NOW"; }
  _vd_get() { printf '%s\n' "$2" >> "$GHD/vd-calls"; [ -f "$GHD/vd-rc" ] && return 2; cat "$GHD/hist.json"; }
  gh_rest() { printf '%s\n' "$*" >> "$GHD/gh-calls"
    if [ -f "$GHD/status-fail" ]; then GH_REST_STATUS=503; return 1; fi
    GH_REST_STATUS=200; cat "$GHD/status.json"; }
  lead_carry() { printf '%s\n' "$*" >> "$GHD/carry-calls"; LC_RESULT=$(cat "$GHD/carry-result"); return "$(cat "$GHD/carry-rc")"; }
  # The PR record seam: $GHD/rec.json = a hit, $GHD/rec-miss = the miss word.
  pr_record_statuses() { printf '%s\n' "$*" >> "$GHD/rec-calls"
    if [ -f "$GHD/rec.json" ]; then cat "$GHD/rec.json"; return 0; fi
    PRR_MISS_WHY=$(cat "$GHD/rec-miss" 2>/dev/null || echo unknown); return 1; }
  KEY="$SLUG#$pr" SLUG="$SLUG" NUM="$pr" HEAD="$head" URL="https://github.com/$SLUG/pull/$pr"
  VERDICT="" REVIEWED="-" HEADBOUND="" MSTATE=CLEAN ACTIONS=1 KILL=0 P=demo H="$H"
  local kv; for kv in "$@"; do eval "$kv"; done
  rc=0
  if command -v mc_mh_moved_head >/dev/null 2>&1; then mc_mh_moved_head || rc=$?; else rc=127; fi
  printf '%s %s %s\n' "$rc" "${VERDICT:--}" "${REVIEWED:--}" > "$GHD/res"
) 2>>"$GHD/stderr"; }
res_rc() { cut -d' ' -f1 "$GHD/res"; }
# act <pr> <head> [VAR=value...]: the first sighting at T0 (the head clock
# starts), then the call MIN (20) minutes later that acts.
act() { local pr="$1" head="$2"; shift 2; mh "$pr" "$head" "$T0" "$@"; mh "$pr" "$head" $((T0 + 1200)) "$@"; }
logof() { grep -F -- "$SLUG#$1 " "$MCLOG"; }
hasmark() { grep -qxF "$1" "$ATT"; }

# ---- M1: patch same -> rebound ----
newcase m1; echo 0 > "$GHD/carry-rc"; echo carried > "$GHD/carry-result"
mh 301 "$HD" "$T0"
[ "$(res_rc)" = 1 ] && [ "$(cnt vd-calls)" = 0 ] && ok || bad "M1 the first sighting only starts the head clock (res $(cat "$GHD/res"), vd $(cnt vd-calls))"
mh 301 "$HD" $((T0 + 1200))
read -r RC V R < "$GHD/res"
[ "$RC" = 0 ] && ok || bad "M1 a carried lead MERGE answers rc 0 (res $RC $V $R; err $(cat "$GHD/stderr" 2>/dev/null | head -3))"
[ "$(cnt carry-calls)" = 1 ] && grep -qx "$SLUG#301 $SLUG 301 $HD moved-head" "$GHD/carry-calls" && ok \
  || bad "M1 lead_carry called once with <key> <slug> <n> <head> moved-head ($(cat "$GHD/carry-calls"))"
[ "$(logof 301 | grep -c "MOVED_HEAD rebound from=${G:0:12} to=${HD:0:12}")" = 1 ] && ok || bad "M1 one rebound line ($(logof 301))"
[ "$(cnt req-calls)" = 0 ] && ok || bad "M1 0 requests ($(cnt req-calls))"
hasmark "mhdone $SLUG#301 $HD" && ok || bad "M1 mhdone written"
mh 301 "$HD" $((T0 + 3600))
[ "$(res_rc)" = 1 ] && [ "$(cnt carry-calls)" = 1 ] && [ "$(cnt vd-calls)" = 1 ] && ok || bad "M1 a later tick on the same head reads nothing (vd $(cnt vd-calls), carry $(cnt carry-calls))"

# ---- M1a: MERGE-WITH-NOTES ----
newcase m1a; echo 0 > "$GHD/carry-rc"; echo carried > "$GHD/carry-result"
hist "$(row 5 "$G" MERGE-WITH-NOTES lead)" > "$GHD/hist.json"
act 302 "$HD"
[ "$(res_rc)" = 0 ] && [ "$(cnt carry-calls)" = 1 ] && ok || bad "M1a MERGE-WITH-NOTES is carried (res $(cat "$GHD/res"))"

# ---- M2 / M2b: patch changed -> one request per head ----
newcase m2
act 303 "$HD"
[ "$(res_rc)" = 1 ] && ok || bad "M2 a request is rc 1 (res $(cat "$GHD/res"))"
[ "$(cnt req-calls)" = 1 ] && grep -q "^request $SLUG 303 $HD --notes .*lead MERGE on ${G:0:12}" "$GHD/req-calls" && ok \
  || bad "M2 exactly one request with args request <slug> <n> <H> ($(cat "$GHD/req-calls"))"
[ "$(logof 303 | grep -c "MOVED_HEAD rereview-requested on ${HD:0:8} (lead MERGE on ${G:0:12})")" = 1 ] && ok || bad "M2 one rereview-requested line ($(logof 303))"
hasmark "mhreq $SLUG#303 $HD" && hasmark "mhdone $SLUG#303 $HD" && ok || bad "M2 mhreq and mhdone written"
mh 303 "$HD" $((T0 + 7200))
[ "$(cnt req-calls)" = 1 ] && ok || bad "M2 a later tick on the same head: 0 more requests ($(cnt req-calls))"
act 303 "$HD2"; mh 303 "$HD2" $((T0 + 7200))
[ "$(cnt req-calls)" = 2 ] && grep -q "^request $SLUG 303 $HD2 " "$GHD/req-calls" && ok || bad "M2b a new head: exactly one more request ($(cat "$GHD/req-calls"))"

# ---- M3: knob 0 ----
newcase m3
scratch_rm "$H/state/merge-conductor/moved-head"
act 304 "$HD" MC_MOVED_HEAD_MIN=0
[ "$(res_rc)" = 1 ] && [ "$(cnt vd-calls)" = 0 ] && [ "$(cnt gh-calls)" = 0 ] && [ "$(cnt carry-calls)" = 0 ] && [ "$(cnt req-calls)" = 0 ] && ok \
  || bad "M3 knob 0: rc 1, 0 calls (res $(cat "$GHD/res"); vd $(cnt vd-calls) gh $(cnt gh-calls) carry $(cnt carry-calls) req $(cnt req-calls))"
[ ! -e "$H/state/merge-conductor/moved-head" ] && ok || bad "M3 knob 0 writes no moved-head dir"
grep -q "$SLUG#304" "$ATT" && bad "M3 knob 0 wrote an attempts line" || ok
M=$( . "$H/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1; . "$H/$FRAG" >/dev/null 2>&1; mc_mh_min 2>/dev/null)
[ "$M" = 20 ] && ok || bad "M3b knob unset -> 20 (got '$M')"
M=$( . "$H/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1; . "$H/$FRAG" >/dev/null 2>&1; MC_MOVED_HEAD_MIN=5 mc_mh_min 2>/dev/null)
[ "$M" = 5 ] && ok || bad "M3b knob 5 -> 5 (got '$M')"
M=$( . "$H/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1; . "$H/$FRAG" >/dev/null 2>&1; MC_MOVED_HEAD_MIN=junk mc_mh_min 2>/dev/null)
[ "$M" = 20 ] && ok || bad "M3b a bad value -> the fallback 20 (got '$M')"

# ---- (d) the newest lead MERGE is on G2 ----
newcase d
hist "$(row 5 "$G" MERGE lead)" "$(row 7 "$G2" MERGE lead)" > "$GHD/hist.json"
act 305 "$HD"
[ "$(cnt req-calls)" = 1 ] && grep -q "lead MERGE on ${G2:0:12}" "$GHD/req-calls" && ok || bad "(d) the request names the newest lead head G2 ($(cat "$GHD/req-calls"))"

# ---- (e) mc_lead_ready's carry already refused this head (LC_RESULT empty) ----
newcase e; : > "$GHD/carry-result"
act 306 "$HD"
[ "$(cnt req-calls)" = 1 ] && ok || bad "(e) an earlier leadcarry mark still gets one request ($(cnt req-calls))"

# ---- (g) ACTIONS=0, (h) builder APPROVE on HEAD, (i) builder BLOCK, (j) blocked@HEAD, (k) DIRTY ----
for c in "g 310 ACTIONS=0" "h 311 VERDICT=APPROVE REVIEWED=$HD" "i 312 VERDICT=BLOCK REVIEWED=$G" \
         "i2 313 VERDICT=CONTRADICTION" "j 314 HEADBOUND=blocked@$HD" "k 315 MSTATE=DIRTY"; do
  # shellcheck disable=SC2086
  set -- $c; name="$1"; pr="$2"; shift 2
  newcase "$name"; echo 0 > "$GHD/carry-rc"
  act "$pr" "$HD" "$@"
  [ "$(res_rc)" = 1 ] && [ "$(cnt vd-calls)" = 0 ] && [ "$(cnt carry-calls)" = 0 ] && [ "$(cnt req-calls)" = 0 ] && ok \
    || bad "($name) $*: rc 1, nothing read, no carry, no request (res $(cat "$GHD/res"); vd $(cnt vd-calls) carry $(cnt carry-calls) req $(cnt req-calls))"
done

# ---- (l) a head younger than MIN ----
newcase l
mh 320 "$HD" "$T0"; mh 320 "$HD" $((T0 + 600))
[ "$(res_rc)" = 1 ] && [ "$(cnt vd-calls)" = 0 ] && ok || bad "(l) a head 10 min old reads nothing (vd $(cnt vd-calls))"
F="$H/state/merge-conductor/moved-head/$(printf '%s' "$SLUG#320" | tr -c 'A-Za-z0-9._-' _)"
[ "$(cut -f1,2 "$F" 2>/dev/null)" = "$HD	$T0" ] && ok || bad "(l) the state file holds <head> <first_seen> ($(cat "$F" 2>/dev/null))"

# ---- (m) a lead row already on HEAD ----
newcase m; hist "$(row 5 "$G" MERGE lead)" "$(row 8 "$HD" BLOCK lead)" > "$GHD/hist.json"
act 321 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt gh-calls)" = 0 ] && [ "$(cnt req-calls)" = 0 ] && hasmark "mhdone $SLUG#321 $HD" && ok \
  || bad "(m) a lead row on HEAD: rc 1, no status read, no request, mhdone"

# ---- (n) the newest lead word on another head is a BLOCK (a MERGE under it) ----
newcase n; hist "$(row 5 "$G" MERGE lead)" "$(row 9 "$G2" BLOCK lead)" > "$GHD/hist.json"
act 322 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt carry-calls)" = 0 ] && [ "$(cnt req-calls)" = 0 ] && hasmark "mhdone $SLUG#322 $HD" && ok \
  || bad "(n) newest lead word BLOCK: no carry, no request, mhdone (carry $(cnt carry-calls) req $(cnt req-calls))"

# ---- (o) a retracted MERGE only, (p) a replay row only ----
newcase o; hist "$(row 5 "$G" MERGE lead 2026-11-28T09:00:00Z)" > "$GHD/hist.json"
act 323 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt req-calls)" = 0 ] && [ "$(cnt carry-calls)" = 0 ] && ! hasmark "mhdone $SLUG#323 $HD" && ok \
  || bad "(o) a retracted MERGE only: no carry, no request, no mark"
newcase p; hist "$(row 5 "$G" MERGE lead '' 'lead-replay:aaaaaaaa1111 how:main-merge')" > "$GHD/hist.json"
act 324 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt req-calls)" = 0 ] && [ "$(cnt carry-calls)" = 0 ] && ! hasmark "mhdone $SLUG#324 $HD" && ok \
  || bad "(p) a replay row only: no carry, no request, no mark"

# ---- (q) harness-verdict pending on HEAD, (r) lead-verdict failure on HEAD ----
newcase q; status harness-verdict pending > "$GHD/status.json"
act 325 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt gh-calls)" = 1 ] && grep -q "GET repos/$SLUG/commits/$HD/status" "$GHD/gh-calls" \
  && [ "$(cnt carry-calls)" = 0 ] && [ "$(cnt req-calls)" = 0 ] && hasmark "mhdone $SLUG#325 $HD" && ok \
  || bad "(q) a pending harness-verdict on HEAD: one status read, no carry, no request, mhdone ($(cat "$GHD/gh-calls"))"
newcase r; status lead-verdict failure > "$GHD/status.json"
act 326 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt carry-calls)" = 0 ] && [ "$(cnt req-calls)" = 0 ] && hasmark "mhdone $SLUG#326 $HD" && ok \
  || bad "(r) a lead-verdict failure on HEAD: no carry, no request, mhdone"

# ---- (s) truncated history, (t) status unreadable, (u) carry held ----
newcase s; hist --truncated "$(row 5 "$G" MERGE lead)" > "$GHD/hist.json"
act 327 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt gh-calls)" = 0 ] && [ "$(cnt req-calls)" = 0 ] && ! hasmark "mhdone $SLUG#327 $HD" && ok \
  || bad "(s) a truncated history: no status read, no request, no mark"
mh 327 "$HD" $((T0 + 1800))
[ "$(cnt vd-calls)" = 1 ] && ok || bad "(s) the re-check waits MIN minutes after the last check (vd $(cnt vd-calls))"
mh 327 "$HD" $((T0 + 2400))
[ "$(cnt vd-calls)" = 2 ] && ok || bad "(s) MIN minutes later it reads again (vd $(cnt vd-calls))"
newcase t; : > "$GHD/status-fail"
act 328 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt carry-calls)" = 0 ] && [ "$(cnt req-calls)" = 0 ] && ! hasmark "mhdone $SLUG#328 $HD" && ok \
  || bad "(t) a status read failure: no carry, no request, no mark"
newcase t2; : > "$GHD/vd-rc"
act 329 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt gh-calls)" = 0 ] && ! hasmark "mhdone $SLUG#329 $HD" && ok || bad "(t2) an unreadable history: no status read, no mark"
newcase u; echo held > "$GHD/carry-result"
act 330 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt carry-calls)" = 1 ] && [ "$(cnt req-calls)" = 0 ] && ! hasmark "mhdone $SLUG#330 $HD" && ok \
  || bad "(u) lead_carry held: no request, no mark (req $(cnt req-calls))"

# ---- (v) the PR record holds harness-verdict on HEAD: no GitHub read ----
newcase v; echo '{"harness-verdict":{"state":"success","sha":"x","at":"2026-11-28T10:00:00Z"}}' > "$GHD/rec.json"
act 334 "$HD"
[ "$(res_rc)" = 1 ] && [ "$(cnt gh-calls)" = 0 ] && [ "$(cnt rec-calls)" = 1 ] && grep -qx "$SLUG 334 $HD row-head" "$GHD/rec-calls" \
  && [ "$(cnt carry-calls)" = 0 ] && [ "$(cnt req-calls)" = 0 ] && hasmark "mhdone $SLUG#334 $HD" && ok \
  || bad "(v) a record verdict status on HEAD: 0 GitHub reads, no carry, no request, mhdone (gh $(cnt gh-calls) rec $(cat "$GHD/rec-calls" 2>/dev/null))"
# ---- (w) the record's fresh "checked, empty" marker: no GitHub read, carried ----
newcase w; echo empty > "$GHD/rec-miss"; echo 0 > "$GHD/carry-rc"; echo carried > "$GHD/carry-result"
act 335 "$HD"
[ "$(res_rc)" = 0 ] && [ "$(cnt gh-calls)" = 0 ] && [ "$(cnt carry-calls)" = 1 ] && ok \
  || bad "(w) a record empty marker: 0 GitHub reads, carried (res $(cat "$GHD/res"); gh $(cnt gh-calls))"
# ---- (x) a record hit with no verdict context is a miss: GitHub decides ----
newcase x; echo '{"ci/build":{"state":"success","sha":"x","at":"2026-11-28T10:00:00Z"}}' > "$GHD/rec.json"
act 336 "$HD"
[ "$(cnt gh-calls)" = 1 ] && [ "$(cnt req-calls)" = 1 ] && ok \
  || bad "(x) a record without a verdict context reads GitHub once (gh $(cnt gh-calls) req $(cnt req-calls))"

# ---- M11: request answers 409; a failed request; the kill switch ----
newcase m11; echo 1 > "$GHD/req-rc"; echo "lead-verdict: HTTP 409 already requested" > "$GHD/req-out"
act 331 "$HD"
[ "$(logof 331 | grep -c "MOVED_HEAD rereview-already-requested on ${HD:0:8}")" = 1 ] && ! grep -q 'rereview-requested on' <<<"$(logof 331)" \
  && hasmark "mhdone $SLUG#331 $HD" && ok || bad "M11 409: one already-requested line, mhdone ($(logof 331))"
newcase m12; echo 1 > "$GHD/req-rc"; echo "lead-verdict: HTTP 500 worker error" > "$GHD/req-out"
act 332 "$HD"; mh 332 "$HD" $((T0 + 7200))
[ "$(cnt req-calls)" = 1 ] && [ "$(logof 332 | grep -c "MOVED_HEAD_REQUEST_FAILED rc=1 on ${HD:0:8}: lead-verdict: HTTP 500 worker error")" = 1 ] && ok \
  || bad "M12 a failed request: one REQUEST_FAILED line, not retried on this head ($(logof 332))"
newcase m13
act 333 "$HD" KILL=1
[ "$(cnt req-calls)" = 0 ] && logof 333 | grep -q "WOULD request a lead re-review of ${HD:0:8}" && ! hasmark "mhreq $SLUG#333 $HD" && ok \
  || bad "M13 KILL=1: a WOULD line, no request, no mhreq ($(logof 333))"

# ---- M1b: the rendered conductor carries the call, and it makes the tick READY ----
MCS="$DIR/bin/merge-conductor.sh"
CALL='  if command -v mc_mh_moved_head >/dev/null 2>&1 && mc_mh_moved_head; then VERDICT=APPROVE; REVIEWED="$HEAD"; fi'
N=$(grep -cxF -- "$CALL" "$MCS")
LF=$(grep -n -- '^  MC_MEMO_FP=\$(read_memo_fp ' "$MCS" | head -1 | cut -d: -f1)
LC=$(grep -nxF -- "$CALL" "$MCS" | head -1 | cut -d: -f1)
LH=$(grep -n -- '^  MC_CI_READ_HELD=0$' "$MCS" | head -1 | cut -d: -f1)
[ "$N" = 1 ] && [ -n "$LF" ] && [ -n "$LC" ] && [ -n "$LH" ] && [ "$LF" -lt "$LC" ] && [ "$LC" -lt "$LH" ] && ok \
  || bad "M1b the call line is in bin/merge-conductor.sh once, between MC_MEMO_FP= ($LF) and MC_CI_READ_HELD=0 ($LH) (count $N, line ${LC:-none})"
newcase m1b; echo 0 > "$GHD/carry-rc"; echo carried > "$GHD/carry-result"
mh 340 "$HD" "$T0"
BLOCK=$(sed -n "${LF:-1},${LH:-1}p" "$MCS" | grep -v -- '^  MC_MEMO_FP=\|^  MC_CI_READ_HELD=0$')
( . "$H/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1
  [ -r "$H/$FRAG" ] && . "$H/$FRAG" >/dev/null 2>&1
  mc_now() { echo $((T0 + 1200)); }
  _vd_get() { cat "$GHD/hist.json"; }
  gh_rest() { GH_REST_STATUS=200; cat "$GHD/status.json"; }
  lead_carry() { LC_RESULT=carried; return 0; }
  KEY="$SLUG#340" SLUG="$SLUG" NUM=340 HEAD="$HD" URL="https://github.com/$SLUG/pull/340"
  VERDICT=APPROVE REVIEWED="$G" HEADBOUND="" MSTATE=CLEAN ACTIONS=1 KILL=0 P=demo
  before=$(mc_classify OPEN CLEAN MERGEABLE "$HEAD" "$REVIEWED" "$VERDICT" claude green 0 0 0 0 - - | cut -f1)
  eval "$BLOCK"
  after=$(mc_classify OPEN CLEAN MERGEABLE "$HEAD" "$REVIEWED" "$VERDICT" claude green 0 0 0 0 - - | cut -f1)
  printf '%s %s %s %s\n' "$before" "$after" "$VERDICT" "$REVIEWED" > "$GHD/m1b" ) 2>>"$GHD/stderr"
read -r B4 AF V R < "$GHD/m1b"
[ "$B4" != READY ] && [ "$AF" = READY ] && [ "$V" = APPROVE ] && [ "$R" = "$HD" ] && ok \
  || bad "M1b the rendered block turns $B4 into READY with APPROVE on HEAD (got $B4 -> $AF, $V $R)"

[ ! -s "$T/case-m1/unexpected" ] && ok || bad "no real gh call was made ($(cat "$T"/case-*/unexpected 2>/dev/null | head -2))"
echo "moved-head-requeue: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
