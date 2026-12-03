#!/bin/bash
# bin/unblock.sh — BH-7722 (UNB-0): the unblock lane (Tackler). A hub lane.
#
#   unblock.sh tick [--project <p>]   one tick; the cron line, every 10 min.
#                                     No --project: every fleet.conf project
#                                     whose mode is not off (unb_scope_projects,
#                                     bin/lib/unblock/scope.sh).
#
# ONE TICK, in this order (spec "One tick, in order"):
#   0. KILL, before any read of a collector, GitHub or the ledger:
#      staff-kill-all, staff-kill-tackler (flag_active: the pause_flags row,
#      else the file; the console's /staff kill switch), staff-off-tackler
#      (lane_switch, file: Archie's Overlooker pause). Then lane_gate_or_exit
#      unblock (flag lane-off-unblock) and lane_env_apply unblock. Then the
#      row unblock.enabled: 0 exits; no row runs. Each stop is one line in
#      logs/unblock.log and rc 0. Unreadable (an outage, BH-9556) is an error:
#      one line, ONE alert unblock-settings-unreachable (bin/lane-alert.sh),
#      rc 1, and no collector, GitHub or ledger call.
#   1. Per project: the lock is unb_scope_lock <p> (scope.sh: pl_lane_lock
#      unblock <p>, locks/unblock-<p>.lock; held = one line, the project is
#      skipped, never a wait). The mode is unb_scope_mode <p> (scope.sh, the
#      same grammar as act.sh): `shadow` or `act` runs; missing, `off`, any
#      other word or no settings cache is off: one `mode off` line and no
#      collector call.
#   2. COLLECT: ubc_collect (bin/lib/unblock/collect.sh) over
#      bin/lib/unblock/collectors/*.sh, at most UNBLOCK_MAX_RECORDS records.
#      Then ub_ticket_pr_enrich (bin/lib/unblock/ticket-pr.sh, BH-9446) gives
#      each ticket-subject record its open PR: pr, head, has_pr, pr_url,
#      pr_source (the jobs ledger's pr_url first, then one read by branch
#      ticket/<key>: the PR record, else GitHub, by the step below); unread =
#      has_pr null, named in unknown.
#      THE STEP (BH-10158): the settings row lane.unblock.gh_source (knob
#      GH_SOURCE, default shadow) is read ONCE per tick, after lane_env_apply,
#      by prr_step unblock (bin/lib/prr-shadow.sh) and exported as GH_SOURCE,
#      so every collector subshell and the PR resolve use one value. A bad
#      value is shadow plus one PRR_STEP line. off = GitHub only; shadow =
#      GitHub plus the PR record, one PRR_SHADOW line per difference in
#      logs/prr-shadow.log, the lane acts on GitHub; record = the PR record (a
#      miss reads GitHub) and the wake-gated answer cache state/unblock-prr/
#      (bin/lib/unblock/prr.sh). ubp_gc prunes that cache once per tick.
#      Then ubs_fold (bin/lib/unblock/seam-defect.sh, BH-8748) removes each
#      lane_defect record: one ALERT per project and reason per
#      UNBLOCK_SEAM_ALERT_WINDOW_H, no card. The tick line adds
#      `seam_defect=<n>` when n > 0, and records= no longer counts them.
#   3. RULES: ub_rules_eval, when bin/lib/unblock/rules.sh defines it, reads
#      the records (JSONL on stdin) and prints decisions (JSONL). Not defined
#      = `rules=unwired`, 0 decisions.
#      Then ubu_fold (bin/lib/unblock/unreadable.sh, BH-9446) holds each U12
#      escalation whose record has an unread GitHub input: no claim, no card,
#      one `wait inputs-unreadable <repo>` line per repo. After
#      UNBLOCK_UNREADABLE_CARD_AFTER_TICKS ticks in a row it adds ONE
#      escalation per repo (subject source:pr-inputs:<repo>). The tick line
#      adds `unreadable_wait=<n>` when n > 0.
#   4. Per decision, BEFORE the claim, the seam it needs must be loaded:
#      a judge question -> ubt_stage_judge; decision escalate -> ubt_stage_card;
#      decision act -> ub_act (bin/lib/unblock/act.sh); refuse -> none;
#      decision wait (BH-8766: the record is under its rule's own threshold,
#      match.wait in catalog/unblock-rules.d) -> no seam and NO claim: one
#      `wait <rule> <subject> [<head12>]: <under predicates>` line, and the
#      next tick reads the record again. The tick line adds `waited=<n>` when
#      n > 0.
#      Not loaded = one `deferred <seam>` line and NO claim (the key stays free
#      for the tick that has the seam). digest has no seam yet: deferred.
#   5. CLAIM: POST /api/unblock/decisions/claim (evidence through token_redact;
#      a record over 8000 bytes AFTER JSON encoding is cut, truncated:true). 409 = another tick owns the key: stop
#      for this decision, no further call. Any other failure: one line, stop
#      (nothing was spent).
#      A new claim on a record with lead_request_open true and
#      lead_request_id null logs one `lead-request-noid` line (BH-9446).
#      BH-11148: an act claim on a key whose row is a shadow `would` takes that
#      key one time (the jobs route keeps the shadow facts on the row). The 200
#      then has from_shadow:true, and the tick logs one line
#      `claim <key>: took the shadow key of row <id> (shadow would at <ts>)`,
#      then goes on as for any claim. Every other old row holds the key (409).
#   6. ROUTE (judge, card): lane_role_model <role> (unblock.judge,
#      stage.unblock). No route = RECORD no-route (the detail names the role),
#      0 model calls, and ONE bin/lane-alert.sh --severity warn --id
#      unblock-no-route-<role> per role per tick. Else the seam is called with
#      (decision JSON, model, claim mode) and prints {outcome, detail, model_calls,
#      cost_usd, card?}; anything else is RECORD failed.
#   7. ACT: ub_act in this shell, with act.sh's input shape; RECORD
#      UB_ACT_OUTCOME / UB_ACT_DETAIL, and UB_ACT_CARD as the row's card when
#      act.sh set one (ask: outcome escalated, BH-8736). rc 1 = RECORD failed
#      bad-input.
#   7b. PAGE (BH-8817), act mode only, whatever UNBLOCK_ACT says:
#      unblock_card_sweep (card.sh) pages the operator once for each card Archie
#      routed back (needs-operator) or left open past the settings row
#      unblock.archie_answer_max_min. The tick line adds `sweep_paged=<n>`
#      when n > 0. A card sent ROUTED_ARCHIE whose RECORD POST failed is in no
#      ledger row, so step 6/7 pages the operator for it direct
#      (unblock_card_page_direct) and the tick line adds `paged_direct=<n>`.
#   8. One summary line per project:
#      <UTC> tick <p> mode=<m> collectors=<n> unwired=<n> failed=<n>
#        records=<n> decisions=<n> claimed=<n> rows=<n> deferred=<n> wall=<s>s
#      and, when no collector is wired and no claim was new:
#      <UTC> tick <p> mode=<m> wall=<s>s 0 collectors, 0 rows
#      wall= (BH-11321) is the project's own seconds. The optional fields
#      (rules=, seam_defect=, waited=, ...) come after it.
#
# TIME LIMIT (BH-11321, slice C1 of BH-11148): one process per project, each
# with its own lock and its own limit.
#   The cron path (no UNBLOCK_TIMED, `timeout` on PATH) is a DISPATCHER. It
#   runs stage 0 once, reads the project list once, then starts one child per
#   project with mode shadow or act, in parallel:
#     UNBLOCK_TIMED=1 UNBLOCK_DISPATCHED=<mode> UNBLOCK_STEP_FILE=<tmp>/step-<p>
#     timeout -k <grace> <limit> bash bin/unblock.sh tick --project <p>
#   and waits for each. A slow project cannot take the time of another.
#   <limit> is UNBLOCK_PROJECT_TIMEOUT_S (row lane.unblock.unblock_project_timeout_s,
#   1..560, fallback 540); <grace> is UNBLOCK_PROJECT_KILL_GRACE_S (row
#   lane.unblock.unblock_project_kill_grace_s, 1..30, fallback 10). 560 + 30 <
#   600 s, the cron gap. A bad value is one warn line and the fallback.
#   A CHILD skips stage 0, keeps its parent's GH_SOURCE and mode, and writes
#   its step (lock, collect, pr-resolve, rules, unreadable-fold, decide <i>/<n>,
#   card-sweep, summary, done) to UNBLOCK_STEP_FILE. TERM = exit 143, so its
#   EXIT trap removes its temp dir.
#   A child that ends rc 124 or 137 (the limit) is one line:
#     <UTC> tick <p>: stopped by the time limit after <limit>s at <step>
#   After UNBLOCK_TIME_LIMIT_ALERT_AFTER (row
#   lane.unblock.unblock_time_limit_alert_after, 1..100, fallback 3) stopped
#   lines of <p> in a row in logs/unblock.log, ONE bin/lane-alert.sh --severity
#   warn --id unblock-time-limit-<p>. The first completed tick after a stopped
#   line resolves that id. The log is the only store.
#   UNBLOCK_TIMED=1 with no dispatched mode is the IN-PROCESS path (the
#   suites, and a host with no `timeout`): every project in sequence, no limit.
#
# THE SEAMS (S0 defines them; the families and stages wire to them):
#   ub_collect_<family> <project> <repo>  in collectors/<family>.sh -> JSONL
#     families: queue, review, infra, lifecycle (BH-8736: stuck tickets from
#     GET /api/lifecycle/stuck, subject_kind build, rules U14-*)
#   ub_rules_eval < records.jsonl         -> decisions JSONL, each:
#     {decision_key, project, repo, subject_kind, subject, pr?, head?,
#      stall_class, rule_id, cites[], class, decision, action:{name,args}|null,
#      judge:{...}|null, evidence:{...}}
#   ubt_stage_judge <decision-json> <model> <mode>  -> {outcome,detail,model_calls,cost_usd}
#     (it must call agent-call stage unblock-judge on route unblock.judge)
#   ubt_stage_card  <decision-json> <model> <mode>  -> the same, plus card
#     (bin/lib/unblock/card.sh; it calls agent-call stage unblock on route
#     stage.unblock, and only for the key in UBT_CLAIMED_KEY)
#   <mode> is the claim's mode (shadow, or act with UNBLOCK_ACT=1). After a
#   claim answered rc 0 the tick sets UBT_CLAIMED_KEY to that decision_key.
#   Both manifest rows: catalog/context-budgets.d/7722-unblock.json.
#   ub_act <record-json>                     bin/lib/unblock/act.sh (BH-7726)
#
# A tick that dies after a claim leaves the row `claimed`: visible in
# GET /api/unblock/decisions?outcome=claimed, and never spent twice (the key
# blocks a second claim).
#
# OFF: unblock.enabled=0, flags/lane-off-unblock, bin/harness-ctl.sh off
# unblock, staff-kill-tackler, staff-kill-all, flags/staff-off-tackler.
# Registry: catalog/lanes.d/unblock.json. Cron: cron/lanes/417-unblock.cron.
# Note: docs/notes/2026-10-22-BH-7722-unblock-contract.md.
# gh-rest: no-graphql
set -uo pipefail
H="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"
VERB="${1:-}"
[ "$VERB" = tick ] || { echo "usage: unblock.sh tick [--project <p>]" >&2; exit 2; }
shift
PROJECTS=""
while [ $# -gt 0 ]; do
  case "$1" in
    --project)
      [[ ${2:-} =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] || { echo "unblock: bad project '${2:-}'" >&2; exit 2; }
      PROJECTS="$2"; shift 2 ;;
    *) echo "usage: unblock.sh tick [--project <p>]" >&2; exit 2 ;;
  esac
