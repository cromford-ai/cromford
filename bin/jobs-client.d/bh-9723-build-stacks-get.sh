# shellcheck shell=bash
# bin/jobs-client.d/bh-9723-build-stacks-get.sh — BH-9723: build_stacks rows of
# one repo (GET /api/build-stacks, worker/jobs/src/routes/build-stacks.js),
# either the one row of a key or the rows of one blocker PR. Prints one line
# per row, every empty value as `-` (a tab is IFS white space, so an empty
# field would fold):
#   key ticket_id blocker_key blocker_pr blocker_branch depth status
#   hold_deadline_at recheck_at rechecks updated_at          (TAB separated)
# No row prints nothing and is rc 0. rc 1 = a bad argument, any request
# failure, a body that is not JSON with a .rows array, or a list the worker
# cut at build_stacks.list_max (.truncated true; then nothing prints).
#: build-stacks-get <repo> key <KEY> | <repo> blocker <pr> [status]
jc_verb_build_stacks_get() {
  local repo="${1:-}" how="${2:-}" v="${3:-}" st="${4:-}" enc q body out
  [ -n "$repo" ] && [ -n "$v" ] || return 1
  enc=$(jq -rn --arg r "$repo" '$r|@uri') || return 1
  case "$how" in
    key)     q="repo=${enc}&key=$(jq -rn --arg r "$v" '$r|@uri')" || return 1 ;;
    blocker) [[ $v =~ ^[1-9][0-9]*$ ]] || return 1
             q="repo=${enc}&blocker_pr=${v}"
             [ -z "$st" ] || q="${q}&status=$(jq -rn --arg r "$st" '$r|@uri')" ;;
    *) return 1 ;;
  esac
  body=$(_jobs_req GET "/api/build-stacks?${q}") || return 1
  out=$(printf '%s' "$body" | jq -r '
    def d: if . == null or . == "" then "-" else tostring end;
    if (type == "object") and ((.rows | type) == "array") and (.truncated != true) then
      .rows[] | [(.key|d), (.ticket_id|d), (.blocker_key|d), (.blocker_pr|d), (.blocker_branch|d), (.depth|d),
                 (.status|d), (.hold_deadline_at|d), (.recheck_at|d), (.rechecks|d), (.updated_at|d)] | @tsv
    else error("no rows array, or truncated") end' 2>/dev/null) || return 1
  [ -z "$out" ] || printf '%s\n' "$out"
  return 0
}
