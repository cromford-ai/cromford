#!/bin/bash
# shellcheck shell=bash
# bin/lib/lead-review/libs.d/202612010130-bh-11177-issue-record.sh — one optional lib of bin/lead-review.sh (docs/notes/2026-10-19-BH-7455-lead-review-libs.md). Sourced at top level, never run.
# BH-11177 (rest of BH-10199): the PR comment list of the lead-review lane
# through the issue record. It defines one function and sets no variable.
#
#   lr_issue_comments <owner/repo> <n> <max> [shadow]
#       The stdout and rc of gh_rest_issue_comments <owner/repo> <n> <max>
#       (a REST comment array, oldest first, at most max; rc 0, 44 or 75),
#       through irr_list_comments (bin/lib/issue-record-list.sh) for lane
#       lead-review. The step is the knob GH_SOURCE_ISSUES (row
#       lane.lead-review.gh_source_issues; empty = shadow, the code fallback),
#       read at each call: off = GitHub only; shadow = GitHub decides, one
#       IRR_COMPARE line per compare, a PRR_SHADOW line when the record
#       differs, and GitHub's answer is written back; record = the record, 0
#       GitHub calls on a hit, a miss reads GitHub and writes it back. Any
#       other value is shadow plus one PRR_STEP line. A 4th argument `shadow`
#       caps the step at shadow, for a reader that needs a field the record
#       does not store.
#
# Readers: lp_evidence (bin/lib/live-probes.sh, max 500) and cqg_comments
# (bin/lib/console-qa-gate.sh, max 1000, capped at shadow: the record stores
# no author_association). Each calls it only when it is defined; with no lib
# on the box this file defines nothing and both read GitHub as before. Other
# callers of those libs (pr-state-reconcile, the lead gates outside this
# lane) do not load this file and read GitHub as before.
# shellcheck source=bin/lib/gh-rest-list.sh
declare -F gh_rest_issue_comments >/dev/null 2>&1 || . "$H/bin/lib/gh-rest-list.sh" 2>/dev/null
# shellcheck source=bin/lib/prr-shadow.sh
[ -r "$H/bin/lib/prr-shadow.sh" ] && . "$H/bin/lib/prr-shadow.sh" 2>/dev/null
# shellcheck source=bin/lib/issue-record-list.sh
[ -r "$H/bin/lib/issue-record-list.sh" ] && . "$H/bin/lib/issue-record-list.sh" 2>/dev/null
if declare -F irr_list_comments >/dev/null 2>&1 && declare -F gh_rest_issue_comments >/dev/null 2>&1 \
   && declare -F prr_read >/dev/null 2>&1; then
  lr_issue_comments() {
    local st="${GH_SOURCE_ISSUES:-shadow}"
    [ "${4:-}" = shadow ] && [ "$st" = record ] && st=shadow
    if [ "$st" = off ]; then gh_rest_issue_comments "${1:-}" "${2:-}" "${3:-200}"; return $?; fi
    IRR_LANE=lead-review IRR_STEP="$st" irr_list_comments "${1:-}" "${2:-}" "${3:-200}"
  }
fi
