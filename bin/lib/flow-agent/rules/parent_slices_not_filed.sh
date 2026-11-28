#!/bin/bash
# bin/lib/flow-agent/rules/parent_slices_not_filed.sh — flow_rule_parent_slices_not_filed <record-file>
# (BH-9924.7, #9957). Sourced by cause.sh.
# owner: BH-9924.7 (#9957)
# MATCH (rc 0): the parent's merged slice plan names remaining slices
# (slice_parent.remaining >= 1, collect.d/slices.sh) and no open child carries
# them (open_children == []). rc 2: the children read did not finish
# (open_children null). rc 1 otherwise: no SLICE line, an excluded remainder,
# an open child, no merged record.
flow_rule_parent_slices_not_filed() {
  local rc
  rc=$(jq -r 'if .slice_parent == null then 1
      elif (.slice_parent.remaining // 0) < 1 then 1
      elif .slice_parent.open_children == null then 2
      elif (.slice_parent.open_children | length) == 0 then 0
      else 1 end' "$1" 2>/dev/null)
  case "$rc" in 0|1|2) return "$rc" ;; *) return 2 ;; esac
}
