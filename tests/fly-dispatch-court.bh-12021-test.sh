#!/bin/bash
# tests/fly-dispatch-court.bh-12021-test.sh — one job that the client-court gate
# refuses does not hold the queue of its project (BH-12021).
#   D1  file pick: [assigned with a lane comment, ready]: the second one is
#       picked in the same tick, and the log names the first with its reason
#   D2  rows pick: the same; a hotfix row at the end of the list is still first
#   D3  20 unassigned jobs, then 1 assigned, limit 5: 5 gate runs in ticks 1 to
#       4, no ticket twice in a tick, picked in tick 5, then no cursor file.
#       File pick and rows pick.
#   D4  the same at the default limit: picked in tick 3
#   D5  a cursor whose job is gone: list order. All asked: no cursor file.
#   D6  a limit of 0, `x` or empty reads as 10
#   D7  gate answer x key; the file pick makes no gate run under rows_only=1;
#       a refused hotfix at the limit does not become the cursor
#   D8  the whole bin/fly-dispatch.sh: the second job is claimed with one gate
#       run per ticket, the first stays queued
# The pick regions are lifted by their markers; the gate is a stub that logs
# each call. No worker, no network.
# hub-load: D8 runs the whole dispatcher tick, which reads fleet-conf; the claim after the pick is only reachable there.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/fly-dispatch-court.bh-12021-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null 2>&1 || { echo "SKIP: jq missing"; exit 0; }
unset FLY_DISPATCH_COURT_READS JOBS_URL HARNESS_SECRET

H="$T/h"; mkdir -p "$H/bin/lib" "$T/q" "$T/ans" "$T/st"
for L in dispatch-court hotfix-lib; do
  [ -r "$REPO/bin/lib/$L.sh" ] && ( cd "$REPO" && scratch_install_closure "bin/lib/$L.sh" "$H" ) >/dev/null || bad "setup: no bin/lib/$L.sh"
done
# The gate: $T/ans/<ticket> is its answer, no file is OK. It drains stdin, so a
# caller in a read loop that does not close stdin loses its list.
cat > "$H/bin/triage-gate.sh" <<EOF
#!/bin/bash
cat >/dev/null
echo "\$2 \$3" >> "$T/gate.log"
[ -f "$T/ans/\$3" ] && cat "$T/ans/\$3" || echo OK
EOF
chmod +x "$H/bin/triage-gate.sh"
span() { awk -v m="$1" '{l=$0; sub(/^ +/,"",l)} index(l,"# >>> " m)==1{f=1;next} index(l,"# <<< " m)==1{exit} f' "$REPO/bin/fly-dispatch.sh"; }
span "next job pick" > "$T/pick.sh"; span "rows pick" > "$T/rows.sh"
[ -s "$T/pick.sh" ] && [ -s "$T/rows.sh" ] || bad "setup: a pick region is missing"

