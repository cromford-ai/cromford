#!/bin/bash
# tests/pool-queue-order-progress.bh-11633-test.sh — the pool walk order puts
# keys with progress before new keys (BH-11633, #11583 item 6).
#
# A key with progress is an ordinary row whose job file has stage "execute":
# pool_stage_reoffer re-offers it after a published plan. hotfix_first prints
# hotfix rows, merge-unblock rows (RB/RR/LR/CP/OG/FXR), dispatched rows, then
# the keys with progress (input order), then the new keys (pur_order and
# pool_walk_rotate as before). The order is a rule, not a limit: no knob.
#   D0-D14 hotfix_first cut out of the REAL bin/fly-pool.sh: the decision rule,
#          the near misses, the other groups, the rotation.
#   K2     jq not on PATH: the old order.
#   R1     writer to reader: pool_stage_reoffer's meta shape through the real
#          queue_row_job_file, then hotfix_first.
#   W1-W3  the REAL bin/fly-pool.sh tick, cap 2, one live build (one free slot):
#          W1 PROG-1 (newer, stage execute) is spawned before NEW-1 (older);
#          W2 HF-1 (hotfix) + PROG-1 + NEW-1: HF-1 is spawned;
#          W3 two new keys, no progress row: the older one is spawned.
#
# Run from anywhere: tests/pool-queue-order-progress.bh-11633-test.sh (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
POOLSH="$DIR/bin/fly-pool.sh"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq(){ if [ "$2" = "$3" ]; then ok; else bad "$1: want [$2] got [$3]"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
unset POOL_WALK_ROTATE POOL_AUTOSCALE POOL_CAP_MAX HOTFIX HOTFIX_LANE FLY_API_TOKEN FLY_ACCESS_TOKEN

# ════════════════════════════ unit cases ════════════════════════════════════
fn() { sed -n "/^$1() {/,/^}/p" "$2"; }
for f in pool_walk_rotate hotfix_first; do
  src=$(fn "$f" "$POOLSH")
  if [ -z "$src" ]; then bad "function $f is not in bin/fly-pool.sh"; continue; fi
  eval "$src"
done
HOTFIX_ON=1; P=qp; HARNESS="$T/uh"; mkdir -p "$HARNESS/state/dispatch-now/qp"
job_is_hot() { [ "$HOTFIX_ON" = 1 ] || return 1; grep -q '"hotfix": *true' "${1:-/dev/null}" 2>/dev/null; }
job_is_now() { local k; k=$(basename "${1:-}" .json); [ -n "$k" ] && [ -e "$HARNESS/state/dispatch-now/$P/$k" ]; }
Q="$T/q"; mkdir -p "$Q"; PMARKS="$T/pm"; mkdir -p "$PMARKS"
job() { printf '%s\n' "$2" > "$Q/$1.json"; }
order() { hotfix_first "$@" | sed 's#.*/##; s#\.json$##' | tr '\n' ' ' | sed 's/ $//'; }
q() { local k out=(); for k in "$@"; do out+=("$Q/$k.json"); done; printf '%s\n' "${out[@]}"; }

# Fresh rows: what a first enqueue and a death requeue write.
job N1 '{"ticket_id":"1","key":"N1","attempt":0,"deferrals":0}'
job N2 '{"ticket_id":"2","key":"N2","attempt":0,"deferrals":1,"deaths":1}'
# Progress rows: the PLANNED re-offer and the CAPPED stage=execute re-offer.
job PA '{"ticket_id":"3","key":"PA","attempt":1,"deferrals":0,"stage":"execute"}'
job PB '{"ticket_id":"4","key":"TK","attempt":1,"deferrals":0,"stage":"execute","cap_brief":"round 1: 3 step commits","fresh_spawn":true}'
# Not progress: a CAPPED stage=plan re-offer (cap_brief, no stage), and near misses.
job CP0 '{"ticket_id":"5","key":"CP0","attempt":1,"deferrals":0,"cap_brief":"plan capped","fresh_spawn":true}'
job SPLAN '{"ticket_id":"6","key":"SPLAN","attempt":1,"deferrals":0,"stage":"plan"}'
job SCASE '{"ticket_id":"7","key":"SCASE","stage":"Execute"}'
job SSPACE '{"ticket_id":"8","key":"SSPACE","stage":"execute "}'
job SBOOL '{"ticket_id":"9","key":"SBOOL","stage":true}'
job SBRIEF '{"ticket_id":"10","key":"SBRIEF","cap_brief":"meta was {\"stage\":\"execute\"} last round"}'
printf '{"ticket_id":"11","key":"BROKEN","stage":"execute"\n' > "$Q/BROKEN.json"
# Grep matches, jq refuses: stage execute only in a nested object.
job SNEST '{"ticket_id":"14","key":"SNEST","last":{"stage":"execute"}}'
# Other groups that also carry stage execute.
job HOT '{"ticket_id":"12","key":"HOT","hotfix":true,"stage":"execute"}'
job RB-7-fixture '{"ticket_id":"7","key":"RB-7-fixture","stage":"execute","rebase":{"kind":"rebase"}}'
job DISP '{"ticket_id":"13","key":"DISP","stage":"execute"}'

mapfile -t L < <(q N1 PA)
eq "D0 empty input prints nothing" "" "$(hotfix_first)"
eq "D1 PLANNED re-offer goes before an older new key" "PA N1" "$(order "${L[@]}")"
mapfile -t L < <(q N1 PB)
eq "D2 CAPPED stage=execute re-offer goes first" "PB N1" "$(order "${L[@]}")"
mapfile -t L < <(q N1 PB N2 PA)
eq "D3 two progress rows keep their input order" "PB PA N1 N2" "$(order "${L[@]}")"
mapfile -t L < <(q CP0 N1 PA)
eq "D4 CAPPED stage=plan (no stage) stays fresh" "PA CP0 N1" "$(order "${L[@]}")"
mapfile -t L < <(q N2 N1 PA)
eq "D5 death requeue stays fresh" "PA N2 N1" "$(order "${L[@]}")"
mapfile -t L < <(q SPLAN N1 PA)
eq "D6 stage plan is not progress" "PA SPLAN N1" "$(order "${L[@]}")"
mapfile -t L < <(q SCASE SSPACE SBOOL PA)
eq "D7-D9 Execute, 'execute ', true are not progress" "PA SCASE SSPACE SBOOL" "$(order "${L[@]}")"
mapfile -t L < <(q SBRIEF PA)
eq "D10 the escaped string inside cap_brief is not progress" "PA SBRIEF" "$(order "${L[@]}")"
mapfile -t L < <(q SNEST PA)
eq "D10b a nested stage execute (the grep prefilter matches) is not progress" "PA SNEST" "$(order "${L[@]}")"
mapfile -t L < <(q BROKEN PA)
got=$(order "${L[@]}" 2>"$T/d11.err")
eq "D11 a malformed job file stays fresh" "PA BROKEN" "$got"
[ -s "$T/d11.err" ] && bad "D11 stderr from the malformed file: $(cat "$T/d11.err")" || ok
mapfile -t L < <(q N1 PA HOT)
eq "D12 a hotfix row with stage execute prints once, in the hotfix group" "HOT PA N1" "$(order "${L[@]}")"
mapfile -t L < <(q N1 PA RB-7-fixture)
eq "D13a an RB row with stage execute stays in the RB group" "RB-7-fixture PA N1" "$(order "${L[@]}")"
: > "$HARNESS/state/dispatch-now/qp/DISP"
mapfile -t L < <(q N1 PA DISP)
eq "D13b a dispatched row with stage execute stays in the dispatched group" "DISP PA N1" "$(order "${L[@]}")"
scratch_rm "$HARNESS/state/dispatch-now/qp/DISP"
mapfile -t L < <(q N1 N2 PA CP0)
echo PA.json > "$PMARKS/_walk-start"
eq "D14a a marker on a progress row leaves the fresh order" "PA N1 N2 CP0" "$(order "${L[@]}")"
echo N2.json > "$PMARKS/_walk-start"
eq "D14b a marker on a fresh row rotates only the fresh group" "PA N2 CP0 N1" "$(order "${L[@]}")"
scratch_rm "$PMARKS/_walk-start"

mapfile -t L < <(q N1 PB N2 PA CP0 HOT SBRIEF)
eq "D15 a mixed list: hotfix, progress rows, then new keys by age" "HOT PB PA N1 N2 CP0 SBRIEF" "$(order "${L[@]}")"
mapfile -t L < <(q PB PA)
eq "D16 only progress rows: both print, in input order" "PB PA" "$(order "${L[@]}")"
hotfix_first "${L[@]}" >/dev/null; eq "D16 rc is 0 when every row has progress" "0" "$?"

# ── K2 no jq on PATH = the old order ───────────────────────────────────────
mapfile -t L < <(q N1 PB N2 PA CP0 HOT SBRIEF)
mkdir -p "$T/nojq"
for c in grep basename head cat sed tr; do ln -sf "$(command -v "$c")" "$T/nojq/$c"; done
got=$( PATH="$T/nojq"; hotfix_first "${L[@]}" | sed 's#.*/##; s#\.json$##' | tr '\n' ' ' | sed 's/ $//' )
eq "K2 jq missing keeps the age order" "HOT N1 PB N2 PA CP0 SBRIEF" "$got"

# ── R1 writer to reader ────────────────────────────────────────────────────
# The meta is built with the expression shape of pool_stage_reoffer
# (config/fly-pool.d/3300-next-job-or-destroy.sh), PLANNED arm.
RQ="$T/r1"; mkdir -p "$RQ"
meta=$(jq -nc --argjson d 0 --argjson x 0 --arg sb "" --arg hf false --arg st execute --arg br "" --arg w PLANNED --arg fs "" \
  '{deferrals:$d,deaths:$x,reoffer:$w}
   + (if $sb == "" then {} else {stack_base:$sb} end)
   + (if $hf == "true" then {hotfix:true} else {} end)
   + (if $st == "" then {} else {stage:$st} end)
   + (if $br == "" then {} else {cap_brief:$br} end)
   + (if $fs == "true" then {fresh_spawn:true} else {} end)')
r1=$( HARNESS="$T/r1h"; mkdir -p "$HARNESS"; . "$DIR/bin/lib/queue-row-job.sh" || exit 9
  queue_row_job_file qp "$RQ/BH-902.json" BH-902 902 1 "$meta" >/dev/null 2>&1 || echo "writer-rc=$?"
  queue_row_job_file qp "$RQ/BH-901.json" BH-901 901 0 '{"deferrals":0}' >/dev/null 2>&1 || echo "writer-rc=$?" )
eq "R1 the real writer accepted both rows" "" "$r1"
eq "R1 the written job file carries stage execute" "execute" "$(jq -r '.stage // "none"' "$RQ/BH-902.json" 2>/dev/null)"
got=$(hotfix_first "$RQ/BH-901.json" "$RQ/BH-902.json" | sed 's#.*/##; s#\.json$##' | tr '\n' ' ' | sed 's/ $//')
eq "R1 the re-offered key goes before the older new key" "BH-902 BH-901" "$got"
unset -f job_is_hot job_is_now hotfix_first pool_walk_rotate
unset HOTFIX_ON P HARNESS PMARKS Q

# ════════════════════════════ the real pool ═════════════════════════════════
H="$T/h"
QD="$H/state/build-queue/tproj"; MD="$H/state/fly-pool/tproj"
mkdir -p "$H/bin" "$H/logs" "$H/flags" "$H/locks" "$H/env" "$H/fly" \
         "$H/state/fly" "$MD" "$QD" "$H/builds" "$T/fakebin"
scratch_install_closure bin/fly-pool.sh "$H" >/dev/null || { echo "closure install of bin/fly-pool.sh failed"; exit 1; }
cp "$DIR/bin/pool-cap.sh" "$DIR/bin/result-prefix-ok.sh" "$H/bin/"
printf 'HARNESS_SECRET=fixture-secret\n' > "$H/env/global.env"
: > "$H/env/fly.env"
printf 'pool-tproj\n' > "$H/flags/fly-pool-app-tproj"
printf '{"app":"pool-tproj"}\n' > "$H/state/fly/tproj.json"
printf 'registry.fly.io/builder-tproj:deployment-01\n' > "$H/state/fly/tproj.image"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/beat.sh"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/alert-line.sh"
printf '#!/bin/bash\nmkdir -p "$2"; : > "$2/global.env"; : > "$2/$1.env"; exit 0\n' > "$H/bin/fly-envbundle.sh"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/flock"
printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/fakebin/timeout"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/sleep"
# flyctl: the live machine m0 is mid-build (started, fresh heartbeat, no
# RESULT), so the reap leaves it alone; `machine run` gets one fixed id per call.
cat > "$T/fakebin/fly" <<FLY
#!/bin/bash
case "\$*" in
  *"machines list"*)  echo '[]' ;;
  *"machine status"*) echo "State: started" ;;
  *stat*heartbeat*)   echo 5 ;;
  *RESULT*)           : ;;
  *"machine run"*) n=\$(( \$(cat "$T/runs" 2>/dev/null || echo 0) + 1 )); echo "\$n" > "$T/runs"
                   printf 'Machine ID: 4100000000000%s\n' "\$n" ;;
  *) : ;;
