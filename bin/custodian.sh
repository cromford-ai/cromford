#!/bin/bash
# bin/custodian.sh — BH-10512 (the rest of BH-9554: items 12, 18, 19): the hub
# custodian lane. One `tick` reads the due custody rows (GET /api/custody/due,
# bin/lib/jobs/custody.sh) and runs the LAST rung of every ladder,
# `return_todo`: it posts one reason comment on the ticket, returns the ticket
# (board: move it to `todo`; GitHub Issues: remove the `ai-build` label) and
# settles the custody row `closed`. A second tick does nothing for that row.
# The other actions (reoffer, requeue_build, resolver, retriage, wait) are not
# dispatched here yet: such a row is counted `not_dispatched` and left alone.
# docs/CUSTODY.md is the contract.
#
#   bin/custodian.sh tick
#
# Cron: cron/lanes/787-custodian.cron, every 5 minutes on the hub, behind
# bin/hub-lease.sh check. Kill switch: flags/lane-off-custodian
# (bin/harness-ctl.sh off custodian).
#
# Settings rows (worker/jobs/schema.d/*-bh-10512-custodian.sql), read once per
# tick with setting_get. A worker that does not answer (rc 1) stops the tick:
# one alert `custodian-settings-unreachable`, exit 1, no due read. No row or a
# bad value uses the code fallback named here:
#   custody.kill.return_todo        "0" = skip the action (one action row
#                                   `skipped`, one alert); any other value = 1
#   custody.return_todo.retry_min   minutes before a failed or skipped return
#                                   is due again (1..43200, fallback 60)
#   custody.return_todo.max_per_tick returns one tick may start (1..999999,
#                                   fallback 20); over it one alert
#                                   `custodian-return-cap`, the rest wait
#
# One row, in this order (docs/CUSTODY.md "The return_todo rung"):
#   1. custody_act ... return_todo "started" with the row's attempt (the CAS):
#      a refusal (rc 9) means another tick owns it, so skip; rc 1 stops the tick
#   2. the tracker kind: github-issues or board; jira/linear fail (no write)
#   3. the live ticket: closed (or an issue with no exact ai-build label) ->
#      settle closed with that evidence, no comment, no move
#   4. the reason comment, deduplicated by bin/lib/comment-mark.sh
#      (key `custody-return <project> <KEY>`, token the row's created_at)
#   5. the move to todo, or the ai-build removal (rc 44 = already gone = done)
#   6. settle closed (actor custodian-lane: the settle route refuses the actor
#      name custodian), then clear the comment mark
# A return_todo row whose deadline is still ahead (due only because a lane
# lease ended) is counted `waiting` and left alone until its deadline: the act
# route does not clear an ended lease, so that row stays due after an act.
# A failed step raises one alert `custodian-return-<project>-<KEY>` and writes
# a `failed: <step>` action row with the retry deadline: the row stays open
# and the action runs again. The last rung is never "alert only".
#
# logs/custodian.log: one line per acted row and one summary line per tick:
#   CUSTODIAN tick due=N returned=R closed_on_tracker=C failed=F skipped_kill=K
#     not_dispatched=D waiting=W capped=X truncated=true|false
set -uo pipefail
H="${HARNESS:-/root/harness}"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")
set -a; . "$HENV/global.env" 2>/dev/null; set +a

CMD="${1:-tick}"
case "$CMD" in
  tick) [ $# -le 1 ] || { echo "usage: bin/custodian.sh tick" >&2; exit 2; } ;;
  *) echo "usage: bin/custodian.sh tick" >&2; exit 2 ;;
esac

