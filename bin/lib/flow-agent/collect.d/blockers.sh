#!/bin/bash
# bin/lib/flow-agent/collect.d/blockers.sh — flow_collect_blockers <records-file>
# (BH-9924.6, #9957). Sourced by collect.sh, never run.
# owner: BH-9924.6 (#9957)
#
# The blockers of each record are the parents of its dependency edges
# (record .edges, the hard edges POST /api/waiting/state answered). For at most
# FLOW_AGENT_MAX_TICKETS distinct blockers:
#   - a blocker in the record set: its record gives verdict, verdict_current,
#     queue status and the open PR; its state is open.
#   - a blocker NOT in the set: ONE POST /api/waiting/state for all of them
#     (triage, queue, live jobs), and tracker_read for its state (open|closed;
#     a failed read is null).
#   - its PR: GET repos/<repo>/pulls?state=all&head=<owner>:<branch> (the open
#     PR's branch, else ticket/<key lower case>): an open PR, else a merged one.
#     A failed read sets pr_unread. With an open PR: the check runs of its head
#     (green: at least one run, every run read, every run completed with
#     conclusion success; pending: any run not completed; red: else; null: a
#     failed read) and bg_scan_read (block 0 clear, 1 a standing BLOCK, null
#     unreadable).
# Each record gets blockers:[{key, parent, kind, state, in_set, verdict,
# verdict_current, queue_status, live_job, pr:{number,head,sha,url,state,checks,
# block}|null, pr_unread}]. A record whose blocker is past the bound gets
# `blockers` in unread.
# A soft edge (GET /api/ticket-edges?project=, ONE read) whose blocker is closed
# gives one log line `report <p> <KEY> link looks wrong: soft edge to closed
# <B>`. The agent never writes, edits or deletes an edge.
# gh-rest: no-graphql
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
FA_BLK_MAX_TICKETS_DEFAULT=50 # knob FLOW_AGENT_MAX_TICKETS (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_MAX_TICKETS.json)