done
# BH-11321: the run shape (see TIME LIMIT). UB_DISPATCH=1 is the cron path
# (the dispatcher); UB_CHILD=<mode> is one dispatched project; neither is the
# in-process path (UNBLOCK_TIMED=1 alone, or no `timeout` on PATH).
UB_DISPATCH=0 UB_CHILD=""
if [ "${UNBLOCK_TIMED:-}" = 1 ]; then
  if [ -n "$PROJECTS" ] && [[ ${UNBLOCK_DISPATCHED:-} =~ ^(shadow|act)$ ]]; then UB_CHILD=$UNBLOCK_DISPATCHED; fi
elif command -v timeout >/dev/null 2>&1; then
  UB_DISPATCH=1
fi
. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$SELF/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }
# shellcheck disable=SC1091
{
  . "$H/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
  . "$SELF/lib/lane-switch.sh" 2>/dev/null || true
  . "$SELF/jobs-client.sh" 2>/dev/null || true
  . "$SELF/lib/lane-model.sh" 2>/dev/null || true
  . "$SELF/lib/project-lanes.sh" 2>/dev/null || true
  . "$SELF/lib/token-redact.sh" 2>/dev/null || true
}
# shellcheck source=bin/lib/unblock/collect.sh
. "$SELF/lib/unblock/collect.sh" || { echo "unblock: bin/lib/unblock/collect.sh missing" >&2; exit 1; }
# shellcheck source=bin/lib/unblock/scope.sh
. "$SELF/lib/unblock/scope.sh" || { echo "unblock: bin/lib/unblock/scope.sh missing" >&2; exit 1; }
# shellcheck source=bin/lib/unblock/act.sh
. "$SELF/lib/unblock/act.sh" || { echo "unblock: bin/lib/unblock/act.sh missing" >&2; exit 1; }
# shellcheck source=bin/lib/unblock/seam-defect.sh
. "$SELF/lib/unblock/seam-defect.sh" || { echo "unblock: bin/lib/unblock/seam-defect.sh missing" >&2; exit 1; }
# The conductor libs (BH-8418): mc_attempt_has and mc_requeued_mark for the
# queue collector's ejected_on_head and requeued_on_head, and the requeue,
# post_block and queue_approve arms of act.sh. Not on the tree = those reads
# are null (unknown) and those arms answer conductor-libs-not-loaded.
# shellcheck source=bin/lib/merge-conductor-lib.sh
[ -r "$SELF/lib/merge-conductor-lib.sh" ] && . "$SELF/lib/merge-conductor-lib.sh"
# lifecycle_stuck and lifecycle_transition (#8731), for the lifecycle collector
# and act.sh's requeue (ticket_key), rebuild and ask arms (BH-8736). Not on the
# tree = the collector is FAILED and those arms answer lifecycle-libs-not-loaded.
# shellcheck source=bin/lib/jobs/lifecycle.sh
[ -r "$SELF/lib/jobs/lifecycle.sh" ] && . "$SELF/lib/jobs/lifecycle.sh"
# fix_round_enqueue, for act.sh's fix_round arm (U10).
# shellcheck source=bin/lib/fix-round-queue.sh
[ -r "$SELF/lib/fix-round-queue.sh" ] && . "$SELF/lib/fix-round-queue.sh"
# Every seam module the tick dispatches to loads when its file is on the tree:
# the rules engine (#7752), the judge (judge.sh, BH-7724 #7753) and the card
# (card.sh, ubt_stage_card, BH-8418). tests/unblock-rules-contract.bh-8418-test.sh
# S5 checks each ubt_stage_* below is defined after this loop.
for m in rules judge card; do
  # shellcheck disable=SC1090
  [ -r "$SELF/lib/unblock/$m.sh" ] && . "$SELF/lib/unblock/$m.sh"
