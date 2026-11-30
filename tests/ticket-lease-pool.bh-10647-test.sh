#!/bin/bash
# tests/ticket-lease-pool.bh-10647-test.sh — BH-10647: one ticket lease. The
# pool claims custody (state building, lane pool) before a spawn and renews it
# on the heartbeat; a Mac session claims the same lease through
# bin/ticket-lease.sh.
#
# The REAL jobs client verb `custody` (bin/jobs-client.sh, bin/lib/jobs/custody.sh)
# over real curl against the REAL jobs worker routes on node:sqlite
# (tests/lib/custody-fixture.bh-9554.sh). pool_lease_gate / pool_lease_renew are
# cut from the RENDERED bin/fly-pool.sh between the
# `# >>> pool custody claim (BH-10647)` markers, and pool_spawn_decision is cut
# from the same render. 0 vendor calls; every key is unique to this run.
#
#   G1  a free key: rc 0; row owner pool, state building, next reoffer,
#       lease = updated_at + 1800 s (custody.lease_s)
#   G2  ticket-lease.sh (lane mac) holds: rc 1, one `K LEASE_HELD mac <until>`
#       line with the row's lease_expires_at; the row is unchanged
#   G3  the mac lease ended 1 s ago: rc 0, owner pool
#   G4  pool holds, the gate again (a re-spawn): rc 0, owner still pool
#   G5  lane triage holds: rc 1, LEASE_HELD triage
#   G6  the jobs DB is down: rc 1, one CUSTODY_DOWN line, one alert
#       custody-unreachable-<P>; a second key in the same shell makes 0
#       requests (rc 1), and so does a renew
#   G7  POOL_CUSTODY_CLAIM=0: gate and renew rc 0, 0 requests, no row
#   G8  the knob unset: on (rc 0, owner pool)
#   G9  RB-/RR-/LR-/CP-/FXR-/OG- keys: rc 0, 0 requests (gate and renew)
#   G10 the custody library cannot load: rc 0 with one `custody not checked` line
#   G11 an unknown answer (404 on claim): rc 1, never a spawn
#   G12 no jobs worker configured (empty JOBS_URL or HARNESS_SECRET): gate and
#       renew rc 0, 0 requests, no line, no alert (not an outage)
#   R1  pool holds, lease aged to now+60 s: renew moves it to now+1800 s, no line
#   R2  knob 0: renew makes 0 requests
#   R3  mac holds: renew writes one `K LEASE_LOST mac <until>` line, rc 0, the
#       row is still mac's
#   R4  no row (a build spawned before this change): renew claims it for pool
#   R6  a renew that meets an outage: rc 0, one CUSTODY_DOWN line, and the
#       next gate makes 0 requests
#   R5  the render: pool_lease_renew sits in the reap's live block after the HB
#       read; pool_lease_gate follows each pool_ticket_lock_gate line
#   Q1  the real pool_spawn_decision (gates active) over [K1 held by mac, K2
#       free] spawns K2 only, one LEASE_HELD line, K1's queue file stays
#   Q2  the same with the gates inactive
#   M1  ticket-lease.sh claim: rc 0, `LEASE_TAKEN K mac <until>`, owner mac
#   M2  pool holds: claim rc 9, `LEASE_HELD pool <until>`
#   M3  who: `OWNER mac until=<M1 until> owned=true state=building`; an
#       unknown key: `OWNER none`, rc 2
#   M4  renew by mac rc 0 LEASE_RENEWED; --lane other rc 9 LEASE_NOT_OWNER
#   M5  release: rc 0 `LEASE_RELEASED K mac next=wait`; owner custodian, next
#       wait; then the pool gate takes it
#   M6  bad verb, missing KEY, --lane with no value: rc 3, one usage line, 0
#       requests
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/ticket-lease-pool.bh-10647-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
# shellcheck source=tests/lib/custody-fixture.bh-9554.sh
. "$(dirname "$0")/lib/custody-fixture.bh-9554.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
# Z1: tests/lib/scratch.sh turns the pool custody gate off for every other
# suite (their fake jobs endpoints have no custody route). This suite turns it
# on: reset() unsets it, so each case reads the production default.
[ "${POOL_CUSTODY_CLAIM-unset}" = 0 ] && ok "Z1 scratch.sh sets POOL_CUSTODY_CLAIM=0" \
  || bad "Z1 scratch.sh must set POOL_CUSTODY_CLAIM=0, got '${POOL_CUSTODY_CLAIM-unset}'"
