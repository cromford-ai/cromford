#!/bin/bash
# bin/lib/flow-agent/trigger.sh — flow_trigger <project> [event:<id>]: the word
# that starts a pass from `bin/flow-agent.sh tick` (BH-9924.2, #9957). Sourced
# by bin/flow-agent.sh, never run. No output at source time, `set -u` safe.
# owner: BH-9924.2 (#9957)
#
# Prints ONE word, always rc 0: underuse | ready | skips | event | none.
# `none` runs no pass. THE ORDER:
#   1 event:<id>. An id that starts with `flow:` or `flow-agent` is the agent's
#     own output (its nudge dedupe, its own marker): none. Any other id: event,
#     and the timer floor is skipped.
#   2 ALWAYS (so no pool tick is missed while the floor holds): ONE GET
#     /api/pool/status. A new .last_tick.at adds 1 to each key the tick skipped
#     (class waits_for|spawn_cap|env_bundle|quota|other) and drops every key the
#     tick did not skip. The same tick_at again changes nothing.
#     state/flow-agent/<p>/skips.json = {tick_at, keys:{KEY:n}}.
#   3 the timer floor: state/flow-agent/<p>/last-pass younger than
#     FLOW_AGENT_TIMER_MIN minutes: none.
#   4 underuse: state/pool-underuse/<p>.json .since at least
#     FLOW_AGENT_TRIGGER_MIN minutes ago.
#   5 ready: a current ready|buildable triage verdict at least
#     FLOW_AGENT_TRIGGER_MIN minutes old with no build_queue row (or only a
#     done|failed row that finished before the verdict). At most
#     FLOW_AGENT_MAX_TICKETS queue reads; the first hit wins.
#   6 skips: a key skipped on FLOW_AGENT_SKIP_PASSES distinct pool ticks.
# Any word but none writes the epoch to state/flow-agent/<p>/last-pass.
# A failed read is never a trigger: it only drops that one rule.
# The root is HARNESS, then H. The clock is FLOW_AGENT_NOW, else the system clock.

FA_TIMER_MIN_DEFAULT=20    # knob FLOW_AGENT_TIMER_MIN (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_TIMER_MIN.json)
FA_TRIGGER_MIN_DEFAULT=20  # knob FLOW_AGENT_TRIGGER_MIN (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_TRIGGER_MIN.json)
FA_SKIP_PASSES_DEFAULT=3   # knob FLOW_AGENT_SKIP_PASSES (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_SKIP_PASSES.json)
FA_TRIG_MAX_TICKETS_DEFAULT=50 # knob FLOW_AGENT_MAX_TICKETS (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_MAX_TICKETS.json)

# _fa_trig_int <value> <default>
_fa_trig_int() { if [[ "${1:-}" =~ ^[0-9]+$ ]]; then printf '%s\n' "$((10#$1))"; else printf '%s\n' "$2"; fi; }

# _fa_write <file> <text> — tmp + mv, so a reader never sees half a file.
_fa_write() {
  local t="$1.tmp.$$"
  printf '%s\n' "$2" > "$t" 2>/dev/null && mv -f "$t" "$1" 2>/dev/null || { rm -f "$t"; return 1; }
}

