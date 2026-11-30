#!/bin/bash
# bin/lib/flow-agent/rules/pr_red_same_test_as_main.sh — flow_rule_pr_red_same_test_as_main <record-file>:
# rc 0 match, 1 no match, 2 an input is unread (BH-9958). Sourced by cause.sh.
# owner: BH-9924.8 (#9958)
#   rc 1  no open PR on the record, even when the open-PR list is unread
#         (as pr_conflict.sh, tracer D13).
#   rc 2  an open PR and `pr` in unread; the pulls read failed (pr_facts.unread); a
#         main-red read failed (main_red.unread, or no main_red); the
#         main_red_pr_errors read was partial (pr_error_unread).
#   rc 1  main is not red (N11: green, none, no verdict); the live
#         freeze names no job; the PR head has no failed job; the head's job
#         is not one of main's failing jobs (N10: exact match after trim, so
#         a prefix such as test-e2e for test is no match).
#   rc 0  the verdict is red AND the PR head failed on a job main fails on.
flow_rule_pr_red_same_test_as_main() {
  local rc
  rc=$(jq -r '
      def trim: if type == "string" then gsub("^\\s+|\\s+$"; "") else "" end;
      if .open_pr == null then 1
      elif ((.unread // []) | index("pr")) != null then 2
      elif (.pr_facts | type) != "object" or .pr_facts.unread == true then 2
      elif (.main_red | type) != "object" or .main_red.unread == true or .pr_error_unread == true then 2
      elif .main_red.decision != "red" then 1
      elif ((.main_red.jobs // []) | map(trim) | map(select(. != "")) | length) == 0 then 1
      elif (.pr_facts.error | type) != "object" then 1
      elif (.pr_facts.error.job | trim) as $j | $j != "" and ((.main_red.jobs // []) | map(trim) | index($j)) != null then 0
      else 1 end' "$1" 2>/dev/null)
  case "$rc" in 0|1|2) return "$rc" ;; *) return 2 ;; esac
}