custody_fixture_start

# The stub alert helper: one line of argv per call.
cat > "$H/bin/alert-line.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$ALERT_LOG"
SH
chmod +x "$H/bin/alert-line.sh"
export ALERT_LOG="$T/alerts"; : > "$ALERT_LOG"

# The Mac CLI, installed in the scratch harness with its closure.
( cd "$REPO" && scratch_install_closure bin/ticket-lease.sh "$H" ) >/dev/null 2>&1 \
  || bad "setup: bin/ticket-lease.sh could not be installed"
TL() { bash "$H/bin/ticket-lease.sh" "$@" > "$T/tout" 2> "$T/terr"; TRC=$?; TOUT=$(cat "$T/tout"); }

# The fragment, cut from the render.
RENDER="$REPO/bin/fly-pool.sh"
awk '/^# >>> pool custody claim \(BH-10647\)/,/^# <<< pool custody claim/' "$RENDER" > "$T/plc.sh"
[ -s "$T/plc.sh" ] || bad "setup: the pool custody claim block is not in bin/fly-pool.sh"
say() { printf '%s\n' "$*" >> "$T/say"; }
P="lease-pool-$$"
# shellcheck source=/dev/null
. "$T/plc.sh"
gate()  { if command -v pool_lease_gate >/dev/null 2>&1; then pool_lease_gate "$@"; else return 99; fi; }
renew() { if command -v pool_lease_renew >/dev/null 2>&1; then pool_lease_renew "$@"; else return 99; fi; }

row() { hook GET "/__row?project=$1&ticket=$2"; }
secs() { jq -rn --arg a "$1" --arg b "$2" '(($b|fromdate) - ($a|fromdate))' 2>/dev/null; }
reqs() { grep -c ' /api/custody/' "$T/srv.log"; }
age() { hook POST /__age "$(jq -nc --arg p "$P" --arg k "$1" --argjson s "$2" '{project:$p,ticket:$k,set:{lease_expires_at:$s}}')" >/dev/null; }
reset() { : > "$T/say"; : > "$ALERT_LOG"; _PLC_DOWN=""; unset POOL_CUSTODY_CLAIM; }
lines() { grep -c . "$T/say"; }

# ============================================================================
echo "G1: a free key is claimed for pool"
reset; export POOL_CUSTODY_CLAIM=1; K1=$(uniq_key g1)
gate "$K1"; rc=$?
R=$(row "$P" "$K1")
[ "$rc" = 0 ] && ok "G1 rc 0" || bad "G1 rc=$rc say=$(cat "$T/say")"
[ "$(jq -c '[.owner_lane,.state,.next_action]' <<<"$R")" = '["pool","building","reoffer"]' ] \
  && ok "G1 owner pool, building, reoffer" || bad "G1 row $R"
[ "$(secs "$(jq -r .updated_at <<<"$R")" "$(jq -r .lease_expires_at <<<"$R")")" = 1800 ] \
  && ok "G1 lease = now + custody.lease_s (1800)" || bad "G1 lease $R"
[ "$(lines)" = 0 ] && ok "G1 no line" || bad "G1 say: $(cat "$T/say")"

# ============================================================================
echo "G2: a mac lease blocks the pool"
reset; K2=$(uniq_key g2)
TL claim "$P" "$K2"
R=$(row "$P" "$K2"); UNTIL=$(jq -r .lease_expires_at <<<"$R")
gate "$K2"; rc=$?
[ "$rc" = 1 ] && ok "G2 rc 1 (skip)" || bad "G2 rc=$rc"
[ "$(lines)" = 1 ] && [ "$(cat "$T/say")" = "$K2 LEASE_HELD mac $UNTIL — not spawned, the row stays queued" ] \
  && ok "G2 one LEASE_HELD mac <until> line" || bad "G2 say: $(cat "$T/say") (until $UNTIL)"
[ "$(row "$P" "$K2")" = "$R" ] && ok "G2 the row is unchanged" || bad "G2 row changed: $(row "$P" "$K2")"

# ============================================================================
echo "G3: an expired lease is taken"
reset; age "$K2" -1
gate "$K2"; rc=$?
[ "$rc" = 0 ] && [ "$(row "$P" "$K2" | jq -r .owner_lane)" = pool ] && ok "G3 rc 0, owner pool" \
  || bad "G3 rc=$rc row $(row "$P" "$K2") say $(cat "$T/say")"