answer() { printf '%s\n' "$2" > "$T/ans/$1"; }
job() { jq -nc --arg k "$1" --arg t "$2" --argjson m "${3:-{\}}" '{key:$k,ticket_id:$t} + $m' > "$T/q/$1.json"; } # job <KEY> <ticket> [meta]
clean() { local f; for f in "$T/q"/* "$T/ans"/* "$T/st"/*; do [ -e "$f" ] && scratch_rm "$f"; done; return 0; }
# tick <file|rows> -> the picked key, or none. One tick of one project: the rows
# are the job files of $T/q in name order.
tick() {
  : > "$T/gate.log"; : > "$T/say"
  ( set -uo pipefail; p=x; qdir="$T/q"; HARNESS="$H"; BIN="$H/bin"; STATE_DIR="$T/st"; next_job=""; rows_only=0
    [ "$1" = rows ] && rows_only=1
    say() { echo "$2" >> "$T/say"; }
    queue_row_job_file() { printf '{}' > "$2"; }
    . "$H/bin/lib/hotfix-lib.sh"; . "$H/bin/lib/dispatch-court.sh"
    rlist=$(for j in "$T/q"/*.json; do jq -r '["x",.key,.ticket_id,"q","f","1","-","-","-",(del(.key,.ticket_id)|tojson)]|join("\t")' "$j"; done)
    f() { . "$T/pick.sh"; if [ "$1" = rows ]; then . "$T/rows.sh"; fi; }
    f "$1"; basename "${next_job:-none}" .json ) 2>"$T/err"
}
gates() { grep -c . "$T/gate.log"; }
dups() { sort "$T/gate.log" | uniq -d | grep -c .; }
LANE="BLOCKED newest-comment-system"; NOPE="BLOCKED not-assigned-to-builder"

# ── D1, D2 ─────────────────────────────────────────────────────────────────
for how in file rows; do
  clean; job HA-1 t1; job HA-2 t2; answer t1 "$LANE"
  eq "D1/D2 $how: the ready job behind a refused one is picked in the same tick ($(cat "$T/err" 2>/dev/null))" "$(tick "$how")" HA-2
  grep -qx "client-court, skipping HA-1 ($LANE) — it stays queued" "$T/say" && ok "D1/D2 $how: the log names HA-1 and the reason" || bad "D1/D2 $how log: $(cat "$T/say")"
  eq "D1/D2 $how: the strict mode is asked, one time for each ticket" "$(tr '\n' ' ' < "$T/gate.log")" "--buildable-strict t1 --buildable-strict t2 "
  [ -f "$T/q/HA-1.json" ] && ok "D1/D2 $how: HA-1 stays queued" || bad "D1/D2 $how: HA-1 is gone"
  answer t1 "$NOPE"
  eq "D1/D2 $how: not assigned" "$(tick "$how")" HA-2
  grep -qx "not assigned to a builder agent, skipping HA-1 — it stays queued" "$T/say" && ok "D1/D2 $how: the text for an unassigned job is as before" || bad "D1/D2 $how log: $(cat "$T/say")"
  job HA-9 t9 '{"hotfix":true}'
  eq "D2 $how: a hotfix at the end of the list is first" "$(tick "$how")" HA-9
  eq "D2 $how: and only it is asked" "$(gates)" 1
  answer t9 "$LANE"
  eq "D2 $how: a refused hotfix does not stop the rest" "$(tick "$how")" HA-2
  eq "D2 $how: it is asked once" "$(dups)" 0
done

# ── D3, D4: 20 unassigned jobs, then one that is assigned ──────────────────
crowd() { local i; clean; for i in $(seq 10 29); do job "HA-$i" "t$i"; answer "t$i" "$NOPE"; done; job HA-30 t30; } # soak-ok: a fixed list of 20 jobs
for how in file rows; do
  crowd
  for n in 1 2 3 4; do
    eq "D3 $how tick $n picks nothing" "$(FLY_DISPATCH_COURT_READS=5 tick "$how")" none
    eq "D3 $how tick $n makes 5 gate runs, none twice" "$(gates)/$(dups)" 5/0
    grep -q '5 ticket reads' "$T/say" && ok "D3 $how tick $n logs the count" || bad "D3 $how log: $(tail -1 "$T/say")"
    [ -f "$T/st/x.court" ] && ok "D3 $how tick $n leaves a cursor" || bad "D3 $how tick $n: no cursor"
  done
  eq "D3 $how tick 5 picks the assigned job" "$(FLY_DISPATCH_COURT_READS=5 tick "$how")" HA-30
  [ -f "$T/st/x.court" ] && bad "D3 $how: the cursor stays after a pick" || ok "D3 $how: no cursor after a pick"
  crowd
  eq "D4 $how ticks 1 to 3 at the default limit" "$(tick "$how") $(tick "$how") $(tick "$how")" "none none HA-30"
done

# ── D5 ─────────────────────────────────────────────────────────────────────
for how in file rows; do
  clean; job HA-1 t1; job HA-2 t2; job HA-3 t3
  echo HA-gone > "$T/st/x.court"
  eq "D5 $how: a cursor that is not in the list is list order" "$(tick "$how")" HA-1
  echo HA-2 > "$T/st/x.court"
  eq "D5 $how: the pick starts after the cursor" "$(tick "$how")" HA-3
  for i in 1 2 3; do answer "t$i" "$LANE"; done; echo HA-2 > "$T/st/x.court"
  eq "D5 $how: it wraps and asks every job once" "$(tick "$how") $(cut -d' ' -f2 "$T/gate.log" | tr '\n' ' ')" "none t3 t1 t2 "
  [ -f "$T/st/x.court" ] && bad "D5 $how: the cursor stays after a full pass" || ok "D5 $how: no cursor after a full pass"
done

# ── D6 ─────────────────────────────────────────────────────────────────────
crowd
for v in 0 x "" -3 1.5 99999999999999999999; do
  scratch_rm "$T/st/x.court" 2>/dev/null
  FLY_DISPATCH_COURT_READS="$v" tick file >/dev/null
  eq "D6 a limit of [$v] reads as 10" "$(gates)" 10
done
scratch_rm "$T/st/x.court" 2>/dev/null
FLY_DISPATCH_COURT_READS=1 tick file >/dev/null; eq "D6 a limit of 1 is 1" "$(gates)" 1

# ── D7 ─────────────────────────────────────────────────────────────────────
case_() { # case_ <answer> <KEY> <picked>
  local how
  for how in file rows; do clean; job "$2" t1; printf '%s' "$1" > "$T/ans/t1"; eq "D7 $how: [$1] $2" "$(tick "$how")" "$3"; done
}
case_ OK HA-2 HA-2
case_ "BLOCKED unreadable" HA-2 HA-2
case_ "" HA-2 HA-2
case_ "BLOCKED waitingOn=client" HA-1 none
case_ "BLOCKED dependencies HA-7" HA-1 none
case_ "$NOPE" HA-1 none
for k in LR-HA-1 RB-7-abc RR-7-abc CP-HA-1 OG-HA-1 FXR-HA-1; do case_ "$NOPE" "$k" "$k"; done
case_ "$LANE" LR-HA-1 none
for how in file rows; do
  clean; job HA-1 t1; job LR-HA-1 t1; answer t1 "$NOPE"
  eq "D7 $how: two jobs of one ticket are one gate run" "$(tick "$how") $(gates)" "LR-HA-1 1"
done
clean; job HA-1 ""
eq "D7 a job with no ticket id is picked" "$(tick file)" HA-1
eq "D7 and it makes no gate run" "$(gates)" 0
clean; job HA-1 t1; job HA-2 t2; answer t1 "$NOPE"
eq "D7 rows_only: one gate run per ticket, none by the file pick" "$(tick rows) $(gates)" "HA-2 2"
clean; job HA-1 t1; job HA-2 t2; job HA-9 t9 '{"hotfix":true}'; for i in 1 9; do answer "t$i" "$LANE"; done
for how in file rows; do
  eq "D7 $how: a refused hotfix uses a read; HA-1 is the cursor, not the hotfix" "$(FLY_DISPATCH_COURT_READS=2 tick "$how") $(cat "$T/st/x.court")" "none HA-1"
  eq "D7 $how: the next tick goes on after it" "$(FLY_DISPATCH_COURT_READS=2 tick "$how")" HA-2
  echo HA-1 > "$T/st/x.court"
  eq "D7 $how: a hotfix that uses every read leaves the cursor as it was" "$(FLY_DISPATCH_COURT_READS=1 tick "$how") $(cat "$T/st/x.court")" "none HA-1"
  scratch_rm "$T/st/x.court"
done

# ── D8: the whole dispatcher ───────────────────────────────────────────────
W="$T/w"; mkdir -p "$W/bin/lib" "$W/logs" "$W/flags" "$W/locks" "$W/env" "$W/state/fly" "$W/state/build-queue/tone" "$T/fakebin"
printf 'tone o/tone - - 0 local\n' > "$W/fleet.conf"
printf 'FLY_API_TOKEN_TONE=tok-fixture-1\n' > "$W/env/fly.env"; : > "$W/env/global.env"
touch "$W/flags/builder-fly-tone"
printf '{"app":"builder-tone","machine_id":"aa11bb22cc33dd"}\n' > "$W/state/fly/tone.json"
cp "$REPO/bin/fleet-conf.sh" "$W/bin/"
( cd "$REPO" && scratch_install_closure bin/fly-dispatch.sh "$W" ) >/dev/null || bad "D8 setup: closure"
[ -f "$W/bin/lib/dispatch-court.sh" ] && ok "D8 bin/fly-dispatch.sh sources the lib" || bad "D8 bin/fly-dispatch.sh does not source bin/lib/dispatch-court.sh"
# BH-11972: a dispatch needs a machine token; the claim is after it.
. "$(dirname "$0")/lib/pool-creds.bh-11972.sh" || exit 1
pool_creds_machine_token "$W"
for f in beat.sh fly-lock-guard.sh fly-sync-harness.sh fly-results-ingest.sh overlap-guard.sh project-of.sh; do printf '#!/bin/bash\nexit 0\n' > "$W/bin/$f"; done
cat > "$W/bin/jobs-client.sh" <<'EOF'
queue_list() { return 1; }
EOF
printf '#!/bin/bash\necho started\n' > "$W/bin/fly-api.sh"
cp "$H/bin/triage-gate.sh" "$W/bin/triage-gate.sh"
# The tick stops after the claim: no env bundle, so nothing is pushed.
printf '#!/bin/bash\nexit 1\n' > "$W/bin/fly-envbundle.sh"
chmod +x "$W/bin"/*.sh
printf '#!/bin/bash\nshift; exec "$@"\n' > "$T/fakebin/timeout"
for f in gh tailscale; do printf '#!/bin/bash\nexit 1\n' > "$T/fakebin/$f"; done
for f in sleep ssh scp; do printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/$f"; done
chmod +x "$T/fakebin"/*
clean; answer t1 "$LANE"
jq -nc '{key:"HA-1",ticket_id:"t1"}' > "$W/state/build-queue/tone/HA-1.json"
jq -nc '{key:"HA-2",ticket_id:"t2"}' > "$W/state/build-queue/tone/HA-2.json"
: > "$T/gate.log"
# fly is a function: the dispatcher puts /root/.fly/bin before every stub on PATH,
# and a box that has the real flyctl there would call it.
fly() { echo "fly $*" >> "$FLY_LOG"; }
( export -f fly; export FLY_LOG="$T/fly.log" PATH="$T/fakebin:$PATH" HARNESS="$W" FLEET_CONF="$W/fleet.conf" LANE_GATE_DISABLE=1; bash "$REPO/bin/fly-dispatch.sh" >/dev/null 2>&1 )
grep -q 'claiming job HA-2 -> active' "$W/logs/fly-dispatch.log" && ok "D8 HA-2 is claimed" || bad "D8 log: $(cat "$W/logs/fly-dispatch.log")"
[ -f "$W/state/build-queue/tone/HA-1.json" ] && ok "D8 HA-1 stays queued" || bad "D8 HA-1 is gone"
eq "D8 one gate run for each ticket in the whole tick" "$(cut -d' ' -f2 "$T/gate.log" | tr '\n' ' ')" "t1 t2 "

# Every job refused: the machine stops, and the log does not say "queue empty".
answer t2 "$LANE"; : > "$W/logs/fly-dispatch.log"; scratch_rm "$W/state/fly/tone-active.json" 2>/dev/null
jq -nc '{key:"HA-2",ticket_id:"t2"}' > "$W/state/build-queue/tone/HA-2.json"
( export -f fly; export FLY_LOG="$T/fly2.log" PATH="$T/fakebin:$PATH" HARNESS="$W" FLEET_CONF="$W/fleet.conf" LANE_GATE_DISABLE=1; bash "$REPO/bin/fly-dispatch.sh" >/dev/null 2>&1 )
grep -q 'no queued job may start (client-court), machine started' "$W/logs/fly-dispatch.log" && ! grep -q 'queue empty' "$W/logs/fly-dispatch.log" && ok "D8 all refused: the log says why the machine stops" || bad "D8 all refused log: $(cat "$W/logs/fly-dispatch.log")"

eq "D8 the only fly call is the stub's agent start" "$(cat "$T/fly.log")" "fly agent start"

echo "fly-dispatch-court.bh-12021: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || { echo FAIL; exit 1; }
echo PASS
