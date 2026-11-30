#!/bin/bash
# tests/post-merge-sweeps.bh-10702-test.sh — BH-10702 T4: the hourly lane
# bin/post-merge-sweeps.sh, which runs the three post-merge sweeps in acting
# mode. The production entry point runs in a scratch harness; the three sweeps,
# bin/alert-line.sh and bin/fleet-conf.sh are stubs that log their calls.
#
#   O1   one tick: builds --apply, then closeout --apply, then stale-review with
#        the 2 distinct repos, in that order; 3 log lines with rc=0
#   K1-3 each kill flag at 0: that kind is not called, `<kind> killed`, the
#        other two run, no alert
#   K4   a flag value 2 reads as 1 (the kind runs) and logs one line
#   F1   builds exits 1: closeout and stale-review still run; one alert with
#        --id post-merge-sweeps-builds
#   F2   the next tick with builds rc 0: one resolve for that id; a third green
#        tick sends no alert call
#   T1   POST_MERGE_SWEEPS_TIMEOUT_S=1 and a stub that sleeps 5: rc=124 and
#        `timeout` in the log, one alert, the tick exits 0 within 10 s
#   G1   flags/lane-off-post-merge-sweeps: no stub is called (the real gate)
#   R1   no fleet repo: stale-review is not called, `skipped=no-repos`
#   U1   a bad verb exits 2; report prints one line per kind
#   C1   the lane is registered, its cron line and its 4 seed rows exist
#
#   HARNESS_TEST_SANDBOX=1 bash tests/post-merge-sweeps.bh-10702-test.sh   exit 0 = pass
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -f "$DIR/bin/post-merge-sweeps.sh" ] || { echo "FAIL: bin/post-merge-sweeps.sh is missing"; echo "post-merge-sweeps.bh-10702: 0 passed, 1 failed"; exit 1; }

FB="$T/fakebin"; mkdir -p "$FB"
# Tripwire: no call leaves the box. The lane gate asks the fixture worker
# (jobs.fixture.test) and gets curl rc 7, the "worker unreachable" answer.
printf '#!/bin/bash\necho "$*" >> "%s/curl-calls"\nexit 7\n' "$T" > "$FB/curl"; chmod +x "$FB/curl"

HN=0
new_harness() { # -> H, C: a scratch harness with the lane, its gate and stubs
  HN=$((HN+1)); H="$T/h$HN"; C="$T/c$HN"
  mkdir -p "$H/logs" "$H/state" "$H/env" "$H/flags" "$H/bin" "$C"
  local S
  for S in bin/post-merge-sweeps.sh bin/jobs-client.sh bin/lib/lane-gate.sh; do
    scratch_install_closure "$S" "$H" >/dev/null || { bad "scratch_install_closure $S failed"; return 1; }
  done
  local n
  for n in builds-merged-sweep merged-build-closeout lead-stale-review-sweep; do
    cat > "$H/bin/$n.sh" <<STUB
#!/bin/bash
echo "$n \$*" >> "\$PMS_CALLS"
v=PMS_FX_SLEEP_${n//-/_}; [ -n "\${!v:-}" ] && sleep "\${!v}"   # determinism: ok the stub outlasts the lane timeout on purpose
v=PMS_FX_RC_${n//-/_}; exit "\${!v:-0}"
STUB
    chmod +x "$H/bin/$n.sh"
  done
  printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$PMS_ALERTS"\nexit 0\n' > "$H/bin/alert-line.sh"; chmod +x "$H/bin/alert-line.sh"
  cat > "$H/bin/fleet-conf.sh" <<'FC'
#!/bin/bash
[ "${PMS_FX_NOREPO:-0}" = 1 ] && exit 0
case "$1" in
  --projects) printf 'pa\npb\npc\n' ;;
  pa) echo acme/one ;;
  pb) echo acme/one ;;
  pc) echo - ;;
esac
FC
  chmod +x "$H/bin/fleet-conf.sh"
  : > "$H/env/global.env"
  : > "$C/calls"; : > "$C/alerts"
}
run() { # run [VAR=value ...] -> RC; the tick (or the verb in VERB)
  env PATH="$FB:$PATH" HARNESS="$H" HARNESS_TEST_SANDBOX=1 \
    JOBS_URL="http://jobs.fixture.test" HARNESS_SECRET="sec-fixture-10702" JOBS_RETRIES=0 \
    LANE_GATE_DISABLE=1 LANE_GATE_CACHE_S=999999999 LANE_START_SPREAD_S=0 \
    PMS_CALLS="$C/calls" PMS_ALERTS="$C/alerts" "$@" \
    bash "$H/bin/post-merge-sweeps.sh" "${VERB:-tick}" </dev/null >"$C/out" 2>&1
  RC=$?
}
n() { [ -s "$1" ] && grep -c . "$1" || echo 0; }
lg() { cat "$H/logs/post-merge-sweeps.log" 2>/dev/null; }
ctx() { echo "rc=$RC calls=[$(tr '\n' '|' < "$C/calls")] alerts=[$(tr '\n' '|' < "$C/alerts")] log=[$(lg | tr '\n' '|')] out=[$(cat "$C/out")]"; }

