#!/bin/bash
# bin/lib/prr-shadow.d/pr-state-reconcile.sh — the prr-shadow seam of lane pr-state-reconcile (BH-9926).
# Sourced by bin/pr-state-reconcile.sh (and prr_seam_load pr-state-reconcile), never executed.
#
# BH-9937 (wave 5). The knob GH_SOURCE (settings row
# lane.pr-state-reconcile.gh_source, default shadow) is registered in
# catalog/lanes.d/pr-state-reconcile.knobs.d/. The lane's GitHub side,
# psr_list_github and psr_state_github, lives in bin/pr-state-reconcile.sh
# beside the reads it replaces, so the lane still runs when this file cannot
# be read. Two reads move:
#
#   psr_list_record <file> <owner/repo>
#       The repo's open PRs from the PR record: pr_record_list <repo> open
#       <tmp> head_sha,base_ref,url, mapped to the lane's harness_pr_list shape
#       [{number, url, isDraft, baseRefName, headRefOid, updatedAt}]. A miss
#       prints the pr_record_list miss word and returns 1; no lib is
#       `unreadable`.
#   psr_list_norm <file>
#       The compare form: [{n, h: head lowercase, d: isDraft}] sorted by n.
#       url and updatedAt move on events that change no fact, so neither counts.
#
#   psr_state_record <file> <owner/repo> <number>
#       The state of one PR from the record: pr_record_peek, one jobs GET, no
#       GitHub call. Writes {"number": n, "state": "open"|"closed"}; the
#       record's `merged` is GitHub's REST state `closed`. A peek miss prints
#       unknown and returns 1, as does a row with no state word.
#   psr_state_norm <file>
#       [{n: "state", s: <state>}]. The PR number is in the prr_read key
#       (<repo>#<n>@state), and GitHub's body is not required to carry it.
if ! command -v pr_record_list >/dev/null 2>&1 && [ -r "${BASH_SOURCE[0]%/*}/../pr-record.sh" ]; then
  # shellcheck source=bin/lib/pr-record.sh
  . "${BASH_SOURCE[0]%/*}/../pr-record.sh"
fi

