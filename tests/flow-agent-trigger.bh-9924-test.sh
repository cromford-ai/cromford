#!/bin/bash
# tests/flow-agent-trigger.bh-9924-test.sh — BH-9924.2 (#9957): flow_trigger
# (bin/lib/flow-agent/trigger.sh), the lane registry row and the cron line,
# against the fake world (the REAL jobs worker on node:sqlite, fake gh, 0
# network and 0 model calls). Each case has its own project.
#
#   T1-T11  the decision table of the plan (Failure modes, trigger)
#   RT2     two ticks on the same pool tick: skips.json unchanged by the second
#   K1      a knob env moves the answer (FLOW_AGENT_TRIGGER_MIN)
#   OBS     the lane: `tick` with under-use 21 min runs a pass (trigger=underuse),
#           19 min runs none (0 PUT /api/flow-agent/waiting)
#   CRON    cron/lanes/779-flow-agent.cron runs tick behind the hub lease, timeout 540
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/flow-agent-trigger.bh-9924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/fake-flow-world.bh-9924.sh" || exit 1
. "$(dirname "$0")/lib/flow-agent-suite.bh-9924.sh" || exit 1
fas_setup

trig() { lib "$H0" 'flow_trigger "$@"' "$@"; }
skips() { jq -c '.keys' "$H0/state/flow-agent/$1/skips.json" 2>/dev/null; }

echo "T: trigger"
ffw_underuse "$H0" p-t1 "$((NOW - 21 * 60))"
eq "T1 under-use since 21 min, no last-pass: underuse" "$(trig p-t1)" underuse
eq "T1 the run word writes last-pass = now" "$(cat "$H0/state/flow-agent/p-t1/last-pass")" "$NOW"
ffw_underuse "$H0" p-t2 "$((NOW - 19 * 60))"
eq "T2 under-use since 19 min: none" "$(trig p-t2)" none
[ -f "$H0/state/flow-agent/p-t2/last-pass" ] && bad "T2 none wrote last-pass" || ok "T2 none writes no last-pass"
eq "T3 no under-use file: none" "$(trig p-t3)" none
mkdir -p "$H0/state/pool-underuse"; echo '{"since":"x"}' > "$H0/state/pool-underuse/p-t3b.json"
eq "T3 since is not a number: none" "$(trig p-t3b)" none
ffw_seed_ticket p-t4 FX-1 ready "$(iso_ago 21)"
eq "T4 ready, current, triaged 21 min, no queue row: ready" "$(trig p-t4)" ready
ffw_seed_ticket p-t5a FX-1 ready "$(iso_ago 19)"
eq "T5 triaged 19 min: none" "$(trig p-t5a)" none
ffw_sql "INSERT INTO triage_state (project, ticket_key, input_hash, verdict, waiting_on, verdict_hash, triaged_at, updated_at) VALUES ('p-t5b','FX-1','h2','ready','team','h1',?,?)" "$(iso_ago 30)" "$(iso_ago 30)" >/dev/null
eq "T5 verdict_hash != input_hash: none" "$(trig p-t5b)" none
ffw_seed_ticket p-t5c FX-1 ready "$(iso_ago 30)" queued
eq "T5 a queued row: none" "$(trig p-t5c)" none
ffw_seed_ticket p-t5d FX-1 needs_clarification "$(iso_ago 30)"
eq "T5 a needs_clarification verdict: none" "$(trig p-t5d)" none
ffw_seed_ticket p-t11a FX-1 ready "$(iso_ago 30)"
ffw_sql "INSERT INTO build_queue (project, ticket_key, status, enqueued_at, finished_at, updated_at) VALUES ('p-t11a','FX-1','failed',?,?,?)" "$(iso_ago 90)" "$(iso_ago 60)" "$(iso_ago 60)" >/dev/null
eq "T11 a failed row that finished BEFORE the verdict: ready" "$(trig p-t11a)" ready
ffw_seed_ticket p-t11b FX-1 ready "$(iso_ago 30)"
ffw_sql "INSERT INTO build_queue (project, ticket_key, status, enqueued_at, finished_at, updated_at) VALUES ('p-t11b','FX-1','done',?,?,?)" "$(iso_ago 25)" "$(iso_ago 5)" "$(iso_ago 5)" >/dev/null
eq "T11 a done row that finished AFTER the verdict: none" "$(trig p-t11b)" none

