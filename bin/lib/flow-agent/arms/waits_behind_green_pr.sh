#!/bin/bash
# bin/lib/flow-agent/arms/waits_behind_green_pr.sh — flow_arm_waits_behind_green_pr <record-file>
# (BH-9924.6, #9957). Sourced by act.sh after its claim.
# owner: BH-9924.6 (#9957)
# rc 0 done, 1 failed, 3 refused; stdout is the detail.
#   1 flow_gate_reread: the blocker PR is still open at the same head sha.
#   2 a STACKED build of the child on the blocker's branch, through
#     bin/launch-fastpath.sh's stack mode (FASTPATH_STACK_BASE=<PR head>,
#     FASTPATH_STACK_PARENT=<blocker id>, FASTPATH_STACK_PARENT_PR=<PR url>),
#     bounded by FLOW_AGENT_ACT_TIMEOUT_S.
#   done ONLY when launch-fastpath exits 0 AND logs/<p>.log gained a
#   `FASTPATH <KEY> (issue #...) — launched` line (after=launched:<head>).
#   124 is failed timeout; rc 1 with the key on stdout is refused declined.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
FA_ACT_TIMEOUT_S_DEFAULT=300 # knob FLOW_AGENT_ACT_TIMEOUT_S (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_ACT_TIMEOUT_S.json)

flow_arm_waits_behind_green_pr() {
  local rec="${1:-}" r p k id b head parent url to log before after out rc root="${HARNESS:-${H:-}}"
  r=$(flow_gate_reread "$rec" waits_behind_green_pr) || { echo "${r#refused }"; return 3; }
  p=$(jq -r '.project // empty' "$rec"); k=$(jq -r '.key // empty' "$rec"); id=$(jq -r '.id // empty' "$rec")
  b=$(jq -c "$_FA_JQ_GREEN" "$rec" 2>/dev/null)
  head=$(jq -r '.pr.head // empty' <<<"$b"); parent=$(jq -r '.parent // empty' <<<"$b"); url=$(jq -r '.pr.url // empty' <<<"$b")
  [ -n "$head" ] && [ -n "$parent" ] || { echo no-blocker-pr; return 1; }
  to="${FLOW_AGENT_ACT_TIMEOUT_S:-}"; [[ "$to" =~ ^[1-9][0-9]*$ ]] || to=$FA_ACT_TIMEOUT_S_DEFAULT
  log="$root/logs/$p.log"
  before=$(grep -F "FASTPATH $k (issue #" "$log" 2>/dev/null | grep -c 'launched')
  out=$(FASTPATH_STACK_BASE="$head" FASTPATH_STACK_PARENT="$parent" FASTPATH_STACK_PARENT_PR="$url" \
        timeout "$to" "$root/bin/launch-fastpath.sh" "$p" "$id" 2>/dev/null </dev/null); rc=$?
  after=$(grep -F "FASTPATH $k (issue #" "$log" 2>/dev/null | grep -c 'launched')
  if [ "$rc" = 0 ] && [ "${after:-0}" -gt "${before:-0}" ]; then
    FLOW_ARM_AFTER="launched:$head"; echo "launched stacked on $head"; return 0
  fi
  case "$rc" in
    0) echo "no-launch-line"; return 1 ;;
    124) echo timeout; return 1 ;;
    1) if grep -qF "$k" <<<"$out"; then echo declined; return 3; fi; echo "launch rc=1"; return 1 ;;
    *) echo "launch rc=$rc"; return 1 ;;
  esac
}
