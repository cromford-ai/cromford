#!/bin/bash
# bin/drain-doctor.sh — BH-11225 slice 1: the drain doctor. Detect, escalate,
# collapse. It writes NOTHING to a PR: no comment, no label, no push.
#
# Hourly on the hub (cron/lanes/789-drain-doctor.cron).
#
# DETECT. The conductor rows (state/merge-conductor/pr-state.tsv, read only
# while its mtime is within DRAIN_DOCTOR_ROWS_MAX_AGE_S) give each open PR with
# a lead verdict and the time in its current state. Past DRAIN_DOCTOR_STALL_MIN
# minutes, the newest HOLD_REASON / PREQUEUE_* / BLOCKED_* line for the PR in
# the last DRAIN_DOCTOR_LOG_TAIL_LINES lines of logs/merge-conductor.log since
# the state began classifies it (bin/lib/drain-doctor.sh): dep-hold,
# render-clash, prequeue-red, prequeue-timeout, queue-ejected, wait-lead,
# owner-question, unknown. owner-question wins over the others: an open
# needs-human question from a bot on the PR or its ticket, older than the
# threshold, that no person answered. It costs up to 3 GitHub reads per PR,
# only for a PR not yet escalated this UTC day, at most
# DRAIN_DOCTOR_GH_READS_MAX per run.
#
# ESCALATE. ONE alert per PR per UTC day through bin/lane-alert.sh (severity
# DRAIN_DOCTOR_SEVERITY, id drain-doctor-<key>-<YYYYMMDD>): cause, evidence
# line, recommended next step and the default if nobody replies. The shared
# once-ledger decides "already sent": job_ledger_claim kind drain_doctor, key
# "<owner/repo#n> <YYYYMMDD>". A ledger that does not answer sends nothing.
#
# COLLAPSE. While DRAIN_DOCTOR_COLLAPSE is 1, the conductor's per-state STUCK
# page is folded (mc_stuck_collapsed, bin/merge-conductor.d/) and this lane
# sends one daily table of the stuck PRs (PR / state / hours / cause / last
# action) at the first run at or after DRAIN_DOCTOR_TABLE_HOUR UTC. Once-ledger
# kind drain_doctor_table, key <YYYYMMDD>.
#
# ACT (slice 2, bin/lib/drain-doctor-act.sh). From an allowed list only, each
# behind its own knob, and each PR action capped per (PR, head, action) at
# DRAIN_DOCTOR_ACT_CAP attempts in the once-ledger (kind drain_doctor_act),
# claimed BEFORE the action. A PR that was acted on this run is not escalated;
# past the cap it goes to the escalation above. A cause not on the list never
# acts.
#   1. prequeue-red / queue-ejected with a named suite, or a queue ejection
#      that names a failing check, or queue-ejected-twice: re-dispatch
#      bin/blocked-resolver.sh for that PR (BR_ONLY_PR). DRAIN_DOCTOR_REDISPATCH.
#   2. prequeue-timeout: the conductor's effective step budget under
#      DRAIN_DOCTOR_BUDGET_CAP_S puts the exact settings command in the
#      escalation. Only DRAIN_DOCTOR_RAISE_BUDGET=1 (default 0: a settings
#      write from a lane needs the operator's OK) writes the row through
#      bin/harness-ctl.sh set.
#   3. gate timeouts on the test host (DRAIN_DOCTOR_TESTHOST_TIMEOUTS_MIN lines
#      in DRAIN_DOCTOR_TESTHOST_WINDOW_MIN minutes) and every started host over
#      its cores (bin/testhost-tick.sh load): start ONE stopped host
#      (bin/testhost-tick.sh start-one), at most one per
#      DRAIN_DOCTOR_TESTHOST_GAP_MIN (once-ledger kind drain_doctor_testhost).
#      DRAIN_DOCTOR_START_TESTHOST. The testhost-tick lane stops it after its
#      idle window.
#   4. settings applied: each lane.<lane>.<project>.<knob> row in
#      state/settings-cache.json against the value the lane really reads; a
#      mismatch escalates once per row per UTC day (kind drain_doctor_setting).
#      DRAIN_DOCTOR_SETTINGS_CHECK.
#
# MAIN-RED (slice 4, bin/lib/drain-doctor-mainred.sh). DRAIN_DOCTOR_MAIN_RED_MIN_PRS
# or more PRs (conductor lines) or red batch records held or failed on ONE
# suite in the last DRAIN_DOCTOR_MAIN_RED_WINDOW_MIN minutes, and that suite
# red on the main head in the selection-gate baseline store (the conductor's
# main-red probe): ONE critical alert and ONE fix-main-red hotfix issue per
# (suite, main head), once-ledger kind drain_doctor_main_red. It names the
# suite, the failing line and the first red / newest green main heads. It
# never pauses the queue, reverts or pushes. DRAIN_DOCTOR_MAIN_RED.
#
# Log: logs/drain-doctor.log, one `row` line per stalled PR, one `testhost`
# line, one `setting` line per mismatch, one `mainred` line per candidate
# suite and one `run` summary line. Every
# path exits 0.
# Off: the switch lane-off-drain-doctor (settings row or flag). With the switch
# on, the conductor pages STUCK as before.
# Knobs: catalog/lanes.d/drain-doctor.knobs.d/ (rows lane.drain-doctor.*).
#
# gh-identity: app-token
# gh-rest: no-graphql
set -uo pipefail
H="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"