# T6-T8 and RT2: the pool's skipped keys, one pool tick at a time.
DEC='[["FX-1","waits_for"],["FX-2","spawned"],["FX-3","hold"],["FX-4","not_queued"]]'
ffw_pool_tick p-t6 "$(iso_ago 6)" "$DEC"; eq "T6 tick 1: none" "$(trig p-t6)" none
eq "T6 tick 1 counts FX-1 only (spawned, hold, not_queued are not skips)" "$(skips p-t6)" '{"FX-1":1}'
ffw_pool_tick p-t6 "$(iso_ago 4)" "$DEC"; eq "T6 tick 2: none" "$(trig p-t6)" none
ffw_pool_tick p-t6 "$(iso_ago 2)" "$DEC"; eq "T6 tick 3 (3 distinct tick_at): skips" "$(trig p-t6)" skips
eq "T6 FX-1 count 3" "$(skips p-t6)" '{"FX-1":3}'
ffw_pool_tick p-t7 "$(iso_ago 6)" "$DEC"
for _ in 1 2 3; do o=$(trig p-t7); done
eq "T7 the same tick_at 3 times: none" "$o" none
eq "T7 the same tick_at 3 times: count 1" "$(skips p-t7)" '{"FX-1":1}'
ffw_pool_tick p-t8 "$(iso_ago 8)" "$DEC"; trig p-t8 >/dev/null
ffw_pool_tick p-t8 "$(iso_ago 6)" "$DEC"; trig p-t8 >/dev/null
ffw_pool_tick p-t8 "$(iso_ago 4)" '[["FX-2","spawned"]]'; trig p-t8 >/dev/null
eq "T8 absent on tick 3: FX-1 dropped" "$(skips p-t8)" '{}'
ffw_pool_tick p-t8 "$(iso_ago 2)" "$DEC"
eq "T8 skipped again: none" "$(trig p-t8)" none
eq "T8 the count restarted at 1" "$(skips p-t8)" '{"FX-1":1}'
ffw_pool_tick p-rt2 "$(iso_ago 2)" '[["FX-9","spawn_cap"]]'
trig p-rt2 >/dev/null; S1=$(cat "$H0/state/flow-agent/p-rt2/skips.json")
trig p-rt2 >/dev/null; S2=$(cat "$H0/state/flow-agent/p-rt2/skips.json")
eq "RT2 the second tick on the same pool tick leaves skips.json as it was" "$S2" "$S1"
eq "RT2 the round trip: tick_at is the pool tick's" "$(jq -r '.tick_at' <<<"$S1")" "$(iso_ago 2)"

# T9 T10: the floor, the event, the own output.
ffw_underuse "$H0" p-t9 "$((NOW - 30 * 60))"; ffw_last_pass "$H0" p-t9 "$((NOW - 5 * 60))"
eq "T9 last-pass 5 min ago + under-use 30 min: none (floor)" "$(trig p-t9)" none
ffw_last_pass "$H0" p-t9 "$((NOW - 21 * 60))"
eq "T9 last-pass 21 min ago: the floor is past, underuse" "$(trig p-t9)" underuse
ffw_last_pass "$H0" p-t10 "$((NOW - 5 * 60))"
eq "T10 event:abc with last-pass 5 min ago: event" "$(trig p-t10 event:abc)" event
eq "T10 event:flow:x (the agent's own nudge): none" "$(trig p-t10 event:flow:x)" none
eq "T10 event:flow-agent-1 (the agent's own marker): none" "$(trig p-t10 event:flow-agent-1)" none
ffw_pool_tick p-t10b "$(iso_ago 2)" '[["FX-1","quota"]]'
trig p-t10b event:flow:x >/dev/null
eq "T10 own output: no skips bookkeeping either" "$(skips p-t10b)" ""