# _fa_blk_pr <repo> <branch> — the PR facts JSON of one branch, or `unread`.
_fa_blk_pr() {
  local repo="$1" br="$2" out pr n sha url cr checks block
  gh_rest_var out GET "repos/$repo/pulls?state=all&head=${repo%%/*}:$br&per_page=10" 2>/dev/null || { echo unread; return 0; }
  pr=$(jq -c 'if type != "array" then error("not a list") else
      ([.[] | select(.state == "open")][0] // [.[] | select(.merged_at != null)][0])
      | if . == null then null else {number, head: (.head.ref // ""), sha: (.head.sha // ""), url: (.html_url // ""),
                                     state: (if .state == "open" then "open" else "merged" end)} end end' <<<"$out" 2>/dev/null) \
    || { echo unread; return 0; }
  if [ "$(jq -r '.state // empty' <<<"$pr")" != open ]; then echo "$pr"; return 0; fi
  n=$(jq -r '.number' <<<"$pr"); sha=$(jq -r '.sha' <<<"$pr"); url=$(jq -r '.url' <<<"$pr")
  checks=null
  if gh_rest_var cr GET "repos/$repo/commits/$sha/check-runs?per_page=100" 2>/dev/null; then
    checks=$(jq -c '(.check_runs // null) as $r
        | if ($r | type) != "array" or (.total_count | type) != "number" then null
          elif (.total_count >= 1) and (.total_count == ($r | length))
               and ($r | all(.status == "completed" and .conclusion == "success")) then "green"
          elif ($r | any(.status != "completed")) then "pending"
          else "red" end' <<<"$cr" 2>/dev/null) || checks=null
  fi
  block=null
  if command -v bg_scan_read >/dev/null 2>&1; then
    bg_scan_read "$repo" "$n" "$url" "$sha" >/dev/null 2>&1
    case $? in 0) block=0 ;; 1) block=1 ;; esac
  fi
  jq -c --argjson c "${checks:-null}" --argjson b "$block" '. + {checks: $c, block: $b}' <<<"$pr"
}

flow_collect_blockers() {
  local recs="${1:-}" p repo now max W n=0 b bkey ins ck facts kind st out pr ctx=1 tmp body
  [ -r "$recs" ] || return 1
  p=$(jq -r '.project // empty' "$recs" 2>/dev/null | head -1)
  repo=$(jq -r '.repo // empty' "$recs" 2>/dev/null | head -1)
  now=$(jq -r '.now // empty' "$recs" 2>/dev/null | head -1)
  [ -n "$p" ] || return 0
  [[ "$now" =~ ^[0-9]+$ ]] || now=$(_fa_clock)
  max="${FLOW_AGENT_MAX_TICKETS:-}"; [[ "$max" =~ ^[0-9]+$ ]] || max=$FA_BLK_MAX_TICKETS_DEFAULT
  kind=$(_fa_proj_kind "$p" 2>/dev/null) || kind=""
  W=$(mktemp -d "${TMPDIR:-/tmp}/fa-blk.XXXXXX") || return 1
  _fa_blk_ctx() {
    if [ "$ctx" = 1 ]; then
      if command -v tracker_context >/dev/null 2>&1 && tracker_context "$p" flow-agent >/dev/null 2>&1; then ctx=0; else ctx=2; fi
    fi
    [ "$ctx" = 0 ]
  }
  # The distinct blockers: parent<TAB>key<TAB>in-set.
  jq -rs '
      (map({key: .key, value: .}) | from_entries) as $byk
      | (map(select(.id != null) | {key: (.id | tostring), value: .}) | from_entries) as $byid
      | [.[] | . as $c | (.edges // [])[] | (.parent | tostring) as $b
         | ($byid[$b] // $byk[$b]) as $r
         | [$b, (if $r != null then $r.key elif ($b | test("^[0-9]+$")) and ($c.key | test("-[0-9]+$"))
                 then ($c.key | sub("-[0-9]+$"; "")) + "-" + $b else $b end), (if $r != null then "1" else "0" end)]]
      | unique_by(.[0])[] | @tsv' "$recs" > "$W/parents.tsv" 2>/dev/null || { rm -rf "$W"; return 1; }
  : > "$W/facts.jsonl"; : > "$W/over.txt"; : > "$W/absent.tsv"
  while IFS=$'\t' read -r b bkey ins; do
    [ -n "$b" ] || continue
    n=$((n + 1))
    if [ "$n" -gt "$max" ]; then echo "$b" >> "$W/over.txt"; continue; fi
    [ "$ins" = 1 ] || printf '%s\t%s\n' "$b" "$bkey" >> "$W/absent.tsv"
  done < "$W/parents.tsv"
  # The absent blockers: ONE waiting/state read for all of them.
  echo '{"triage":[],"queue":[],"live_jobs":[],"knobs":{}}' > "$W/state.json"
  if [ -s "$W/absent.tsv" ]; then
    body=$(jq -Rsc --arg p "$p" '{tickets: (split("\n") | map(select(. != "") | split("\t") | {project: $p, key: .[1], id: .[0]}))}' "$W/absent.tsv")
    out=$(_jobs_req POST /api/waiting/state "$body") && jq -e '(.triage | type) == "array"' <<<"$out" >/dev/null 2>&1 \
      && printf '%s' "$out" > "$W/state.json" || echo '{"unread":true}' > "$W/state.json"
  fi
  n=0
  while IFS=$'\t' read -r b bkey ins; do
    [ -n "$b" ] || continue
    n=$((n + 1)); [ "$n" -le "$max" ] || break
    if [ "$ins" = 1 ]; then
      facts=$(jq -c --arg b "$b" 'select((.id | tostring) == $b or .key == $b)
          | {key, parent: $b, in_set: true, state: "open", verdict, verdict_current, queue_status: (.queue.status // null),
             live_job: (.live_job == true), open_head: (.open_pr.head // null)}' "$recs" 2>/dev/null | head -1)
    else
      st=null
      if _fa_blk_ctx; then
        out=$(tracker_read "$b" 2>/dev/null) && st=$(jq -c 'if .state == "open" or .state == "closed" then .state else null end' <<<"$out" 2>/dev/null) || st=null
      fi
      facts=$(jq -c --arg b "$b" --arg k "$bkey" --argjson st "${st:-null}" --argjson now "$now" '
          def norm: if type == "string" and (gsub("^\\s+|\\s+$"; "") != "") then gsub("^\\s+|\\s+$"; "") | ascii_downcase else null end;
          def ep(s): (s // "" | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601?) // null;
          if .unread == true then {key: $k, parent: $b, in_set: false, state: $st, verdict: null, verdict_current: false,
                                   queue_status: null, live_job: null, open_head: null, state_unread: true}
          else
          ([.triage[] | select(.ticket_key == $k or .ticket_key == $b)][0]) as $t
          | ([.queue[] | select(.ticket_key == $k or .ticket_key == $b)][0]) as $q
          | (((.knobs.stale_claim_min // 30) * 60)) as $stale
          | {key: $k, parent: $b, in_set: false, state: $st,
             verdict: ($t.verdict | norm), verdict_current: ($t != null and ($t.input_hash == null or $t.verdict_hash == $t.input_hash)),
             queue_status: ($q.status // null),
             live_job: ([.live_jobs[] | select(.ticket_id == $k or .ticket_id == $b)
                         | select(($now - (ep(.beat_at // .updated_at) // 0)) < $stale)] | length > 0),
             open_head: null}
          end' "$W/state.json" 2>/dev/null)
    fi
    [ -n "$facts" ] || continue
    pr=$(_fa_blk_pr "$repo" "$(jq -r --arg k "$bkey" '.open_head // ("ticket/" + ($k | ascii_downcase))' <<<"$facts")")
    if [ "$pr" = unread ]; then facts=$(jq -c '. + {pr: null, pr_unread: true} | del(.open_head)' <<<"$facts")
    else facts=$(jq -c --argjson pr "${pr:-null}" '. + {pr: $pr, pr_unread: false} | del(.open_head)' <<<"$facts"); fi
    printf '%s\n' "$facts" >> "$W/facts.jsonl"
  done < "$W/parents.tsv"

  # The soft edges: report a link that looks wrong. Never written.
  if [ "$kind" = github ] && out=$(_jobs_req GET "/api/ticket-edges?project=$(_fa_uri "$p")" 2>/dev/null); then
    while IFS=$'\t' read -r b ck; do
      [ -n "$b" ] || continue
      n=$((n + 1)); [ "$n" -le "$max" ] || break
      st=""
      _fa_blk_ctx && st=$(tracker_read "$b" 2>/dev/null | jq -r '.state // empty' 2>/dev/null)
      [ "$st" = closed ] && fa_log "report $p $ck link looks wrong: soft edge to closed #$b"
    done < <(jq -r --slurpfile R "$recs" '
        ([$R[] | {key: (.id | tostring), value: .key}] | from_entries) as $set
        | (.edges // [])[] | select(.kind == "soft") | (.child | tostring) as $c | select($set[$c] != null)
        | select($set[(.parent | tostring)] == null)
        | [(.parent | tostring), $set[$c]] | @tsv' <<<"$out" 2>/dev/null)
  fi

  tmp="$W/out.jsonl"
  if jq -c --slurpfile F "$W/facts.jsonl" --rawfile O "$W/over.txt" '
      ($F | map({key: .parent, value: .}) | from_entries) as $f
      | ($O | split("\n") | map(select(. != ""))) as $over
      | . as $r
      | .blockers = [(.edges // [])[] | (.parent | tostring) as $b | select($f[$b] != null) | $f[$b] + {kind: (.kind // "hard")}]
      | if any((.edges // [])[]; (.parent | tostring) as $b | ($over | index($b)) != null or $f[$b] == null)
        then .unread = ((.unread // []) + ["blockers"] | unique) else . end' "$recs" > "$tmp" 2>/dev/null && mv -f "$tmp" "$recs"; then
    rm -rf "$W"; return 0
  fi
  rm -rf "$W"
  return 1
}