LOG="$H/logs/custodian.log"
STATE="$H/state/custodian"
log() { mkdir -p "$H/logs" 2>/dev/null; echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG"; }

# >>> lane gate (BH-1165). Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off custodian.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit custodian
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply custodian

# The lane switch through lane_switch (settings row switch.lane-off-custodian,
# then flags/lane-off-custodian), read before any custody read. The gate above
# reads it too; this read also holds when LANE_GATE_DISABLE=1.
# shellcheck source=bin/lib/lane-switch.sh
. "$H/bin/lib/lane-switch.sh" 2>/dev/null || true
if command -v lane_switch >/dev/null 2>&1 && lane_switch lane-off-custodian file; then
  log "lane off (switch lane-off-custodian); tick skipped"; exit 0
fi

# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" 2>/dev/null || { log "missing bin/jobs-client.sh; tick skipped"; exit 1; }
# shellcheck source=bin/lib/jobs/custody.sh
. "$H/bin/lib/jobs/custody.sh" || { log "missing bin/lib/jobs/custody.sh; tick skipped"; exit 1; }
# shellcheck source=bin/lib/comment-mark.sh
. "$H/bin/lib/comment-mark.sh" || { log "missing bin/lib/comment-mark.sh; tick skipped"; exit 1; }
# shellcheck source=bin/lib/tracker.sh
. "$H/bin/lib/tracker.sh" || { log "missing bin/lib/tracker.sh; tick skipped"; exit 1; }

alert() { # alert <id> <project|-> <text>
  if [ "$2" = - ]; then "$H/bin/alert-line.sh" --id "$1" "$3" >/dev/null 2>&1 || true
  else "$H/bin/alert-line.sh" --id "$1" --project "$2" "$3" >/dev/null 2>&1 || true; fi
}

mkdir -p "$STATE/marks" 2>/dev/null
exec 9>"$STATE/tick.lock"
if ! flock -n 9; then log "another custodian tick holds state/custodian/tick.lock; skipped"; exit 0; fi

# ---- settings -----------------------------------------------------------------
# cust_setting <key> — the value in CUST_V; rc 1 only on an outage.
cust_setting() {
  local v rc
  CUST_V=""
  v=$(setting_get "$1" 2>/dev/null); rc=$?
  case "$rc" in
    0) CUST_V="$v" ;;
    2) ;;
    *) return 1 ;;
  esac
  return 0
}
KILL=1; RETRY_MIN=60; CAP=20   # code fallbacks of the three settings rows
for k in custody.kill.return_todo custody.return_todo.retry_min custody.return_todo.max_per_tick; do
  if ! cust_setting "$k"; then
    alert custodian-settings-unreachable - "[custodian] the settings row $k did not read (jobs worker outage). No custody row was read or returned this tick."
    log "settings read failed ($k); tick stopped"
    exit 1
  fi
  case "$k" in
    custody.kill.return_todo) [ "$CUST_V" = 0 ] && KILL=0 ;;
    custody.return_todo.retry_min) [[ $CUST_V =~ ^[1-9][0-9]{0,4}$ ]] && [ "$CUST_V" -le 43200 ] && RETRY_MIN="$CUST_V" ;;
    custody.return_todo.max_per_tick) [[ $CUST_V =~ ^[1-9][0-9]{0,5}$ ]] && CAP="$CUST_V" ;;
  esac
done

# ---- the reason comment ---------------------------------------------------------
# cust_state_phrase <state> — the step name a client reads.
cust_state_phrase() {
  case "${1:-}" in
    triaged) echo "triage" ;;
    planned) echo "plan" ;;
    plan_blocked) echo "plan (waiting on an answer)" ;;
    building) echo "build" ;;
    pr_open) echo "pull request review" ;;
    in_queue) echo "merge queue" ;;
    ejected) echo "merge queue (ejected)" ;;
    abandoned) echo "build (abandoned)" ;;
    *) echo "work" ;;
  esac
}

# cust_reason_text <kind> <state> <deadline_at> — the comment body on stdout.
#   It never quotes the row's last_evidence: lane text can hold paths or ids.
cust_reason_text() {
  local kind="$1" phrase dl
  phrase=$(cust_state_phrase "$2")
  dl="${3:-unknown}"; dl="${dl/T/ }"; dl="${dl%Z}"
  if [ "$kind" = github-issues ]; then
    printf '%s\n\n%s\n' \
      "We moved this ticket back to todo and removed the ai-build label. The $phrase step passed its deadline ($dl UTC) and the harness could not move it forward." \
      "When you want us to build it again, add the ai-build label."
  else
    printf '%s\n\n%s\n' \
      "We moved this ticket back to todo. The $phrase step passed its deadline ($dl UTC) and the harness could not move it forward." \
      "When you want us to build it again, move it to the build column."
  fi
}