echo "G4: the pool re-spawns its own key"
reset; gate "$K2"; rc=$?
[ "$rc" = 0 ] && [ "$(row "$P" "$K2" | jq -r .owner_lane)" = pool ] && [ "$(lines)" = 0 ] && ok "G4 rc 0, owner pool" \
  || bad "G4 rc=$rc say $(cat "$T/say")"

echo "G5: a triage lease blocks the pool"
reset; K5=$(uniq_key g5)
jc custody claim "$P" "$K5" triage triaged reoffer
gate "$K5"; rc=$?
[ "$rc" = 1 ] && grep -q "^$K5 LEASE_HELD triage " "$T/say" && ok "G5 rc 1, LEASE_HELD triage" || bad "G5 rc=$rc say $(cat "$T/say")"

# ============================================================================
echo "G6: the jobs DB is down (the custody fail rule)"
reset
DEADP=$(node -e "const s=require('net').createServer();s.listen(0,'127.0.0.1',()=>{console.log(s.address().port);s.close();})")
LIVE="$JOBS_URL"; K6=$(uniq_key g6)
JOBS_URL="http://127.0.0.1:$DEADP"
gate "$K6"; rc=$?
[ "$rc" = 1 ] && ok "G6 rc 1 (not spawned)" || bad "G6 rc=$rc"
[ "$(lines)" = 1 ] && grep -q "^$K6 CUSTODY_DOWN " "$T/say" && ok "G6 one CUSTODY_DOWN line" || bad "G6 say: $(cat "$T/say")"
[ "$(grep -c . "$ALERT_LOG")" = 1 ] && grep -q -- "--id custody-unreachable-$P " "$ALERT_LOG" \
  && ok "G6 one alert custody-unreachable-$P" || bad "G6 alerts: $(cat "$ALERT_LOG")"
JOBS_URL="$LIVE"; n0=$(reqs); : > "$T/say"
gate "$(uniq_key g6b)"; rc=$?
[ "$rc" = 1 ] && [ "$(reqs)" = "$n0" ] && grep -q CUSTODY_DOWN "$T/say" && ok "G6 a second key: rc 1, 0 requests" \
  || bad "G6b rc=$rc reqs $n0 -> $(reqs) say $(cat "$T/say")"
renew "$K2"; rc=$?
[ "$rc" = 0 ] && [ "$(reqs)" = "$n0" ] && ok "G6 a renew after the outage: rc 0, 0 requests" || bad "G6c rc=$rc reqs $(reqs)"
[ "$(grep -c . "$ALERT_LOG")" = 1 ] && ok "G6 still one alert" || bad "G6 alerts grew: $(cat "$ALERT_LOG")"

# ============================================================================
echo "G7: knob 0 is today's behaviour"
reset; export POOL_CUSTODY_CLAIM=0; K7=$(uniq_key g7); n0=$(reqs)
gate "$K7"; rc=$?; renew "$K7"; rc2=$?
[ "$rc" = 0 ] && [ "$rc2" = 0 ] && [ "$(reqs)" = "$n0" ] && [ "$(row "$P" "$K7")" = null ] && [ "$(lines)" = 0 ] \
  && ok "G7 rc 0, 0 requests, no row" || bad "G7 rc=$rc/$rc2 reqs $(reqs) row $(row "$P" "$K7")"

echo "G8: the knob unset is on"
reset; K8=$(uniq_key g8)
gate "$K8"; rc=$?
[ "$rc" = 0 ] && [ "$(row "$P" "$K8" | jq -r .owner_lane)" = pool ] && ok "G8 rc 0, owner pool" || bad "G8 rc=$rc"

echo "G9: non-ticket rows make no request"
reset; n0=$(reqs)
for k in RB-1-abcd1234 RR-1-abcd1234 LR-1 CP-1-abcd1234 FXR-1-2 OG-1; do
  gate "$k"; rc=$?; renew "$k"; rc2=$?
  [ "$rc" = 0 ] && [ "$rc2" = 0 ] && ok "G9 $k rc 0" || bad "G9 $k rc=$rc/$rc2"
