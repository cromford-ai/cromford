# shellcheck shell=bash
# bin/merge-conductor.d/bh-11923-lead-enqueue.sh — rule A of BH-11923: the
# conductor itself puts a cleared lead PR into the queue. Sourced by
# bin/merge-conductor.sh (the BH-7453 fragment block); functions only.
#
# WHY. A `lead-unpinned` PR waited for a person to run bin/lead-enqueue.sh.
# Every gate that person relied on is in the tool, and it reads the head, the
# verdict and the note again, live. So the tick runs the same tool, with no
# gate left out and none added in a second place.
#
# mc_lead_enqueue_step — called by the lead-unpinned arm (fragment 3700) after
#   it wrote the `lead-unpinned` ready-why note, which gate 3 of the tool reads.
#   Reads the pr_worker's globals.
#   rc 0  Mergify confirmed the PR: the row is QUEUED, as after a normal enqueue
#   rc 1  not queued: the arm says "left for the lead" as before, the row stays
#         lead-unpinned, and the next tick tries again
#
# One `merge` budget unit per run, given back when the PR did not go in. After
# MC_LEAD_ENQUEUE_ALERT_N failures in a row on one head (rc 1, 4 or 75; a gate
# answer, rc 3, never counts): one warn alert per (PR, head).
#
# Log lines: LEAD_ENQUEUED, LEAD_ENQUEUE_WOULD, LEAD_ENQUEUE_HELD and
# LEAD_ENQUEUE_FAILED (once per head and rc).

# _mc_le_say <word> <why> — one log line per (PR, head, word).
_mc_le_say() {
  mc_attempt_has "leadenqlog $KEY $HEAD $1" 2>/dev/null && return 0
  mc_attempt_put "leadenqlog $KEY $HEAD $1"
  mc_log "$1 $KEY $HEAD — $2"
}

mc_lead_enqueue_step() {
  local tool="$MC_H/bin/lead-enqueue.sh" out="" rc=0 n=0 base max reask
  # Rows: lane.merge-conductor.mc_lead_enqueue (fallback 1) and
  # lane.merge-conductor.mc_lead_enqueue_alert_n (fallback 6).
  [ "$(_mc_rqc_knob MC_LEAD_ENQUEUE 1)" != 0 ] || return 1
  [ -r "$tool" ] || return 1
  if [ "${MERGES:-0}" != 1 ]; then
    _mc_le_say LEAD_ENQUEUE_WOULD "would run bin/lead-enqueue.sh (merge mode off)"; return 1
  fi
  # A lane-run machine lands nothing without the project lease (BH-6495, BH-6890).
  if [ "${MC_ON_MACHINE:-}" = 1 ] && ! { [ "${MC_LEASED_RUN:-}" = 1 ] && [ -n "${MC_LEASE_FENCE:-}" ]; }; then
    mc_defer_word land "$KEY"; return 1
  fi
  mc_lease_fence_ok || return 1
  if mc_same_head_hold "$KEY" "$HEAD"; then
    _mc_le_say LEAD_ENQUEUE_HELD "this head is the culprit of a failed merge batch; only a new head clears it"; return 1
  fi
  mc_step enqueue
  mc_tick_budget_take "$P" merge "$MERGE_BUDGET" || { budget_spent "$P" merge "$KEY"; return 1; }

  # Failures in a row: all of this head's, less those before its last success.
  n=$(mc_attempt_count leadenqfail "$KEY" "$HEAD"); base=$(mc_attempt_tail leadenqok "$KEY" "$HEAD" last)
  [[ "$n" =~ ^[0-9]+$ ]] || n=0
  [[ "$base" =~ ^[0-9]+$ ]] && [ "$base" -le "$n" ] || base=0
  max=$(_mc_rqc_knob MC_LEAD_ENQUEUE_ALERT_N 6)
  # The queue command is posted again after MC_REQUEUE_REASK_S; after the alert
  # count, after the tool's own MC_MERGIFY_REASK_S. 0 (no alert) paces like 6.
  reask=""; [ $((n - base)) -lt "$([ "$max" -gt 0 ] && echo "$max" || echo 6)" ] && reask=$(_mc_rqc_knob MC_REQUEUE_REASK_S 240)

  out=$(HARNESS="$MC_H" LE_REASK_S="$reask" bash "$tool" "$SLUG" "$NUM" "$HEAD" 2>/dev/null </dev/null) || rc=$?
  out=$(grep '^LEAD-ENQUEUE ' <<<"$out" | tail -1)
  if [ "$rc" = 0 ]; then
    [ "$n" -gt "$base" ] && mc_attempt_put "leadenqok $KEY $HEAD $n"
    mc_count_inc "$P" merges >/dev/null
    command -v ae_mark >/dev/null 2>&1 && ae_mark "$P" asked "$KEY" "$HEAD"
    mc_attempt_clear crdequeue "$KEY" "$HEAD" 2>/dev/null
    mc_log "LEAD_ENQUEUED $KEY $HEAD — ${out:-bin/lead-enqueue.sh rc 0}; the conductor settles it when the queue merges it"
    [ -n "${MC_LANDED_FILE:-}" ] && printf 'queued %s\n' "$KEY" >> "$MC_LANDED_FILE"
    mc_transition "$KEY" QUEUED "lead PR enqueued at ${HEAD:0:8}, confirmed by Mergify" "$HEAD" "$REVIEWED" "$URL" "$VERDICT" "$MSTATE" "$REC" >/dev/null
    command -v mclc_put >/dev/null 2>&1 && mclc_put in_queue "$P" "$SLUG" "$BR" "$NUM" "$HEAD" "lead PR enqueued in the $PROVIDER merge queue at ${HEAD:0:8}"
    return 0
  fi
  mc_tick_budget_give "$P" merge
  _mc_le_say "LEAD_ENQUEUE_FAILED rc=$rc" "${out:-bin/lead-enqueue.sh gave no answer}; tried again on the next tick"
  case "$rc" in 1|4|75) ;; *) return 1 ;; esac
  mc_attempt_put_n leadenqfail "$KEY" "$HEAD"; n=$((n + 1))
  if [ "$max" -gt 0 ] && [ $((n - base)) -ge "$max" ] && ! mc_attempt_has "leadenqalert $KEY $HEAD" 2>/dev/null; then
    mc_attempt_put "leadenqalert $KEY $HEAD"
    [ -x "$MC_H/bin/lane-alert.sh" ] && "$MC_H/bin/lane-alert.sh" --severity warn --id "lead-enqueue:$KEY:${HEAD:0:12}" merge-conductor \
      "$KEY is cleared by the lead, but $((n - base)) tries in a row did not put it in the merge queue. The conductor still tries. Last answer: ${out:-none}. PR: $URL" >/dev/null 2>&1 || true
  fi
  return 1
}