esac
exit 0
FLY
chmod +x "$H/bin"/*.sh "$T/fakebin"/*

setup() {
  local p
  for p in "$QD"/* "$MD"/* "$T/runs"; do [ -e "$p" ] && scratch_rm "$p"; done
  : > "$H/logs/fly-pool.log"
  printf '2\n' > "$H/flags/fly-pool-tproj"
  jq -nc '{machine:"m0",key:"LV-0",ticket_id:"10",attempt:0,deferrals:0}' > "$MD/m0.json"
  jq -nc '{ticket_id:"11",key:"NEW-1",attempt:0,deferrals:0}' > "$QD/NEW-1.json"
  jq -nc '{ticket_id:"12",key:"PROG-1",attempt:1,deferrals:0,stage:"execute"}' > "$QD/PROG-1.json"
  # The new key is the OLDER one, with an absolute stamp: mtime order alone
  # hands the slot to NEW-1, so PROG-1 winning is the progress rule.
  touch -d '2020-01-01' "$QD/NEW-1.json"
}
# BH-11972: a spawn needs an App token and a machine token.
. "$(dirname "$0")/lib/pool-creds.bh-11972.sh" || exit 1
pool_creds "$H"

tick() {
  ( export PATH="$T/fakebin:$PATH" HARNESS="$H" FLY_BIN_DIR="$T/fakebin" FLY_API_TOKEN_TPROJ=tok-fixture-proj "$@"
    bash "$DIR/bin/fly-pool.sh" tproj >/dev/null 2>&1 )
}
spawned() { local f; for f in "$MD"/*.json; do [ "$(basename "$f")" = m0.json ] || jq -r '.key' "$f" 2>/dev/null; done | sort | tr '\n' ' '; }

# W1 one free slot: the key with progress takes it (acceptance test 7).
setup
tick
eq "W1 the one free slot starts the key with progress" "PROG-1 " "$(spawned)"
[ -f "$QD/NEW-1.json" ] && ok || bad "W1 the new key must still be queued"
[ -f "$QD/PROG-1.json" ] && bad "W1 PROG-1's queue file must be gone once it is spawned" || ok

# W2 a hotfix still goes before a key with progress.
setup
jq -nc '{ticket_id:"13",key:"HF-1",attempt:0,deferrals:0,hotfix:true}' > "$QD/HF-1.json"
tick
eq "W2 the hotfix takes the one free slot" "HF-1 " "$(spawned)"
[ -f "$QD/PROG-1.json" ] && [ -f "$QD/NEW-1.json" ] && ok || bad "W2 PROG-1 and NEW-1 stay queued"

# W3 no progress row: the old order (the older new key) is kept.
setup
scratch_rm "$QD/PROG-1.json"
jq -nc '{ticket_id:"14",key:"NEW-2",attempt:0,deferrals:0}' > "$QD/NEW-2.json"
tick
eq "W3 with no progress row the older new key takes the slot" "NEW-1 " "$(spawned)"
[ -f "$QD/NEW-2.json" ] && ok || bad "W3 NEW-2 stays queued"

echo "pool-queue-order-progress (BH-11633): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
