#!/bin/bash
# bin/staff.sh — BH-5561 (BH-5556.4): the generic staff heartbeat. One script
# runs every staff agent on the roster (worker/jobs/schema.d/0010: staff_agents);
# what makes an agent different is its soul (prompts/staff/<name>-soul.md), its
# collector (bin/staff/<name>-collect.sh) and its roster row.
#
#   staff.sh tick <agent>   one heartbeat for one agent
#   staff.sh tick-all       the hub cron line: one tick per active agent, each
#                           in its own process, one after the other
#
# TICK, in this order:
#   1. <agent> must match ^[a-z][a-z0-9-]{1,39}$ (else rc 2). The tick runs
#      under timeout 600 (D21).
#   2. KILL, before any read: staff-off-all, staff-kill-all, then
#      staff-off-<agent>, staff-kill-<agent> (flag_active: the pause_flags row
#      decides, the file when there is no row). The console's /staff kill
#      switch writes the staff-kill-* rows. Set = one `killed by <flag>` line
#      in logs/staff.log, exit 0. No roster read, collector, claim, model call
#      or gh call comes before this.
#   3. lane_gate_or_exit / lane_env_apply staff; STAFF_ENABLED=0 exits; flock -n
#      locks/staff-<agent>.lock (held = skip, never wait).
#   4. GET /api/staff/agent?name=<agent>. Unreadable or not active: exit 0.
#   5. The soul must pass the agent-core parser (bin/staff-core.mjs soul). A
#      soul that fails is one log line and one warn beat (id staff-soul-<agent>).
#  5a. CHAT (BH-6823): POST /api/staff/chat/take claims at most
#      STAFF_CHAT_MAX_NOTES operator notes for this tick (tick_key). A failed
#      take is one log line and the tick goes on: chat never blocks findings.
#      Taken notes go in the prompt as `## Messages`, with the agent's last
#      log lines as `## Last ticks`, and ride the SAME model call as the
#      findings: notes alone open the call (no collector, a failed collector
#      or 0 items), nothing new and no note is still 0 calls. After rc 0 a
#      note with a `replies` entry is settled with its reply (dashes folded),
#      one without is unanswered (billed, terminal); POST
#      /api/staff/chat/settle. Every other exit releases the taken notes
#      (EXIT trap, before the tick record).
#   6. COLLECT: bin/staff/<agent>-collect.sh prints JSONL, one item per line:
#      {"item":…, "title":…, "source":{"kind","url","labels"[,"filedBy"]},
#      "observedAt":…[, "class":…][, "severity":…]}. Absent = 0 items, silent. rc != 0 =
#      unreadable, nothing claimed. A malformed line is counted and skipped; a
#      line with a staff:* label is dropped (output is never input). At most
#      STAFF_MAX_ITEMS lines are claimed; the rest come back next tick
#      (logged deferred=<n>). The collector runs with STAFF_COLLECT_COMPLETE
#      set to a marker path (removed before the run). A collector writes the
#      marker ONLY when its read was whole: every source read, nothing skipped.
#      No marker = this tick clears nothing (step 7a).
#   7. CLAIM each line (POST /api/staff/findings/claim) BEFORE any spend, with
#      its class (.class, else .source.kind): an approved family suppression
#      matches on it. New =
#      200. Our own row still `claimed` = PENDING. Another agent's claim,
#      suppressed or staff_filed = dropped. agent_not_active stops the tick.
#      The claim carries the line's optional .severity (null when absent).
#  7a. SWEEP (BH-9395), before any model call: POST /api/staff/findings/sweep
#      {agent, tick_key, keep} with every fingerprint the claims answered (new,
#      pending, another agent's, suppressed, staff_filed). The worker clears
#      this agent's open findings that are not in keep (state off, cleared).
#      It runs ONLY when the collector exists, ran with rc 0 and wrote the
#      marker, no line was malformed or deferred, and every claim answered
#      200 or a known 409 with a fingerprint and no state "unrecorded". A
#      failed sweep is one log line and the tick goes on. The summary line
#      carries cleared=<n> (the worker's answer) or sweep=<why it did not run>.
#   8. PENDING with state/staff/<agent>/acted/<fp>.json: the act already
#      happened and only the record was lost; the record is re-posted, nothing
#      else. PENDING with state/staff/<agent>/held/<fp>.json: the model already
#      decided `file a ticket` and GitHub refused the filing; only the filing
#      is retried (step 11), with no model call and no attempt count. PENDING
#      with neither joins the new set.
#   9. An item already at STAFF_MAX_ATTEMPTS model calls is recorded failed. If
#      nothing new is left the tick ends here, with 0 model calls.
#  10. Model route stage.staff-tick (model_routes; no route = no call, the
#      items stay claimed). ONE stage for every agent (the operator, 2026-10-12): the
#      agent rides as STAFF_AGENT and in AGENT_CALL_FP, never in the stage.
#      The attempt counters are written BEFORE the call. ONE agent-call, stage
#      staff-tick, project fleet, lane staff, budget STAFF_LLM_MAX_USD (as
#      AGENT_CALL_BUDGET_USD_STAFF_TICK). rc != 0: nothing recorded, retried next tick up to
#      the attempt cap. rc 0 with no parsable answer: billed and terminal,
#      every item recorded failed.
#  11. DECIDE per item with agent-core (bin/staff-core.mjs decide):
#      NEVER match = refused + ONE warn beat (id staff-never-<agent>-<fp12>);
#      refuse (automation, or the level above the cap) = one digest line in
#      logs/staff-digest.log; ask/allow on `file a ticket` = ONE ticket for
#      STAFF_FILE_REPO through the filer seam (bin/lib/trk-file.sh
#      trk_file_once: search the tracker by title first, create once), label
#      staff:<agent>, body marker <!-- staff-fp:<fp> --> (an open ticket with
#      the title and the marker is reused, never duplicated; a search that
#      does not answer files nothing, and a rate-limited one stops filing for
#      the rest of the tick); ask/allow on any other action = digest line,
#      verdict=unsupported. A filing the tracker refuses (search or create
#      failed) is HELD: the decision goes to
#      state/staff/<agent>/held/<fp>.json, and later ticks retry the filing
#      from it with no model call until it files. A GitHub outage never buys a
#      second model call and never ends as `failed`.
#      CONTRACT GATE (BH-9187), before every filing, held retries too: the
#      level row staff.<agent>.level (bin/lib/staff-contract.sh staff_level,
#      read once per tick after the roster row; no row, an outage or a bad
#      value is observe) must be file or act, and the filings today (acted
#      files with outcome `filed` in the UTC day) must be under
#      staff.<agent>.file_max_day (fallback 3). Else, for a new decision, one
#      digest line (verdict=level or verdict=file-cap), the item is recorded
#      digested and GitHub is not called. A HELD filing the gate stops stays
#      held: one log line `held filing <fp12> waits: contract <why>`, no
#      digest line, no state write; a later tick files it when the gate
#      allows. The summary line carries contract_level=<l>.
#      POLICY RE-CHECK (BH-10531), on a held filing the contract allows: decide
#      runs again on the CURRENT level, cap and NEVER list with the saved
#      action (no model call). refuse, or no saved action = one digest line
#      verdict=refuse, outcome digested, held file removed; allow files with
#      mode auto, ask with mode ask. No level or cap on the roster row, or a
#      decide that fails = one log line `held filing <fp12> waits: policy
#      unreadable`, and the file stays held.
#  12. The outcome goes to state/staff/<agent>/acted/<fp>.json first, then to
#      POST /api/staff/findings/record.
#  13. One summary line in logs/staff.log per tick that had work.
#  14. RECORD: every tick that got the lock posts one row at exit (EXIT trap)
#      to POST /api/staff/ticks: its phase (roster, soul, collect, claim,
#      model, act, done: where it stopped), the collector's rc and seconds,
#      agent-call's rc and the counts. agent-call runs with
#      COST_RUN_ID=staff-tick:<tick_key>, so its cost row carries that run_id.
#      A failed post is one line in logs/staff-ticks.log, never staff.log,
#      and never changes the exit code. A killed tick records nothing.
#      The EXIT trap runs chat_release (5a) first, then the tick record.
#
# OFF: STAFF_ENABLED=0, staff-off-all, staff-kill-all, staff-off-<agent>,
# staff-kill-<agent>. Filing only: staff.<agent>.level = observe (the seed);
# held filings then stay held until the level is file or act again.
# Registry: catalog/lanes.d/staff.json. Cron: cron/lanes/729-staff.cron.
# Note: docs/notes/2026-10-10-BH-5561-staff-heartbeat.md.
set -uo pipefail
H="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"
MODE="${1:-}"
AGENT="${2:-}"
NAME_RE='^[a-z][a-z0-9-]{1,39}$'
case "$MODE" in
  tick) [[ $AGENT =~ $NAME_RE ]] || { echo "staff: bad agent name '$AGENT'" >&2; exit 2; } ;;
  tick-all) ;;
  *) echo "usage: staff.sh tick <agent> | tick-all" >&2; exit 2 ;;