# >>> lane gate. Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off drain-doctor.
# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit drain-doctor
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    drain-doctor
# <<< lane gate
# shellcheck source=bin/lib/lane-switch.sh
. "$H/bin/lib/lane-switch.sh" 2>/dev/null || true
command -v lane_switch >/dev/null 2>&1 || lane_switch() { [ -f "$H/flags/$1" ]; }   # no lib: the file
lane_switch lane-off-drain-doctor && exit 0

LOG="$H/logs/drain-doctor.log"
mkdir -p "$H/logs" 2>/dev/null
# shellcheck source=bin/lib/std/log.sh
. "$SELF/lib/std/log.sh" || exit 0
# shellcheck source=bin/lib/drain-doctor.sh
. "$SELF/lib/drain-doctor.sh" || { log "run status=lib-missing"; exit 0; }
# shellcheck source=bin/lib/drain-doctor-act.sh
. "$SELF/lib/drain-doctor-act.sh" || { log "run status=act-lib-missing"; exit 0; }
# shellcheck source=bin/lib/drain-doctor-mainred.sh
. "$SELF/lib/drain-doctor-mainred.sh" || { log "run status=mainred-lib-missing"; exit 0; }

# _dd_int <value> <default> <min> <max> — a whole number in range, else the default.
_dd_int() {
  local v="${1:-}"
  [[ "$v" =~ ^[0-9]+$ ]] && [ "$((10#$v))" -ge "$3" ] && [ "$((10#$v))" -le "$4" ] && { printf '%s' "$((10#$v))"; return 0; }
  printf '%s' "$2"
}
# Code fallbacks; each names its settings row lane.drain-doctor.<env lower>.
STALL_MIN=$(_dd_int "${DRAIN_DOCTOR_STALL_MIN:-}" 120 1 10080)
COLLAPSE=$(_dd_int "${DRAIN_DOCTOR_COLLAPSE:-}" 1 0 1)
TABLE_HOUR=$(_dd_int "${DRAIN_DOCTOR_TABLE_HOUR:-}" 8 0 23)
TAIL_LINES=$(_dd_int "${DRAIN_DOCTOR_LOG_TAIL_LINES:-}" 200000 1000 5000000)
ROWS_MAX_AGE=$(_dd_int "${DRAIN_DOCTOR_ROWS_MAX_AGE_S:-}" 900 0 86400)
TABLE_MAX=$(_dd_int "${DRAIN_DOCTOR_TABLE_MAX_ROWS:-}" 40 1 500)
DD_GH_LEFT=$(_dd_int "${DRAIN_DOCTOR_GH_READS_MAX:-}" 30 0 1000)
# Slice 2, the act knobs (rows lane.drain-doctor.<env lower>).
ACT_CAP=$(_dd_int "${DRAIN_DOCTOR_ACT_CAP:-}" 2 0 10)
REDISPATCH=$(_dd_int "${DRAIN_DOCTOR_REDISPATCH:-}" 1 0 1)
RAISE_BUDGET=$(_dd_int "${DRAIN_DOCTOR_RAISE_BUDGET:-}" 0 0 1)
BUDGET_CAP=$(_dd_int "${DRAIN_DOCTOR_BUDGET_CAP_S:-}" 600 1 1500)
START_TESTHOST=$(_dd_int "${DRAIN_DOCTOR_START_TESTHOST:-}" 1 0 1)
TH_GAP=$(_dd_int "${DRAIN_DOCTOR_TESTHOST_GAP_MIN:-}" 60 1 1440)
TH_WINDOW=$(_dd_int "${DRAIN_DOCTOR_TESTHOST_WINDOW_MIN:-}" 60 1 1440)
TH_MIN=$(_dd_int "${DRAIN_DOCTOR_TESTHOST_TIMEOUTS_MIN:-}" 2 1 1000)
TH_LOGS="${DRAIN_DOCTOR_TESTHOST_LOGS:-logs/merge-conductor.log logs/blocked-resolver.log logs/blocked-resolver-cron.log}"
SETTINGS_CHECK=$(_dd_int "${DRAIN_DOCTOR_SETTINGS_CHECK:-}" 1 0 1)
SETTINGS_MAX=$(_dd_int "${DRAIN_DOCTOR_SETTINGS_MAX_ROWS:-}" 200 1 5000)
# Slice 4, the main-red knobs.
MAIN_RED=$(_dd_int "${DRAIN_DOCTOR_MAIN_RED:-}" 1 0 1)
MR_MIN=$(_dd_int "${DRAIN_DOCTOR_MAIN_RED_MIN_PRS:-}" 2 2 50)
MR_WIN=$(_dd_int "${DRAIN_DOCTOR_MAIN_RED_WINDOW_MIN:-}" 120 10 1440)
MR_LABELS="${DRAIN_DOCTOR_MAIN_RED_LABELS:-ai-build,hotfix,fix-main-red}"
[[ "$MR_LABELS" =~ ^[A-Za-z0-9._-]+(,[A-Za-z0-9._-]+)*$ ]] || MR_LABELS=ai-build,hotfix,fix-main-red
SEV="${DRAIN_DOCTOR_SEVERITY:-warn}"
case "$SEV" in info|warn|critical) ;; *) SEV=warn ;; esac

