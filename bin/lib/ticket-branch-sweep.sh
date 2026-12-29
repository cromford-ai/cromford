#!/bin/bash
# shellcheck shell=bash
# bin/lib/ticket-branch-sweep.sh — the decisions of bin/ticket-branch-sweep.sh
# (BH-11921). Sourced, never run: it defines functions and nothing else.
#
#   tbs_candidate <branch> <PREFIX>   prints the ticket number, rc 0, when the
#       branch is ticket/<prefix>-<n>-r<k> of this project. ticket/<key>,
#       -vN, -sN, -mac and another project's prefix are rc 1.
#   tbs_verdict <file> <now epoch> <keep days>   <file> is the answer of
#       GET /repos/<slug>/pulls?state=all&head=<owner>:<branch>&per_page=100.
#       Prints one word: delete | open-pr | recent-merge | unreadable. A full
#       page, an answer that is not a list, or a merge time nobody can read is
#       `unreadable`: the branch stays.
#   tbs_delete <git dir> <remote> <branch> <sha>   deletes the branch only when
#       it still points at <sha>. rc is git's.

if ! command -v ticket_branch_key >/dev/null 2>&1; then
  # shellcheck source=bin/lib/ticket-branch.sh
  . "$(dirname "${BASH_SOURCE[0]}")/ticket-branch.sh" || return 1
fi

tbs_candidate() {
  local re='-r[0-9]+$' k   # the grammar is ticket_branch_key's; this asks for its rebuild form
  [ -n "${2:-}" ] && k=$(ticket_branch_key "${1:-}") && [[ $1 =~ $re ]] || return 1
  [ "${k%-*}" = "$2" ] || return 1
  printf '%s\n' "${k##*-}"
}

tbs_verdict() {
  local v
  v=$(jq -r --argjson now "${2:-0}" --argjson days "${3:-0}" '
    if type != "array" or length >= 100 then "unreadable"
    elif any(.[]; .state == "open") then "open-pr"
    elif any(.[]; .merged_at != null and (.merged_at | fromdateiso8601) >= $now - $days * 86400) then "recent-merge"
    elif all(.[]; .state == "closed") then "delete"
    else "unreadable" end' "${1:-/dev/null}" 2>/dev/null) || v=unreadable
  case "$v" in delete|open-pr|recent-merge) printf '%s\n' "$v" ;; *) printf 'unreadable\n' ;; esac
}

tbs_delete() {
  git -C "$1" push -q "--force-with-lease=refs/heads/$3:$4" "$2" ":refs/heads/$3" >/dev/null 2>&1
}
