#!/bin/bash
# bin/lib/flow-agent/arms/parent_slices_not_filed.sh — flow_arm_parent_slices_not_filed <record-file>
# (BH-9924.7, #9957). Sourced by act.sh after its claim.
# owner: BH-9924.7 (#9957)
# rc 0 done, 1 failed, 3 refused; stdout is the detail.
# ONE slice_remainder_settle <repo> <n> <pr-url> <record-dir> (the BH-5961
# filer: its own record lock and `filed` marker, its own switch). Then stop.
#   remainder-filed:<list>  done (after=filed:<list>)
#   remainder-unknown:*     failed (the filer pages)
#   remainder-deferred:*    failed
#   remainder-skip:*        refused
# It writes no scope and edits no ticket itself.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
flow_arm_parent_slices_not_filed() {
  local rec="${1:-}" r repo n pr d out
  r=$(flow_gate_reread "$rec" parent_slices_not_filed) || { echo "${r#refused }"; return 3; }
  repo=$(jq -r '.repo // empty' "$rec"); n=$(jq -r '.slice_parent.n // empty' "$rec")
  pr=$(jq -r '.slice_parent.pr_url // empty' "$rec"); d=$(jq -r '.slice_parent.record // empty' "$rec")
  [ -n "$n" ] && [ -n "$d" ] || { echo no-slice-parent; return 1; }
  command -v slice_remainder_settle >/dev/null 2>&1 || { echo no-settle; return 1; }
  out=$(slice_remainder_settle "$repo" "$n" "$pr" "$d" 2>/dev/null | tail -1)
  case "$out" in
    remainder-filed:*) FLOW_ARM_AFTER="filed:${out#remainder-filed:}"; echo "$out"; return 0 ;;
    remainder-skip:*) echo "$out"; return 3 ;;
    *) echo "${out:-remainder-unknown:no-answer}"; return 1 ;;
  esac
}