esac
if [ "$MODE" = tick ] && [ "${STAFF_TIMED:-}" != 1 ] && command -v timeout >/dev/null 2>&1; then
  STAFF_TIMED=1 exec timeout 600 bash "$0" "$@"
fi
. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$SELF/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }
# shellcheck disable=SC1091
{
  . "$H/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
  . "$SELF/jobs-client.sh" 2>/dev/null || true
  . "$SELF/lib/lane-model.sh" 2>/dev/null || true
  . "$SELF/lib/gh-rest.sh" 2>/dev/null || true
  . "$SELF/lib/gh-rest-list.sh" 2>/dev/null || true
  . "$SELF/lib/trk-file.sh" 2>/dev/null || true
  . "$SELF/lib/staff-contract.sh" 2>/dev/null || true
}
# The suite's seam. Sandbox only, and settable:false in the registry.
if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [ -n "${STAFF_FIXTURE:-}" ]; then
  # shellcheck disable=SC1090
  . "$STAFF_FIXTURE"
fi
command -v _jobs_req >/dev/null 2>&1 && command -v _jobs_req_file >/dev/null 2>&1 \
  && command -v flag_active >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 \
  || { echo "staff: jobs-client (_jobs_req, flag_active) or jq missing" >&2; exit 1; }

mkdir -p "$H/logs" "$H/locks" 2>/dev/null
LOG="$H/logs/staff.log"
DIGEST="$H/logs/staff-digest.log"
nowiso() { date -u +%Y-%m-%dT%H:%M:%SZ; }
log() { printf '%s agent=%s %s\n' "$(nowiso)" "${AGENT:-all}" "$*" >> "$LOG"; }

# ═════ KILL: the first thing either mode does ════════════════════════════════
if flag_active staff-off-all; then log "killed by staff-off-all"; exit 0; fi
if flag_active staff-kill-all; then log "killed by staff-kill-all"; exit 0; fi

if [ "$MODE" = tick-all ]; then
  roster=$(_jobs_req GET /api/staff/agents) || { log "roster unreadable (GET /api/staff/agents); nothing ran"; exit 0; }
  names=$(jq -r '.agents[]? | select(.status == "active") | .name' <<<"$roster" 2>/dev/null) \
    || { log "roster unparsable; nothing ran"; exit 0; }
  for n in $names; do
    [[ $n =~ $NAME_RE ]] || { log "roster name '$n' is not a valid agent name; skipped"; continue; }
    bash "$0" tick "$n"
  done
  exit 0
fi

if flag_active "staff-off-$AGENT"; then log "killed by staff-off-$AGENT"; exit 0; fi
if flag_active "staff-kill-$AGENT"; then log "killed by staff-kill-$AGENT"; exit 0; fi

# ═════ gate, knobs, lock ═════════════════════════════════════════════════════
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit staff
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply staff

