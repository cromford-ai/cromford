#!/bin/bash
# bin/lib/flow-agent/rules/row_for_archived_ticket.sh — flow_rule_row_for_archived_ticket <record-file>
# (BH-9924.5, #9957). Sourced by cause.sh.
# owner: BH-9924.5 (#9957)
# MATCH (rc 0): the build_queue row is queued, ready or claimed AND the ticket
# is archived (collect.d/archived.sh: archived == true). A null flag (the
# ticket read failed) never matches. rc 1 otherwise.
flow_rule_row_for_archived_ticket() {
  jq -e '((.queue.status // "") as $q | ($q == "queued" or $q == "ready" or $q == "claimed")) and .archived == true' "$1" >/dev/null 2>&1
  case $? in 0) return 0 ;; *) return 1 ;; esac
}
