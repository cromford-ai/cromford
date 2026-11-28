#!/bin/bash
# bin/lib/flow-agent/arms/waits_behind_dead_blocker.sh — flow_arm_waits_behind_dead_blocker <record-file>
# (BH-9924.6, #9957). Sourced by act.sh after its claim.
# owner: BH-9924.6 (#9957)
# rc 0 done, 1 failed, 3 refused; stdout is the detail.
#   1 flow_gate_reread: the blocker still has no active queue row.
#   2 a blocker with a current ready|buildable verdict: the ready path for the
#     BLOCKER (fa_nudge untriaged, or the in-app board's triage route), then
#     the marker state/dispatch-now/<p>/<BLOCKER> = `<epoch> flow-agent:<KEY>`
#     (tmp + mv, the bin/cmd-dispatch-issue.sh format bin/fly-pool.sh reads).
#     Both ok is done (after=blocker-nudged).
#   3 a blocker that is not ready: one report line, refused `reported
#     blocker-not-ready`. The agent never edits an edge or the blocker's scope.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
_FA_ARM_DEAD_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
flow_arm_waits_behind_dead_blocker() {
  local rec="${1:-}" r p k b bk bid v cur kind repo ep out rc md root="${HARNESS:-${H:-}}"
  r=$(flow_gate_reread "$rec" waits_behind_dead_blocker) || { echo "${r#refused }"; return 3; }
  p=$(jq -r '.project // empty' "$rec"); k=$(jq -r '.key // empty' "$rec")
  repo=$(jq -r '.repo // empty' "$rec"); ep=$(jq -r '.episode // empty' "$rec")
  b=$(jq -c "$_FA_JQ_DEAD" "$rec" 2>/dev/null)
  bk=$(jq -r '.key // empty' <<<"$b"); bid=$(jq -r '.parent // empty' <<<"$b")
  v=$(jq -r '(.verdict // "") | ascii_downcase' <<<"$b"); cur=$(jq -r '.verdict_current == true' <<<"$b")
  [ -n "$bk" ] && [ -n "$bid" ] || { echo no-blocker; return 1; }
  if ! { [ "$cur" = true ] && { [ "$v" = ready ] || [ "$v" = buildable ]; }; }; then
    fa_log "report $p $k waits_behind_dead_blocker blocker $bk is not ready (verdict ${v:-none}): a person decides"
    echo "reported blocker-not-ready"; return 3
  fi
  kind=$(_fa_proj_kind "$p") || { echo no-project-kind; return 1; }
  if [ "$kind" = board ]; then
    if ! declare -F _fa_board_triage >/dev/null 2>&1; then
      # shellcheck source=bin/lib/flow-agent/arms/answered_not_retriaged.sh
      . "$_FA_ARM_DEAD_DIR/answered_not_retriaged.sh" 2>/dev/null
    fi
    out=$(_fa_board_triage "$p" "$bid"); rc=$?
    case "$rc" in 0) ;; 3) echo "$out"; return 3 ;; *) echo "blocker triage $out"; return 1 ;; esac
  else
    [ "$kind" = github ] || bid="$bk"
    fa_nudge "$repo" "$bid" "$ep" untriaged; rc=$?
    case "$rc" in 0) ;; 9) echo already-nudged; return 3 ;; *) echo "blocker nudge rc=$rc"; return 1 ;; esac
  fi
  md="$root/state/dispatch-now/$p"
  mkdir -p "$md" 2>/dev/null || { echo "marker-dir"; return 1; }
  { printf '%s flow-agent:%s\n' "$(_fa_clock)" "$k" > "$md/.$bk.tmp.$$" && mv -f "$md/.$bk.tmp.$$" "$md/$bk"; } \
    || { rm -f "$md/.$bk.tmp.$$"; echo "marker-write"; return 1; }
  FLOW_ARM_AFTER="blocker-nudged"
  echo "blocker $bk nudged, dispatch-now marker written"
  return 0
}