NOW=$(date -u +%s)
if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ "${DRAIN_DOCTOR_NOW:-}" =~ ^[0-9]+$ ]]; then NOW="$DRAIN_DOCTOR_NOW"; fi
DAY=$(date -u -d "@$NOW" +%Y%m%d 2>/dev/null || date -u -r "$NOW" +%Y%m%d)
HOUR=$(date -u -d "@$NOW" +%H 2>/dev/null || date -u -r "$NOW" +%H)

if command -v flock >/dev/null 2>&1; then
  mkdir -p "$H/locks" 2>/dev/null
  exec 9>"$H/locks/drain-doctor.lock" || exit 0
  flock -n 9 || { log "run status=locked"; exit 0; }
fi

ROWS_FILE="$H/state/merge-conductor/pr-state.tsv"
MC_LOG_FILE="$H/logs/merge-conductor.log"
W=$(mktemp -d "${TMPDIR:-/tmp}/drain-doctor.XXXXXX") || { log "run status=no-temp-dir"; exit 0; }
trap 'rm -rf "$W"; command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset; true' EXIT

# No rows or stale rows: no PR is read, but the test-host and settings checks
# (slice 2) still run, since neither needs the conductor rows.
ROWS=ok
if [ ! -r "$ROWS_FILE" ]; then ROWS=no-rows; log "rows status=no-rows file=state/merge-conductor/pr-state.tsv"
else
  MT=$(date -r "$ROWS_FILE" +%s 2>/dev/null) || MT=0
  AGE=$(( $(date -u +%s) - MT ))
  if [ "$ROWS_MAX_AGE" -gt 0 ] && [ "$AGE" -gt "$ROWS_MAX_AGE" ]; then
    ROWS=rows-stale; log "rows status=rows-stale age=${AGE}s limit=${ROWS_MAX_AGE}s"
  fi
fi

if [ "$ROWS" = ok ]; then dd_rows "$ROWS_FILE" "$NOW" "$STALL_MIN" > "$W/rows" || : > "$W/rows"; else : > "$W/rows"; fi
dd_scan "$MC_LOG_FILE" "$TAIL_LINES" "$W/rows" > "$W/scan" 2>/dev/null || : > "$W/scan"

