#!/bin/bash
# bin/lib/flow-agent/collect.d/comments.sh — flow_collect_comments <records-file>
# (BH-9924.4, #9957). Sourced by collect.sh, never run.
# owner: BH-9924.4 (#9957)
#
# A CANDIDATE is a record whose verdict is needs_clarification (trimmed, lower
# case, `-` or `_`) and current. For at most FLOW_AGENT_MAX_TICKETS candidates
# it reads the ticket once (tracker_read, one tracker_context for the pass) and
# sets newest_human_comment_at: the newest createdAt of a comment whose author
# is not a machine account (bg_bot_login) and whose body carries no
# `<!-- flow-agent:` or `<!-- tackler:` marker (the harness's own output never
# counts as an answer). null when there is none.
# A failed read, or a candidate past the bound: null, and `comments` is added to
# that record's unread. A record that is not a candidate gets no field.
# rc 0, unless the records file cannot be rewritten (collect.sh then marks the
# area unread on every record).
# shellcheck source=bin/lib/flow-agent/common.sh
[ -n "${_FA_COMMON_LOADED:-}" ] || . "$(dirname "${BASH_SOURCE[0]}")/../common.sh" 2>/dev/null
FA_COMMENTS_MAX_TICKETS_DEFAULT=50 # knob FLOW_AGENT_MAX_TICKETS (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_MAX_TICKETS.json)

flow_collect_comments() {
  local recs="${1:-}" p max n=0 ctx=1 id k t out at facts tmp
  [ -r "$recs" ] || return 1
  max="${FLOW_AGENT_MAX_TICKETS:-}"; [[ "$max" =~ ^[0-9]+$ ]] || max=$FA_COMMENTS_MAX_TICKETS_DEFAULT
  p=$(jq -r '.project // empty' "$recs" 2>/dev/null | head -1)
  facts=$(mktemp "${TMPDIR:-/tmp}/fa-comments.XXXXXX") || return 1
  while IFS=$'\t' read -r k id; do
    [ -n "$k" ] || continue
    n=$((n + 1))
    if [ "$n" -gt "$max" ]; then printf '%s\tnull\t1\n' "$k" >> "$facts"; continue; fi
    if [ "$ctx" = 1 ]; then
      if [ -n "$p" ] && command -v tracker_context >/dev/null 2>&1 && tracker_context "$p" flow-agent >/dev/null 2>&1; then ctx=0; else ctx=2; fi
    fi
    out=""
    [ "$ctx" = 0 ] && out=$(tracker_read "$id" 2>/dev/null)
    if [ -z "$out" ] || ! jq -e '(.comments | type) == "array"' <<<"$out" >/dev/null 2>&1; then
      printf '%s\tnull\t1\n' "$k" >> "$facts"; continue
    fi
    at=""
    while IFS=$'\t' read -r t a; do
      [ -n "$t" ] || continue
      command -v bg_bot_login >/dev/null 2>&1 && bg_bot_login "$a" && continue
      at="$t"
    done < <(jq -r '.comments[]
        | select((.body // "") | (contains("<!-- flow-agent:") or contains("<!-- tackler:")) | not)
        | select((.createdAt // "") | test("^[0-9]{4}-[0-9]{2}-[0-9]{2}T"))
        | [.createdAt, (.author // "")] | @tsv' <<<"$out" 2>/dev/null | LC_ALL=C sort)
    printf '%s\t%s\t0\n' "$k" "${at:-null}" >> "$facts"
  done < <(jq -r '((.verdict // "") | gsub("^\\s+|\\s+$"; "") | ascii_downcase | gsub("-"; "_")) as $v
      | select($v == "needs_clarification" and .verdict_current == true) | [.key, (.id // .key)] | @tsv' "$recs" 2>/dev/null)
  tmp=$(mktemp "${TMPDIR:-/tmp}/fa-comments.XXXXXX") || { rm -f "$facts"; return 1; }
  if jq -c --rawfile f "$facts" '
      ($f | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: {at: (if .[1] == "null" then null else .[1] end), unread: (.[2] == "1")}}) | from_entries) as $m
      | if $m[.key] == null then .
        else .newest_human_comment_at = $m[.key].at
             | if $m[.key].unread then .unread = ((.unread // []) + ["comments"] | unique) else . end end' "$recs" > "$tmp" 2>/dev/null \
     && mv -f "$tmp" "$recs"; then
    rm -f "$facts"; return 0
  fi
  rm -f "$facts" "$tmp"
  return 1
}
