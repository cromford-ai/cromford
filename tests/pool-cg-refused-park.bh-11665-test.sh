#!/bin/bash
# tests/pool-cg-refused-park.bh-11665-test.sh — BH-11665 ask 2: when the call
# guard refused EXECUTE for a ticket, the pool parks the key with one alert and
# spawns no new plan machine for it.
#
# Before: `BUILD_DEFERRED execute refused by the call-guard: AGENT_CALL_REFUSED
# call-guard repeat execute paid=3/3 fp=...` (bin/lib/rb/execute.sh) fell into
# the reap's generic BUILD_DEFERRED arm and was requeued with deferrals+1. The
# next machine paid for a plan and was refused again (TK-696: 00:09Z, 00:34Z,
# 01:02Z).
#
# DRIVEN: `bash bin/fly-pool.sh project-5` with a fake fly
# (tests/lib/pool-stage-fixture.bh-9065.sh). 0 network calls.
#   P1  the TK-696 RESULT (paid=3/3) and paid=2/2 -> parked
#   P2  near misses -> not parked (the generic deferral, as today)
#   P3  POOL_CG_REFUSED_PARK=0 (row lane.fly-pool.<p>.pool_cg_refused_park) -> requeued
#   P4  parked -> QROW failed `call-guard park`, no queue file, DEFERRED and
#       COMMENTED markers, a `CG-REFUSED PARK` say line, deferrals not advanced
#   P5  the park reason does not match br_from_queue's rebuild patterns
#   P6  two reaps of one key with the same refusal -> exactly 1 ALERTS line
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pool-cg-refused-park.bh-11665-test.sh  (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
export HOME="$T/home"; mkdir -p "$HOME"

mkdir -p "$T/reg/catalog"; cp -r "$DIR/catalog/lanes.d" "$T/reg/catalog/"
bash "$DIR/bin/lanes-build.sh" --root "$T/reg" --write >/dev/null 2>&1 || bad "P0: lanes-build.sh --write failed on a scratch copy"
REG="$T/reg/catalog/lanes.json"
jq -e '.. | objects | select(.env? == "POOL_CG_REFUSED_PARK") | select(.default == 1 and .min == 0 and .max == 1)' "$REG" >/dev/null 2>&1 && ok \
  || bad "P0b: the registry carries the knob POOL_CG_REFUSED_PARK (default 1, 0..1)"
. "$(dirname "$0")/lib/pool-stage-fixture.bh-9065.sh" || exit 1
MID=1234567890abcd
CG3="BUILD_DEFERRED execute refused by the call-guard: AGENT_CALL_REFUSED call-guard repeat execute paid=3/3 fp=TK-696:x2f439"
CG2="BUILD_DEFERRED execute refused by the call-guard: AGENT_CALL_REFUSED call-guard repeat execute paid=2/2 fp=BH-2:abc"
# reap <key> <result> [VAR=val...] -> one reap of one machine; deferrals 1 on the machine
reap() { local k="$1" r="$2"; shift 2; reset_case; machine "$MID" "$k" compute "$r" 1 0 1; run_pool POOL_SPAWN=0 "$@"; }
parked() { grep -q $'^done\tproject-5\t'"$1"$'\tfailed\tcall-guard park: ' "$H/qrow.log"; }
hubdir() { ls -d "$H/builds/pool-project-5-$1-"* 2>/dev/null | head -1; }
cgalerts() { local n; n=$(grep -c "pool-cg-refused-park\|CG-REFUSED PARK" "$H/logs/ALERTS.log" 2>/dev/null); echo "${n:-0}"; }

# ══ P1 / P4: the refusal parks ══════════════════════════════════════════════
: > "$H/logs/ALERTS.log"
reap BH-2 "$CG3"
parked BH-2 && ok || bad "P1: the TK-696 refusal closes the row FAILED with the call-guard park reason: $(cat "$H/qrow.log") / $(log)"
[ ! -e "$QD/BH-2.json" ] && ! grep -q $'^put\t' "$H/qrow.log" && ok || bad "P4: nothing is requeued (no queue file, no put): $(ls "$QD") / $(cat "$H/qrow.log")"
HD=$(hubdir BH-2)
[ -n "$HD" ] && [ -e "$HD/DEFERRED" ] && [ -e "$HD/COMMENTED" ] && ok || bad "P4b: the hub build dir carries DEFERRED and COMMENTED: '$HD' $(ls "$HD" 2>/dev/null)"
grep -q "CG-REFUSED PARK BH-2 on $MID" "$H/logs/fly-pool.log" && ok || bad "P4c: one CG-REFUSED PARK say line: $(log)"
PR=$(grep $'\tcall-guard park: ' "$H/qrow.log" | head -1)
[[ "$PR" == *"paid=3/3"* ]] && [[ "$PR" == *"fp=TK-696:x2f439"* ]] && [[ "$PR" == *"parked, not requeued"* ]] && ok || bad "P4d: the reason names paid and fp: '$PR'"
! grep -q '"deferrals":2' "$QD"/*.json 2>/dev/null && ok || bad "P4e: deferrals are not advanced"
[ "$(cgalerts)" = 1 ] && ok || bad "P4f: exactly 1 park alert: $(cat "$H/logs/ALERTS.log")"
AL=$(grep "CG-REFUSED PARK" "$H/logs/ALERTS.log" | head -1)
[[ "$AL" == *BH-2* ]] && [[ "$AL" == *"call-guard-reset"* ]] && [[ "$AL" == *"nothing is requeued"* ]] && ok || bad "P4g: the alert names the key, the reset and the requeue: '$AL'"
# ══ P5: the discovery reader skips the reason ══════════════════════════════
case "$PR" in *"deferred "*times*|*"died "*times*|*"died twice"*|*"spawn cap"*) bad "P5: the reason must not match a pattern br_from_queue rebuilds: '$PR'" ;; *) ok ;; esac
DSC=$(awk '/^      case "\$rsn" in$/ { f = 1 } f { print } f && /^      esac$/ { exit }' "$DIR/bin/lib/br/discovery.sh")
[ -n "$DSC" ] && OUT=$( rsn="${PR##*$'\t'failed$'\t'}"; p=project-5; k=BH-2; br_rkey() { echo "$1"; }; for _ in 1; do eval "$DSC"; echo not-skipped; done ) && [ -z "$OUT" ] && ok \
  || bad "P5b: br_from_queue's own case block skips the park reason: '$OUT'"
# ══ P6: one alert per key and refusal ═══════════════════════════════════════
reap BH-2 "$CG3"
parked BH-2 && [ "$(cgalerts)" = 1 ] && ok || bad "P6: a second reap of the same refusal parks again and writes no second alert line: $(cat "$H/logs/ALERTS.log")"
reap BH-9 "$CG2"
parked BH-9 && [ "$(cgalerts)" = 2 ] && ok || bad "P1b: paid=2/2 on another key parks with its own alert: $(cat "$H/qrow.log") / $(cat "$H/logs/ALERTS.log")"

# ══ P2: near misses are the generic deferral ════════════════════════════════
n=0
for r in "BUILD_DEFERRED plan refused by the call-guard: AGENT_CALL_REFUSED call-guard repeat plan paid=3/3 fp=BH-3:a" \
         "BUILD_DEFERRED REFUSED box * build 1 :: rule" \
         "BUILD_DEFERRED budget-stage-day execute over budget" \
         "EXECUTE_EMPTY parked: no diff" \
         "BUILD_DEFERRED execute refused by the call-guard: AGENT_CALL_REFUSED call-guard repeat triage-shard paid=3/3 fp=BH-3:a"; do
  n=$((n+1))
  reap BH-3 "$r"
  parked BH-3 && bad "P2.$n: a near miss must not park: '$r' / $(cat "$H/qrow.log")" || ok
  grep -q "CG-REFUSED PARK" "$H/logs/fly-pool.log" && bad "P2.$n: no CG-REFUSED PARK say line for '$r'" || ok
done
reap BH-3 "BUILD_DEFERRED all 1 slots busy"
[ -s "$QD/BH-3.json" ] && ok || bad "P2.6: an ordinary deferral is requeued as today: $(log)"
# An RB- key with the execute shape is not a build key.
reap RB-4 "$CG3"
parked RB-4 && bad "P2.7: an RB- key must not park: $(cat "$H/qrow.log")" || ok

# ══ P3: the knob at 0 restores the requeue ══════════════════════════════════
reap BH-5 "$CG3" POOL_CG_REFUSED_PARK=0
! parked BH-5 && [ -s "$QD/BH-5.json" ] && ok || bad "P3: POOL_CG_REFUSED_PARK=0 -> requeued as today: $(cat "$H/qrow.log") / $(log)"
reset_case; rows pool_cg_refused_park=0; machine "$MID" BH-6 compute "$CG3" 1 0 1; run_pool POOL_SPAWN=0
! parked BH-6 && [ -s "$QD/BH-6.json" ] && ok || bad "P3b: row lane.fly-pool.project-5.pool_cg_refused_park=0 -> requeued: $(cat "$H/qrow.log")"

echo "pool-cg-refused-park.bh-11665: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
