#!/bin/bash
# bin/lib/flow-agent/rules/pr_conflict.sh — flow_rule_pr_conflict <record-file>:
# rc 0 match, 1 no match, 2 an input is unread (BH-9958). Sourced by cause.sh.
# owner: BH-9924.8 (#9958)
#   rc 1  no open PR on the record, even when the open-PR list is unread:
#         the arm can act only on a PR the pass read, and a ticket in normal
#         flow must not turn unreadable (tracer D13).
#   rc 2  an open PR, and `pr` is in unread (the PR collector failed), or the
#         pulls read of this PR failed or was capped (pr_facts.unread, or no
#         pr_facts).
#   rc 1  any mergeable_state but `dirty` (N9: GitHub answers
#         unknown while it computes, and blocked, behind, clean, unstable,
#         has_hooks and draft say nothing about a conflict).
#   rc 0  the PR is open and GitHub's mergeable_state is exactly `dirty`.
flow_rule_pr_conflict() {
  local rc
  rc=$(jq -r '
      if .open_pr == null then 1
      elif ((.unread // []) | index("pr")) != null then 2
      elif (.pr_facts | type) != "object" or .pr_facts.unread == true then 2
      elif .pr_facts.state == "open" and .pr_facts.mergeable_state == "dirty" then 0
      else 1 end' "$1" 2>/dev/null)
  case "$rc" in 0|1|2) return "$rc" ;; *) return 2 ;; esac
}
