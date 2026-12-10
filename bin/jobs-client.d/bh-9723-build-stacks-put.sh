# shellcheck shell=bash
# bin/jobs-client.d/bh-9723-build-stacks-put.sh — BH-9723: write one
# build_stacks row, an upsert on (repo, key) (POST /api/build-stacks,
# worker/jobs/src/routes/build-stacks.js). The writer is bin/lib/build-stack.sh.
# The answer {row} is printed. rc 0 = written, 1 = empty argument, transport,
# 400, or not configured.
#: build-stacks-put <json>
jc_verb_build_stacks_put() {
  [ -n "${1:-}" ] || return 1
  local rc=0
  _jobs_req POST /api/build-stacks "$1" || rc=$?
  printf '\n'
  return "$rc"
}