# ── O1: order, --apply, repos ─────────────────────────────────────────────────
new_harness; run
[ "$RC" = 0 ] && ok || bad "O1 tick exits 0 $(ctx)"
EXP=$'builds-merged-sweep --apply\nmerged-build-closeout --apply\nlead-stale-review-sweep acme/one'
[ "$(cat "$C/calls")" = "$EXP" ] && ok || bad "O1 the three sweeps in order, acting, 1 distinct repo $(ctx)"
for k in builds closeout stale-review; do
  lg | grep -qE "^[^ ]+ $k rc=0 secs=[0-9]+$" && ok || bad "O1 log line '$k rc=0' $(ctx)"
done
[ "$(n "$C/alerts")" = 0 ] && ok || bad "O1 a green tick sends no alert $(ctx)"

# O1b: two distinct repos (another owner stays, a duplicate and `-` drop)
sed -i 's#  pc) echo - ;;#  pc) echo - ;;\n  pd) echo other/two ;;#; s#pa\\npb\\npc\\n#pa\\npb\\npc\\npd\\n#' "$H/bin/fleet-conf.sh"
: > "$C/calls"; run
grep -qx 'lead-stale-review-sweep acme/one other/two' "$C/calls" && ok || bad "O1b stale-review gets exactly the 2 distinct repos $(ctx)"

# ── K1-K3: one kill flag per kind ─────────────────────────────────────────────
for pair in BUILDS:builds:builds-merged-sweep CLOSEOUT:closeout:merged-build-closeout STALE_REVIEW:stale-review:lead-stale-review-sweep; do
  IFS=: read -r E K S <<<"$pair"
  new_harness; run "POST_MERGE_SWEEPS_$E=0"
  grep -q "^$S" "$C/calls" && bad "K[$K] a killed kind is not called $(ctx)" || ok
  [ "$(n "$C/calls")" = 2 ] && ok || bad "K[$K] the other two run $(ctx)"
  lg | grep -qE "^[^ ]+ $K killed$" && ok || bad "K[$K] log '$K killed' $(ctx)"
  [ "$(n "$C/alerts")" = 0 ] && ok || bad "K[$K] no alert $(ctx)"
done

# ── K4: a bad flag value reads as 1 ───────────────────────────────────────────
new_harness; run POST_MERGE_SWEEPS_CLOSEOUT=2
grep -q '^merged-build-closeout --apply' "$C/calls" && ok || bad "K4 flag 2 runs the kind $(ctx)"
[ "$(lg | grep -c "knob POST_MERGE_SWEEPS_CLOSEOUT='2' is not 0 or 1")" = 1 ] && ok || bad "K4 one log line for the bad value $(ctx)"
new_harness; run POST_MERGE_SWEEPS_STALE_REVIEW=00
grep -q '^lead-stale-review-sweep' "$C/calls" && ok || bad "K4 flag 00 is a bad value, reads as 1 $(ctx)"

# ── F1 / F2: alert, resolve, then quiet ───────────────────────────────────────
new_harness; run PMS_FX_RC_builds_merged_sweep=1
[ "$RC" = 0 ] && ok || bad "F1 tick exits 0 when a sweep fails $(ctx)"
[ "$(n "$C/calls")" = 3 ] && ok || bad "F1 closeout and stale-review still run $(ctx)"
lg | grep -qE '^[^ ]+ builds rc=1 secs=' && ok || bad "F1 log 'builds rc=1' $(ctx)"
[ "$(n "$C/alerts")" = 1 ] && grep -q -- '^--id post-merge-sweeps-builds \[post-merge-sweeps\] builds exited 1' "$C/alerts" && ok \
  || bad "F1 one alert with --id post-merge-sweeps-builds $(ctx)"
: > "$C/alerts"; run
[ "$(n "$C/alerts")" = 1 ] && grep -q -- '^--severity resolved --id post-merge-sweeps-builds ' "$C/alerts" && ok \
  || bad "F2 the next green tick resolves the builds alert once $(ctx)"
: > "$C/alerts"; run
[ "$(n "$C/alerts")" = 0 ] && ok || bad "F2 a third green tick sends no alert call $(ctx)"