done
# BH-9446: the ticket-subject PR resolve (ub_ticket_pr_enrich) and the
# unread-inputs fold (ubu_fold). Optional: not on the tree = the step is
# skipped and the tick runs as before.
# shellcheck source=bin/lib/unblock/ticket-pr.sh
. "$SELF/lib/unblock/ticket-pr.sh" 2>/dev/null || true
# shellcheck source=bin/lib/unblock/unreadable.sh
. "$SELF/lib/unblock/unreadable.sh" 2>/dev/null || true
# BH-10196: gh_rest and gh_rest_budget_empty (bin/lib/gh-rest-empty.sh, through
# the ledger lib), so the tick can stop at the first empty-budget refusal.
# Optional: not on the tree = no stop check, the tick runs as before.
# shellcheck source=bin/lib/gh-rest.sh
[ -r "$SELF/lib/gh-rest.sh" ] && . "$SELF/lib/gh-rest.sh" 2>/dev/null
# The suite's seam. Sandbox only, and settable:false in the registry.
COLLECTORS_DIR="$SELF/lib/unblock/collectors"
if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ]; then
  [ -n "${UNBLOCK_COLLECTORS_DIR:-}" ] && COLLECTORS_DIR="$UNBLOCK_COLLECTORS_DIR"
  # shellcheck disable=SC1090
  [ -n "${UNBLOCK_FIXTURE:-}" ] && . "$UNBLOCK_FIXTURE"