# ---- one row --------------------------------------------------------------------
# cust_return_todo <row-json> — sets CUST_OUT to returned | closed | failed |
#   skipped_kill | lost. rc 1 only when the start act failed loud (stop the tick).
cust_return_todo() {
  local row="$1" p k state attempt dl created a1 rc kind tid live lstate why mkey mfile body
  p=$(jq -r '.project' <<<"$row"); k=$(jq -r '.ticket' <<<"$row")
  state=$(jq -r '.state // ""' <<<"$row"); attempt=$(jq -r '.attempt // 0' <<<"$row")
  dl=$(jq -r '.deadline_at // .due_at // ""' <<<"$row"); created=$(jq -r '.created_at // "-"' <<<"$row")
  CUST_OUT=lost

  if [ "$KILL" = 0 ]; then
    custody_act "$p" "$k" custodian "$attempt" return_todo "kill flag custody.kill.return_todo=0" skipped return_todo \
      --deadline-min "$RETRY_MIN" >/dev/null 2>&1; rc=$?
    case "$rc" in
      0) CUST_OUT=skipped_kill
         if [ "$KILL_ALERTED" = 0 ]; then
           alert custodian-kill-return_todo - "[custodian] custody.kill.return_todo is 0: due return_todo rows are skipped, not returned. Set the row to 1 to return them."
           KILL_ALERTED=1
         fi
         log "$p $k return_todo skipped (kill flag 0)" ;;
      9|2) log "$p $k return_todo skip: the row moved (act rc $rc)" ;;
      *) log "$p $k return_todo skip act failed rc=$rc"; return 1 ;;
    esac
    return 0
  fi

  why="the $(cust_state_phrase "$state") step passed its deadline ($dl)"
  custody_act "$p" "$k" custodian "$attempt" return_todo "$why" started return_todo \
    --deadline-min "$RETRY_MIN" >/dev/null 2>&1; rc=$?
  case "$rc" in
    0) a1=$((attempt + 1)) ;;
    9|2) log "$p $k return_todo: another tick owns the row (act rc $rc)"; return 0 ;;
    *) log "$p $k return_todo: the start act failed rc=$rc; tick stopped"; return 1 ;;
  esac

  # cust_fail <step> — one alert, one failed action row; the row stays open.
  cust_fail() {
    local step="$1" frc
    alert "custodian-return-$p-$k" "$p" "[$p] custodian: $k was due to return to todo, but the step '$step' failed. The custody row stays open and the return runs again in $RETRY_MIN min."
    custody_act "$p" "$k" custodian "$a1" return_todo "$step" "failed: $step" return_todo \
      --deadline-min "$RETRY_MIN" >/dev/null 2>&1; frc=$?
    [ "$frc" = 0 ] || log "$p $k the failed act for '$step' answered rc=$frc"
    log "$p $k return_todo failed: $step"
    CUST_OUT=failed
  }
  # cust_settle_closed <evidence> <out> — settle, then CUST_OUT=<out>.
  cust_settle_closed() {
    local src
    custody_settle "$p" "$k" custodian-lane closed --evidence "$1" >/dev/null 2>&1; src=$?
    if [ "$src" = 0 ]; then CUST_OUT="$2"; log "$p $k settled closed: $1"
    else cust_fail "settle rc=$src"; fi
  }

  tracker_kind "$p" >/dev/null 2>&1
  kind=$(tracker_kind "$p" 2>/dev/null) || { cust_fail "context:kind"; return 0; }
  case "$kind" in
    github-issues|board) ;;
    *) cust_fail "unsupported-tracker:$kind"; return 0 ;;
  esac
  TRK_CTX_MISSING=""
  tracker_context "$p" custodian 2>/dev/null || { cust_fail "context:${TRK_CTX_MISSING:-context}"; return 0; }

  if [ "$kind" = github-issues ]; then
    tid=$(trk_gh_issue_number "$p" "$k" 2>/dev/null) || { cust_fail "issue-number"; return 0; }
    live=$(tracker_read "$tid" 2>/dev/null) || { cust_fail "read rc=$?"; return 0; }
    lstate=$(jq -r '.state // "open"' <<<"$live" 2>/dev/null)
    if [ "$lstate" = closed ]; then cust_settle_closed "ticket closed on the tracker; not returned" closed; return 0; fi
    if ! jq -e '[.labels[]? | ascii_downcase] | index("ai-build") != null' >/dev/null 2>&1 <<<"$live"; then
      cust_settle_closed "no ai-build label; nothing to return" closed; return 0
    fi
  else
    live=$(tracker_list --state open 2>/dev/null) || { cust_fail "list rc=$?"; return 0; }
    live=$(jq -c --arg k "$k" '[.[]? | select(.key == $k)][0] // empty' <<<"$live" 2>/dev/null)
    [ -n "$live" ] || { cust_fail "not-in-open-list"; return 0; }
    tid=$(jq -r '.id // empty' <<<"$live")
    [ -n "$tid" ] || { cust_fail "not-in-open-list"; return 0; }
    lstate=$(jq -r '.state // "open"' <<<"$live" 2>/dev/null)
    if [ "$lstate" = closed ]; then cust_settle_closed "ticket closed on the tracker; not returned" closed; return 0; fi
  fi

  mkey="custody-return $p $k"; mfile="$STATE/marks/$p-$k"
  if ! cm_has "$mkey" "$created" "$mfile"; then
    body=$(mktemp "${TMPDIR:-/tmp}/custodian-body.XXXXXX") || { cust_fail "mktemp"; return 0; }
    cust_reason_text "$kind" "$state" "$dl" > "$body"
    tracker_comment "$tid" "$body" >/dev/null 2>&1; rc=$?
    rm -f "$body"
    [ "$rc" = 0 ] || { cust_fail "comment rc=$rc"; return 0; }
    cm_put "$mkey" "$created" "$mfile" || log "$p $k commented, but the comment mark did not write"
  fi

  if [ "$kind" = github-issues ]; then
    tracker_label_remove "$tid" ai-build >/dev/null 2>&1; rc=$?
    [ "$rc" = 0 ] || [ "$rc" = 44 ] || { cust_fail "move rc=$rc"; return 0; }
  else
    tracker_transition "$tid" todo >/dev/null 2>&1; rc=$?
    [ "$rc" = 0 ] || { cust_fail "move rc=$rc"; return 0; }
  fi

  cust_settle_closed "returned to todo: $why" returned
  [ "$CUST_OUT" = returned ] && { cm_clear "$mkey" "$mfile" >/dev/null 2>&1 || log "$p $k the comment mark did not clear"; }
  return 0
}

