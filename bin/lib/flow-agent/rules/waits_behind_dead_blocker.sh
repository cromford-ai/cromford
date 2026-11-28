#!/bin/bash
# bin/lib/flow-agent/rules/waits_behind_dead_blocker.sh — flow_rule_waits_behind_dead_blocker <record-file>
# (BH-9924.6, #9957). Sourced by cause.sh.
# owner: BH-9924.6 (#9957)
# MATCH (rc 0): the child waits (a current ready|buildable verdict, no open PR
# of its own) behind a HARD blocker that is open, has no live job, no open and
# no merged PR, and no active queue row (queued|ready|claimed): nothing moves
# it. The pick is _FA_JQ_DEAD in gates.sh, the same one the arm uses.
# rc 2: a hard blocker whose state, PR or job was not read. rc 1 otherwise.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
flow_rule_waits_behind_dead_blocker() {
  local rc
  [ -n "${_FA_JQ_DEAD:-}" ] || return 2
  rc=$(jq -r "($_FA_JQ_CHILD_READY) as \$ready | ($_FA_JQ_DEAD) as \$d
      | if \$ready | not then 1
        elif \$d != null then 0
        elif ((.unread // []) | index(\"blockers\")) != null then 2
        elif any((.blockers // [])[]; .kind == \"hard\" and (.state == null or .pr_unread == true or .live_job == null)) then 2
        else 1 end" "$1" 2>/dev/null)
  case "$rc" in 0|1|2) return "$rc" ;; *) return 2 ;; esac
}
