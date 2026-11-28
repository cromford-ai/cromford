#!/bin/bash
# bin/lib/flow-agent/gates.sh — the safety gates of the flow agent (BH-9924.3,
# #9957), and the helpers every arm of this slice shares. Sourced by
# bin/flow-agent.sh at the top level (before act.sh), never run. No output at
# source time, `set -u` safe, no `exit`.
# owner: BH-9924.3 (#9957)
#
#   flow_gates <record-file> <code>  prints ONE word, rc 0:
#     pass                the arm may run (act.sh claims, then runs it)
#     held:<why>          a hold or a cap; act.sh logs `outcome=held gate=<word>`
#     escalate            the ticket is at the 24 h action cap: one warn
#                         message per ticket per UTC day went out (or already had)
#     deferred            at the cap, but this pass already sent
#                         FLOW_AGENT_MAX_MESSAGES_TICK messages
#     failed              a read the gate needs failed: FAIL CLOSED, no arm
#   Codes with no arm (held, not_stalled, inputs_unreadable, unknown) answer
#   pass at once, so act.sh keeps its own handling of them.
#
#   THE ORDER: (1) the per-pass cap on gate reads (FLOW_AGENT_MAX_TICKETS);
#   (2) the holds, fail closed: the ticket_holds rows (numeric ids), the HOLD
#   comment read (hold_check, GitHub-issues projects), the board status
#   (in-app boards: paused/on_hold/hold); (3) the 24 h cap (fa_count24h <
#   FLOW_AGENT_MAX_ACTIONS_24H passes); (4) the escalation: claim
#   sha256(esc:<p>:<KEY>:<UTC day>) in flow_actions, THEN one lane-alert, THEN
#   record escalated. The claim is the dedupe: a 409 sends no second message.
#
#   flow_gate_reread <record-file> <code>  the one fact each arm re-reads before
#     it acts. `pass` rc 0; `refused state-moved` or `refused reread-unread` rc 3.
#     act.sh does not call it: every arm calls it first.
#
# Per-pass counters live beside the record file (the lane's pass dir, removed
# after the pass): gates.tickets, gates.msgs.
# The clock is FLOW_AGENT_NOW (epoch, a test seam), else the system clock.
# gh-rest: no-graphql
_FA_GATES_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)

FA_MAX_ACTIONS_24H_DEFAULT=3   # knob FLOW_AGENT_MAX_ACTIONS_24H (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_MAX_ACTIONS_24H.json)
FA_MAX_MESSAGES_TICK_DEFAULT=5 # knob FLOW_AGENT_MAX_MESSAGES_TICK (catalog/lanes.d/flow-agent.knobs.d/FLOW_AGENT_MAX_MESSAGES_TICK.json)
# FLOW_AGENT_MAX_TICKETS: fa_max_tickets in common.sh (FA_MAX_TICKETS_DEFAULT, 50).

# shellcheck source=bin/lib/flow-agent/common.sh
. "$_FA_GATES_DIR/common.sh" 2>/dev/null