# _fa_skips_update <project> <state-dir> — step 2. Always rc 0.
_fa_skips_update() {
  local p="$1" d="$2" st old new
  command -v _jobs_req >/dev/null 2>&1 || return 0
  st=$(_jobs_req GET "/api/pool/status?project=$(jq -rn --arg v "$p" '$v | @uri')" 2>/dev/null) || return 0
  old=$(cat "$d/skips.json" 2>/dev/null)
  jq -e 'type == "object"' <<<"$old" >/dev/null 2>&1 || old='{}'
  new=$(jq -c --argjson o "$old" '
      (.last_tick.at? // null) as $at
      | if ($at | type) != "string" or (.decisions | type) != "array" then empty
        elif $at == ($o.tick_at // null) then empty
        else {tick_at: $at,
              keys: ([.decisions[] | select(type == "array" and (.[0] | type) == "string")
                      | select(.[1] as $c | ["waits_for","spawn_cap","env_bundle","quota","other"] | index($c) != null)
                      | .[0]] | unique
                     | map({key: ., value: ((($o.keys // {})[.] // 0) + 1)}) | from_entries)}
        end' <<<"$st" 2>/dev/null)
  [ -n "$new" ] && _fa_write "$d/skips.json" "$new"
  return 0
}

# _fa_ready_hit <project> <now> <trigger-min> <max> — rc 0 on the first
# ready-not-queued ticket, rc 1 otherwise (a failed read included).
_fa_ready_hit() {
  local p="$1" now="$2" tmin="$3" max="$4" tri k at q
  command -v _jobs_req >/dev/null 2>&1 || return 1
  tri=$(_jobs_req GET "/api/triage-state?project=$(jq -rn --arg v "$p" '$v | @uri')" 2>/dev/null) || return 1
  while IFS=$'\t' read -r k at; do
    [ -n "$k" ] || continue
    q=$(_jobs_req GET "/api/queue?project=$(jq -rn --arg v "$p" '$v | @uri')&key=$(jq -rn --arg v "$k" '$v | @uri')" 2>/dev/null) || continue
    if jq -e --arg at "$at" '
        def ep(x): (x // "" | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601?) // null;
        (.queue | type) == "array"
        and ((.queue | length) == 0
             or (.queue | all((.status == "done" or .status == "failed")
                               and ep(.finished_at) != null and ep(.finished_at) < ep($at))))' <<<"$q" >/dev/null 2>&1; then
      return 0
    fi
  done < <(jq -r --argjson now "$now" --argjson m "$tmin" --argjson max "$max" '
      def ep(x): (x // "" | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601?) // null;
      [(.triage_state // [])[]
       | select(((.verdict // "") | gsub("^\\s+|\\s+$"; "") | ascii_downcase) as $v | $v == "ready" or $v == "buildable")
       | select(.input_hash == null or .verdict_hash == .input_hash)
       | select(ep(.triaged_at) != null and ep(.triaged_at) <= ($now - $m * 60))][:$max][]
      | [.ticket_key, .triaged_at] | @tsv' <<<"$tri" 2>/dev/null)
  return 1
}

flow_trigger() {
  local p="${1:-}" ev="${2:-}" root="${HARNESS:-${H:-}}" now d word="" timer tmin skipn max last since
  if [ -z "$p" ] || [ -z "$root" ]; then echo none; return 0; fi
  now="${FLOW_AGENT_NOW:-}"; [[ "$now" =~ ^[0-9]+$ ]] || now=$(date -u +%s)
  timer=$(_fa_trig_int "${FLOW_AGENT_TIMER_MIN:-}" "$FA_TIMER_MIN_DEFAULT")
  tmin=$(_fa_trig_int "${FLOW_AGENT_TRIGGER_MIN:-}" "$FA_TRIGGER_MIN_DEFAULT")
  skipn=$(_fa_trig_int "${FLOW_AGENT_SKIP_PASSES:-}" "$FA_SKIP_PASSES_DEFAULT")
  max=$(_fa_trig_int "${FLOW_AGENT_MAX_TICKETS:-}" "$FA_TRIG_MAX_TICKETS_DEFAULT")
  d="$root/state/flow-agent/$p"
  mkdir -p "$d" 2>/dev/null

  # 1 the event, and the agent's own output.
  case "$ev" in
    event:flow:*|event:flow-agent*) echo none; return 0 ;;
    event:?*) word=event ;;
  esac
  # 2 the skips bookkeeping, every tick.
  _fa_skips_update "$p" "$d"
  if [ -z "$word" ]; then
    # 3 the timer floor.
    last=$(cat "$d/last-pass" 2>/dev/null)
    if [[ "$last" =~ ^[0-9]+$ ]] && [ $((now - last)) -lt $((timer * 60)) ]; then echo none; return 0; fi
    # 4 under-use.
    since=$(jq -r '.since | if type == "number" and . == floor then tostring else empty end' "$root/state/pool-underuse/$p.json" 2>/dev/null)
    if [ -n "$since" ] && [ $((now - since)) -ge $((tmin * 60)) ]; then word=underuse
    # 5 ready, not queued.
    elif _fa_ready_hit "$p" "$now" "$tmin" "$max"; then word=ready
    # 6 skipped on N distinct pool ticks.
    elif jq -e --argjson n "$skipn" '(.keys // {}) | to_entries | any(.value >= $n)' "$d/skips.json" >/dev/null 2>&1; then word=skips
    fi
  fi
  [ -n "$word" ] || { echo none; return 0; }
  _fa_write "$d/last-pass" "$now"
  echo "$word"
  return 0
}