done
[ "$(reqs)" = "$n0" ] && [ "$(lines)" = 0 ] && ok "G9 0 requests" || bad "G9 reqs $n0 -> $(reqs)"

echo "G10: no custody library spawns with a line"
reset
rc=0
( unset -f custody_claim custody_renew _jobs_req; HARNESS="$T/nolib"; gate "$(uniq_key g10)" ) || rc=$?
[ "$rc" = 0 ] && grep -q "^custody not checked for T-$$-g10: the custody library is not loadable — spawning$" "$T/say" \
  && ok "G10 rc 0, one line" || bad "G10 rc=$rc say $(cat "$T/say")"

echo "G12: no jobs worker configured is not an outage"
reset; n0=$(reqs)
JOBS_URL=""; gate "$(uniq_key g12)"; rc=$?; renew "$K2"; rc2=$?; JOBS_URL="$LIVE"
[ "$rc" = 0 ] && [ "$rc2" = 0 ] && [ "$(reqs)" = "$n0" ] && [ "$(lines)" = 0 ] && [ "$(grep -c . "$ALERT_LOG")" = 0 ] && [ -z "${_PLC_DOWN:-}" ] \
  && ok "G12 empty JOBS_URL: rc 0, 0 requests, no line, no alert" || bad "G12 rc=$rc/$rc2 reqs $(reqs) say $(cat "$T/say") alerts $(cat "$ALERT_LOG")"
reset; HARNESS_SECRET_SAVED="$HARNESS_SECRET"; HARNESS_SECRET=""
gate "$(uniq_key g12b)"; rc=$?; HARNESS_SECRET="$HARNESS_SECRET_SAVED"
[ "$rc" = 0 ] && [ "$(reqs)" = "$n0" ] && ok "G12 empty HARNESS_SECRET: rc 0, 0 requests" || bad "G12b rc=$rc reqs $(reqs)"

echo "G11: an unknown answer is never free"
reset
hook PUT /__answer '{"status":404,"body":"{\"error\":\"no_row\"}"}' >/dev/null
gate "$(uniq_key g11)"; rc=$?
hook PUT /__answer '{}' >/dev/null
[ "$rc" = 1 ] && grep -q CUSTODY_DOWN "$T/say" && ok "G11 rc 1" || bad "G11 rc=$rc say $(cat "$T/say")"

# ============================================================================
echo "R1: renew extends the pool lease"
reset; age "$K1" 60
renew "$K1"; rc=$?
R=$(row "$P" "$K1")
[ "$rc" = 0 ] && [ "$(secs "$(jq -r .updated_at <<<"$R")" "$(jq -r .lease_expires_at <<<"$R")")" = 1800 ] \
  && ok "R1 lease = now + 1800 s" || bad "R1 rc=$rc row $R"
[ "$(lines)" = 0 ] && ok "R1 no line" || bad "R1 say $(cat "$T/say")"

echo "R2: knob 0 makes no renew"
reset; export POOL_CUSTODY_CLAIM=0; n0=$(reqs); R=$(row "$P" "$K1")
renew "$K1"; rc=$?
[ "$rc" = 0 ] && [ "$(reqs)" = "$n0" ] && [ "$(row "$P" "$K1")" = "$R" ] && ok "R2 0 requests" || bad "R2 rc=$rc reqs $(reqs)"

echo "R3: a lost lease is a line, never a stop"
reset; K3=$(uniq_key r3)
TL claim "$P" "$K3"; UNTIL=$(row "$P" "$K3" | jq -r .lease_expires_at)
renew "$K3"; rc=$?
[ "$rc" = 0 ] && [ "$(cat "$T/say")" = "$K3 LEASE_LOST mac $UNTIL — the build keeps running" ] \
  && ok "R3 rc 0, one LEASE_LOST mac line" || bad "R3 rc=$rc say $(cat "$T/say")"
[ "$(row "$P" "$K3" | jq -r .owner_lane)" = mac ] && ok "R3 the row is still mac's" || bad "R3 row $(row "$P" "$K3")"

echo "R4: a build with no row claims on its first renew"
reset; K4=$(uniq_key r4)
renew "$K4"; rc=$?
[ "$rc" = 0 ] && [ "$(row "$P" "$K4" | jq -r .owner_lane)" = pool ] && [ "$(lines)" = 0 ] && ok "R4 owner pool" \
  || bad "R4 rc=$rc row $(row "$P" "$K4") say $(cat "$T/say")"