# _fa_gate_holds <record-file> <code> — `clear`, or the held word. Fail closed.
_fa_gate_holds() {
  local rec="$1" code="${2:-}" p k id repo kind out st tk tf
  p=$(jq -r '.project // empty' "$rec" 2>/dev/null); k=$(jq -r '.key // empty' "$rec" 2>/dev/null)
  id=$(jq -r '.id // empty' "$rec" 2>/dev/null); repo=$(jq -r '.repo // empty' "$rec" 2>/dev/null)
  # 1 the ticket_holds rows (HOLD/RESUME comments as rows, state hold|resume,
  #   newest first; issue numbers only). The newest row decides.
  if [[ "$id" =~ ^[1-9][0-9]{0,8}$ ]]; then
    out=$(_jobs_req GET "/api/ticket-holds?project=$(_fa_uri "$p")&ticket=$id") || { echo "held:holds-unread"; return 0; }
    st=$(jq -r 'if (.holds | type) == "array" then (.holds[0].state // "none") else "bad" end' <<<"$out" 2>/dev/null)
    case "$st" in
      hold) echo "held:ticket-hold"; return 0 ;;
      none|resume) ;;
      *) echo "held:holds-unread"; return 0 ;;
    esac
  fi
  kind=$(_fa_proj_kind "$p") || { echo "held:holds-unread"; return 0; }
  case "$kind" in
    github)
      command -v hold_check >/dev/null 2>&1 || { echo "held:hold-unread"; return 0; }
      if [ "$code" = row_for_archived_ticket ]; then
        # A closed or de-labelled issue is a fact about the ticket, not a
        # person's hold, and for this code it IS the cause. hold_classify asks
        # `closed` first, so the issue is classified as open and labelled:
        # only a HOLD (comment, title, body, label, waiting-on-human) holds it.
        # The raw issue comes through the tracker seam (trk_gh_issue_raw, one
        # GET into a file), never a direct issues read here (BH-7919 ratchet).
        declare -F trk_gh_issue_raw >/dev/null 2>&1 || . "$_FA_GATES_DIR/../tracker/github-issues.sh" 2>/dev/null
        declare -F trk_gh_issue_raw >/dev/null 2>&1 || { echo "held:hold-unread"; return 0; }
        tf=$(mktemp "${TMPDIR:-/tmp}/fa-gate-issue.XXXXXX") || { echo "held:hold-unread"; return 0; }
        if ! TRK_SLUG="$repo" trk_gh_issue_raw "$id" > "$tf" 2>/dev/null </dev/null; then
          rm -f "$tf"; echo "held:hold-unread"; return 0
        fi
        out=$(jq -c '.state = "open" | .labels = ((.labels // []) + [{name: "ai-build"}])' "$tf" 2>/dev/null) || out=""
        rm -f "$tf"
        [ -n "$out" ] || { echo "held:hold-unread"; return 0; }
        hold_check_issue "$repo" "$id" "$out" >/dev/null 2>&1; st=$?
      else
        hold_check "$repo" "$id" >/dev/null 2>&1; st=$?
      fi
      case "$st" in 0) ;; 1) echo "held:hold-comment"; return 0 ;; *) echo "held:hold-unread"; return 0 ;; esac ;;
    board)
      { tracker_context "$p" flow-agent >/dev/null 2>&1 && out=$(tracker_read "$id" 2>/dev/null); } \
        || { echo "held:board-unread"; return 0; }
      tk=$(jq -r '(.status // "") | ascii_downcase' <<<"$out" 2>/dev/null) || { echo "held:board-unread"; return 0; }
      case "$tk" in paused|on_hold|on-hold|hold) echo "held:board-paused"; return 0 ;; esac ;;
  esac
  echo clear
}

# _fa_counter <file> — the whole number in the file, 0 when there is none.
_fa_counter() { _fa_int "$(cat "$1" 2>/dev/null)" 0; }

flow_gates() {
  local rec="${1:-}" code="${2:-}" dir p k ep n max h cnt cap mmax m dk day rc before msg arc
  case "$code" in ''|held|not_stalled|inputs_unreadable|unknown) echo pass; return 0 ;; esac
  dir=$(dirname "$rec")
  p=$(jq -r '.project // empty' "$rec" 2>/dev/null); k=$(jq -r '.key // empty' "$rec" 2>/dev/null)
  ep=$(jq -r '.episode // empty' "$rec" 2>/dev/null)
  [ -n "$p" ] && [ -n "$k" ] || { echo failed; return 0; }

  max=$(fa_max_tickets)
  n=$(_fa_counter "$dir/gates.tickets")
  if [ "$n" -ge "$max" ]; then echo "held:max-tickets"; return 0; fi
  echo "$((n + 1))" > "$dir/gates.tickets" 2>/dev/null

  h=$(_fa_gate_holds "$rec" "$code")
  [ "$h" = clear ] || { echo "$h"; return 0; }

  cnt=$(fa_count24h "$p" "$k") || { echo failed; return 0; }
  cap=$(_fa_int "${FLOW_AGENT_MAX_ACTIONS_24H:-}" "$FA_MAX_ACTIONS_24H_DEFAULT")
  if [ "$cnt" -lt "$cap" ]; then echo pass; return 0; fi

  # At the cap: one escalation per ticket per UTC day.
  mmax=$(_fa_int "${FLOW_AGENT_MAX_MESSAGES_TICK:-}" "$FA_MAX_MESSAGES_TICK_DEFAULT")
  m=$(_fa_counter "$dir/gates.msgs")
  if [ "$m" -ge "$mmax" ]; then
    fa_log "gate $p $k code=$code escalation=deferred"
    echo deferred; return 0
  fi
  day=$(date -u -d "@$(_fa_clock)" +%F)
  dk=$(printf 'esc:%s:%s:%s' "$p" "$k" "$day" | sha256sum | cut -d' ' -f1)
  before=$(fa_state "$rec" 2>/dev/null); before="${before:-unreadable}"
  fa_claim "$dk" "$p" "$k" "$code" escalate "${ep:-none}" claimed "$before" >/dev/null; rc=$?
  case "$rc" in
    0) ;;
    9) echo escalate; return 0 ;;
    *) echo failed; return 0 ;;
  esac
  echo "$((m + 1))" > "$dir/gates.msgs" 2>/dev/null
  msg="$k on $p: the flow agent acted $cnt times in 24 h and the ticket still waits. Evidence: code=$code before=$before. Recommendation: read the ticket thread and decide by hand; the agent stops acting on it for 24 h."
  arc=0
  "${HARNESS:-${H:-}}/bin/lane-alert.sh" --severity warn --id "flow-esc-${dk:0:12}" flow-agent "$msg" >/dev/null 2>&1 </dev/null || arc=$?
  if [ "$arc" = 0 ]; then fa_record "$dk" escalated "" "lane-alert rc=0" >/dev/null
  else fa_record "$dk" failed "" "lane-alert rc=$arc" >/dev/null; fi
  echo escalate
  return 0
}

