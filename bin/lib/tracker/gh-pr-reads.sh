#!/bin/bash
# bin/lib/tracker/gh-pr-reads.sh — the two GitHub PR-surface reads of the
# blocked resolver, on the tracker seam (BH-11620, slice C2 of BH-11453). Each
# helper sends EXACTLY the request bin/blocked-resolver.sh sent before, so the
# gh-rest ledger path, the ETag key and every suite's gh_rest stub see the same
# call:
#
#   trk_gh_pr_search <q>      GET search/issues -f q=<q> -F per_page=20
#                             (br_merged_prs_for: the merged-PR search; 20
#                             hits, each hit costs one PR read)
#   trk_gh_pr_comments <n>    GET repos/$TRK_SLUG/issues/<n>/comments
#                             -F per_page=100 (br_findings: the PR's own thread)
#
# The raw answer is on stdout and the rc is gh_rest's own (0, 44 absent, 75
# rate-limited or unverifiable). rc 1 and no call: no gh_rest defined, an empty
# query, a slug that is not owner/repo, a number that is not digits.
# GH_REST_STATUS is set in the caller's shell: call them as plain commands,
# never inside $( ). The caller's GH_REASON (BH-10352) passes through.
#
# This file does not source bin/lib/gh-rest.sh: the caller (or a test's stub)
# defines gh_rest. Context, as in bin/lib/tracker.sh: TRK_SLUG (owner/repo).
# Reads only: no dry-run arm, no log line.
# Identity: gh_rest runs on the token its caller armed; this file arms none.
#
# Sourced, never executed: no `set -e`, no `exit`, no call and no output at
# source time, safe under `set -u`. Sourcing it twice is inert.
[ -n "${TRK_GH_PR_READS_LIB:-}" ] && return 0
TRK_GH_PR_READS_LIB=1

# trk_gh_pr_search <q> — one page of the issues search, 20 rows.
trk_gh_pr_search() {
  [ -n "${1:-}" ] && command -v gh_rest >/dev/null 2>&1 || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET search/issues -f "q=$1" -F per_page=20
}

# trk_gh_pr_comments <n> — the first page (100 rows) of issue or PR <n>'s thread.
trk_gh_pr_comments() {
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "${1:-}" =~ ^[0-9]+$ ]] \
    && command -v gh_rest >/dev/null 2>&1 || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues/$1/comments" -F per_page=100
}
