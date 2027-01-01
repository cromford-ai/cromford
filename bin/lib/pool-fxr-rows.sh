#!/bin/bash
# bin/lib/pool-fxr-rows.sh — a fix-round row (FXR-<id>-<ck8>[-r<n>]) of a merged
# or closed PR ends before bin/fly-pool.sh gives it a machine (BH-12116).
#
# A PR can merge while its fix round is in the pool queue. The round then has
# nothing to repair, and its machine is paid for.
#
#   pool_fxr_close_if_pr_closed <job-file> <key>
#       rc 0: the PR is closed or merged. The fix round is finished
#       `box-paused <base64 reason>` as the box that claimed it, the pool row is
#       closed `done` with the reason `empty: pr-closed (PR #<n> <state>)`, and
#       the job file is removed. The caller starts no machine.
#       rc 1: spawn as before. The PR is open, its state is not known, the row
#       has no url (a row from before BH-12116), or the PR is not in the pool's
#       repo. One log line says which, except for an open PR.
#       rc 2: the PR is closed or merged and the finish failed. The caller starts
#       no machine and leaves the row in the queue for the next tick.
#
# `box-paused` is the result of a round that did not run: the resolver spends
# nothing on it and sends no alert (br_fix_adopt in bin/blocked-resolver.sh).
#
# THE FINISH IS FIRST, then the pool row. With the pool row closed first, a
# failed finish leaves the round claimed, and the box's stale re-offer then
# reports a round that ran with no finish. A round that is not held any more
# (409) or does not exist (404) needs no finish, so the pool row closes. A
# finish whose answer was lost is repeated with the same text and reads as done.
#
# Needs from the caller: say, QROW, POOL_SLUG, pool_rb_pr_state
# (bin/lib/pool-rb-rows.sh, one PR read a process) and the jobs client.

_pool_fxr_say() { if declare -F say >/dev/null 2>&1; then say "$@"; else echo "$*" >&2; fi; }

pool_fxr_close_if_pr_closed() {
  local jf="${1:-}" key="${2:-}" id box url n why b64 rc
  IFS=$'\t' read -r id box url < <(jq -r '.fixround // {} | [.id // "-", .box // "-", .url // "-"] | map(tostring) | @tsv' "$jf" 2>/dev/null)
  if ! [[ ${url:-} =~ ^https://github\.com/([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)/pull/([1-9][0-9]*)$ ]]; then
    _pool_fxr_say "$key: the row names no PR — spawning with no check of the PR state"; return 1
  fi
  n=${BASH_REMATCH[2]}
  if [ "${BASH_REMATCH[1]}" != "${POOL_SLUG:-}" ]; then
    _pool_fxr_say "$key: the PR is in ${BASH_REMATCH[1]}, not in ${POOL_SLUG:-(no repo)} — spawning with no check of the PR state"; return 1
  fi
  if ! declare -F pool_rb_pr_state >/dev/null 2>&1; then
    _pool_fxr_say "$key: bin/lib/pool-rb-rows.sh is not loaded — spawning with no check of the PR state"; return 1
  fi
  pool_rb_pr_state "$n"
  case "$_PRB_ST" in
    closed|merged) ;;
    open) return 1 ;;
    *) _pool_fxr_say "$key: PR #$n state unreadable ($_PRB_WHY) — spawning as before"; return 1 ;;
  esac
  why="PR #$n is $_PRB_ST"
  # shellcheck source=bin/lib/fix-round-queue.sh
  declare -F fix_round_finish >/dev/null 2>&1 || . "$(dirname "${BASH_SOURCE[0]}")/fix-round-queue.sh" 2>/dev/null
  b64=$(printf '%s: the round did not run' "$why" | base64 -w0)
  JOBS_HTTP=""
  fix_round_finish "$id" "$box" "box-paused $b64" >/dev/null 2>&1; rc=$?
  if [ "$rc" != 0 ] && [ "$rc" != 9 ] && [ "$JOBS_HTTP" != 404 ]; then
    _pool_fxr_say "$key: $why, but the finish of round $id failed (rc $rc, http ${JOBS_HTTP:-none}) — no machine, the row stays queued for the next tick"
    return 2
  fi
  QROW done "$key" "empty: pr-closed (PR #$n $_PRB_ST)"
  rm -f -- "$jf"
  _pool_fxr_say "$key: $why — round $id ended with no run (finish rc $rc), row closed empty (pr-closed), no machine"
  return 0
}