# knob_int <name> <value> <default> <min> <max>: out of range is one warn line
# and the default, never a silent clamp (D11).
knob_int() {
  local v=$2
  if [[ $v =~ ^[0-9]+$ ]] && [ "$((10#$v))" -ge "$4" ] && [ "$((10#$v))" -le "$5" ]; then
    printf '%s' "$((10#$v))"
  else
    log "warn: $1=$v is outside $4..$5; using the default $3"
    printf '%s' "$3"
  fi
}
[ "$(knob_int STAFF_ENABLED "${STAFF_ENABLED:-1}" 1 0 1)" = 0 ] && exit 0
MAX_ITEMS=$(knob_int STAFF_MAX_ITEMS "${STAFF_MAX_ITEMS:-20}" 20 1 100)
MAX_ATT=$(knob_int STAFF_MAX_ATTEMPTS "${STAFF_MAX_ATTEMPTS:-2}" 2 1 10)
COLLECT_T=$(knob_int STAFF_COLLECT_TIMEOUT_S "${STAFF_COLLECT_TIMEOUT_S:-120}" 120 10 600)
USD="${STAFF_LLM_MAX_USD:-0.60}"
if ! [[ $USD =~ ^[0-9]+(\.[0-9]+)?$ ]]; then log "warn: STAFF_LLM_MAX_USD=$USD is not a number; using the default 0.60"; USD=0.60; fi
# BH-4080: the harness repo's default lives in the deployment defaults home.
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$SELF/lib/deployment.sh}" || exit 1
REPO="${STAFF_FILE_REPO:-$HARNESS_REPO}"
if ! [[ $REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]]; then log "warn: STAFF_FILE_REPO=$REPO is not owner/repo; using $HARNESS_REPO"; REPO=$HARNESS_REPO; fi

exec 9>"$H/locks/staff-$AGENT.lock" || exit 0
flock -n 9 || exit 0

STATE="$H/state/staff/$AGENT"
mkdir -p "$STATE/acted" "$STATE/attempts" "$STATE/held" || { log "cannot create $STATE; nothing claimed"; exit 0; }
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/staff.XXXXXX") || { log "mktemp failed; nothing claimed"; exit 0; }
TICK_START=$(nowiso)
TICK_KEY="$AGENT-$(date -u +%Y%m%dt%H%M%Sz)-$$"
PHASE=roster
# tick_record: the tick's one row (step 14). Every counter is ${X:-0}, so an
# exit before the counters exist still posts a valid body.
tick_record() {
  local run=null rrc=0
  [ "${CALLS:-0}" -gt 0 ] && run="\"staff-tick:$TICK_KEY\""
  jq -n --arg k "$TICK_KEY" --arg a "$AGENT" --arg s "$TICK_START" --arg e "$(nowiso)" --arg p "$PHASE" \
    --argjson crc "${COLLECT_RC:-null}" --argjson cs "${COLLECT_S:-null}" --argjson mrc "${MODEL_RC:-null}" \
    --argjson col "${COLLECTED:-0}" --argjson nw "${NEWN:-0}" --argjson df "${DEFERRED:-0}" --argjson mc "${CALLS:-0}" \
    --argjson dg "${DIGESTED:-0}" --argjson fi "${FILED:-0}" --argjson rf "${REFUSED:-0}" --argjson un "${UNSUPPORTED:-0}" \
    --argjson fa "${FAILED:-0}" --argjson he "${HELD:-0}" --argjson run "$run" '
    {tick_key: $k, agent: $a, started_at: $s, ended_at: $e, phase: $p, collector_rc: $crc, collector_s: $cs,
     model_rc: $mrc, collected: $col, new_items: $nw, deferred: $df, model_calls: $mc, digested: $dg, filed: $fi,
     refused: $rf, unsupported: $un, failed: $fa, held: $he, cost_run_id: $run}' > "$TMPD/tick.json" 2>/dev/null || rrc=$?
  [ "$rrc" = 0 ] && { _jobs_req_file POST /api/staff/ticks "$TMPD/tick.json" >/dev/null 2>&1 || rrc=$?; }
  [ "$rrc" = 0 ] || printf '%s agent=%s tick %s record failed rc=%s\n' "$(nowiso)" "$AGENT" "$TICK_KEY" "$rrc" \
    >> "$H/logs/staff-ticks.log" 2>/dev/null
  return 0
}
# >>> staff chat release
# chat_release: taken notes that were not settled go back to pending (one
# settle with `release`). A failed release is one log line; the worker's take
# lease returns them.
chat_release() {
  [ "${NOTES_N:-0}" -gt 0 ] && [ "${CHAT_SETTLED:-0}" = 0 ] || return 0
  local rrc=0
  jq -n --arg a "$AGENT" --arg k "$TICK_KEY" --slurpfile n "$TMPD/notes" \
    '{agent: $a, tick_key: $k, replies: [], unanswered: [], release: [$n[].id]}' > "$TMPD/release.json" 2>/dev/null || rrc=$?
  [ "$rrc" = 0 ] && { _jobs_req_file POST /api/staff/chat/settle "$TMPD/release.json" >/dev/null 2>&1 || rrc=$?; }
  [ "$rrc" = 0 ] || log "chat release failed (rc=$rrc); the take lease returns $NOTES_N note(s)"
  return 0
}
# <<< staff chat release
trap 'chat_release; tick_record; rm -rf "$TMPD"' EXIT

# ═════ roster row and soul ═══════════════════════════════════════════════════
row=$(_jobs_req GET "/api/staff/agent?name=$AGENT"); rc=$?
case "$rc" in
  0) ;;
  2) log "not on the staff roster (404); nothing ran"; exit 0 ;;
  *) log "roster row unreadable (rc=$rc); nothing ran"; exit 0 ;;
esac
STATUS=$(jq -r '.agent.status // ""' <<<"$row" 2>/dev/null)
LEVEL=$(jq -r '.agent.autonomy // ""' <<<"$row" 2>/dev/null)
CAP=$(jq -r '.agent.cap // ""' <<<"$row" 2>/dev/null)
SOUL=$(jq -r '.agent.soul // ""' <<<"$row" 2>/dev/null)
[ "$STATUS" = active ] || exit 0
# BH-9187: the contract level gates every filing (step 11). A missing lib is
# observe, so a half-synced bin/ never files.
CONTRACT_FB=0
if command -v staff_level >/dev/null 2>&1; then
  CONTRACT_LEVEL=$(staff_level "$AGENT") || CONTRACT_FB=1
