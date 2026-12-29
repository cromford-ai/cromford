#!/bin/bash
# shellcheck shell=bash
# module: ticket-thread
# bin/lib/lead-review/ticket-thread.sh — the PR ticket thread read of
# bin/lead-review.sh review_one (BH-11452, slice C3 of #7923), on the
# github-issues adapter of the tracker contract. Sourced by bin/lead-review.sh
# through bin/lib/lead-review/load.sh, never run.
#
# The adapter is sourced here by a LITERAL path relative to this file, so the
# closure of load.sh (tests/lib/scratch.sh scratch_install_closure) carries it
# into every scratch tree a lead-review suite builds. A libs.d fragment did not:
# rounds 1-3 of BH-11452 read "(the ticket thread could not be read: HTTP 200)".
# Top level holds no declare or local: mm_load sources modules at function scope.
# shellcheck source=bin/lib/tracker/github-issues.sh
command -v trk_gh_issue_raw >/dev/null 2>&1 || . "${BASH_SOURCE[0]%/*}/../tracker/github-issues.sh" 2>/dev/null || true

# lr_thread_read <repo> <n> <issue-out> <comments-out> — the issue GET and the
# first comments page (per_page=100), the same two requests review_one sent on
# main. rc 0 only when the issue is a JSON object and the comments a JSON
# array; rc 1 otherwise, and rc 1 with no call when the adapter is not loaded.
# Never run it in a subshell: GH_REST_STATUS and GH_REST_REASON of the failed
# read stay in the caller's shell for its note.
lr_thread_read() {
  declare -F trk_gh_issue_raw >/dev/null 2>&1 && declare -F trk_gh_comments_first >/dev/null 2>&1 || return 1
  ! declare -F lr_gh_token >/dev/null 2>&1 || lr_gh_token
  TRK_SLUG="$1" trk_gh_issue_raw "$2" > "$3" 2>/dev/null \
    && jq -e 'type == "object"' "$3" >/dev/null 2>&1 || return 1
  TRK_SLUG="$1" trk_gh_comments_first "$2" > "$4" 2>/dev/null \
    && jq -e 'type == "array"' "$4" >/dev/null 2>&1 || return 1
  return 0
}
