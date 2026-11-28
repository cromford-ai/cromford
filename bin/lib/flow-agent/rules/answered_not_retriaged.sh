#!/bin/bash
# bin/lib/flow-agent/rules/answered_not_retriaged.sh — flow_rule_answered_not_retriaged <record-file>
# (BH-9924.4, #9957). Sourced by cause.sh.
# owner: BH-9924.4 (#9957)
# MATCH (rc 0): the verdict is needs_clarification and current, and the newest
# human comment (collect.d/comments.sh) is newer than triaged_at by at least
# fa_stall_min minutes (the row flow_agent.stall_min, else FLOW_AGENT_STALL_MIN,
# else 20). rc 2: a candidate whose comments were not read, or whose triaged_at
# does not parse. rc 1 otherwise (no human comment after triage included).
flow_rule_answered_not_retriaged() {
  local rc
  rc=$(jq -r --argjson s "$(fa_stall_min)" '
      def ep(x): (x // "" | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601?) // null;
      ((.verdict // "") | gsub("^\\s+|\\s+$"; "") | ascii_downcase | gsub("-"; "_")) as $v
      | if $v != "needs_clarification" or .verdict_current != true then 1
        elif .newest_human_comment_at == null and ((.unread // []) | index("comments")) != null then 2
        elif ep(.triaged_at) == null then 2
        elif ep(.newest_human_comment_at) == null then 1
        elif (ep(.newest_human_comment_at) - ep(.triaged_at)) >= ($s * 60) then 0
        else 1 end' "$1" 2>/dev/null)
  case "$rc" in 0|1|2) return "$rc" ;; *) return 2 ;; esac
}