echo "R6: a renew that meets an outage is a line, and stops later requests"
reset; JOBS_URL="http://127.0.0.1:$DEADP"
renew "$K1"; rc=$?
JOBS_URL="$LIVE"
[ "$rc" = 0 ] && [ "$(lines)" = 1 ] && grep -q "^$K1 CUSTODY_DOWN — lease not renewed" "$T/say" && ok "R6 rc 0, one CUSTODY_DOWN line" \
  || bad "R6 rc=$rc say $(cat "$T/say")"
n0=$(reqs); gate "$(uniq_key r6)"; rc=$?
[ "$rc" = 1 ] && [ "$(reqs)" = "$n0" ] && ok "R6 the next gate: rc 1, 0 requests" || bad "R6b rc=$rc reqs $n0 -> $(reqs)"

# ============================================================================
echo "R5: the render calls both"
live=$(awk '/^  if \[ "\$DEAD" = 0 \]; then$/{n++} n>=2 && /pool_lease_renew "\$KEY"/{print NR; exit}' "$RENDER")
hb=$(grep -n 'HB=$(mexec "$MID"' "$RENDER" | head -1 | cut -d: -f1)
blk=$(awk -v l="${live:-0}" 'NR<l && /^  if \[ "\$DEAD" = 0 \]; then$/{s=NR} NR<l && /^  fi$/{s=0} END{print s+0}' "$RENDER")
[ -n "$live" ] && [ -n "$hb" ] && [ "$live" -gt "$hb" ] && [ "$blk" -gt "$hb" ] \
  && ok "R5 pool_lease_renew is in the live block after the HB read (line $live)" || bad "R5 live=$live hb=$hb blk=$blk"
grep -q '\[ -n "${HB:-}" \] && command -v pool_lease_renew' "$RENDER" && ok "R5 no renew without a heartbeat read" || bad "R5 the HB guard is missing"
awk '/^pool_spawn_decision\(\) \{/,/^\}/' "$RENDER" > "$T/psd.sh"
order=$(grep -o 'pool_ticket_lock_gate "\$KEY"\|pool_lease_gate "\$KEY"' "$T/psd.sh" | tr '\n' ' ')
[ "$order" = 'pool_ticket_lock_gate "$KEY" pool_lease_gate "$KEY" pool_ticket_lock_gate "$KEY" pool_lease_gate "$KEY" ' ] \
  && ok "R5 the custody gate follows each ticket-lock gate" || bad "R5 order: $order"

# ============================================================================
echo "Q1/Q2: the real pool_spawn_decision"
QD="$T/q"; mkdir -p "$QD"
walk() { # walk <gates-applicable 0|1> <key>... — prints the keys spawned
  ( LOG="$T/pool.log"; QDIR="$QD"; GA="$1"; shift
    pool_gates_applicable() { [ "$GA" = 1 ]; }
    pool_after_gate() { return 0; }
    pool_hold_read() { _PHR_V=ok; }
    pool_terminal_path() { printf '%s/%s.terminal\n' "$T" "$1"; }
    pool_hold_clear() { return 0; }
    pr_exists_for_key_rest() { return 1; }
    pool_terminal_check() { return 0; }
    pool_spawn_cap_check() { return 0; }
    pool_actor_gate() { return 0; }
    pool_ticket_lock_gate() { return 0; }
    pool_tick_budget_spent() { return 1; }
    _PHC_READ_S=0; _POOL_ROWS_DECIDED=0
    # shellcheck source=/dev/null
    . "$T/psd.sh"
    for k in "$@"; do
      pool_spawn_decision "$QD/$k.json" "$k" "${k##*-}" && echo "$k" >> "$T/spawned"
    done )
}
for GA in 1 0; do
  tag=Q1; [ "$GA" = 0 ] && tag=Q2
  reset; : > "$T/spawned"
  QA=$(uniq_key "q$GA-a"); QB=$(uniq_key "q$GA-b")
  for k in "$QA" "$QB"; do jq -nc --arg k "$k" '{key:$k,ticket_id:"1",attempt:0}' > "$QD/$k.json"; done
  TL claim "$P" "$QA"
  walk "$GA" "$QA" "$QB"
  [ "$(tr '\n' ' ' < "$T/spawned")" = "$QB " ] && ok "$tag spawns the free key only" \
    || bad "$tag spawned: $(tr '\n' ' ' < "$T/spawned") say: $(cat "$T/say")"
  [ "$(grep -c ' LEASE_HELD ' "$T/say")" = 1 ] && grep -q "^$QA LEASE_HELD mac " "$T/say" && ok "$tag one LEASE_HELD line" \
    || bad "$tag say: $(cat "$T/say")"
  [ -f "$QD/$QA.json" ] && ok "$tag the held key's queue file stays" || bad "$tag the queue file is gone"
  [ "$(row "$P" "$QB" | jq -r .owner_lane)" = pool ] && ok "$tag the spawned key is pool's" || bad "$tag row $(row "$P" "$QB")"