# The seams, each sourced only when its function is not loaded yet.
# shellcheck disable=SC1091
command -v job_ledger_claim >/dev/null 2>&1 || . "$H/bin/jobs-client.sh" 2>/dev/null || true
# shellcheck source=bin/lib/gh-rest.sh
command -v gh_rest >/dev/null 2>&1 || . "$SELF/lib/gh-rest.sh" 2>/dev/null || true
# shellcheck source=bin/lib/tracker/github-issues.sh
command -v trk_gh_comments_since >/dev/null 2>&1 || . "$SELF/lib/tracker/github-issues.sh" 2>/dev/null || true
# shellcheck source=bin/lib/gh-app-auth.sh
command -v gh_auth_for >/dev/null 2>&1 || . "$SELF/lib/gh-app-auth.sh" 2>/dev/null || true

STUCK=0 UNTICKED=0 SENT=0 ALREADY=0 DOWN=0 ACTED=0 GH0="$DD_GH_LEFT"
BUDGET=""; BUDGET_READ=0; RAISED=""
: > "$W/table"
while IFS=$'\t' read -r KEY ST _ AGEMIN WHY URL HEADSHA; do
  [ -n "$KEY" ] || continue
  IFS=$'\t' read -r _ CL ACT TICKED < <(awk -F'\t' -v k="$KEY" '$1 == k {print; exit}' "$W/scan")
  [ "${TICKED:-0}" = 1 ] || { UNTICKED=$((UNTICKED+1)); continue; }
  STUCK=$((STUCK+1))
  [ -n "$CL" ] || CL="-"; [ -n "$ACT" ] || ACT="-"
  IFS=$'\t' read -r CAUSE EV < <(dd_classify "$ST" "$WHY" "$CL")
  HRS=$(awk -v m="$AGEMIN" 'BEGIN{printf "%.1f", m/60}')
  SLUG="${KEY%#*}"; NUM="${KEY##*#}"
  # Seen today? rc 0 yes, 2 no, anything else: the ledger did not answer.
  SEEN=1
  if command -v job_ledger_get >/dev/null 2>&1; then
    job_ledger_get drain_doctor "$KEY $DAY" >/dev/null 2>&1; SEEN=$?
  fi
  QUESTION=""
  if [ "$SEEN" = 2 ] && [ "$DD_GH_LEFT" -gt 0 ]; then
    command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$SLUG" >/dev/null 2>&1 || true; }
    mkdir -p "$W/gh"
    dd_owner_question "$SLUG" "$NUM" "$NOW" "$((STALL_MIN * 60))" "$W/gh" > "$W/q" 2>/dev/null && QUESTION=$(cat "$W/q")
  fi
  if [ -n "$QUESTION" ]; then
    IFS=$'\t' read -r QN QAT QTXT QREC <<<"$QUESTION"
    CAUSE="owner-question"
    EV="open owner question on $QN since $QAT: $QTXT"
  fi
  IFS=$'\t' read -r NEXT DEFAULT < <(dd_advice "$CAUSE")
  [ -n "$QUESTION" ] && NEXT="Answer the question on $QN. Recommended answer: $QREC"
  # ACT (slice 2): the allowed list only, never on an owner question.
  ACTION="-"
  if [ -z "$QUESTION" ]; then
    case "$CAUSE" in
      prequeue-red|queue-ejected)
        SUITE=$(dd_suite_of "$EV") || SUITE=""
        # A queue ejection that names a failing check (or a second ejection) is
        # enough: the resolver's merged-tree-red rung reads the CI log itself.
        if [ -z "$SUITE" ] && [ "$CAUSE" = queue-ejected ] && CHK=$(dd_check_of "$EV $WHY"); then SUITE="check ${CHK:0:80}"; fi
        if [ -z "$SUITE" ]; then ACTION="none(no-suite)"
        elif [ "$REDISPATCH" != 1 ]; then ACTION="off(redispatch)"
        elif ! PROJ=$(dd_project_of "$H" "$SLUG"); then ACTION="none(no-project)"
        else
          ARC=0; N=$(dd_attempt "$KEY" "$HEADSHA" redispatch "$ACT_CAP") || ARC=$?
          case "$ARC" in
            0) if dd_redispatch "$H" "$PROJ" "$KEY"; then
                 ACTION="redispatch#$N"
                 log "act $KEY redispatch attempt $N of $ACT_CAP: BR_ONLY_PR=$KEY bin/blocked-resolver.sh $PROJ (suite $SUITE, head ${HEADSHA:0:8})"
               else ACTION="none(no-resolver)"; fi ;;
            3) ACTION="capped(redispatch)"
               NEXT="The doctor re-dispatched the resolver $ACT_CAP times on head ${HEADSHA:0:8} and $SUITE is still red. $NEXT" ;;
            *) ACTION="ledger-down(redispatch)" ;;
          esac
        fi ;;
      prequeue-timeout)
        if [ "$BUDGET_READ" = 0 ]; then BUDGET=$(dd_step_budget "$SELF/lib") || BUDGET=""; BUDGET_READ=1; fi
        if [ -z "$BUDGET" ]; then ACTION="none(budget-unread)"
        elif [ "$BUDGET" = 0 ]; then ACTION="none(budget-off)"
          EV="$EV; conductor step budget is off (MC_STEP_TIMEOUT_S 0)"
        elif [ -n "$RAISED" ]; then
          # One raise per run covers every prequeue-timeout PR of the run.
          ACTION="raise-budget#shared"
        elif [ "$BUDGET" -ge "$BUDGET_CAP" ]; then
          ACTION="none(budget-at-cap)"
          EV="$EV; conductor step budget ${BUDGET}s is at or over the cap ${BUDGET_CAP}s"
        else
          NEWB=$((BUDGET * 2)); [ "$NEWB" -gt "$BUDGET_CAP" ] && NEWB=$BUDGET_CAP
          CMD="bin/harness-ctl.sh set merge-conductor MC_STEP_TIMEOUT_S $NEWB"
          EV="$EV; conductor step budget ${BUDGET}s (mc_step_timeout_s prequeue), under the cap ${BUDGET_CAP}s"
          if [ "$RAISE_BUDGET" != 1 ]; then
            ACTION="off(raise-budget)"
            NEXT="Check the test host load, then run: $CMD (DRAIN_DOCTOR_RAISE_BUDGET is 0, so the doctor writes no settings row)."
          else
            ARC=0; N=$(dd_attempt "$KEY" "$HEADSHA" raise-budget "$ACT_CAP") || ARC=$?
            case "$ARC" in
              0) if "$H/bin/harness-ctl.sh" set merge-conductor MC_STEP_TIMEOUT_S "$NEWB" </dev/null >/dev/null 2>&1; then
                   ACTION="raise-budget#$N"; BUDGET=$NEWB; RAISED=1
                   log "act $KEY raise-budget attempt $N of $ACT_CAP: $CMD"
                 else ACTION="none(settings-write-failed)"; NEXT="Run: $CMD (the doctor's write failed)."; fi ;;
              3) ACTION="capped(raise-budget)"; NEXT="The doctor raised the budget $ACT_CAP times on this head. Check the test host, then run: $CMD" ;;
              *) ACTION="ledger-down(raise-budget)" ;;
            esac
          fi
        fi ;;
    esac
  fi
  ESC=already
  case "$ACTION" in redispatch#*|raise-budget#*) SEEN=acted; ACTED=$((ACTED+1)); ESC=acted ;; esac
  case "$SEEN" in
    acted) ;;
    0) ALREADY=$((ALREADY+1)) ;;
    2)
      CRC=1
      command -v job_ledger_claim >/dev/null 2>&1 && { job_ledger_claim drain_doctor "$KEY $DAY" escalated 86400 escalated "$CAUSE" >/dev/null 2>&1; CRC=$?; }
      case "$CRC" in
        0) TEXT="$KEY stuck ${HRS}h in $ST: cause $CAUSE. Evidence: ${EV:0:300}. Recommended next step: $NEXT Default if no reply: $DEFAULT $URL"
           "$H/bin/lane-alert.sh" --severity "$SEV" --id "drain-doctor-${KEY//[^A-Za-z0-9]/_}-$DAY" drain-doctor "$TEXT" >/dev/null 2>&1 || true
           ESC=sent; SENT=$((SENT+1)) ;;
        3) ESC=already; ALREADY=$((ALREADY+1)) ;;
        *) ESC=ledger-down; DOWN=$((DOWN+1)) ;;
      esac ;;
    *) ESC=ledger-down; DOWN=$((DOWN+1)) ;;
  esac
  log "row $KEY state=$ST hours=$HRS cause=$CAUSE esc=$ESC act=$ACTION evidence=${EV:0:160}"
  printf '%s / %s / %sh / %s / %s\n' "$KEY" "$ST" "$HRS" "$CAUSE" "${ACT:0:120}" >> "$W/table"