# K1: the knob env decides, not the literal.
ffw_underuse "$H0" p-k1 "$((NOW - 19 * 60))"
eq "K1 FLOW_AGENT_TRIGGER_MIN=10: 19 min is under-use" "$(FLOW_AGENT_TRIGGER_MIN=10 trig p-k1)" underuse
ffw_underuse "$H0" p-k1b "$((NOW - 30 * 60))"; ffw_last_pass "$H0" p-k1b "$((NOW - 30 * 60))"
eq "K1 FLOW_AGENT_TIMER_MIN=40: last-pass 30 min ago holds the floor" "$(FLOW_AGENT_TIMER_MIN=40 trig p-k1b)" none
ffw_pool_tick p-k1c "$(iso_ago 2)" '[["FX-1","other"]]'
eq "K1 FLOW_AGENT_SKIP_PASSES=1: one skip is enough" "$(FLOW_AGENT_SKIP_PASSES=1 trig p-k1c)" skips

# OBS: the shipped lane.
echo "OBS: lane"
proj p-obs; proj p-obs2
issues p-obs 1; issues p-obs2 1
ffw_underuse "$H0" p-obs "$((NOW - 21 * 60))"
run_lane "$H0" tick --project p-obs; RC=$?
eq "OBS tick rc" "$RC" 0
has "OBS under-use 21 min: tick runs a pass with trigger=underuse" ' tick p-obs mode=log trigger=underuse tickets=1 ' "$(cat "$H0/logs/flow-agent.log")"
ffw_underuse "$H0" p-obs2 "$((NOW - 19 * 60))"
: > "$FFW_WLOG"
run_lane "$H0" tick --project p-obs2
has "OBS under-use 19 min: trigger=none" ' tick p-obs2 trigger=none$' "$(cat "$H0/logs/flow-agent.log")"
eq "OBS under-use 19 min: 0 PUT /api/flow-agent/waiting" "$(grep -c '^PUT /api/flow-agent/waiting' "$FFW_WLOG")" 0
run_lane "$H0" tick --project p-obs
has "OBS a second tick inside the floor: trigger=none" ' tick p-obs trigger=none$' "$(tail -1 "$H0/logs/flow-agent.log")"

echo "CRON: registry and cron"
C="$REPO/cron/lanes/779-flow-agent.cron"
has "CRON the line runs tick behind the hub lease, timeout 540" '^\*/10 \* \* \* \* /root/harness/bin/hub-lease\.sh check && timeout 540 /root/harness/bin/flow-agent\.sh tick >> /root/harness/logs/flow-agent-cron\.log 2>&1$' "$(cat "$C")"
eq "CRON the line sits between two @hub-lanes markers" "$(grep -c '^# @hub-lanes$' "$C")" 2
R="$REPO/catalog/lanes.d/flow-agent.json"
eq "REG scope hub, cadence */10, flag lane-off-flow-agent, script bin/flow-agent.sh" \
  "$(jq -r '[.scope, .cadence, .switch.name, .script, .wired] | join("|")' "$R")" 'hub|*/10 * * * *|lane-off-flow-agent|bin/flow-agent.sh|true'
eq "REG the 12 settable knobs, one file each (LLM_LANE_ENABLED, LLM_RUNNER_ALLOWED, LLM_USD_CAP_DAY: BH-9958 diagnosis gate)" "$(jq -rs '[.[] | select(.settable != false) | .env] | sort | join(" ")' "$REPO/catalog/lanes.d/flow-agent.knobs.d/"*.json)" \
  'FLOW_AGENT_ACT_TIMEOUT_S FLOW_AGENT_MAX_ACTIONS_24H FLOW_AGENT_MAX_MESSAGES_TICK FLOW_AGENT_MAX_TICKETS FLOW_AGENT_QUEUE_PAGE FLOW_AGENT_SKIP_PASSES FLOW_AGENT_STALL_MIN FLOW_AGENT_TIMER_MIN FLOW_AGENT_TRIGGER_MIN LLM_LANE_ENABLED LLM_RUNNER_ALLOWED LLM_USD_CAP_DAY'
eq "REG the other entries are not settable (state and identity, not knobs)" "$(jq -rs '[.[] | select(.settable == false) | .env] | sort | join(" ")' "$REPO/catalog/lanes.d/flow-agent.knobs.d/"*.json)" 'BOX_NAME FA_BOARD_TRUNCATED FA_COLLECT_WHY FA_TRUNCATED'
fas_end flow-agent-trigger