done

# ============================================================================
echo "M1-M6: bin/ticket-lease.sh"
KM=$(uniq_key m1)
TL claim "$P" "$KM"
UNTIL=$(row "$P" "$KM" | jq -r .lease_expires_at)
[ "$TRC" = 0 ] && [ "$TOUT" = "LEASE_TAKEN $KM mac $UNTIL" ] && ok "M1 rc 0, LEASE_TAKEN" || bad "M1 rc=$TRC out=$TOUT err=$(cat "$T/terr")"
[ "$(row "$P" "$KM" | jq -c '[.owner_lane,.state]')" = '["mac","building"]' ] && ok "M1 owner mac, building" || bad "M1 row $(row "$P" "$KM")"

KP=$(uniq_key m2); reset; gate "$KP" >/dev/null
UP=$(row "$P" "$KP" | jq -r .lease_expires_at)
TL claim "$P" "$KP"
[ "$TRC" = 9 ] && [ "$TOUT" = "LEASE_HELD pool $UP" ] && ok "M2 rc 9, LEASE_HELD pool" || bad "M2 rc=$TRC out=$TOUT"

TL who "$P" "$KM"
[ "$TRC" = 0 ] && [ "$TOUT" = "OWNER mac until=$UNTIL owned=true state=building" ] && ok "M3 who" || bad "M3 rc=$TRC out=$TOUT"
TL who "$P" "$(uniq_key nobody)"
[ "$TRC" = 2 ] && [ "$TOUT" = "OWNER none" ] && ok "M3 who on an unknown key: OWNER none, rc 2" || bad "M3b rc=$TRC out=$TOUT"

TL renew "$P" "$KM"
U2=$(row "$P" "$KM" | jq -r .lease_expires_at)
[ "$TRC" = 0 ] && [ "$TOUT" = "LEASE_RENEWED $KM mac $U2" ] && ok "M4 renew" || bad "M4 rc=$TRC out=$TOUT"
TL renew "$P" "$KM" --lane other
[ "$TRC" = 9 ] && [ "$TOUT" = "LEASE_NOT_OWNER mac $U2" ] && ok "M4 renew by another lane: rc 9" || bad "M4b rc=$TRC out=$TOUT"

TL release "$P" "$KM"
[ "$TRC" = 0 ] && [ "$TOUT" = "LEASE_RELEASED $KM mac next=wait" ] && ok "M5 release" || bad "M5 rc=$TRC out=$TOUT err=$(cat "$T/terr")"
[ "$(row "$P" "$KM" | jq -c '[.owner_lane,.next_action]')" = '["custodian","wait"]' ] && ok "M5 owner custodian, next wait" || bad "M5 row $(row "$P" "$KM")"
reset; gate "$KM"; rc=$?
[ "$rc" = 0 ] && [ "$(row "$P" "$KM" | jq -r .owner_lane)" = pool ] && ok "M5 then the pool takes it" || bad "M5b rc=$rc"

n0=$(reqs)
for a in "bogus $P $KM" "claim $P" "claim $P $KM --lane" "who" "claim $P $KM --lease-s"; do
  # shellcheck disable=SC2086
  TL $a
  [ "$TRC" = 3 ] && [ -z "$TOUT" ] && [ "$(grep -c . "$T/terr")" = 1 ] && grep -q '^usage: ' "$T/terr" \
    && ok "M6 [$a] rc 3, one usage line" || bad "M6 [$a] rc=$TRC out=$TOUT err=$(cat "$T/terr")"
done
[ "$(reqs)" = "$n0" ] && ok "M6 0 requests" || bad "M6 reqs $n0 -> $(reqs)"

echo "ticket-lease-pool: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
