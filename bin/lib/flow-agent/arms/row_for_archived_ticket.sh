#!/bin/bash
# bin/lib/flow-agent/arms/row_for_archived_ticket.sh — flow_arm_row_for_archived_ticket <record-file>
# (BH-9924.5, #9957). Sourced by act.sh after its claim.
# owner: BH-9924.5 (#9957)
# rc 0 done, 1 failed, 3 refused; stdout is the detail.
#   A `claimed` row is never changed: a live build owns it. One report line in
#   logs/flow-agent.log, refused `reported claimed-row`.
#   Else flow_gate_reread (the row status is still the record's), then
#   POST /api/queue/action {action:drop, reason:"DROPPED by flow-agent
#   (archived ticket)", actor:flow-agent}: ready|queued -> failed. 200 (dropped
#   or already) is done, after=queue:failed; 409 is refused state-moved.
#   It starts no machine and writes nothing else.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
FA_ARCH_DROP_REASON="DROPPED by flow-agent (archived ticket)"
flow_arm_row_for_archived_ticket() {
  local rec="${1:-}" p k st r body out rc
  p=$(jq -r '.project // empty' "$rec"); k=$(jq -r '.key // empty' "$rec"); st=$(jq -r '.queue.status // empty' "$rec")
  if [ "$st" = claimed ]; then
    fa_log "report $p $k row_for_archived_ticket claimed row kept: a live build owns it"
    echo "reported claimed-row"; return 3
  fi
  r=$(flow_gate_reread "$rec" row_for_archived_ticket) || { echo "${r#refused }"; return 3; }
  body=$(jq -nc --arg p "$p" --arg k "$k" --arg r "$FA_ARCH_DROP_REASON" '{action:"drop", project:$p, key:$k, reason:$r, actor:"flow-agent"}')
  out=$(_jobs_req POST /api/queue/action "$body"); rc=$?
  case "$rc" in
    0) FLOW_ARM_AFTER="queue:failed"; echo "drop $(jq -r '.decision // "dropped"' <<<"$out" 2>/dev/null)"; return 0 ;;
    9) echo state-moved; return 3 ;;
    *) echo "drop rc=$rc"; return 1 ;;
  esac
}