psr_list_record() {
  local f="${1:-}" repo="${2:-}" tmp why rc
  [ -n "$f" ] || return 2
  command -v pr_record_list >/dev/null 2>&1 || { echo unreadable; return 1; }
  tmp=$(mktemp "${TMPDIR:-/tmp}/psr-open.XXXXXX") || { echo unreadable; return 1; }
  why=$(pr_record_list "$repo" open "$tmp" head_sha,base_ref,url); rc=$?
  if [ "$rc" != 0 ]; then
    rm -f "$tmp" "$tmp.sync"
    echo "${why:-unreadable}"; return 1
  fi
  if ! jq -c '[.[] | {number, url: (.url // ""), isDraft: (.draft == true or .draft == 1),
        baseRefName: (.base_ref // "main"), headRefOid: (.head_sha // ""), updatedAt: (.updated_at // "")}]' "$tmp" > "$f" 2>/dev/null; then
    rm -f "$tmp" "$tmp.sync"; : > "$f"
    echo malformed; return 1
  fi
  rm -f "$tmp" "$tmp.sync"
  return 0
}

psr_list_norm() {
  jq -c '[.[] | {n: .number, h: ((.headRefOid // "") | ascii_downcase), d: (.isDraft == true)}] | sort_by(.n)' "${1:-}" 2>/dev/null
}

psr_state_record() {
  local f="${1:-}" repo="${2:-}" n="${3:-}" row
  [ -n "$f" ] || return 2
  command -v pr_record_peek >/dev/null 2>&1 || { echo unreadable; return 1; }
  row=$(pr_record_peek "$repo" "$n") || { echo unknown; return 1; }
  jq -ce --argjson n "$n" '.state | if . == "merged" then "closed" else . end
      | select(. == "open" or . == "closed") | {number: $n, state: .}' <<<"$row" > "$f" 2>/dev/null \
    || { : > "$f"; echo unknown; return 1; }
  return 0
}

psr_state_norm() {
  jq -c 'select(type == "object" and (.state | type) == "string") | [{n: "state", s: .state}]' "${1:-}" 2>/dev/null
}

# BH-10351, the write-backs. prr_read calls each ONCE in step record after a
# record miss, as `<prefix>_note <out> <github-rc> <why> [args...]`, with the
# GitHub answer in <out>. A failed or refused read (rc not 0) or a body of the
# wrong shape writes nothing. stdout and rc are ignored.
#
#   psr_list_note <out> <github-rc> <why> <owner/repo>
#       psr_list_whole (above, called by the lane's psr_list_github), reads
#       the WHOLE REST open list into <out>.rest (all authors) and maps the
#       lane's rows from it. That file, when it is an array of fewer than 1000
#       rows (the _gh_rest_list cap: 1000 may be cut), is written back with
#       pr_record_list_sync <repo> open at PRR_READ_AT. The worker marks an
#       open record that is not in the list `unknown`, so a list filtered to
#       our authors is never written back. <out>.rest is always removed.
#   psr_state_note <out> <github-rc> <why> <owner/repo> <n>
#       The closed sweep's pulls/<n> answer -> prr_note_pull (one PUT, source
#       github, at PRR_READ_AT), only when its .number is <n>.
# psr_list_whole <file> <owner/repo> — the lane's list read after a miss
#   (PRR_NOTE=1 from prr_read): the whole REST open list into <file>.rest, the
#   lane's rows (harness_pr_list's author filter, _hpl_map_rows) into <file>.
#   rc 0, or the read's rc (44/75) with <file> empty and no .rest. rc 3: not
#   after a miss, or a helper is missing; the lane reads harness_pr_list.
psr_list_whole() {
  local f="${1:-}" slug="${2:-}" rc=0 au
  [ "${PRR_NOTE:-}" = 1 ] && [ -n "$f" ] || return 3
  command -v _gh_rest_list >/dev/null 2>&1 && command -v _hpl_map_rows >/dev/null 2>&1 \
    && command -v _hpl_bare >/dev/null 2>&1 && command -v harness_pr_authors >/dev/null 2>&1 || return 3
  _gh_rest_list "$slug" pulls 1000 '.' -f state=open > "$f.rest" 2>/dev/null || rc=$?
  if [ "$rc" != 0 ] || ! jq -e 'type == "array"' "$f.rest" >/dev/null 2>&1; then
    rm -f "$f.rest"; : > "$f"; [ "$rc" = 0 ] && rc=75; return "$rc"
  fi
  au=$(harness_pr_authors | tr ' ' '\n' | while read -r a; do [ -n "$a" ] && printf '%s\n' "$(_hpl_bare "$a")"; done | jq -R . | jq -sc .)
  _hpl_map_rows open "$au" '["number","url","isDraft","baseRefName","headRefOid","updatedAt"]' "$f.rest" > "$f" 2>/dev/null \
    || { rm -f "$f.rest"; : > "$f"; return 75; }
  return 0
}

psr_list_note() {
  local f="${1:-}" repo="${4:-}" n at="${PRR_READ_AT:-}"
  [ -n "$f" ] || return 0
  if [ "${2:-}" = 0 ] && [ -r "$f.rest" ] && command -v pr_record_list_sync >/dev/null 2>&1; then
    n=$(jq -r 'if type == "array" then length else empty end' "$f.rest" 2>/dev/null)
    if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -lt 1000 ] \
       && [[ "$at" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; then
      pr_record_list_sync "$repo" open "$f.rest" "$at" >/dev/null 2>&1 || true
    fi
  fi
  rm -f "$f.rest"
  return 0
}

psr_state_note() {
  command -v prr_note_pull >/dev/null 2>&1 || return 0
  prr_note_pull "${1:-}" "${2:-}" "${4:-}" "${5:-}" || true
  return 0
}
