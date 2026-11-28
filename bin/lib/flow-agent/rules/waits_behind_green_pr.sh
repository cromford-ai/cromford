#!/bin/bash
# bin/lib/flow-agent/rules/waits_behind_green_pr.sh — flow_rule_waits_behind_green_pr <record-file>
# (BH-9924.6, #9957). Sourced by cause.sh.
# owner: BH-9924.6 (#9957)
# MATCH (rc 0): the child waits (a current ready|buildable verdict, no open PR
# of its own) behind a HARD blocker that is open and has an open PR whose check
# runs are all green and that carries no standing BLOCK (collect.d/blockers.sh;
# the pick is _FA_JQ_GREEN in gates.sh, the same one the arm uses).
# rc 2: an open hard blocker whose state, PR, checks or BLOCK scan was not read.
# rc 1 otherwise: a red or pending check, a standing BLOCK, a soft edge.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
flow_rule_waits_behind_green_pr() {
  local rc
  [ -n "${_FA_JQ_GREEN:-}" ] || return 2
  rc=$(jq -r "($_FA_JQ_CHILD_READY) as \$ready | ($_FA_JQ_GREEN) as \$g
      | if \$ready | not then 1
        elif \$g != null then 0
        elif ((.unread // []) | index(\"blockers\")) != null then 2
        elif any((.blockers // [])[]; .kind == \"hard\" and (.state == null or .pr_unread == true
                 or (.state == \"open\" and .pr != null and .pr.state == \"open\" and (.pr.checks == null or .pr.block == null)))) then 2
        else 1 end" "$1" 2>/dev/null)
  case "$rc" in 0|1|2) return "$rc" ;; *) return 2 ;; esac
}
