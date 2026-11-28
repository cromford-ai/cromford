#!/bin/bash
# bin/lib/flow-agent/collect.d/archived.sh — flow_collect_archived <records-file>
# (BH-9924.5, #9957). Sourced by collect.sh, never run.
# owner: BH-9924.5 (#9957)
#
#   1 the live build_queue rows of the project: GET /api/queue?project=&status=
#     &limit=FLOW_AGENT_QUEUE_PAGE for queued, ready and claimed (3 reads, in
#     parallel; idx_build_queue_status). A page that comes back full may hide
#     rows past it: the pass logs `archived <p> page-full status=<s> limit=<n>`
#     and the collector answers rc 1 after it writes the records, so collect.sh
#     marks the archived area unread (the rows on the page still count).
#   2 a key with a live row and NO record in the file is outside the open board
#     set. For at most FLOW_AGENT_MAX_TICKETS of them it reads the ticket
#     (tracker_read): GitHub `state` closed, or a board `status` of archived, is
#     archived:true; any other answer false (a board `done` is NOT archived); a
#     failed read null. One record per such key is appended, in the record
#     shape of collect.sh, with episode `queue:<enqueued_at>`. A false or null
#     flag reaches cause as normal flow (an active queue row): no action.
#   3 every record already in the file gets archived:false (it is in the open
#     board set).
# rc 1 when a queue read fails or a page comes back full (collect.sh marks the
# area unread), or the file cannot be rewritten.
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
FA_ARCH_MAX_TICKETS_DEFAULT=50 # knob FLOW_AGENT_MAX_TICKETS (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_MAX_TICKETS.json)
# knob FLOW_AGENT_QUEUE_PAGE (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_QUEUE_PAGE.json):
# the fallback is the queue route's own cap (worker/jobs/src/routes/queue.js).
FA_ARCH_QUEUE_PAGE_DEFAULT=500

flow_collect_archived() {
  # collect.sh's flow_collect has a local p; it is the project when the file is empty.
  local _fa_outer_p="${p:-}"
  local recs="${1:-}" p repo ctx=1 now max page full="" W s rc=0 n=0 k st enq fin id out flag kind tmp
  [ -r "$recs" ] || return 1
  p=$(jq -r '.project // empty' "$recs" 2>/dev/null | head -1)
  repo=$(jq -r '.repo // empty' "$recs" 2>/dev/null | head -1)
  now=$(jq -r '.now // empty' "$recs" 2>/dev/null | head -1)
  # An empty set still has a project: FA_PROJECT, else collect.sh's own p.
  [ -n "$p" ] || p="${FA_PROJECT:-$_fa_outer_p}"
  [ -n "$p" ] || return 0
  [[ "$now" =~ ^[0-9]+$ ]] || now=$(_fa_clock)
  max="${FLOW_AGENT_MAX_TICKETS:-}"; [[ "$max" =~ ^[0-9]+$ ]] || max=$FA_ARCH_MAX_TICKETS_DEFAULT
  page="${FLOW_AGENT_QUEUE_PAGE:-}"
  if ! [[ "$page" =~ ^[0-9]+$ ]] || [ "$((10#$page))" -lt 1 ] || [ "$((10#$page))" -gt "$FA_ARCH_QUEUE_PAGE_DEFAULT" ]; then
    page=$FA_ARCH_QUEUE_PAGE_DEFAULT
  fi
  page=$((10#$page))
  W=$(mktemp -d "${TMPDIR:-/tmp}/fa-arch.XXXXXX") || return 1
  for s in queued ready claimed; do
    ( _jobs_req GET "/api/queue?project=$(_fa_uri "$p")&status=$s&limit=$page" > "$W/$s.json" 2>/dev/null; echo $? > "$W/$s.rc" ) &
  done
  wait
  for s in queued ready claimed; do
    [ "$(cat "$W/$s.rc" 2>/dev/null)" = 0 ] && jq -e '(.queue | type) == "array"' "$W/$s.json" >/dev/null 2>&1 || rc=1
  done
  if [ "$rc" != 0 ]; then rm -rf "$W"; return 1; fi
  for s in queued ready claimed; do
    if jq -e --argjson n "$page" '(.queue | length) >= $n' "$W/$s.json" >/dev/null 2>&1; then
      full="$full $s"
      if declare -F fa_log >/dev/null 2>&1; then
        fa_log "archived $p page-full status=$s limit=$page: live rows past it were not read"
      fi
    fi
  done
  kind=$(_fa_proj_kind "$p" 2>/dev/null) || kind=""
  : > "$W/extra.jsonl"
  while IFS=$'\t' read -r k st enq fin; do
    [ -n "$k" ] || continue
    n=$((n + 1)); flag=null; id="$k"
    if [ "$kind" = github ] && [[ "$k" =~ -([0-9]+)$ ]]; then id="${BASH_REMATCH[1]}"; fi
    if [ "$n" -le "$max" ]; then
      out=""
      if [ "$ctx" = 1 ]; then
        if command -v tracker_context >/dev/null 2>&1 && tracker_context "$p" flow-agent >/dev/null 2>&1; then ctx=0; else ctx=2; fi
      fi
      [ "$ctx" = 0 ] && out=$(tracker_read "$id" 2>/dev/null)
      if [ -n "$out" ]; then
        flag=$(jq -r --arg kind "$kind" 'if type != "object" then "null"
            elif $kind == "github" then (if .state == "closed" then "true" elif .state == "open" then "false" else "null" end)
            elif (.status | type) == "string" then (if (.status | ascii_downcase) == "archived" then "true" else "false" end)
            else "null" end' <<<"$out" 2>/dev/null) || flag=null
        case "$flag" in true|false) ;; *) flag=null ;; esac
      fi
    fi
    jq -nc --arg p "$p" --arg k "$k" --arg id "$id" --arg repo "$repo" --arg st "$st" --arg enq "$enq" --arg fin "$fin" \
      --argjson now "$now" --argjson a "$flag" '
      {project: $p, key: $k, id: $id, repo: $repo, title: "", url: null, verdict: null, verdict_current: false,
       waiting_on: null, triaged_at: null,
       queue: {status: $st, enqueued_at: (if $enq == "" then null else $enq end), finished_at: (if $fin == "" then null else $fin end)},
       live_job: false, parked: false, open_pr: null, pr_truncated: 0, edges: [], unread: [],
       episode: ("queue:" + (if $enq == "" then "none" else $enq end)), updated_at: null, now: $now, archived: $a}' >> "$W/extra.jsonl"
  done < <(jq -rn --slurpfile R "$recs" --slurpfile a "$W/queued.json" --slurpfile b "$W/ready.json" --slurpfile c "$W/claimed.json" '
      ([$R[] | .key, .id] | map(select(. != null) | tostring)) as $have
      | [($a[0].queue + $b[0].queue + $c[0].queue)[] | select(.ticket_key as $k | ($have | index($k)) == null)]
      | unique_by(.ticket_key)[] | [.ticket_key, .status, (.enqueued_at // ""), (.finished_at // "")] | @tsv' 2>/dev/null)
  tmp="$W/out.jsonl"
  if jq -c '.archived = false' "$recs" > "$tmp" 2>/dev/null && cat "$W/extra.jsonl" >> "$tmp" && mv -f "$tmp" "$recs"; then
    rm -rf "$W"
    # A full page: the records stand, and the area is marked unread.
    [ -z "$full" ] || return 1
    return 0
  fi
  rm -rf "$W"
  return 1
}