fi
command -v _jobs_req >/dev/null 2>&1 && command -v flag_active >/dev/null 2>&1 \
  && command -v setting_get >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 \
  || { echo "unblock: jobs-client (_jobs_req, flag_active, setting_get) or jq missing" >&2; exit 1; }
command -v token_redact >/dev/null 2>&1 || { echo "unblock: bin/lib/token-redact.sh missing" >&2; exit 1; }

NOW=""
if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ ${UNBLOCK_NOW:-} =~ ^[0-9]+$ ]]; then NOW=$UNBLOCK_NOW; fi
mkdir -p "$H/logs" "$H/locks" 2>/dev/null
LOG="$H/logs/unblock.log"
ubt_log() { printf '%s %s\n' "$(date -u -d "@${NOW:-$(date -u +%s)}" +%Y-%m-%dT%H:%M:%SZ)" "$*" >> "$LOG"; }

# ═════ 0. KILL: before any read ══════════════════════════════════════════════
# A dispatched child (BH-11321) skips stage 0: its parent ran it once for the
# whole run and exported what it set (lane_env_apply's knobs, GH_SOURCE).
ubt_stage0() {
  for F in staff-kill-all staff-kill-tackler; do
    if flag_active "$F"; then ubt_log "killed by $F"; exit 0; fi
  done
  command -v lane_switch >/dev/null 2>&1 || lane_switch() { [ -f "$H/flags/$1" ]; }   # no lib: the file
  if lane_switch staff-off-tackler file; then ubt_log "killed by staff-off-tackler"; exit 0; fi
  command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit unblock
  command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply unblock
  # BH-10158: the step of the lane's GitHub reads, once per tick (see THE STEP).
  # shellcheck source=bin/lib/prr-shadow.sh
  if . "$SELF/lib/prr-shadow.sh" 2>/dev/null; then GH_SOURCE=$(prr_step unblock); else GH_SOURCE=off; fi
  export GH_SOURCE
  EN=$(setting_get unblock.enabled 2>/dev/null); rc=$?
  EN=$(printf '%s' "$EN" | tr -d '[:space:]')
  case "$rc:$EN" in
    0:1|2:*) ;;
    0:0) ubt_log "off: unblock.enabled=0"; exit 0 ;;
    0:*) ubt_log "off: unblock.enabled='$EN' is not 0 or 1 (fail closed)"; exit 0 ;;
    *) # BH-9556: an outage is an error, not a quiet skip: one line, ONE alert, rc 1.
       ubt_log "unblock.enabled unreadable (rc $rc); tick skipped (error)"
       HARNESS="$H" "$H/bin/lane-alert.sh" --severity warn --id unblock-settings-unreachable unblock \
         "[unblock-settings-unreachable] the settings read of unblock.enabled failed (rc $rc). The unblock tick did not run." >/dev/null 2>&1 || true
       exit 1 ;;
  esac
}
if [ -z "$UB_CHILD" ]; then ubt_stage0
elif [ -z "${GH_SOURCE:-}" ]; then
  # shellcheck source=bin/lib/prr-shadow.sh
  if . "$SELF/lib/prr-shadow.sh" 2>/dev/null; then GH_SOURCE=$(prr_step unblock); else GH_SOURCE=off; fi
  export GH_SOURCE
fi

MAXREC="${UNBLOCK_MAX_RECORDS:-200}"
if ! [[ $MAXREC =~ ^[0-9]+$ ]] || [ "$MAXREC" -lt 10 ] || [ "$MAXREC" -gt 1000 ]; then
  # A dispatched child does not log it again: its parent logged it once.
  [ -n "$UB_CHILD" ] || ubt_log "warn: UNBLOCK_MAX_RECORDS='$MAXREC' is not 10..1000; 200 used"
  MAXREC=200
fi
TMPD=$(mktemp -d "${TMPDIR:-/tmp}/unblock.XXXXXX") || exit 0
trap 'rm -rf "$TMPD"' EXIT
# BH-11321: timeout stops a child with TERM. exit 143 runs the EXIT trap, so
# the child's temp dir goes with it.
[ -n "$UB_CHILD" ] && trap 'exit 143' TERM
# The per-tick memo of the record's open lists (bin/lib/prr-shadow.d/unblock.sh).
export UBP_MEMO_DIR="$TMPD/ubp-memo"
mkdir -p "$UBP_MEMO_DIR" 2>/dev/null || UBP_MEMO_DIR=""