# ── T1: the timeout ───────────────────────────────────────────────────────────
new_harness; S0=$(date +%s)
run POST_MERGE_SWEEPS_TIMEOUT_S=1 PMS_FX_SLEEP_merged_build_closeout=5
EL=$(( $(date +%s) - S0 ))
[ "$RC" = 0 ] && [ "$EL" -lt 10 ] && ok || bad "T1 tick exits 0 within 10 s (took ${EL}s) $(ctx)"
lg | grep -qE '^[^ ]+ closeout rc=124 secs=[0-9]+ timeout$' && ok || bad "T1 log 'closeout rc=124 ... timeout' $(ctx)"
grep -q -- '^--id post-merge-sweeps-closeout \[post-merge-sweeps\] closeout exited 124' "$C/alerts" && ok || bad "T1 one alert for the timeout $(ctx)"
grep -q '^lead-stale-review-sweep' "$C/calls" && ok || bad "T1 stale-review still runs after a timeout $(ctx)"
new_harness; run POST_MERGE_SWEEPS_TIMEOUT_S=abc
lg | grep -q "knob POST_MERGE_SWEEPS_TIMEOUT_S='abc' is not a positive integer: using 900" && [ "$(n "$C/calls")" = 3 ] && ok \
  || bad "T1 a bad timeout reads as 900 $(ctx)"

# ── G1: the lane switch (the real lane gate, its worker unreachable) ─────────
new_harness; touch "$H/flags/lane-off-post-merge-sweeps"
run LANE_GATE_DISABLE=0
[ "$RC" = 0 ] && [ "$(n "$C/calls")" = 0 ] && ok || bad "G1 lane-off: exit 0 and no sweep runs $(ctx)"
rm -f "$H/flags/lane-off-post-merge-sweeps"; scratch_rm "$H/state/lane-gate"
run LANE_GATE_DISABLE=0
[ "$(n "$C/calls")" = 3 ] && ok || bad "G1 control: with the flag gone the real gate lets the tick run $(ctx)"

# ── R1: no repo ───────────────────────────────────────────────────────────────
new_harness; run PMS_FX_NOREPO=1
grep -q '^lead-stale-review-sweep' "$C/calls" && bad "R1 stale-review is not called with no repo $(ctx)" || ok
lg | grep -qE '^[^ ]+ stale-review rc=0 skipped=no-repos$' && ok || bad "R1 log 'skipped=no-repos' $(ctx)"

# ── U1: usage and report ──────────────────────────────────────────────────────
new_harness; VERB=bogus run
[ "$RC" = 2 ] && [ "$(n "$C/calls")" = 0 ] && ok || bad "U1 a bad verb exits 2 $(ctx)"
run PMS_FX_RC_lead_stale_review_sweep=1; VERB=report run
[ "$RC" = 0 ] && [ "$(n "$C/out")" = 3 ] && grep -qE ' stale-review rc=1 ' "$C/out" && grep -qE ' builds rc=0 ' "$C/out" && ok \
  || bad "U1 report prints the last line of each kind $(ctx)"
new_harness; VERB=report run
[ "$RC" = 0 ] && [ "$(grep -c 'never-run' "$C/out")" = 3 ] && ok || bad "U1 report on an empty log $(ctx)"

# ── C1: registry, cron line, seed rows ────────────────────────────────────────
J="$DIR/catalog/lanes.d/post-merge-sweeps.json"
command -v jq >/dev/null 2>&1 && {
  [ "$(jq -r '.switch.name + " " + .scope + " " + .cadence' "$J")" = 'lane-off-post-merge-sweeps hub 41 * * * *' ] && ok || bad "C1 the lane row"
  [ "$(jq -r '[.knobs[].env] | sort | join(",")' "$J")" = POST_MERGE_SWEEPS_BUILDS,POST_MERGE_SWEEPS_CLOSEOUT,POST_MERGE_SWEEPS_STALE_REVIEW,POST_MERGE_SWEEPS_TIMEOUT_S ] && ok || bad "C1 the four knobs"
}
grep -qE '^41 \* \* \* \* /root/harness/bin/hub-lease.sh check && /root/harness/bin/post-merge-sweeps.sh tick ' "$DIR/cron/lanes/788-post-merge-sweeps.cron" && ok || bad "C1 the hub cron line"
SQL=$(cat "$DIR"/worker/jobs/schema.d/*-bh-10702-post-merge-sweeps.sql 2>/dev/null)
for k in builds:1 closeout:1 stale_review:1 timeout_s:900; do
  grep -qF "('lane.post-merge-sweeps.post_merge_sweeps_${k%%:*}','${k#*:}'" <<<"$SQL" && ok || bad "C1 the seed row post_merge_sweeps_${k%%:*}=${k#*:}"
done

[ "$(grep -v 'http://jobs.fixture.test/' "$T/curl-calls" 2>/dev/null | grep -c 'http')" = 0 ] && ok || bad "no network: a curl call left the fixture worker $(cat "$T/curl-calls")"
echo "post-merge-sweeps.bh-10702: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
