#!/bin/bash
# bin/lib/flow-agent/rules/dependency_not_done_but_on_staging.sh — flow_rule_dependency_not_done_but_on_staging <record-file>
# (BH-9924.6, #9957). Sourced by cause.sh.
# owner: BH-9924.6 (#9957)
# MATCH (rc 0): the child waits (a current ready|buildable verdict, no open PR
# of its own) behind a blocker whose PR is MERGED while the blocker ticket is
# still open (the board is not done). REPORT ONLY: there is no arm file, so
# act.sh records `would` (log mode) or `refused no-arm`. rc 1 otherwise.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
flow_rule_dependency_not_done_but_on_staging() {
  [ -n "${_FA_JQ_CHILD_READY:-}" ] || return 2
  jq -e "($_FA_JQ_CHILD_READY) and any((.blockers // [])[]; .state == \"open\" and .pr != null and .pr.state == \"merged\")" "$1" >/dev/null 2>&1
  case $? in 0) return 0 ;; *) return 1 ;; esac
}