done < "$W/rows"

TABLE=none
if [ "$COLLAPSE" != 1 ]; then TABLE=off
elif [ "$STUCK" = 0 ]; then TABLE=none
elif [ "$((10#$HOUR))" -lt "$TABLE_HOUR" ]; then TABLE=early
else
  CRC=1
  command -v job_ledger_claim >/dev/null 2>&1 && { job_ledger_claim drain_doctor_table "$DAY" sent 86400 sent >/dev/null 2>&1; CRC=$?; }
  case "$CRC" in
    0) BODY=$(head -n "$TABLE_MAX" "$W/table" | awk 'BEGIN{ORS=""} {print (NR>1 ? " ;; " : "") $0}')
       MORE=$((STUCK - TABLE_MAX)); [ "$MORE" -gt 0 ] && BODY="$BODY ;; +$MORE more in logs/drain-doctor.log"
       "$H/bin/lane-alert.sh" --severity "$SEV" --id "drain-doctor-table-$DAY" drain-doctor \
         "drain-doctor daily table $DAY: $STUCK stuck PRs (PR / state / hours / cause / last action): $BODY" >/dev/null 2>&1 || true
       TABLE=sent ;;
    3) TABLE=already ;;
    *) TABLE=ledger-down ;;
  esac
fi
# ACT 3 — the test host: gate timeouts AND every started host over its cores.
TH=off
if [ "$START_TESTHOST" = 1 ]; then
  # shellcheck disable=SC2086 # the knob is a space-separated list of relative paths
  TH_FILES=(); for f in $TH_LOGS; do case "$f" in /*|*..*) continue ;; esac; TH_FILES+=("$H/$f"); done
  TOUTS=$(dd_gate_timeouts "$NOW" "$TH_WINDOW" ${TH_FILES[@]+"${TH_FILES[@]}"})
  if [ "${TOUTS:-0}" -lt "$TH_MIN" ]; then TH="quiet(timeouts=${TOUTS:-0})"
  elif [ ! -x "$H/bin/testhost-tick.sh" ]; then TH="no-testhost-tick"
  else
    "$H/bin/testhost-tick.sh" load > "$W/load" 2>/dev/null </dev/null || true
    if ! OVER=$(dd_overloaded "$W/load"); then TH="not-overloaded(timeouts=$TOUTS)"
    else
      CRC=1
      command -v job_ledger_claim >/dev/null 2>&1 && { job_ledger_claim drain_doctor_testhost "slot $((NOW / (TH_GAP * 60)))" started 86400 started >/dev/null 2>&1; CRC=$?; }
      case "$CRC" in
        0) "$H/bin/testhost-tick.sh" start-one > "$W/start" 2>/dev/null </dev/null || true
           RES=$(sed -n 's/^start-one-result: //p' "$W/start" | tail -n 1); RES="${RES:-unknown}"
           TH="start-one($RES)"
           "$H/bin/lane-alert.sh" --severity "$SEV" --id "drain-doctor-testhost-$((NOW / (TH_GAP * 60)))" drain-doctor \
             "drain-doctor: $TOUTS gate timeout lines in ${TH_WINDOW}m and every started test host is over its cores ($OVER). Started one stopped test host: $RES. At most one start per ${TH_GAP}m. The testhost-tick lane stops it again after TESTHOST_IDLE_STOP_MIN idle minutes; no manual stop is needed." >/dev/null 2>&1 || true ;;
        3) TH="capped(one start per ${TH_GAP}m)" ;;
        *) TH="ledger-down" ;;
      esac
    fi
  fi
fi
log "testhost $TH"

# ACT 4 — settings applied: a per-project lane row the lane does not read.
SETS=off SMIS=0
if [ "$SETTINGS_CHECK" = 1 ]; then
  SETS=no-lane-gate
  if command -v lane_knob >/dev/null 2>&1 && [ -r "$H/state/settings-cache.json" ]; then
    command -v _lg_registry >/dev/null 2>&1 && _lg_registry >/dev/null 2>&1
    REG="${_LG_REG_OUT:-$H/catalog/lanes.json}"
    dd_settings_check "$H/state/settings-cache.json" "$REG" "$H" "$SETTINGS_MAX" > "$W/settings" 2>/dev/null || : > "$W/settings"
    SETS=ok
    while IFS=$'\t' read -r SROW SVAL SEFF SWHY; do
      [ -n "$SROW" ] || continue
      SMIS=$((SMIS+1)); SESC=already
      CRC=1
      command -v job_ledger_claim >/dev/null 2>&1 && { job_ledger_claim drain_doctor_setting "$SROW $DAY" escalated 86400 escalated >/dev/null 2>&1; CRC=$?; }
      case "$CRC" in
        0) "$H/bin/lane-alert.sh" --severity "$SEV" --id "drain-doctor-setting-${SROW//[^A-Za-z0-9]/_}-$DAY" drain-doctor \
             "drain-doctor: settings row $SROW = $SVAL does not take effect: the lane reads ${SEFF}. Why: $SWHY. Recommended next step: set the fleet row (bin/harness-ctl.sh set <lane> <ENV> <value>) or make the lane read its knobs per project. Default if no reply: the lane keeps ${SEFF}; the doctor asks again on the next UTC day." >/dev/null 2>&1 || true
           SESC=sent ;;
        3) SESC=already ;;
        *) SESC=ledger-down ;;
      esac
      log "setting $SROW value=$SVAL effective=$SEFF esc=$SESC why=${SWHY:0:160}"
    done < "$W/settings"
  fi
fi
# MAIN-RED (slice 4): one suite that holds 2+ PRs or batches, red on main too.
MR=off MRN=0
if [ "$MAIN_RED" = 1 ]; then
  MR=ok
  # shellcheck source=bin/lib/deployment.sh
  [ -n "${HARNESS_REPO:-}" ] || . "$SELF/lib/deployment.sh" 2>/dev/null || true
  # shellcheck source=bin/lib/tracker.sh
  command -v tracker_create >/dev/null 2>&1 || . "$SELF/lib/tracker.sh" 2>/dev/null || true
  MR_SE=$((NOW - MR_WIN * 60))
  MR_SINCE=$(date -u -d "@$MR_SE" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || date -u -r "$MR_SE" '+%Y-%m-%d %H:%M:%S')
  ddm_suites "$MC_LOG_FILE" "$TAIL_LINES" "$MR_SINCE" "${HARNESS_REPO:-}" "$H/state/ci-batch-red/runs" "$MR_SE" > "$W/mr" 2>/dev/null || : > "$W/mr"
  while IFS=$'\t' read -r MS MNP MND MPL MDL MEV; do
    [ -n "$MS" ] || continue
    [ "$MNP" -ge "$MR_MIN" ] || [ "$MND" -ge "$MR_MIN" ] || continue
    MRN=$((MRN+1))
    IFS=$'\t' read -r MMAIN MVERD MFR MNG < <(ddm_main "$H/state/selection-gate/baseline" "$H/state/selection-gate/prime.tsv" "$MS" || printf -- '-\tnone\t-\t-\n')
    MESC=none
    if [ "$MVERD" = red ]; then
      MLINE=$(ddm_fail_line "$H/builds" "$MS" 20) || MLINE="$MEV"
      command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$HARNESS_REPO" >/dev/null 2>&1 || true; }
      DDM_RES=""; ddm_act "$H" "$HARNESS_REPO" "$MS" "$MMAIN" "$MFR" "$MNG" "$MPL" "$MDL" "$MLINE" "$MR_LABELS"
      MESC="${DDM_RES:-ledger-down}"
    fi
    log "mainred $MS prs=$MNP drafts=$MND main=${MMAIN:0:12} on_main=$MVERD first_red=${MFR:0:12} newest_green=${MNG:0:12} esc=$MESC"
  done < "$W/mr"
fi
log "run status=ok stuck=$STUCK unticked=$UNTICKED sent=$SENT already=$ALREADY acted=$ACTED ledger_down=$DOWN gh_reads=$((GH0 - DD_GH_LEFT)) table=$TABLE testhost=$TH settings=$SETS mismatches=$SMIS mainred=$MR mainred_suites=$MRN stall_min=$STALL_MIN collapse=$COLLAPSE rows=$ROWS"
exit 0