# ubt_evidence <decision-json> — the stall record, redacted, at most 8000
# bytes as it goes on the wire. A record over that is cut: the wrapper
# {truncated:true, head:<string>} is measured AFTER jq encodes it (a quote
# or a backslash costs 2 bytes there), and the head is halved until it fits.
ubt_evidence() {
  local ev cut n
  ev=$(jq -c '.evidence // {} | if type == "object" then . else {value: .} end' <<<"$1" | token_redact)
  jq -e 'type == "object"' >/dev/null 2>&1 <<<"$ev" || ev='{"unreadable":true}'
  n=$(printf '%s' "$ev" | wc -c)
  if [ "$n" -gt 8000 ]; then
    cut=7600
    while :; do
      ev=$(jq -nc --arg h "${ev:0:$cut}" '{truncated: true, head: $h}')
      n=$(printf '%s' "$ev" | wc -c)
      [ "$n" -le 8000 ] || [ "$cut" -le 1 ] && break
      cut=$((cut / 2))
    done
  fi
  printf '%s' "$ev"
}

# ubt_record <key> <outcome> <detail> <model_calls> <cost_usd> [card-json]
# model_calls goes out as an integer and cost_usd as a number (the route
# refuses anything else): "1" and 1.0 are 1; a word is 0.
ubt_record() {
  local body
  body=$(jq -nc --arg k "$1" --arg o "$2" --arg d "${3:0:500}" --arg n "$4" --arg c "$5" \
    --argjson card "${6:-null}" '{decision_key: $k, outcome: $o, outcome_detail: $d,
      model_calls: (($n | tonumber? // 0) | floor), cost_usd: ($c | tonumber? // 0)}
      + (if $card == null then {} else {card: $card} end)') || return 1
  if _jobs_req POST /api/unblock/decisions/record "$body" >/dev/null; then
    ROWS=$((ROWS + 1)); return 0
  fi
  ubt_log "record $1 $2 failed (http ${JOBS_HTTP:-none}); the row stays claimed"
  return 1
}

# ubt_decide <decision-json> <mode> — steps 4 to 7 for one decision.
ubt_decide() {
  local d="$1" mode="$2" key kind seam="" role="" model ans out body ev cm rc
  UBT_CLAIMED_KEY=""
  key=$(jq -r '.decision_key // ""' <<<"$d")
  kind=$(jq -r '.decision // ""' <<<"$d")
  if ! [[ $key =~ ^[A-Za-z0-9._:-]{1,128}$ ]]; then ubt_log "decision dropped: bad decision_key"; return 0; fi
  # BH-8766: a record under its matched rule's own threshold. No claim, no
  # seam, no spend: one line, and the next tick reads the record again.
  if [ "$kind" = wait ]; then
    WAITED=$((WAITED + 1))
    ubt_log "$(jq -r '"wait \(.rule_id // "?") \(.subject // "?")\((.head // "") | .[0:12] | if . == "" then "" else " " + . end): \((.waiting_on // []) | join(" and "))"' <<<"$d")"
    return 0
  fi
  if jq -e '.judge != null' >/dev/null 2>&1 <<<"$d"; then seam=ubt_stage_judge role=unblock.judge
  else
    case "$kind" in
      escalate) seam=ubt_stage_card role=stage.unblock ;;
      act) seam=ub_act ;;
      refuse) seam=refuse ;;
      *) DEFERRED=$((DEFERRED + 1)); ubt_log "deferred $kind $key (no seam for decision '$kind')"; return 0 ;;
    esac
  fi
  if [ "$seam" != refuse ] && ! declare -F "$seam" >/dev/null; then
    DEFERRED=$((DEFERRED + 1)); ubt_log "deferred $seam $key (seam not loaded; not claimed)"; return 0
  fi
  # 5. CLAIM, before any spend.
  ev=$(ubt_evidence "$d")
  cm=shadow; [ "$mode" = act ] && [ "${UNBLOCK_ACT:-0}" = 1 ] && cm=act
  body=$(jq -c --argjson ev "$ev" --arg m "$cm" '{decision_key, project, repo, subject_kind, subject, head,
      stall_class, rule_id, rule_cites: (.cites // []), evidence: $ev, decision,
      action: (.action.name // null), action_args: (.action.args // null), mode: $m}' <<<"$d") \
    || { ubt_log "decision $key dropped: unreadable"; return 0; }
  out=$(_jobs_req POST /api/unblock/decisions/claim "$body"); rc=$?
  case "$rc" in
    0) CLAIMED=$((CLAIMED + 1)); UBT_CLAIMED_KEY=$key
       # BH-11148: an act claim that took a shadow `would` key.
       if jq -e '.from_shadow == true' >/dev/null 2>&1 <<<"$out"; then
         ubt_log "claim $key: took the shadow key of row $(jq -r '.id // "?"' <<<"$out") (shadow would at $(jq -r '.shadow_would_at // "?"' <<<"$out"))"
       fi
       # BH-9446: once per PR head (the claim is UNIQUE per decision key).
       if jq -e '.evidence | type == "object" and .lead_request_open == true and has("lead_request_id") and .lead_request_id == null' >/dev/null 2>&1 <<<"$d"; then
         ubt_log "$(jq -r '"lead-request-noid \(.subject // "?") \((.head // "") | .[0:12]): an open lead request with no id read as not open"' <<<"$d")"
       fi ;;
    9) ubt_log "claim $key: held by row $(jq -r '.id // "?"' <<<"$out" 2>/dev/null) ($(jq -r '.outcome // "?"' <<<"$out" 2>/dev/null)); skipped"; return 0 ;;
    *) ubt_log "claim $key failed (http ${JOBS_HTTP:-none}); nothing spent"; return 0 ;;
  esac
  # 6/7. the seam
  case "$seam" in
    refuse) ubt_record "$key" refused "rule refused" 0 0 ;;
    ub_act)
      UB_ACT_OUTCOME="" UB_ACT_DETAIL="" UB_ACT_CARD=""
      ub_act "$(jq -c '{decision_key, project, repo, subject_kind, subject, pr, head, rule_id, class,
          cites, action: {name: (.action.name // ""), args: (.action.args // {})}}' <<<"$d")" >/dev/null
      rc=$?
      if [ "$rc" = 0 ] && [ -n "$UB_ACT_OUTCOME" ]; then
        ubt_record "$key" "$UB_ACT_OUTCOME" "$UB_ACT_DETAIL" 0 0 "${UB_ACT_CARD:-null}"
      else
        ubt_record "$key" failed bad-input 0 0
      fi ;;
    *)
      if ! model=$(lane_role_model "$role" "$P" 2>/dev/null) || [ -z "$model" ]; then
        ubt_record "$key" no-route "no model route for role $role" 0 0
        case " $ALERTED " in
          *" $role "*) ;;
          *) ALERTED="$ALERTED $role"
             "$H/bin/lane-alert.sh" --severity warn --id "unblock-no-route-$role" unblock \
               "unblock: no model route for role $role; decisions recorded no-route (fail closed)" >/dev/null 2>&1 || true ;;
        esac
        return 0
      fi
      ans=$("$seam" "$d" "$model" "$cm" 2>/dev/null)
      if jq -e 'type == "object" and (.outcome | IN("would","done","failed","refused","escalated"))
          and ([.model_calls | tonumber?] | length == 1) and ([.cost_usd | tonumber?] | length == 1)' >/dev/null 2>&1 <<<"$ans"; then
        if ! ubt_record "$key" "$(jq -r .outcome <<<"$ans")" "$(jq -r '.detail // ""' <<<"$ans")" \
          "$(jq -r .model_calls <<<"$ans")" "$(jq -r .cost_usd <<<"$ans")" "$(jq -c '.card // null' <<<"$ans")" \
          && jq -e '.outcome == "escalated" and ((.detail // "") | test("ROUTED_ARCHIE"))' >/dev/null 2>&1 <<<"$ans"; then
          # BH-8817: the record is the only carrier of a card routed to Archie.
          # With it lost, Archie's lane and the sweep never see the card, so
          # page the operator direct now (fail toward a page, as unblock_card_route).
          if declare -F unblock_card_page_direct >/dev/null \
             && unblock_card_page_direct "$(jq -c '.card' <<<"$ans")" "the ledger record failed, so Archie cannot see this card"; then
            PAGED_DIRECT=$((PAGED_DIRECT + 1)); ubt_log "record $key failed after ROUTED_ARCHIE; paged the operator direct"
          else
            ubt_log "record $key failed after ROUTED_ARCHIE; the direct page failed too"
            "$H/bin/alert-line.sh" "[unblock] card $(jq -r '.card.id // "?"' <<<"$ans") ($key): the ledger record and the direct page both failed; nobody sees this card" >/dev/null 2>&1 || true
          fi
        fi
      else
        ubt_record "$key" failed "$seam answered no outcome object" 0 0
      fi ;;
  esac
  return 0
}

