#!/bin/bash
# bin/lib/issue-record-list.sh — an issue's comment list through the issue
# record (BH-10199, slice 2a). Sourced, never executed. Defines functions
# only: no set -e, no exit, nounset-safe.
#
# WHY. Slice 1 (bin/lib/issue-record.sh) moved the hold readers. The other
# per-issue comment readers call gh_rest_issue_comments (bin/lib/gh-rest-list.sh)
# directly: pipeline-health's stale-HOLD check (13f, up to STALL_MAX_THREADS
# threads per project per tick), orphan-reconcile's thread read, and more.
# This file is the drop-in for them.
#
#   irr_list_comments <owner/repo> <n> [max]
#       The stdout and rc of `gh_rest_issue_comments <owner/repo> <n> [max]`:
#       a REST comment array, oldest first, at most max (default 200); rc 0,
#       44 or 75. For the lane named in $IRR_LANE, at the step $IRR_STEP
#       (irr_step: off, shadow, record; empty = shadow):
#         off, no IRR_LANE, no prr_read or irr_read: gh_rest_issue_comments
#               alone, 0 jobs calls.
#         shadow: issue_record_sync first, then prr_read <lane>
#               "<repo>#<n>@comments:<max>": GitHub decides, one PRR_SHADOW
#               line when the record differs, and a miss or a difference
#               writes GitHub's answer back. Each compare (a record hit and
#               a GitHub answer) also logs one line in logs/prr-shadow.log:
#               `IRR_COMPARE lane=<l> key=<lower-repo>#<n>@comments:<max> same=<1|0>`.
#         record: the record decides (0 GitHub calls on a hit); a miss reads
#               GitHub, logs PRR_MISS and writes the answer back.
#       The record answer is its comments, oldest first, cut to max, in the
#       REST fields the readers use: id, body, created_at, updated_at,
#       user.login, user.type.
#
# READ ONLY (BH-11177). With IRR_READ_ONLY=1 the read makes no jobs write: no
# issue_record_sync claim and no write-back, in every step. A lane whose
# contract is "no worker write" (the unblock review collector) sets it; the
# compare lines and the record answer are the same.
#
# A GITHUB ANSWER AT THE CAP IS NOT THE THREAD. gh_rest_issue_comments stops
# at max, and a full write marks every comment that is not in the list as
# deleted. So an answer with max or more items is never written back.
#
# THE WRITE-BACK is slice 1's irr_comments_note: the base rev is the one the
# record read saw BEFORE the GitHub read (a webhook that landed during the read
# wins); a failed jobs read writes no base, so nothing is written; base 0 (no
# row) seeds the row with one issues/N read.
if [ -n "${_IRR_LIST_LOADED:-}" ]; then return 0 2>/dev/null; fi
_IRR_LIST_LOADED=1
_IRR_LIST_DIR="${BASH_SOURCE[0]%/*}"
if ! command -v irr_read >/dev/null 2>&1 && [ -r "$_IRR_LIST_DIR/issue-record.sh" ]; then
  # shellcheck source=bin/lib/issue-record.sh
  . "$_IRR_LIST_DIR/issue-record.sh"
fi

# The seam functions for prr_read: <file> <owner/repo> <n> <max> <markdir>.
irr_clist_github() {
  local rc=0
  [ -n "${1:-}" ] || return 75
  : > "$1"
  command -v gh_rest_issue_comments >/dev/null 2>&1 || return 75
  gh_rest_issue_comments "${2:-}" "${3:-}" "${4:-200}" > "$1" || rc=$?
  return "$rc"
}
irr_clist_record() {
  local why
  why=$(issue_record_peek "${2:-}" "${3:-}" "${1:-}" "${5:-}") || { printf '%s\n' "${why:-unreadable}"; return 1; }
  if ! jq -c --argjson m "${4:-200}" '.comments[:$m]' "$1" > "$1.c" 2>/dev/null || ! mv "$1.c" "$1"; then
    rm -f "$1.c"; : > "$1"; echo malformed; return 1
  fi
  [ -d "${5:-}" ] && irr_clist_norm "$1" > "$5/norm" 2>/dev/null
  return 0
}
irr_clist_norm() {
  jq -c '[.[] | {n: .id, b: (.body // ""), c: (.created_at // ""), u: ((.user.type // "") | ascii_downcase)}]
         | sort_by(.n)' "${1:-}" 2>/dev/null
}
# <out> <github-rc> <why> <owner/repo> <n> <max> <markdir>
irr_clist_note() {
  local len f
  [ "${IRR_READ_ONLY:-}" = 1 ] && return 0
  [ "${2:-}" = 0 ] && command -v irr_comments_note >/dev/null 2>&1 || return 0
  len=$(jq 'if type == "array" then length else -1 end' "${1:-}" 2>/dev/null) || return 0
  [[ "$len" =~ ^[0-9]+$ ]] && [ "$len" -lt "${6:-200}" ] || return 0
  f=$(mktemp "${TMPDIR:-/tmp}/irr-clist.XXXXXX") || return 0
  jq -c '{comments: .}' "$1" > "$f" 2>/dev/null && irr_comments_note "$f" 0 "${3:-}" "${4:-}" "${5:-}" "${7:-}"
  rm -f "$f"
  return 0
}

irr_list_comments() {
  local repo="${1:-}" n="${2:-}" max="${3:-200}" lane="${IRR_LANE:-}" step=off md out rc nr ng
  [[ "$max" =~ ^[1-9][0-9]{0,4}$ ]] || max=200
  command -v irr_step >/dev/null 2>&1 && step=$(irr_step)
  if [ "$step" = off ] || [ -z "$lane" ] || ! command -v prr_read >/dev/null 2>&1 \
     || ! command -v irr_read >/dev/null 2>&1 || ! _irr_args_ok "$repo" "$n"; then
    gh_rest_issue_comments "$repo" "$n" "$max"; return $?
  fi
  md=$(mktemp -d "${TMPDIR:-/tmp}/irr-clist.XXXXXX") || { gh_rest_issue_comments "$repo" "$n" "$max"; return $?; }
  out="$md/out"
  [ "${IRR_READ_ONLY:-}" = 1 ] || issue_record_sync "$repo" >/dev/null 2>&1 || true
  GH_SOURCE="$step" GH_SOURCE_LANE="$lane" \
    prr_read "$lane" "$(_irr_lower "$repo")#$n@comments:$max" "$out" irr_clist_record irr_clist_github irr_clist_norm "$repo" "$n" "$max" "$md"
  rc=$?
  # Shadow: write GitHub's answer back when the record missed or differs.
  # Each compare (a record hit and a GitHub answer) logs one IRR_COMPARE line,
  # so a shadow count has its denominator (BH-11177).
  if [ "$step" = shadow ] && [ "$rc" = 0 ]; then
    nr=$(cat "$md/norm" 2>/dev/null); ng=$(irr_clist_norm "$out")
    if [ -n "$nr" ] && [ -n "$ng" ] && command -v _prr_shadow_log >/dev/null 2>&1; then
      _prr_shadow_log "IRR_COMPARE lane=$lane key=$(_irr_lower "$repo")#$n@comments:$max same=$([ "$nr" = "$ng" ] && echo 1 || echo 0)"
    fi
    [ -n "$nr" ] && [ "$nr" = "$ng" ] || irr_clist_note "$out" 0 shadow "$repo" "$n" "$max" "$md"
  fi
  [ "$rc" = 0 ] && cat "$out"
  rm -rf "$md"
  return "$rc"
}