_fa_moved()  { echo "refused state-moved"; }
_fa_unread() { echo "refused reread-unread"; }

# flow_gate_reread <record-file> <code> — see the header.
flow_gate_reread() {
  local rec="${1:-}" code="${2:-}" p k rows want out sha n repo b
  p=$(jq -r '.project // empty' "$rec" 2>/dev/null); k=$(jq -r '.key // empty' "$rec" 2>/dev/null)
  case "$code" in
    ready_not_queued)
      rows=$(_fa_queue_rows "$p" "$k") || { _fa_unread; return 3; }
      [ "$(jq 'length' <<<"$rows")" = 0 ] || { _fa_moved; return 3; } ;;
    row_for_archived_ticket)
      want=$(jq -r '.queue.status // empty' "$rec" 2>/dev/null)
      rows=$(_fa_queue_rows "$p" "$k") || { _fa_unread; return 3; }
      [ -n "$want" ] && [ "$(jq -r '.[0].status // empty' <<<"$rows")" = "$want" ] || { _fa_moved; return 3; } ;;
    answered_not_retriaged)
      want=$(jq -r '.triaged_at // empty' "$rec" 2>/dev/null)
      out=$(_jobs_req GET "/api/triage-state/$(_fa_uri "$p")/$(_fa_uri "$k")") || { _fa_unread; return 3; }
      [ -n "$want" ] && [ "$(jq -r '.triage_state.triaged_at // empty' <<<"$out" 2>/dev/null)" = "$want" ] || { _fa_moved; return 3; } ;;
    waits_behind_green_pr)
      b=$(jq -c "$_FA_JQ_GREEN" "$rec" 2>/dev/null)
      n=$(jq -r '.pr.number // empty' <<<"$b" 2>/dev/null); sha=$(jq -r '.pr.sha // empty' <<<"$b" 2>/dev/null)
      repo=$(jq -r '.repo // empty' "$rec" 2>/dev/null)
      [ -n "$n" ] && [ -n "$sha" ] || { _fa_moved; return 3; }
      gh_rest_var out GET "repos/$repo/pulls/$n" 2>/dev/null || { _fa_unread; return 3; }
      [ "$(jq -r '"\(.state)|\(.head.sha)"' <<<"$out" 2>/dev/null)" = "open|$sha" ] || { _fa_moved; return 3; } ;;
    waits_behind_dead_blocker)
      b=$(jq -r "$_FA_JQ_DEAD | .key // empty" "$rec" 2>/dev/null)
      [ -n "$b" ] || { _fa_moved; return 3; }
      rows=$(_fa_queue_rows "$p" "$b") || { _fa_unread; return 3; }
      [ "$(jq '[.[] | select(.status == "queued" or .status == "ready" or .status == "claimed")] | length' <<<"$rows")" = 0 ] \
        || { _fa_moved; return 3; } ;;
    parent_slices_not_filed) ;;  # slice_remainder_settle has its own record lock and `filed` marker
    *) _fa_unread; return 3 ;;
  esac
  echo pass
  return 0
}