else
  CONTRACT_LEVEL=observe; CONTRACT_FB=1
fi
NOW_E=$(date -u +%s)
[ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ ${STAFF_NOW:-} =~ ^[0-9]+$ ]] && NOW_E=$STAFF_NOW

PHASE=soul
command -v node >/dev/null 2>&1 || { log "node is not installed; the soul cannot be read; nothing ran"; exit 0; }
soul_fail() {
  log "soul $SOUL failed the agent-core parser: $1; nothing ran"
  "$H/bin/lane-alert.sh" --id "staff-soul-$AGENT" --severity warn staff \
    "$AGENT soul $SOUL failed the agent-core parser: $1" >/dev/null 2>&1 || true
  exit 0
}
case "$SOUL" in
  prompts/*.md) [[ $SOUL == *..* ]] && soul_fail "the path leaves the harness" ;;
  *) soul_fail "the roster names no soul under prompts/" ;;
esac
SJ=$(node "$SELF/staff-core.mjs" soul "$H/$SOUL" 2>/dev/null) || soul_fail "staff-core.mjs did not run"
[ "$(jq -r '.ok' <<<"$SJ" 2>/dev/null)" = true ] || soul_fail "$(jq -r '.errors | join("; ")' <<<"$SJ" 2>/dev/null)"
NEVER=$(jq -c '.never' <<<"$SJ")

# >>> staff chat take
NOTES_N=0; CHAT_SETTLED=0; REPLIED=0
: > "$TMPD/notes"
MAX_NOTES=$(knob_int STAFF_CHAT_MAX_NOTES "${STAFF_CHAT_MAX_NOTES:-5}" 5 1 20)
jq -n --arg a "$AGENT" --arg k "$TICK_KEY" --argjson l "$MAX_NOTES" '{agent: $a, tick_key: $k, limit: $l}' > "$TMPD/take.json"
take=$(_jobs_req_file POST /api/staff/chat/take "$TMPD/take.json"); rc=$?
if [ "$rc" != 0 ]; then
  log "chat take failed (rc=$rc); notes wait for the next tick"
elif ! jq -e '(.notes | type) == "array"' <<<"$take" >/dev/null 2>&1; then
  log "chat take failed (rc=0, unparsable answer); notes wait for the next tick"
else
  jq -c '.notes[] | objects | select((.id | type) == "number" and (.text | type) == "string") | {id, text, at}' \
    <<<"$take" > "$TMPD/notes" 2>/dev/null || : > "$TMPD/notes"
  NOTES_N=$(grep -c . "$TMPD/notes")
  nf=$(jq -r '.failed | if type == "array" then length else 0 end' <<<"$take" 2>/dev/null)
  [ "${nf:-0}" -gt 0 ] 2>/dev/null && log "chat: $nf note(s) failed after the attempt cap"
fi
if [ "$NOTES_N" -gt 0 ]; then
  { grep -F "agent=$AGENT " "$LOG" 2>/dev/null | tail -n 10
    grep -F "agent=$AGENT " "$DIGEST" 2>/dev/null | tail -n 5; } | cut -c1-300 > "$TMPD/lastticks"
fi
# <<< staff chat take

# ═════ collect ═══════════════════════════════════════════════════════════════
PHASE=collect
COL="$H/bin/staff/$AGENT-collect.sh"
# >>> staff chat collect
# No collector, or a failed one, with notes taken: no item, the notes go on.
if [ ! -x "$COL" ]; then
  [ "$NOTES_N" -gt 0 ] || exit 0
  : > "$TMPD/raw"
else
crc=0
COLLECT_T0=$(date +%s)
rm -f "$TMPD/complete"
STAFF_COLLECT_COMPLETE="$TMPD/complete" STAFF_COLLECT_TIMEOUT_S="$COLLECT_T" timeout "$COLLECT_T" "$COL" > "$TMPD/raw" 2>/dev/null || crc=$?
COLLECT_RC=$crc; COLLECT_S=$(( $(date +%s) - COLLECT_T0 ))
if [ "$crc" != 0 ]; then log "collector rc=$crc; nothing claimed"; [ "$NOTES_N" -gt 0 ] || exit 0; : > "$TMPD/raw"; fi
fi
# <<< staff chat collect
# One classified line per input line: ok, staff (a staff:* label) or bad.
grep -v '^[[:space:]]*$' "$TMPD/raw" | jq -cR '
  (try fromjson catch null) as $o
  | if ($o | type) != "object" or $o.item == null then {k: "bad"}
    elif ([$o.source.labels[]? | strings | ascii_downcase | ltrimstr(" ") | startswith("staff:")] | any) then {k: "staff"}
    else {k: "ok", o: $o} end' > "$TMPD/class" 2>/dev/null
BADN=$(grep -c '"k":"bad"' "$TMPD/class")
STAFFN=$(grep -c '"k":"staff"' "$TMPD/class")
jq -c 'select(.k == "ok") | .o' "$TMPD/class" > "$TMPD/items"
TOTAL=$(grep -c . "$TMPD/items")
DEFERRED=0
[ "$TOTAL" -gt "$MAX_ITEMS" ] && DEFERRED=$((TOTAL - MAX_ITEMS))
[ "$BADN" -gt 0 ] && log "collector printed $BADN malformed line(s); skipped"
[ "$STAFFN" -gt 0 ] && log "dropped $STAFFN staff-filed item(s) before the claim"

# ═════ claim ═════════════════════════════════════════════════════════════════
PHASE=claim
COLLECTED=0; NEWN=0; PENDN=0; REPLAYED=0; CALLS=0
CLEARED=0; CLAIMFAIL=0; SWEEP_NOTE="sweep=not-run"
DIGESTED=0; FILED=0; REFUSED=0; UNSUPPORTED=0; FAILED=0; HELD=0
# A tick that claimed nothing of its own writes no line.
summary() {
  [ $((NEWN + PENDN + DEFERRED + BADN + NOTES_N + CLEARED)) -gt 0 ] || return 0
  log "level=$LEVEL collected=$COLLECTED new=$NEWN pending=$PENDN replayed=$REPLAYED deferred=$DEFERRED model_calls=$CALLS digested=$DIGESTED filed=$FILED refused=$REFUSED unsupported=$UNSUPPORTED failed=$FAILED held=$HELD contract_level=$CONTRACT_LEVEL$([ "$CONTRACT_FB" = 1 ] && printf ' contract_level_fallback=1') $SWEEP_NOTE notes=$NOTES_N replied=$REPLIED"
}
: > "$TMPD/new"
: > "$TMPD/keep"
while IFS= read -r line; do
  COLLECTED=$((COLLECTED+1))
  jq -c --arg a "$AGENT" '{agent: $a, item, title, source, observedAt, class: (.class // .source.kind), severity: (.severity // null)}' <<<"$line" > "$TMPD/claim.json"
  resp=$(_jobs_req_file POST /api/staff/findings/claim "$TMPD/claim.json"); rc=$?
  fp=$(jq -r '.fingerprint // ""' <<<"$resp" 2>/dev/null)
  state=""
  known=0
  case "$rc" in
    0) state=new; known=1 ;;
    9)
      case "$(jq -r '.error // ""' <<<"$resp" 2>/dev/null)" in
        already_claimed)
          known=1
          [ "$(jq -r '"\(.finding.agent)/\(.finding.status)"' <<<"$resp" 2>/dev/null)" = "$AGENT/claimed" ] && state=pending ;;
        suppressed|staff_filed) known=1 ;;
        agent_not_active) log "the claim says the agent is not active; tick stopped, claimed items stay claimed"; summary; exit 0 ;;
        *) log "claim answered 409 $(head -c 200 <<<"$resp"); skipped" ;;
      esac ;;
    *) log "claim failed (rc=$rc); the item comes back next tick" ;;
  esac
  # 7a: a known answer with a fingerprint and a recorded state is kept;
  # anything else means this tick cannot tell present from absent.
  if [ "$known" = 1 ] && [[ $fp =~ ^[0-9a-f]{64}$ ]] \
     && [ "$(jq -r '.state == "unrecorded"' <<<"$resp" 2>/dev/null)" = false ]; then
    printf '%s\n' "$fp" >> "$TMPD/keep"
  else
    CLAIMFAIL=$((CLAIMFAIL+1))
  fi
  [ -n "$state" ] || continue
  [[ $fp =~ ^[0-9a-f]{64}$ ]] || { log "claim answered no fingerprint; skipped"; continue; }
  if [ "$state" = pending ]; then
    PENDN=$((PENDN+1))
    if [ -f "$STATE/acted/$fp.json" ]; then
      jq -c --arg a "$AGENT" --arg f "$fp" '{agent: $a, fingerprint: $f} + .' "$STATE/acted/$fp.json" > "$TMPD/rec.json"
      _jobs_req_file POST /api/staff/findings/record "$TMPD/rec.json" >/dev/null \
        && REPLAYED=$((REPLAYED+1)) || log "record replay ${fp:0:12} failed (rc=$?)"
      continue
    fi
    # A decided filing GitHub refused: retry the filing only, no model call.
    if [ -s "$STATE/held/$fp.json" ]; then printf '%s\n' "$fp" >> "$TMPD/held"; continue; fi
  else
    NEWN=$((NEWN+1))
  fi
  jq -c --arg f "$fp" '{fingerprint: $f, title, class: (.class // .source.kind), source, item}' <<<"$line" >> "$TMPD/new"
done < <(head -n "$MAX_ITEMS" "$TMPD/items")

# ═════ 7a. sweep: clear what a whole read did not see (BH-9395) ═════════════
SWEEP_WHY=""
if [ ! -x "$COL" ]; then SWEEP_WHY=no-collector
elif [ "${COLLECT_RC:-1}" != 0 ]; then SWEEP_WHY=collector-rc
elif [ ! -e "$TMPD/complete" ]; then SWEEP_WHY=no-marker
elif [ "$BADN" -gt 0 ]; then SWEEP_WHY=malformed
elif [ "$DEFERRED" -gt 0 ]; then SWEEP_WHY=deferred
elif [ "$CLAIMFAIL" -gt 0 ]; then SWEEP_WHY=claim-failed
fi
if [ -n "$SWEEP_WHY" ]; then
  SWEEP_NOTE="sweep=skipped($SWEEP_WHY)"
else
  jq -n --arg a "$AGENT" --arg k "$TICK_KEY" --rawfile f "$TMPD/keep" \
    '{agent: $a, tick_key: $k, keep: ($f | split("\n") | map(select(. != "")) | unique)}' > "$TMPD/sweep.json"
  sresp=$(_jobs_req_file POST /api/staff/findings/sweep "$TMPD/sweep.json"); rc=$?
  sn=$(jq -r '.cleared | numbers' <<<"$sresp" 2>/dev/null)
  if [ "$rc" = 0 ] && [[ $sn =~ ^[0-9]+$ ]]; then
    CLEARED=$sn; SWEEP_NOTE="cleared=$CLEARED"
  else
    log "sweep failed (rc=$rc); nothing cleared this tick"; SWEEP_NOTE="sweep=failed"
  fi
fi

# finish <fp> <outcome> <class> <recommendation> [ticket_url mode]: the acted
# file first, then the record. A lost record replays from the acted file.
finish() {
  local fp=$1
  jq -cn --arg o "$2" --arg c "$3" --arg r "$4" --arg u "${5:-}" --arg m "${6:-}" '
    {outcome: $o, class: $c[0:200], recommendation: $r[0:500]}
    + (if $u == "" then {} else {ticket_url: $u, mode: $m} end)' > "$STATE/acted/$fp.json" \
    || { log "cannot write the acted file for ${fp:0:12}; not recorded"; return 1; }
  jq -c --arg a "$AGENT" --arg f "$fp" '{agent: $a, fingerprint: $f} + .' "$STATE/acted/$fp.json" > "$TMPD/rec.json"
  _jobs_req_file POST /api/staff/findings/record "$TMPD/rec.json" >/dev/null \
    || log "record ${fp:0:12} $2 failed (rc=$?); the next tick re-posts it"
}

# ═════ act helpers ═════════════════════════════════════════════════════════════
LISTED=0
digest() { # digest <verdict> <action> <fp> <title> <url>
  printf '%s agent=%s level=%s verdict=%s action="%s" fp=%s title="%s" url=%s\n' "$(nowiso)" "$AGENT" "$LEVEL" \
    "$1" "$(tr -d '"\n' <<<"$2")" "${3:0:12}" "$(tr -d '"\n' <<<"$4")" "$5" >> "$DIGEST"
}
# file_issue <row json> -> ISSUE_URL; rc 1 = nothing filed. Called in this
# shell, never in a $( ), so LISTED (the per-tick rate-limit stop) is kept:
# 0 = file, 2 = the tracker search was rate-limited this tick, file nothing.
file_issue() {
  local r=$1 fp title grc=0 out line lm
  ISSUE_URL=""
  [ "$LISTED" = 2 ] && return 1
  fp=$(jq -r .fingerprint <<<"$r")
  command -v trk_file_once >/dev/null 2>&1 \
    || { log "ticket file for ${fp:0:12} failed: bin/lib/trk-file.sh not loaded; the finding stays claimed"; return 1; }
  { jq -r .body <<<"$r"; printf '\nSource: %s\n\n<!-- staff-fp:%s -->\n' "$(jq -r .url <<<"$r")" "$fp"; } \
    | sed 's/—/-/g' > "$TMPD/issue-body"
  title=$(jq -r '.title[0:80]' <<<"$r" | sed 's/—/-/g')
  printf '%s\n' "$title" > "$TMPD/issue-title"
  trk_file_once "$REPO" "$title" "$TMPD/issue-title" "$TMPD/issue-body" \
    --marker "<!-- staff-fp:$fp -->" --label "staff:$AGENT" > "$TMPD/filed.json" 2> "$TMPD/filed.err" || grc=$?
  line=$(grep -m1 '^trk-file:' "$TMPD/filed.err" 2>/dev/null)
  if [ "$grc" = 75 ]; then
    LISTED=2; log "ticket search rate-limited; nothing filed this tick (${fp:0:12} stays claimed)"
    return 1
  fi
  if [ "$grc" != 0 ]; then
    log "ticket file for ${fp:0:12} failed (rc=$grc${line:+: $line}); the finding stays claimed"
    return 1
  fi
  out=$(cat "$TMPD/filed.json")
  ISSUE_URL=$(jq -r '.url // .key // empty' <<<"$out" 2>/dev/null)
  if [ -z "$ISSUE_URL" ]; then
    log "ticket file for ${fp:0:12} answered no url or key; the finding stays claimed"
    return 1
  fi
  lm=$(jq -r '(.labelsMissing // []) | join(",")' <<<"$out" 2>/dev/null)
  [ -n "$lm" ] && log "ticket $ISSUE_URL is missing label(s) $lm; filed anyway"
  return 0
}
# hold <fp> <row json> <mode> <class> <title>: GitHub refused a decided
# filing. The decision is kept, so a later tick files it with no model call.
hold() {
  jq -cn --argjson r "$2" --arg m "$3" --arg c "$4" --arg t "$5" '{row: $r, mode: $m, class: $c, ftitle: $t}' \
    > "$STATE/held/$1.json.tmp" 2>/dev/null && mv -f "$STATE/held/$1.json.tmp" "$STATE/held/$1.json" \
    || log "cannot write the held filing for ${1:0:12}; the next tick asks the model again"
  HELD=$((HELD+1))
}
# unhold <fp>: remove the held filing of <fp>. It is the one place that
# deletes a held file (filed, digested, or unreadable).
unhold() { rm -f "$STATE/held/$1.json"; }

# contract_allows (BH-9187): rc 0 = the filing may go. rc 1 = it may not, and
# CONTRACT_REFUSAL says why: `level` when the level is not file or act,
# `file-cap` when FILE_MAX_DAY filings are already in today's acted files.
# A check only: no output, no state write. The count is read once, then kept
# by this tick. Call it in this shell, never in a $( ).
FILED_TODAY=""
CONTRACT_REFUSAL=""
contract_allows() {
  CONTRACT_REFUSAL=""
  case "$CONTRACT_LEVEL" in
    file|act) ;;
    *) CONTRACT_REFUSAL=level; return 1 ;;
  esac
  if [ -z "$FILED_TODAY" ]; then
    # Row staff.<agent>.file_max_day (seeded 3); 3 is its fallback.
    FILE_MAX_DAY=$(staff_knob "$AGENT" file_max_day 3)
    FILED_TODAY=$(staff_filed_today "$STATE" "$NOW_E")
    if ! [[ $FILED_TODAY =~ ^[0-9]+$ ]]; then
      log "filings today unreadable; the day cap $FILE_MAX_DAY counts as reached"; FILED_TODAY=$FILE_MAX_DAY
    fi
  fi
  if [ "$FILED_TODAY" -ge "$FILE_MAX_DAY" ]; then CONTRACT_REFUSAL=file-cap; return 1; fi
  return 0
}
# contract_gate <fp> <action> <title> <url>: contract_allows, plus one digest
# line (verdict=level or verdict=file-cap) on a refusal. The act loop uses it.
contract_gate() {
  contract_allows && return 0
  digest "$CONTRACT_REFUSAL" "$2" "$1" "$3" "$4"
  return 1
}

# ═════ held filings: the filing again, never the model ═════════════════════
: >> "$TMPD/held"
while IFS= read -r fp; do
  hf="$STATE/held/$fp.json"
  r=$(jq -c '.row // empty' "$hf" 2>/dev/null)
  if [ -z "$r" ]; then log "held filing ${fp:0:12} unreadable; removed, the next tick asks the model"; unhold "$fp"; continue; fi
  # BH-9187: a held filing the contract stops STAYS held. No digest line, no
  # acted file, no GitHub call: the held file is the record, and a later tick
  # files it when the level is file or act and the day cap has room.
  if ! contract_allows; then
    log "held filing ${fp:0:12} waits: contract $CONTRACT_REFUSAL"
    HELD=$((HELD+1)); continue
  fi
  # BH-10531: the policy may have changed since the hold (NEVER list, level,
  # cap). Re-run decide on the CURRENT policy, with no model call. A missing
  # action or `refuse` is digested; allow files as auto, ask as ask. A policy
  # that cannot be read keeps the file held.
  haction=$(jq -r '.action // "" | strings' <<<"$r")
  hverdict=refuse
  if [ -n "$haction" ]; then
    hverdict=""
    if [ -n "$LEVEL" ] && [ -n "$CAP" ]; then
      hverdict=$(jq -cn --arg l "$LEVEL" --arg c "$CAP" --argjson n "$NEVER" --argjson r "$r" \
        '{level: $l, cap: $c, never: $n, decisions: [{fingerprint: $r.fingerprint, action: $r.action}]}' \
        | node "$SELF/staff-core.mjs" decide 2>/dev/null \
        | jq -r '.items[0].verdict // "" | select(. == "allow" or . == "ask" or . == "refuse")' 2>/dev/null)
    fi
    if [ -z "$hverdict" ]; then
      log "held filing ${fp:0:12} waits: policy unreadable (level=$LEVEL cap=$CAP, or decide failed)"
      HELD=$((HELD+1)); continue
    fi
  fi
  if [ "$hverdict" = refuse ]; then
    digest refuse "$haction" "$fp" "$(jq -r .ftitle "$hf")" "$(jq -r '.url // ""' <<<"$r")"
    finish "$fp" digested "$(jq -r .class "$hf")" "$(jq -r .ftitle "$hf")" && unhold "$fp"
    DIGESTED=$((DIGESTED+1))
    continue
  fi
  [ "$hverdict" = allow ] && hmode=auto || hmode=ask
  if file_issue "$r"; then
    finish "$fp" filed "$(jq -r .class "$hf")" "$(jq -r .ftitle "$hf")" "$ISSUE_URL" "$hmode" && unhold "$fp"
    FILED=$((FILED+1)); FILED_TODAY=$((FILED_TODAY+1))
  else
    HELD=$((HELD+1))
  fi
done < "$TMPD/held"

# ═════ the attempt cap ═══════════════════════════════════════════════════════
: > "$TMPD/todo"
while IFS= read -r it; do
  fp=$(jq -r .fingerprint <<<"$it")
  att=$(cat "$STATE/attempts/$fp" 2>/dev/null); [[ $att =~ ^[0-9]+$ ]] || att=0
  if [ "$att" -ge "$MAX_ATT" ]; then
    log "finding ${fp:0:12} reached $att model attempts; recorded failed"
    finish "$fp" failed "$(jq -r .class <<<"$it")" "$(jq -r .title <<<"$it")"
    FAILED=$((FAILED+1))
  else
    printf '%s\n' "$it" >> "$TMPD/todo"
  fi
done < "$TMPD/new"

TODO=$(grep -c . "$TMPD/todo")
# Nothing left for the model, and no operator note, is a normal end.
[ "$TODO" -gt 0 ] || [ "$NOTES_N" -gt 0 ] || { PHASE=done; summary; exit 0; }

# ═════ one model turn ════════════════════════════════════════════════════════
PHASE=model
# One literal stage for every agent (stage-route-seed, lane-stage-ratchet): the
# agent rides as STAFF_AGENT and in AGENT_CALL_FP, never in the stage name.
STAGE=staff-tick
model=$(lane_role_model "stage.$STAGE" 2>/dev/null); rc=$?
if [ "$rc" != 0 ] || [ -z "$model" ]; then
  log "no model route stage.$STAGE (rc=$rc); nothing guessed; $TODO item(s) stay claimed"
  summary; exit 0
fi
while IFS= read -r fp; do
  att=$(cat "$STATE/attempts/$fp" 2>/dev/null); [[ $att =~ ^[0-9]+$ ]] || att=0
  printf '%s\n' "$((att+1))" > "$STATE/attempts/$fp" \
    || { log "cannot write the attempt for ${fp:0:12}; no model call"; summary; exit 0; }
done < <(jq -r .fingerprint "$TMPD/todo")
pf="$TMPD/prompt.md"; raw="$TMPD/answer"
{ cat "$H/$SOUL"; printf '\n\n'; cat "$H/catalog/prompts/staff-tick.md" 2>/dev/null
  # >>> staff chat prompt
  if [ "$NOTES_N" -gt 0 ]; then
    printf '\n## Messages\n'; jq -sc '.' "$TMPD/notes"
    printf '\n## Last ticks\n'; cat "$TMPD/lastticks" 2>/dev/null
  fi
  # <<< staff chat prompt
  printf '\n## Items\n'
  jq -sc '.' "$TMPD/todo"; } > "$pf"
callfp=$({ jq -r .fingerprint "$TMPD/todo"; jq -r '"note:\(.id)"' "$TMPD/notes"; } | sort | sha256sum | cut -c1-64)
# agent-call's _budget_for reads AGENT_CALL_BUDGET_USD_<STAGE>: STAFF_TICK.
# AGENT_CALL_NO_TOOLS=1 (BH-10531): the tick reads text and answers JSON; it
# gets no tool, no MCP server and no settings source.
env AGENT_CALL_NO_TOOLS=1 AGENT_CALL_LANE=staff STAFF_AGENT="$AGENT" AGENT_CALL_FP="staff:$AGENT:$callfp" AGENT_CALL_BUDGET_USD_STAFF_TICK="$USD" \
  COST_RUN_ID="staff-tick:$TICK_KEY" "$H/bin/agent-call.sh" staff-tick fleet "$model" 300 "$raw" "@$pf" >/dev/null 2>&1
rc=$?
CALLS=1; MODEL_RC=$rc
if [ "$rc" != 0 ]; then
  log "agent-call rc=$rc; $TODO item(s) stay claimed and retry up to $MAX_ATT attempts"
  summary; exit 0
fi
sed '/^[[:space:]]*```/d' "$raw" 2>/dev/null | awk '!p && index($0,"{"){ $0=substr($0,index($0,"{")); p=1 } p' \
  | jq -cn 'first(inputs) | select(type == "object")' > "$TMPD/answer.json" 2>/dev/null
dec=$(jq -c 'select((.decisions | type) == "array") | .decisions' "$TMPD/answer.json" 2>/dev/null)
# >>> staff chat settle
# A note with a non-empty reply is answered; one without is unanswered (billed
# and terminal). Em and en dashes fold to ", ", whitespace folds, 4000 chars.
if [ "$NOTES_N" -gt 0 ]; then
  jq -n --arg a "$AGENT" --arg k "$TICK_KEY" --slurpfile n "$TMPD/notes" --slurpfile ans "$TMPD/answer.json" '
    ($ans[0].replies // [] | if type == "array" then [.[] | objects] else [] end) as $r
    | [$n[] | . as $x
       | {id: $x.id, text: ([$r[] | select((.id | tostring) == ($x.id | tostring)) | .text | strings
           | gsub("\\s*[\u2014\u2013]\\s*"; ", ") | gsub("\\s+"; " ") | ltrimstr(" ") | rtrimstr(" ") | .[0:4000]
           | select(. != "")] | .[0])}] as $all
    | {agent: $a, tick_key: $k, replies: [$all[] | select(.text != null)],
       unanswered: [$all[] | select(.text == null) | .id], release: []}' > "$TMPD/settle.json" 2>/dev/null
  settled=$(_jobs_req_file POST /api/staff/chat/settle "$TMPD/settle.json"); rc=$?
  if [ "$rc" = 0 ]; then
    CHAT_SETTLED=1
    REPLIED=$(jq -r '.replied | numbers' <<<"$settled" 2>/dev/null); [[ $REPLIED =~ ^[0-9]+$ ]] || REPLIED=0
  else
    log "chat settle failed (rc=$rc); $NOTES_N note(s) are released"
  fi
fi
[ "$TODO" -gt 0 ] || { PHASE=done; summary; exit 0; }
# <<< staff chat settle
if [ -z "$dec" ]; then
  log "agent-call answered rc 0 with no parsable decisions (model_empty); $TODO item(s) recorded failed"
  while IFS= read -r it; do
    finish "$(jq -r .fingerprint <<<"$it")" failed "$(jq -r .class <<<"$it")" "$(jq -r .title <<<"$it")"
    FAILED=$((FAILED+1))
  done < "$TMPD/todo"
  summary; exit 0
fi
ignored=$(jq -n --argjson d "$dec" --slurpfile t "$TMPD/todo" \
  '[$d[] | objects | .fingerprint] - [$t[].fingerprint] | length')
[ "${ignored:-0}" -gt 0 ] && log "the answer had $ignored decision(s) for unknown fingerprints; ignored"
# One row per item: its decision (action `none` when the answer skipped it).
jq -c --argjson d "$dec" '. as $i
  | ([$d[] | objects | select(.fingerprint == $i.fingerprint)] | .[0] // {}) as $x
  | {fingerprint, class, ftitle: .title, url: (.source.url // ""),
     action: (if ($x.action | type) == "string" then $x.action else "none" end),
     title: (if ($x.title | type) == "string" and $x.title != "" then $x.title else .title end),
     body: (if ($x.body | type) == "string" then $x.body else "" end)}' "$TMPD/todo" > "$TMPD/rows"
jq -sc --arg l "$LEVEL" --arg c "$CAP" --argjson n "$NEVER" \
  '{level: $l, cap: $c, never: $n, decisions: [.[] | {fingerprint, action}]}' "$TMPD/rows" \
  | node "$SELF/staff-core.mjs" decide > "$TMPD/verdicts" 2>/dev/null \
  || { log "staff-core.mjs decide failed; $TODO item(s) stay claimed"; summary; exit 0; }

# ═════ act ═══════════════════════════════════════════════════════════════════
PHASE=act
while IFS= read -r r; do
  fp=$(jq -r .fingerprint <<<"$r")
  v=$(jq -c --arg f "$fp" '[.items[] | select(.fingerprint == $f)][0] // {}' "$TMPD/verdicts")
  verdict=$(jq -r '.verdict // "refuse"' <<<"$v")
  action=$(jq -r .action <<<"$r"); ftitle=$(jq -r .ftitle <<<"$r"); class=$(jq -r .class <<<"$r")
  if [ "$(jq -r '.never // false' <<<"$v")" = true ]; then
    "$H/bin/lane-alert.sh" --id "staff-never-$AGENT-${fp:0:12}" --severity warn staff \
      "$AGENT proposed \"$action\" for \"$ftitle\". It is on the NEVER list. I refused it. Finding ${fp:0:12}." >/dev/null 2>&1 || true
    finish "$fp" refused "$class" "$ftitle"; REFUSED=$((REFUSED+1))
  elif [ "$verdict" = refuse ]; then
    digest refuse "$action" "$fp" "$ftitle" "$(jq -r .url <<<"$r")"
    finish "$fp" digested "$class" "$ftitle"; DIGESTED=$((DIGESTED+1))
  elif [ "$(jq -r '.executable // false' <<<"$v")" = true ]; then
    [ "$verdict" = allow ] && mode=auto || mode=ask
    if ! contract_gate "$fp" "$action" "$ftitle" "$(jq -r .url <<<"$r")"; then
      finish "$fp" digested "$class" "$ftitle"; DIGESTED=$((DIGESTED+1))
    elif file_issue "$r"; then
      finish "$fp" filed "$class" "$ftitle" "$ISSUE_URL" "$mode"; FILED=$((FILED+1)); FILED_TODAY=$((FILED_TODAY+1))
    else
      hold "$fp" "$r" "$mode" "$class" "$ftitle"
    fi
  else
    digest unsupported "$action" "$fp" "$ftitle" "$(jq -r .url <<<"$r")"
    finish "$fp" unsupported "$class" "$ftitle"; UNSUPPORTED=$((UNSUPPORTED+1))
  fi
done < "$TMPD/rows"
PHASE=done
summary
exit 0
