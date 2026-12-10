# shellcheck shell=bash
# bin/jobs-client.d/bh-9723-build-stacks-held-due.sh — BH-9723: the held
# build_stacks rows whose recheck_at is at or before <now>, every repo, oldest
# first (GET /api/build-stacks/held-due, worker/jobs/src/routes/build-stacks.js).
# The reader is bin/lib/wake-class-stack.sh's sweep. Prints one line per row:
#   repo<TAB>key<TAB>blocker_key<TAB>recheck_at
# No row prints nothing and is rc 0. rc 1 = a bad argument, any request
# failure, a body with no .rows array, or a truncated list.
#: build-stacks-held-due <now-iso>
jc_verb_build_stacks_held_due() {
  [[ ${1:-} =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
  local body out
  body=$(_jobs_req GET "/api/build-stacks/held-due?now=$(jq -rn --arg r "$1" '$r|@uri')") || return 1
  out=$(printf '%s' "$body" | jq -r '
    if (type == "object") and ((.rows | type) == "array") and (.truncated != true) then
      .rows[] | [.repo, .key, .blocker_key, .recheck_at] | @tsv
    else error("no rows array, or truncated") end' 2>/dev/null) || return 1
  [ -z "$out" ] || printf '%s\n' "$out"
  return 0
}
