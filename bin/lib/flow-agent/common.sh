#!/bin/bash
# bin/lib/flow-agent/common.sh — the helpers the trigger, gates, collectors,
# rules and arms of BH-9924.2-.7 (#9957) share. Each of those files sources it
# when it is not loaded yet, so a test that replaces one seam file (gates.sh,
# say) does not take the helpers of the others with it. Sourced, never run.
# No output at source time, `set -u` safe, no `exit`. Sourcing it twice is inert.
# owner: BH-9924.3 (#9957)
# gh-rest: no-graphql
[ -n "${_FA_COMMON_LOADED:-}" ] && return 0
_FA_COMMON_LOADED=1
_FA_COMMON_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)

FA_MAX_TICKETS_DEFAULT=50      # knob FLOW_AGENT_MAX_TICKETS (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_MAX_TICKETS.json)

# The libraries the gates, collectors and arms of this slice call. bin/flow-agent.sh
# loads them at the top level (gates.sh sources this file there), so their
# globals are never function-local.
# shellcheck source=bin/lib/hold.sh
command -v hold_check >/dev/null 2>&1 || . "$_FA_COMMON_DIR/../hold.sh" 2>/dev/null
# shellcheck source=bin/lib/block-gate.sh
command -v bg_scan_read >/dev/null 2>&1 || . "$_FA_COMMON_DIR/../block-gate.sh" 2>/dev/null
# shellcheck source=bin/lib/issue-state-lib.sh
command -v _issue_open_children >/dev/null 2>&1 || . "$_FA_COMMON_DIR/../issue-state-lib.sh" 2>/dev/null
# shellcheck source=bin/lib/slice-remainder.sh
command -v slice_remainder_parse >/dev/null 2>&1 || . "$_FA_COMMON_DIR/../slice-remainder.sh" 2>/dev/null

# _fa_int <value> <default> — the value when it is a whole number, else the default.
_fa_int() { if [[ "${1:-}" =~ ^[0-9]+$ ]]; then printf '%s\n' "$((10#$1))"; else printf '%s\n' "$2"; fi; }

# fa_max_tickets — FLOW_AGENT_MAX_TICKETS, else 50: the per-pass bound on gate
# evaluations and on the per-ticket reads of each collect.d collector.
fa_max_tickets() { _fa_int "${FLOW_AGENT_MAX_TICKETS:-}" "$FA_MAX_TICKETS_DEFAULT"; }

# _fa_clock — the epoch of this pass (FLOW_AGENT_NOW, else the system clock).
_fa_clock() {
  local n="${FLOW_AGENT_NOW:-}"
  [[ "$n" =~ ^[0-9]+$ ]] || n=$(date -u +%s)
  printf '%s\n' "$n"
}

# _fa_proj_kind <project> — github | board | jira | linear, or rc 1.
# fleet.conf column 4 `-` is a GitHub-issues project; else tracker_kind.
_fa_proj_kind() {
  local p="${1:-}" root="${HARNESS:-${H:-}}" col4 k=""
  col4=$(awk -v p="$p" '!/^[[:space:]]*(#|$)/ && $1 == p {print $4; exit}' "$root/fleet.conf" 2>/dev/null)
  [ -n "$col4" ] || return 1
  if [ "$col4" = "-" ]; then
    command -v tracker_kind >/dev/null 2>&1 && k=$(HARNESS="$root" tracker_kind "$p" 2>/dev/null)
    case "$k" in jira|linear) printf '%s\n' "$k" ;; *) printf 'github\n' ;; esac
    return 0
  fi
  printf 'board\n'
}

# _fa_uri <text> — the text, URI-encoded.
_fa_uri() { jq -rn --arg v "${1:-}" '$v | @uri'; }

# _fa_queue_rows <project> <KEY> — the build_queue rows of one key (a JSON
# array, [] when there is none). rc 1 on a failed read, nothing printed.
_fa_queue_rows() {
  local out
  out=$(_jobs_req GET "/api/queue?project=$(_fa_uri "$1")&key=$(_fa_uri "$2")") || return 1
  jq -ce 'if (.queue | type) == "array" then .queue else error("no queue") end' <<<"$out" 2>/dev/null || return 1
}

# The blocker the two acting blocker rules, their arms and the re-read pick:
# the FIRST hard blocker that matches, so the rule and the arm name the same one.
# shellcheck disable=SC2016 # jq text
_FA_JQ_CHILD_READY='((.verdict // "") | gsub("^\\s+|\\s+$"; "") | ascii_downcase) as $cv
    | (.verdict_current == true and ($cv == "ready" or $cv == "buildable") and .open_pr == null)'
# shellcheck disable=SC2016
_FA_JQ_GREEN='[(.blockers // [])[] | select(.kind == "hard" and .state == "open" and .pr != null
    and .pr.state == "open" and .pr.checks == "green" and .pr.block == 0)][0]'
# shellcheck disable=SC2016
_FA_JQ_DEAD='[(.blockers // [])[] | select(.kind == "hard" and .state == "open" and .live_job == false and .pr == null and .pr_unread != true
    and ((.queue_status // "") as $q | ($q == "queued" or $q == "ready" or $q == "claimed") | not))][0]'

# _fa_board_env <project> — sets _FA_BOARD_URL (<base><prefix>) and
# _FA_BOARD_TOK from env/<project>.env (bin/lib/board-creds.sh, as collect.sh
# reads the board). rc 1 when any part is missing.
_fa_board_env() {
  local p="${1:-}" root="${HARNESS:-${H:-}}" envf tv bv base tok pfx
  _FA_BOARD_URL=""; _FA_BOARD_TOK=""
  command -v board_token_var >/dev/null 2>&1 || return 1
  envf="$(harness_env_dir "$root" 2>/dev/null || printf '%s/env' "$root")/$p.env"
  tv=$(board_token_var "$p" "$envf" flow-agent 2>/dev/null) || return 1
  bv=$(board_base_var "$p" "$envf" flow-agent 2>/dev/null) || return 1
  base=$(board_env_value "$bv" "$envf"); tok=$(board_env_value "$tv" "$envf")
  pfx=$(awk -v p="$p" '!/^[[:space:]]*(#|$)/ && $1 == p {print $4; exit}' "$root/fleet.conf" 2>/dev/null)
  [ -n "$base" ] && [ -n "$tok" ] && [ -n "$pfx" ] && [ "$pfx" != "-" ] || return 1
  while [ "${base%/}" != "$base" ]; do base="${base%/}"; done
  _FA_BOARD_URL="$base$pfx"; _FA_BOARD_TOK="$tok"
  return 0
}

