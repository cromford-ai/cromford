# shellcheck shell=bash
# bin/merge-conductor.d/bh-8935-queue-clear.sh - NO VERDICT ROW, OR AN OPEN
# SELF-CHECK REFUSAL, IS NOT READY (BH-8935). Sourced by bin/merge-conductor.sh
# (the BH-7453 fragment block).
#
# mc_queue_clear_hold — pr_worker calls it right after mc_ovh_ready_hold, with
# pr_worker's STATE, WHY, SLUG, NUM, KEY, HEAD, URL, REC, JOB, ACTIONS and KILL
# in scope, above every arm that labels, asks Mergify or merges. It asks the
# one decider, qc_decide strict (bin/lib/queue-clear.sh):
#   * rc 0: the row stays READY and QC_OK=<slug>#<num>@<head>, so
#     mc_enqueue_mergify does not decide the same head twice;
#   * no-verdict-row (the #3531 shape: no record verdict, no ledger row, no
#     lead row; only the conductor's own re-review approved it): WAIT_LEAD, and
#     ONE lead review is asked per (PR, head) through bin/lead-verdict.sh
#     request. The attempts mark `leadreq <key> <head>` (shared with BH-8890) is
#     written BEFORE the ask, so a crash costs one ask, never a storm. A failed
#     ask is logged and not retried on that head;
#   * selfcheck-open: WAIT_LEAD naming the rule ids, no ask (the lead-review
#     lane owns the refusal: a body edit, a push or a newer lead row ends it);
#   * rc 2 (a reader could not be read): WAIT_LEAD this tick, no mark, no ask.
# One QUEUE_CLEAR_REFUSED line per (key, head, class) (attempts mark `qcref`).
# Observe mode or the kill switch: held, a WOULD line, no mark, no ask.
# The row is re-derived every tick, so the tick after the verdict is READY.
# shellcheck source=bin/lib/queue-clear.sh
command -v qc_decide >/dev/null 2>&1 || { [ -r "${BASH_SOURCE[0]%/*}/../lib/queue-clear.sh" ] && . "${BASH_SOURCE[0]%/*}/../lib/queue-clear.sh"; }

# _mc_qc_refused_once <class> <text> — the refusal line, once per (key, head, class).
_mc_qc_refused_once() {
  mc_attempt_has "qcref $KEY $HEAD $1" 2>/dev/null && return 0
  mc_attempt_put "qcref $KEY $HEAD $1"
  mc_log "$KEY QUEUE_CLEAR_REFUSED $1 on ${HEAD:0:8} ($URL): $2"
}

mc_queue_clear_hold() {
  [ "${STATE:-}" = READY ] || return 0
  [ -n "${KEY:-}" ] && [ -n "${HEAD:-}" ] && [ -n "${SLUG:-}" ] && [ -n "${NUM:-}" ] && [ -n "${URL:-}" ] || return 0
  command -v qc_decide >/dev/null 2>&1 || return 0
  local h8="${HEAD:0:8}" out rc=0 cls txt req
  out=$(qc_decide strict "$SLUG" "$NUM" "$HEAD" "$URL" "${REC:--}" "${JOB:--}") || rc=$?
  out="${out%%$'\n'*}"; cls="${out%%$'\t'*}"; txt="${out#*$'\t'}"
  if [ "$rc" = 0 ]; then
    QC_OK="$SLUG#$NUM@$HEAD"
    return 0
  fi
  STATE=WAIT_LEAD
  if [ "$rc" != 1 ]; then
    WHY="WAIT_LEAD queue clear undecidable on $h8 (${cls:-unknown}): held this tick"
    mc_log "$KEY WAIT_LEAD on $h8: ${txt:-the queue-clear check could not decide} — held this tick, nothing asked"
    return 0
  fi
  case "$cls" in
    selfcheck-open)
      WHY="WAIT_LEAD self-check refused $h8: ${txt##*: }; fix the body or push"
      _mc_qc_refused_once selfcheck-open "$txt"
      return 0 ;;
    no-verdict-row) ;;
    *) WHY="WAIT_LEAD queue clear refused $h8 (${cls:-unknown})"
       _mc_qc_refused_once "${cls:-unknown}" "$txt"
       return 0 ;;
  esac
  WHY="WAIT_LEAD no verdict row on $h8: no record, ledger or lead verdict"
  _mc_qc_refused_once no-verdict-row "$txt"
  if [ "${ACTIONS:-0}" != 1 ] || [ "${KILL:-0}" = 1 ]; then
    mc_log "$KEY WOULD request a lead review of $h8 (no verdict row, observe mode: nothing sent)"
    return 0
  fi
  mc_attempt_has "leadreq $KEY $HEAD" 2>/dev/null && return 0
  # BH-10644's moved-head ask on this head counts as the one ask.
  mc_attempt_has "mhreq $KEY $HEAD" 2>/dev/null && return 0
  # The mark before the send: a crash costs one ask, never a storm.
  mc_attempt_put "leadreq $KEY $HEAD"
  req=$("$H/bin/lead-verdict.sh" request "$SLUG" "$NUM" "$HEAD" \
          --notes "auto: no verdict row on ${HEAD:0:12}" 2>&1); rc=$?
  req="${req%%$'\n'*}"; req="${req//[$'\t\r']/ }"
  if [ "$rc" = 0 ]; then
    mc_log "$KEY LEAD_REQUESTED on $h8: ${req:-no output} (no verdict row; the conductor's own re-review alone does not clear it)"
  else
    mc_log "$KEY LEAD_REQUEST_FAILED rc=$rc on $h8: ${req:-no output} — not retried on this head"
  fi
  return 0
}
