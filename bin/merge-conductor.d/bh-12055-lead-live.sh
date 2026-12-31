# shellcheck shell=bash
# bin/merge-conductor.d/bh-12055-lead-live.sh - NO MERGE OF MAIN INTO A HEAD
# THAT A LIVE LEAD REVIEW IS READING (BH-12055). Sourced by
# bin/merge-conductor.sh (the BH-7453 fragment block); functions only, no side
# effect at source time.
#
# THE DEFECT (PR #12031). The restamp rebase of a stale schema stamp moved the
# head 57 minutes into a lead review of it, and the review ended `superseded`.
# mc_ovh_ready_hold (bh-9823-one-verdict.sh) did not hold the row: its limit is
# the total age of the request (MC_LEAD_REVIEW_WAIT_S). This hold reads the
# reviewer's lease instead, so it ends when the reviewer stops, not before.
#
# WHO ASKS. mc_rebase_gate (bin/lib/mc/rebase.sh), for the `restamp` and `land`
# rebases only: those merge main into a reviewed head that has no conflict. A
# rebase of a real conflict never asks.
#
# Fail OPEN: an answer that cannot be read holds nothing (today's path).
#
# Knobs (catalog/lanes.d/merge-conductor.knobs.d/):
#   MC_LEAD_LIVE_HOLD      1 = on (default), 0 = off: nothing is read.
#   MC_LEAD_LIVE_QUEUED_S  how long a request that nobody claimed holds, in
#                          seconds (fallback 21600); 0 = it never holds.
# The lease of a running review is the settings row lead_review_claim_stale_s
# (fallback 900), the jobs worker's own limit.
# Tests: tests/mc-restamp-waits-for-lead-review.bh-12055-test.sh.

# mc_ll_epoch <iso> — the epoch of an ISO stamp. rc 1 when it is not one: GNU
#   date reads "" and a bare word like `now` as a time, so the shape is checked.
mc_ll_epoch() {
  local ts="${1:-}"
  [ -n "$ts" ] || return 1
  [[ "$ts" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T ]] || return 1
  date -u -d "$ts" +%s 2>/dev/null
}

# mc_lead_live <slug> <num> <head> — is a lead review of this exact head live?
#   rc 0 live | rc 1 not live | rc 2 not readable. MC_LL_WHY is
#   `<status> request <id>, <age>s since ...` when a request was judged.
#   running:   live while its last beat (heartbeat_at, else updated_at) is not
#              older than the lease.
#   requested: it has no lease yet, so it is live for MC_LEAD_LIVE_QUEUED_S from
#              its last reset (reset_at), else from created_at.
#   The age is measured on the worker's clock (as_of of the same answer).
mc_lead_live() {
  local rc=0 st id beat asked asof now at lim since
  MC_LL_WHY=""
  command -v mc_ovh_lead_pending >/dev/null 2>&1 || return 2
  # Not in a $( ): the memo must live in this shell.
  mc_ovh_lead_pending "$1" "$2" "$3" >/dev/null || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  # Separated by "|", not a tab: `read` joins empty tab fields.
  IFS='|' read -r st id beat asked asof < <(jq -r '[.status, (.id | tostring), (.heartbeat_at // .updated_at // ""),
    (.reset_at // .created_at // ""), (.as_of // "")] | join("|")' <<<"${_MC_OVH_MEMO_ROW:-}" 2>/dev/null) || return 2
  now=$(mc_ll_epoch "$asof") || now=$(mc_now)
  case "$st" in
    running)
      at=$(mc_ll_epoch "$beat") || return 2
      since="its last beat"
      lim=$(setting_get lead_review_claim_stale_s 2>/dev/null) || lim=""
      case "$lim" in ''|*[!0-9]*|0*) lim=900 ;; esac ;;
    requested)
      at=$(mc_ll_epoch "$asked") || return 2
      since="it was requested"
      lim="${MC_LEAD_LIVE_QUEUED_S:-}"
      case "$lim" in ''|*[!0-9]*) lim=21600 ;; esac
      lim=$((10#$lim)) ;;
    *) return 2 ;;
  esac
  MC_LL_WHY="$st request $id, $((now - at))s since $since"
  [ "$lim" != 0 ] && [ "$((now - at))" -le "$lim" ]
}

# mc_lead_live_hold <slug> <num> <head> — rc 0 = hold the rebase of this head,
#   rc 1 = go. Go when the switch is off, no review is live, a read failed, or
#   a lead or human approval already stands on the head (it carries over the
#   rebase). A standing BLOCK is no approval. The verdicts are read only when a
#   review is live.
mc_lead_live_hold() {
  local line rc=0
  MC_LL_WHY=""
  [ "${MC_LEAD_LIVE_HOLD:-1}" != 0 ] || return 1
  mc_lead_live "$1" "$2" "$3" || return 1
  command -v vd_standing >/dev/null 2>&1 || return 1
  line=$(vd_standing "$1" "$2" "$3" 2>/dev/null) || rc=$?
  [ "$rc" != 1 ] || return 0
  [ "$rc" = 0 ] || return 1
  case "$(cut -f1,2 <<<"$line")" in
    MERGE$'\t'lead|MERGE$'\t'human|MERGE-WITH-NOTES$'\t'lead|MERGE-WITH-NOTES$'\t'human) return 1 ;;
  esac
  return 0
}