# The projects: --project <p>, else unb_scope_projects (mode not off). A
# dispatched child uses its parent's mode and reads no setting for it.
if [ -n "$UB_CHILD" ]; then
  LIST=$(printf '%s\t%s\n' "$PROJECTS" "$UB_CHILD")
elif [ -n "$PROJECTS" ]; then
  LIST=$(printf '%s\t%s\n' "$PROJECTS" "$(unb_scope_mode "$PROJECTS")")
else
  LIST=$(unb_scope_projects)
  [ -n "$LIST" ] || ubt_log "tick: no project has an unblock mode other than off"
fi

# ═════ TIME LIMIT (BH-11321) ══════════════════════════════════════════════════
# ubt_step <step> — a dispatched child writes the step it is at to
# UNBLOCK_STEP_FILE, so its parent can name it in the stopped line.
ubt_step() {
  [ -n "$UB_CHILD" ] && [ -n "${UNBLOCK_STEP_FILE:-}" ] && printf '%s\n' "$1" > "$UNBLOCK_STEP_FILE" 2>/dev/null
  return 0
}
# ubt_knob_int <env> <default> <min> <max> — prints the knob's integer. Empty
# is the default; a value that is not an integer in min..max is one warn line
# in logs/unblock.log and the default.
ubt_knob_int() {
  local v="${!1:-}"
  if [ -z "$v" ]; then printf '%s' "$2"; return 0; fi
  if [[ $v =~ ^[0-9]{1,6}$ ]] && [ $((10#$v)) -ge "$3" ] && [ $((10#$v)) -le "$4" ]; then
    printf '%s' "$((10#$v))"; return 0
  fi
  ubt_log "warn: $1='$v' is not $3..$4; $2 used"
  printf '%s' "$2"
}
# _ubt_tick_lines <p> — the tick lines and the stopped lines of <p> in
# logs/unblock.log, newest first. Only ` tick <p> mode=` and
# ` tick <p>: stopped by the time limit` count: `lock held`, `mode off`,
# `budget empty` and the lines of p20 or p2x do not.
_ubt_tick_lines() {
  [ -r "$LOG" ] || return 0
  tac "$LOG" 2>/dev/null | awk -v a=" tick $1 mode=" -v b=" tick $1: stopped by the time limit" \
    'index($0, a) || index($0, b)'
}
# ubt_limit_streak <p> stopped <step> | <p> done — the stopped-streak alert.
# stopped: when the newest UB_ALERT_AFTER (or more) lines of <p> are all
# stopped lines, ONE warn alert unblock-time-limit-<p> (lane-alert dedups an
# open id). done: when the line before this tick line is a stopped line, one
# resolve of that id. The log is the only store: no state file.
ubt_limit_streak() {
  local p="$1" n
  if [ "$2" = stopped ]; then
    n=$(_ubt_tick_lines "$p" | awk '/: stopped by the time limit/ { n++; next } { exit } END { print n + 0 }')
    [ "${n:-0}" -ge "$UB_ALERT_AFTER" ] || return 0
    HARNESS="$H" "$H/bin/lane-alert.sh" --severity warn --id "unblock-time-limit-$p" unblock \
      "[unblock-time-limit] tick $p stopped by the time limit $n ticks in a row (limit ${UB_LIMIT}s, last step $3)" >/dev/null 2>&1 || true
  else
    _ubt_tick_lines "$p" | sed -n 2p | grep -q ': stopped by the time limit' || return 0
    HARNESS="$H" "$H/bin/lane-alert.sh" --resolve --id "unblock-time-limit-$p" unblock \
      "[unblock-time-limit] tick $p completed again inside its time limit" >/dev/null 2>&1 || true
  fi
  return 0
}

# THE DISPATCHER (the cron path): one child per project, in parallel, each
# under its own limit and with its own lock. The parent waits for each child.
if [ "$UB_DISPATCH" = 1 ]; then
  # Fallbacks of the settings rows lane.unblock.unblock_project_timeout_s,
  # lane.unblock.unblock_project_kill_grace_s and
  # lane.unblock.unblock_time_limit_alert_after (lane_env_apply exports them).
  # 560 + 30 < 600, the cron gap: the run ends before the next cron start.
  UB_LIMIT=$(ubt_knob_int UNBLOCK_PROJECT_TIMEOUT_S 540 1 560)
  UB_GRACE=$(ubt_knob_int UNBLOCK_PROJECT_KILL_GRACE_S 10 1 30)
  UB_ALERT_AFTER=$(ubt_knob_int UNBLOCK_TIME_LIMIT_ALERT_AFTER 3 1 100)
  UB_NAMES=() UB_PIDS=()
  while IFS=$'\t' read -r -u 3 P MODE; do
    [ -n "$P" ] || continue
    if [ "$MODE" != shadow ] && [ "$MODE" != act ]; then ubt_log "tick $P: $P mode off; no collector"; continue; fi
    : > "$TMPD/step-$P"
    UNBLOCK_TIMED=1 UNBLOCK_DISPATCHED="$MODE" UNBLOCK_STEP_FILE="$TMPD/step-$P" \
      timeout -k "$UB_GRACE" "$UB_LIMIT" bash "$0" tick --project "$P" &
    UB_NAMES+=("$P") UB_PIDS+=("$!")
  done 3<<< "$LIST"
  for i in "${!UB_NAMES[@]}"; do
    P=${UB_NAMES[$i]}
    wait "${UB_PIDS[$i]}"; rc=$?
    STEP=$(head -n1 "$TMPD/step-$P" 2>/dev/null); STEP=${STEP:-start}
    case "$rc" in
      124|137) # timeout: 124 after TERM, 137 after the KILL of the grace.
        ubt_log "tick $P: stopped by the time limit after ${UB_LIMIT}s at $STEP"
        ubt_limit_streak "$P" stopped "$STEP" ;;
      0) [ "$STEP" = done ] && ubt_limit_streak "$P" done ;;
    esac
  done
  # BH-10158: the retention of the answer cache state/unblock-prr/ (3 days).
  declare -F ubp_gc >/dev/null && ubp_gc
  exit 0
fi
# ubt_unlock — release what unb_scope_lock took (fd 9 and the shared fd 4).
ubt_unlock() { exec 9>&- 4>&- 2>/dev/null; return 0; }
while IFS=$'\t' read -r -u 3 P MODE; do
  [ -n "$P" ] || continue
  PT0=$SECONDS
  if [ "$MODE" != shadow ] && [ "$MODE" != act ]; then ubt_log "tick $P: $P mode off; no collector"; continue; fi
  ubt_step lock
  if ! unb_scope_lock "$P"; then ubt_log "tick $P: lock held (locks/unblock-$P.lock); skipped"; continue; fi
  REPO=$("$H/bin/fleet-conf.sh" "$P" repo 2>/dev/null)
  [[ $REPO =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || { ubt_log "tick $P: no fleet.conf repo; skipped"; ubt_unlock; continue; }
  # BH-10196: an empty GitHub bucket stops the tick. Nothing is read, decided
  # or recorded, and no later project is tried (the bucket is shared).
  if command -v gh_rest_budget_empty >/dev/null 2>&1 && gh_rest_budget_empty "repos/$REPO"; then
    ubt_log "tick $P: GitHub core budget empty — tick stopped before collect; nothing read, decided or recorded"
    ubt_unlock; break
  fi
  CLAIMED=0 ROWS=0 DEFERRED=0 NDEC=0 WAITED=0 PAGED_DIRECT=0 ALERTED=""
  ubt_step collect
  UBC_MAX=$MAXREC ubc_collect "$P" "$REPO" "$COLLECTORS_DIR" > "$TMPD/records.jsonl"
  # BH-9446: a ticket-subject record gets its open PR (pr, head, has_pr).
  # In this shell (redirects, not a pipe) so the per-tick memo stays. A
  # failed pass keeps the collected records.
  ubt_step pr-resolve
  if declare -F ub_ticket_pr_enrich >/dev/null; then
    if ub_ticket_pr_enrich "$P" "$REPO" < "$TMPD/records.jsonl" > "$TMPD/records.enriched" 2>/dev/null; then
      mv "$TMPD/records.enriched" "$TMPD/records.jsonl"
    else
      ubt_log "tick $P: ticket PR resolve failed; records kept as collected"
    fi
  fi
  # BH-10196: a read in the resolve found the bucket empty. The records hold
  # unread inputs, so no rule, decision, unreadable count or card sweep runs.
  if command -v gh_rest_budget_empty >/dev/null 2>&1 && gh_rest_budget_empty "repos/$REPO"; then
    ubt_log "tick $P: GitHub core budget empty — tick stopped after collect; no rule, decision, unreadable count or card sweep this tick"
    ubt_unlock; break
  fi
  # BH-8748: a lane-wide batch_failure seam defect is one ALERT, never a card.
  SEAMD=$(ubs_fold "$P" "$TMPD/records.jsonl"); [[ $SEAMD =~ ^[0-9]+$ ]] || SEAMD=0
  UBC_RECORDS=$((UBC_RECORDS - SEAMD))
  [ "$UBC_BAD" -gt 0 ] || [ "$UBC_OWN" -gt 0 ] && ubt_log "tick $P: dropped bad=$UBC_BAD own=$UBC_OWN"
  [ "$UBC_TRUNCATED" -gt 0 ] && ubt_log "tick $P: records truncated=$UBC_TRUNCATED (UNBLOCK_MAX_RECORDS=$MAXREC)"
  ubt_step rules
  RULES=wired
  : > "$TMPD/decisions.jsonl"
  if ! declare -F ub_rules_eval >/dev/null; then
    RULES=unwired
  elif [ "$UBC_RECORDS" -gt 0 ]; then
    ub_rules_eval < "$TMPD/records.jsonl" > "$TMPD/decisions.jsonl" 2>/dev/null \
      || ubt_log "tick $P: ub_rules_eval rc $?"
  fi
  # BH-9446: a U12 escalation with an unread GitHub input waits; after
  # UNBLOCK_UNREADABLE_CARD_AFTER_TICKS ticks in a row, one card per repo.
  ubt_step unreadable-fold
  HELD=0
  if declare -F ubu_fold >/dev/null; then
    HELD=$(ubu_fold "$P" "$TMPD/decisions.jsonl"); [[ $HELD =~ ^[0-9]+$ ]] || HELD=0
  fi
  NLINES=$(grep -c . "$TMPD/decisions.jsonl" 2>/dev/null); NLINES=${NLINES:-0}; DI=0
  while IFS= read -r D; do
    [ -n "$D" ] || continue
    DI=$((DI + 1)); ubt_step "decide $DI/$NLINES"
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$D" || { ubt_log "tick $P: a decision line is not an object; dropped"; continue; }
    NDEC=$((NDEC + 1))
    ubt_decide "$D" "$MODE"
  done < "$TMPD/decisions.jsonl"
  # 7b. PAGE (BH-8817): in act mode, Tackler pages the operator for each card Archie
  # handed back (needs-operator) or left open past unblock.archie_answer_max_min.
  # It runs whatever UNBLOCK_ACT says: that switch stops new cards, and must
  # not strand a card already routed to Archie. Shadow makes no sweep read.
  ubt_step card-sweep
  SWEPT=0
  if [ "$MODE" = act ] && declare -F unblock_card_sweep >/dev/null; then
    SWEPT=$(unblock_card_sweep "$P" "${NOW:-$(date -u +%s)}"); [[ $SWEPT =~ ^[0-9]+$ ]] || SWEPT=0
  fi
  ubt_step summary
  # BH-11321: wall= is this project's own seconds, from its first step.
  WALL=$((SECONDS - PT0))
  if [ "$UBC_COLLECTORS" = 0 ] && [ "$CLAIMED" = 0 ]; then
    LINE="tick $P mode=$MODE wall=${WALL}s 0 collectors, 0 rows"
  else
    LINE="tick $P mode=$MODE collectors=$UBC_COLLECTORS unwired=$UBC_UNWIRED failed=$UBC_FAILED records=$UBC_RECORDS decisions=$NDEC claimed=$CLAIMED rows=$ROWS deferred=$DEFERRED wall=${WALL}s"
  fi
  [ "$RULES" = unwired ] && [ "$UBC_RECORDS" -gt 0 ] && LINE="$LINE rules=unwired"
  [ "$SEAMD" -gt 0 ] && LINE="$LINE seam_defect=$SEAMD"
  [ "$WAITED" -gt 0 ] && LINE="$LINE waited=$WAITED"
  [ "$HELD" -gt 0 ] && LINE="$LINE unreadable_wait=$HELD"
  [ "$SWEPT" -gt 0 ] && LINE="$LINE sweep_paged=$SWEPT"
  [ "$PAGED_DIRECT" -gt 0 ] && LINE="$LINE paged_direct=$PAGED_DIRECT"
  ubt_log "$LINE"
  printf '%s\n' "$LINE"
  ubt_step done
  ubt_unlock
done 3<<< "$LIST"
# BH-10158: the retention of the answer cache state/unblock-prr/ (3 days).
# A dispatched child leaves it to its parent (once per run).
[ -z "$UB_CHILD" ] && declare -F ubp_gc >/dev/null && ubp_gc
exit 0
