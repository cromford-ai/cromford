#!/bin/bash
# bin/lib/flow-agent/arms/ready_not_queued.sh — flow_arm_ready_not_queued <record-file>
# (BH-9924.4, #9957). Sourced by act.sh after its claim.
# owner: BH-9924.4 (#9957)
# rc 0 done, 1 failed, 3 refused; stdout is the detail.
#   1 flow_gate_reread: still no build_queue row for the key.
#   2 the triage action of arms/answered_not_retriaged.sh (_fa_triage_nudge):
#     GitHub-issues/Jira/Linear fa_nudge untriaged; an in-app board its own
#     scoped triage route. done only after the 2xx or the inserted nudge.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
_FA_ARM_RNQ_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
flow_arm_ready_not_queued() {
  local rec="${1:-}" r
  if ! declare -F _fa_triage_nudge >/dev/null 2>&1; then
    # shellcheck source=bin/lib/flow-agent/arms/answered_not_retriaged.sh
    . "$_FA_ARM_RNQ_DIR/answered_not_retriaged.sh" 2>/dev/null
  fi
  declare -F _fa_triage_nudge >/dev/null 2>&1 || { echo no-triage-helper; return 1; }
  r=$(flow_gate_reread "$rec" ready_not_queued) || { echo "${r#refused }"; return 3; }
  _fa_triage_nudge "$rec"
}
