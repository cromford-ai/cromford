# >>> pool call-guard refused park (BH-11665)
# pool_cg_refused_park — the reap's BUILD_DEFERRED arm (fragment 3400) calls it
# first. Reads the reap's P, KEY, MID, RLINE, LOCAL and HARNESS. rc 0 = parked
# (the caller hands the machine on and continues); rc 1 = not this RESULT.
#
# bin/lib/rb/execute.sh ends a build `BUILD_DEFERRED execute refused by the
# call-guard: AGENT_CALL_REFUSED call-guard repeat execute paid=<n>/<m>
# fp=<fp>` when the call guard refused EXECUTE at its ceiling. The generic
# deferral requeued it, and the next machine paid for a PLAN and was refused
# again (TK-696: 3 plan machines in one hour). So this RESULT parks the key:
# the queue row is closed FAILED with a reason that has no `deferred N times`
# or `died N times` words (bin/lib/br/discovery.sh br_from_queue does not
# rebuild it), nothing is requeued, `deferrals` and the per-key spawn cap are
# not touched, and one alert says a person must reset the guard and requeue.
# A plan-stage refusal, another guard stage and job_open's `BUILD_DEFERRED
# REFUSED` keep the generic deferral. Never a pass.
#
# The alert has one id per key (pool-cg-refused-park-<P>-<KEY>), and a line
# for the same key and fingerprint already in ALERTS.log is not
# written again.
#
# Knob: POOL_CG_REFUSED_PARK (row lane.fly-pool.<p>.pool_cg_refused_park,
# catalog/lanes.d/fly-pool.knobs.d/). 1 is the documented fallback of that row;
# 0 = requeue as before BH-11665.
pool_cg_refused_park() {
  local on="${POOL_CG_REFUSED_PARK:-1}" paid fp why line
  [ "$on" = 0 ] && return 1
  case "${KEY:-}" in ''|RB-*|RR-*|LR-*|CP-*|OG-*|FXR-*) return 1 ;; esac
  case "${RLINE:-}" in
    "BUILD_DEFERRED execute refused by the call-guard: AGENT_CALL_REFUSED call-guard repeat execute paid="*) ;;
    *) return 1 ;;
  esac
  paid=$(printf '%s' "$RLINE" | sed -nE 's/.* paid=([0-9]+\/[0-9]+).*/\1/p' | head -1); [ -n "$paid" ] || paid=unknown
  fp=$(printf '%s' "$RLINE" | sed -nE 's/.* fp=([A-Za-z0-9:._-]+).*/\1/p' | head -1); [ -n "$fp" ] || fp=unknown
  : > "$LOCAL/DEFERRED"; : > "$LOCAL/COMMENTED"
  why="call-guard park: execute refused (paid=$paid fp=$fp)"
  QROW failed "$KEY" "$why — parked, not requeued"
  say "CG-REFUSED PARK $KEY on $MID: $why — queue row FAILED, not requeued, no plan machine is spawned for it"
  line="[pool/$P] $KEY: CG-REFUSED PARK — the call guard refused EXECUTE at its ceiling (paid=$paid fp=$fp). The queue row is FAILED and nothing is requeued, so no new plan machine is paid for. To build it again, a person resets the guard (bin/jobs-client.sh call-guard-reset $P execute $fp) and requeues the ticket. Row lane.fly-pool.$P.pool_cg_refused_park (BH-11665)."
  if ! grep -qF -- "[pool/$P] $KEY: CG-REFUSED PARK — the call guard refused EXECUTE at its ceiling (paid=$paid fp=$fp)" "$HARNESS/logs/ALERTS.log" 2>/dev/null; then
    HARNESS="$HARNESS" "$HARNESS/bin/alert-line.sh" --id "pool-cg-refused-park-$P-$KEY" --project "$P" "$line" >/dev/null 2>&1 || true
  fi
  "$HARNESS/bin/beat.sh" "$(jq -nc --arg p "$P" --arg k "$KEY" --arg r "${why:0:120}" '{kind:"build",project:$p,ticket_key:$k,stage:"pool_cg_refused_park",detail:$r}')" >/dev/null 2>&1 || true
  return 0
}
# <<< pool call-guard refused park