# ---- the tick ---------------------------------------------------------------------
DUE=$(custody_due 2>/dev/null) || { log "custody due read failed; tick stopped"; exit 1; }
mapfile -t ROWS < <(jq -c '.rows[]?' <<<"$DUE" 2>/dev/null)
TRUNC=$(jq -r '.truncated // false' <<<"$DUE" 2>/dev/null)
AS_OF=$(jq -r '.as_of // ""' <<<"$DUE" 2>/dev/null)
N_DUE=${#ROWS[@]}; RETURNED=0; CLOSED=0; FAILED=0; SKIPPED_KILL=0; NOT_DISPATCHED=0; CAPPED=0; STARTED=0; WAITING=0
KILL_ALERTED=0; FATAL=0
for ROW in "${ROWS[@]}"; do
  [ -n "$ROW" ] || continue
  if [ "$(jq -r '.next_action // ""' <<<"$ROW")" != return_todo ]; then NOT_DISPATCHED=$((NOT_DISPATCHED + 1)); continue; fi
  # Due only because a lane lease ended, deadline still ahead: wait for the
  # deadline. The act route does not clear an ended lease, so without this a
  # row the custodian already acted on would be due again on every tick.
  DL_ROW=$(jq -r '.deadline_at // ""' <<<"$ROW")
  if [ -n "$DL_ROW" ] && [ -n "$AS_OF" ] && [[ "$DL_ROW" > "$AS_OF" ]]; then WAITING=$((WAITING + 1)); continue; fi
  if [ "$STARTED" -ge "$CAP" ]; then CAPPED=$((CAPPED + 1)); continue; fi
  STARTED=$((STARTED + 1))
  CUST_OUT=lost
  cust_return_todo "$ROW" || { FATAL=1; break; }
  case "$CUST_OUT" in
    returned) RETURNED=$((RETURNED + 1)) ;;
    closed) CLOSED=$((CLOSED + 1)) ;;
    failed) FAILED=$((FAILED + 1)) ;;
    skipped_kill) SKIPPED_KILL=$((SKIPPED_KILL + 1)) ;;
  esac
done
if [ "$CAPPED" -gt 0 ]; then
  alert custodian-return-cap - "[custodian] $CAPPED due return_todo row(s) waited: custody.return_todo.max_per_tick is $CAP. They run on the next tick."
fi
log "CUSTODIAN tick due=$N_DUE returned=$RETURNED closed_on_tracker=$CLOSED failed=$FAILED skipped_kill=$SKIPPED_KILL not_dispatched=$NOT_DISPATCHED waiting=$WAITING capped=$CAPPED truncated=$TRUNC$( [ "$FATAL" = 1 ] && echo ' stopped=act-failed')"
[ "$FATAL" = 0 ] || exit 1
exit 0
