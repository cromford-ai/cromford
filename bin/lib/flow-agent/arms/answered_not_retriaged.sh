#!/bin/bash
# bin/lib/flow-agent/arms/answered_not_retriaged.sh — flow_arm_answered_not_retriaged <record-file>
# (BH-9924.4, #9957). Sourced by act.sh after its claim.
# owner: BH-9924.4 (#9957)
# rc 0 done, 1 failed, 3 refused; stdout is the detail; FLOW_ARM_AFTER the state after.
#   1 flow_gate_reread: the triage_state triaged_at is still the record's.
#   2 an in-app board: _fa_board_triage, the board's own scoped triage route
#     (POST <base><prefix>/tickets/<id>/triage, internal bearer). 2xx is done
#     (after=triage:http<code>). No route configured is refused no-board-route.
#   3 GitHub-issues, Jira, Linear: fa_nudge <repo> <id|key> <episode> untriaged
#     (one untriaged wake, deduped flow:<key>:<episode12>). 0 done
#     (after=nudged), 9 refused already-nudged, else failed.
# Never a fake success: done needs the 2xx or the inserted nudge.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
FA_ARM_BOARD_TIMEOUT_S_DEFAULT=30 # settings row flow_agent.board_timeout_s (seeded by the BH-9924 schema fragment)

# _fa_board_triage <project> <ticket-id> — rc 0 on a 2xx (prints http<code>),
# 1 on anything else (prints http<code>), 3 when the board is not configured.
_fa_board_triage() {
  local p="$1" id="$2" to code
  _fa_board_env "$p" || { echo no-board-route; return 3; }
  to=$(fa_knob flow_agent.board_timeout_s "$FA_ARM_BOARD_TIMEOUT_S_DEFAULT")
  [ "${to:-0}" -ge 1 ] 2>/dev/null || to=$FA_ARM_BOARD_TIMEOUT_S_DEFAULT
  # The bearer rides on fd 3, never argv: ps shows argv to every user (BH-9946).
  code=$(curl -s -o /dev/null -w '%{http_code}' -X POST --max-time "$to" \
    -H @/dev/fd/3 -H 'content-type: application/json' -d '{}' \
    "$_FA_BOARD_URL/tickets/$(_fa_uri "$id")/triage" 2>/dev/null \
    3<<<"Authorization: Bearer $_FA_BOARD_TOK") || code="${code:-000}"
  echo "http${code:-000}"
  case "$code" in 2[0-9][0-9]) return 0 ;; esac
  return 1
}

# _fa_triage_nudge <record-file> — the triage action both triage arms share.
_fa_triage_nudge() {
  local rec="$1" p id k repo ep kind out rc
  p=$(jq -r '.project // empty' "$rec"); id=$(jq -r '.id // empty' "$rec"); k=$(jq -r '.key // empty' "$rec")
  repo=$(jq -r '.repo // empty' "$rec"); ep=$(jq -r '.episode // empty' "$rec")
  kind=$(_fa_proj_kind "$p") || { echo no-project-kind; return 1; }
  if [ "$kind" = board ]; then
    out=$(_fa_board_triage "$p" "$id"); rc=$?
    case "$rc" in
      0) FLOW_ARM_AFTER="triage:$out"; echo "triage $out"; return 0 ;;
      3) echo "$out"; return 3 ;;
      *) echo "triage $out"; return 1 ;;
    esac
  fi
  [ "$kind" = github ] || id="$k"
  fa_nudge "$repo" "$id" "$ep" untriaged; rc=$?
  case "$rc" in
    0) FLOW_ARM_AFTER="nudged"; echo "nudged untriaged"; return 0 ;;
    9) echo already-nudged; return 3 ;;
    *) echo "nudge rc=$rc"; return 1 ;;
  esac
}

flow_arm_answered_not_retriaged() {
  local rec="${1:-}" r
  r=$(flow_gate_reread "$rec" answered_not_retriaged) || { echo "${r#refused }"; return 3; }
  _fa_triage_nudge "$rec"
}
