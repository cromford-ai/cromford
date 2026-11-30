#!/bin/bash
# shellcheck shell=bash
# bin/lib/dequeue-watch/act.sh — BH-3729 (slice 4 of BH-3719): what dequeue-watch
# DOES about a classified dequeue. Sourced by the lane (bin/dequeue-watch.sh,
# a sibling slice), never run; nothing here runs on source.
#
#   dqw_act <P> <slug> <num> <url> <head> <class> <ctx-json>
#     Picks one action for the class, claims it through dqw_action_claim BEFORE
#     any side effect (one action per (pr, head, class)), then does it:
#       bystander, flake                    -> requeue (flake: metric_flake first)
#       stale-status                        -> lead-request
#       main-red                            -> main-red-wait (dqw_mainred_recheck)
#       textual-conflict                    -> fix-round, or hold past the bound
#       rule-break, scanner-fp,
#       semantic-test, unclassified         -> by the ctx's `attribution`
#                                              (BH-9557, below)
#     BH-9557, the cause decision. With an `attribution` key in the ctx (the
#     lane always passes it):
#       culprit                -> fix-round (unclassified too), hold past the bound
#       unknown / "" / other   -> no solo try on this head yet: requeue ALONE
#                                 once (_dqw_requeue_solo, action `requeue`,
#                                 note `solo run=<run_id>`); a solo try from an
#                                 EARLIER run: fix-round (the second red is the
#                                 cause); a solo row of THIS run: owned, nothing;
#                                 no run_id in the ctx: unread, nothing.
#     "Solo try on this head" = a dequeue_actions row of (pr, head) whose note
#     starts `solo run=`, or the conductor's `batchvictim <slug>#<num> <head>`
#     attempt mark (mc_bv_solo, BH-9253): one solo try per head across both
#     lanes. An unreadable row list is `unread`, nothing done (D9). With NO
#     `attribution` key: the classes keep the old map (fix-round; unclassified
#     -> hold), so a direct caller is unchanged.
#     A bystander/flake (or an unknown cause going solo) with no standing
#     verdict (verdict_word not MERGE or MERGE-WITH-NOTES) is claimed as
#     stale-status/lead-request instead, so mc_requeue_mergify is never reached
#     without one.
#     A second red on the same (pr, head, class) finds its claim refused by the
#     solo row; that row is taken over for the fix round (note
#     `solo-red run=<run_id>`), once.
#     ctx: {rule_id, suite, fail_lines, hint, brief, run_id, run_url, draft,
#           head_ref, verdict_word, attribution?, workflow?}. rc 1 = bad input,
#     nothing claimed.
#     Sets DQW_A_CLASS to the class it claimed under (after the stale-status
#     remap; "" when it never got that far) and DQW_A_OUTCOME (BH-3859) to one of:
#       acted   act mode 1 and the claim (or an observe-row takeover) reached the
#               side effect, whatever that side effect's own status
#       killed  act mode 1 and the kill flag of the chosen action is 0 (BH-9557):
#               nothing claimed, KILLED_<ACTION> logged, one dqw-kill:<action>
#               warn per process
#       would   act mode 0, WOULD_<ACTION> logged
#       owned   another row owns (pr, head, class), or the takeover failed
#       unread  the fix-round count, the solo-try list, the requeue count
#               (BH-10651) or the claim could not be read
#       deferred  a requeue inside DEQUEUE_WATCH_REQUEUE_BACKOFF_S, or another
#               lane holds the custody row (BH-10651): nothing claimed, the
#               next tick tries again
#       bad-input  rc 1
#     BH-10651: every requeue (plain or solo) passes the requeue cap first
#     (requeue-cap.sh, sourced below). Past DEQUEUE_WATCH_REQUEUE_MAX it is
#     claimed as a hold and dead-lettered: custody next_action=dead_letter and
#     one alert dequeue-dead:<slug>#<n>.
#   dqw_mainred_recheck <P> <slug>
#     Every waiting main-red-wait row of <slug> whose main has gone green gets
#     its requeue (verdict=MERGE* in the row note) or lead request, on the SAME
#     row. No new claim. The requeue passes the requeue cap (ticket=<KEY> in
#     the row note, BH-10651); a row note with no ticket= is not bounded.
#   dqw_watchdog <P> <slug> <num> <head> <age_s> <url> [class]
#     Pages once when a dequeued head has no non-failed action row after
#     DEQUEUE_WATCH_UNOWNED_MIN minutes; resolves the page once a row owns it.
#     With <class> (BH-3859: the class this tick claimed under) only a row of
#     THAT class owns it, so a second class on the same head is never resolved
#     off the first class's row. Without it, any class owns it.
#
# Knobs (env, the lane registers them; the code default is the fallback):
#   DEQUEUE_WATCH_ACT          1   1 acts (BH-9557: the default, no shadow
#                                  phase). 0 = an operator's observe mode: claim
#                                  `observe` and log WOULD_<ACTION>
#   DEQUEUE_WATCH_ACT_<KIND>   1   kill flag per action kind (BH-9557): REQUEUE,
#                                  REQUEUE_SOLO, FIX_ROUND, LEAD_REQUEST, HOLD.
#                                  0 = that kind is not done (outcome killed).
#                                  Anything but 0 or 1 is 1, logged. Rows
#                                  lane.dequeue-watch.dequeue_watch_act_<kind>
#   DEQUEUE_WATCH_FIX_ROUNDS   2   fix rounds per (pr, class) before a hold
#   DEQUEUE_WATCH_HOLD_CLASSES ""  classes that always hold (comma/space list)
#   DEQUEUE_WATCH_UNOWNED_MIN  30  watchdog window in minutes
#   DEQUEUE_WATCH_REQUEUE_MAX  3   requeues per PR across heads; 0 = no bound
#   DEQUEUE_WATCH_REQUEUE_BACKOFF_S 600  seconds between two requeues of a PR
#
# Every read that fails (claim, count, list) is "do nothing this tick", never
# "no rows" (D9). `done` is set only after the side effect answered.
#
# NO ROOT DEFAULT (D43): the root is $HARNESS, then $H; with neither every verb
# returns 1 and builds no path.
#
# Ticket branches (ticket/bh-77, and the rebuild form ticket/bh-77-r2) are parsed
# by bin/lib/ticket-branch.sh, sourced below from this file's own directory
# (BH-3835). If it did not load, _dqw_ticket logs that and resolves no ticket.

. "$(dirname "${BASH_SOURCE[0]}")/../ticket-branch.sh" 2>/dev/null || true
. "$(dirname "${BASH_SOURCE[0]}")/requeue-cap.sh" 2>/dev/null || true

_dqw_root() { printf '%s' "${HARNESS:-${H:-}}"; }

_dqw_log() {
  local h; h=$(_dqw_root)
  [ -n "$h" ] || return 0
  mkdir -p "$h/logs" 2>/dev/null
  echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$h/logs/dequeue-watch.log" 2>/dev/null || true
}

# _dqw_alert <lane-alert args…> — never fails the caller.
_dqw_alert() { "$(_dqw_root)/bin/lane-alert.sh" "$@" >/dev/null 2>&1 || true; }

# _dqw_set <slug> <num> <head> <class> <status> [ref] [note] [action] — a failed
# set is logged only; the watchdog covers the row it left behind.
_dqw_set() {
  dqw_action_set "$@" >/dev/null 2>&1 || _dqw_log "act: dqw_action_set $1#$2 ${3:0:12} $4 $5 failed"
  return 0
}

_dqw_standing() { case "$1" in MERGE|MERGE-WITH-NOTES) return 0 ;; esac; return 1; }

# _dqw_ticket <head_ref> -> "<PREFIX>-<n>" for ticket/<prefix>-<n> or
# ticket/<prefix>-<n>-r<k>, else nothing. Always rc 0.
_dqw_ticket() {
  local r="${1:-}"
  if ! declare -F ticket_branch_key >/dev/null; then
    _dqw_log "act: bin/lib/ticket-branch.sh not loaded, no ticket for $r"
    return 0
  fi
  ticket_branch_key "$r" || true
}

# _dqw_class_held <class> — is it in DEQUEUE_WATCH_HOLD_CLASSES?
_dqw_class_held() {
  local c="$1" list w
  list=$(printf '%s' "${DEQUEUE_WATCH_HOLD_CLASSES:-}" | tr ',' ' ')
  local -
  set -f
  for w in $list; do [ "$w" = "$c" ] && return 0; done
  return 1
}

dqw_act() {
  DQW_A_CLASS="" DQW_A_OUTCOME=bad-input
  local h; h=$(_dqw_root)
  [ -n "$h" ] || return 1
  [ "$#" -eq 7 ] || { _dqw_log "act: usage: dqw_act <P> <slug> <num> <url> <head> <class> <ctx-json> (got $# args)"; return 1; }
  local P="$1" slug="$2" num="$3" url="$4" head="$5" class="$6" ctx="$7"
  local verdict action reason="" n cap act ans claimed row_action row_note want
  local has_attr attr run solo="" tried kind np="" tkey="" rq=""
  # BH-10651: _dqw_requeue reads these (dynamic scope) to write the count.
  local DQW_RQ_P="$P" DQW_RQ_KEY="" DQW_RQ_N=""
  printf '%s' "$ctx" | jq -e 'type == "object"' >/dev/null 2>&1 \
    || { _dqw_log "act: $slug#$num ctx is not a JSON object, nothing claimed"; return 1; }
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || { _dqw_log "act: $slug#$num head '$head' is not a 40-hex sha, nothing claimed"; return 1; }
  [[ "$num" =~ ^[0-9]+$ ]] || { _dqw_log "act: $slug pr '$num' is not a number, nothing claimed"; return 1; }
  verdict=$(printf '%s' "$ctx" | jq -r '.verdict_word // ""')
  has_attr=$(printf '%s' "$ctx" | jq -r 'has("attribution")')
  attr=$(printf '%s' "$ctx" | jq -r '.attribution // "" | tostring')
  run=$(printf '%s' "$ctx" | jq -r '.run_id // "" | tostring')

  case "$class" in
    bystander|flake)
      action=requeue
      if ! _dqw_standing "$verdict"; then
        _dqw_log "act: $slug#$num ${head:0:12} $class with verdict '${verdict:-none}': no standing verdict, claimed as stale-status"
        class=stale-status; action=lead-request
      fi ;;
    stale-status) action=lead-request ;;
    main-red) action=main-red-wait ;;
    textual-conflict) action=fix-round ;;
    rule-break|scanner-fp|semantic-test|unclassified)
      if [ "$has_attr" != true ]; then
        action=fix-round; [ "$class" = unclassified ] && { action=hold; reason=unclassified; }
      elif [ "$attr" = culprit ]; then
        action=fix-round
      else
        # BH-9557: the cause is not known. One solo run decides it (D11: an
        # unknown never reads as bystander, and never as the cause either).
        # With no run id, this run cannot be told from an earlier one, so a
        # re-read of the same dequeue would read as a second red: unread.
        if [ -z "$run" ]; then
          _dqw_log "act: $slug#$num ${head:0:12} $class cause unknown and the ctx has no run_id, nothing claimed this tick"
          DQW_A_CLASS="$class" DQW_A_OUTCOME=unread
          return 0
        fi
        if ! tried=$(_dqw_solo_tried "$slug" "$num" "$head" "$run"); then
          _dqw_log "act: $slug#$num ${head:0:12} $class solo-try list unreadable, nothing claimed this tick"
          DQW_A_CLASS="$class" DQW_A_OUTCOME=unread
          return 0
        fi
        case "$tried" in
          same-run)
            _dqw_log "act: $slug#$num ${head:0:12} $class already-owned (solo requeue of run ${run:-?}), nothing done"
            DQW_A_CLASS="$class" DQW_A_OUTCOME=owned
            return 0 ;;
          tried)
            _dqw_log "act: $slug#$num ${head:0:12} $class red again after its solo try (run ${run:-?}), treated as the cause"
            action=fix-round ;;
          *)
            action=requeue; solo=1
            if ! _dqw_standing "$verdict"; then
              _dqw_log "act: $slug#$num ${head:0:12} $class cause unknown with verdict '${verdict:-none}': no standing verdict, claimed as stale-status"
              class=stale-status; action=lead-request; solo=""
            fi ;;
        esac
      fi ;;
    *) _dqw_log "act: $slug#$num unknown class '$class', nothing claimed"; return 1 ;;
  esac

  # The bound, before any claim (D11: an unreadable count is not 0).
  if [ "$action" = fix-round ]; then
    if ! n=$(dqw_rounds_count "$slug" "$num" "$class" 2>/dev/null) || ! [[ "$n" =~ ^[0-9]+$ ]]; then
      _dqw_log "act: $slug#$num ${head:0:12} $class rounds-unreadable, nothing claimed this tick"
      DQW_A_CLASS="$class" DQW_A_OUTCOME=unread
      return 0
    fi
    cap="${DEQUEUE_WATCH_FIX_ROUNDS:-2}"
    if ! [[ "$cap" =~ ^[0-9]+$ ]] || [ "$cap" -lt 1 ]; then
      _dqw_alert --severity warn --id "dqw-knob:DEQUEUE_WATCH_FIX_ROUNDS" dequeue-watch \
        "DEQUEUE_WATCH_FIX_ROUNDS is '$cap', not a positive integer. dequeue-watch is using 2 until it is fixed."
      cap=2
    fi
    if [ "$n" -ge "$cap" ]; then action=hold; reason="$n fix rounds spent"
    elif _dqw_class_held "$class"; then action=hold; reason="class held by DEQUEUE_WATCH_HOLD_CLASSES"
    fi
  fi

  case "$action" in requeue|main-red-wait) tkey=$(_dqw_ticket "$(printf '%s' "$ctx" | jq -r '.head_ref // ""')") ;; esac

  # BH-10651: the requeue cap, before any claim, so a deferral never spends
  # the (pr, head, class) claim. An unreadable count is not 0 (D9).
  if [ "$action" = requeue ]; then
    if ! declare -F dqw_rq_gate >/dev/null; then
      _dqw_log "act: $slug#$num ${head:0:12} $class requeue-cap.sh not loaded, nothing claimed this tick"
      DQW_A_CLASS="$class" DQW_A_OUTCOME=unread
      return 0
    fi
    read -r rq n <<<"$(dqw_rq_gate "$P" "$slug" "$num" "$head" "$tkey" "$verdict")"
    case "$rq" in
      backoff|held)
        [ "$rq" = backoff ] && _dqw_log "act: $slug#$num ${head:0:12} $class requeue backoff ($n of $(dqw_rq_max))"
        DQW_A_CLASS="$class" DQW_A_OUTCOME=deferred
        return 0 ;;
      cap)  action=hold; reason="dead-letter: $n requeues spent"; solo="" ;;
      dead) action=hold; reason="dead-letter (already)"; solo="" ;;
      go)   DQW_RQ_KEY="$tkey" DQW_RQ_N="$n" ;;
      unbounded) ;;
      *) _dqw_log "act: $slug#$num ${head:0:12} $class requeue gate answered '${rq:-nothing}', nothing claimed this tick"
         DQW_A_CLASS="$class" DQW_A_OUTCOME=unread
         return 0 ;;
    esac
  fi

  # Code fallback 1 (BH-9557); the row is lane.dequeue-watch.dequeue_watch_act.
  act="${DEQUEUE_WATCH_ACT:-1}"
  case "$act" in 0|1) ;; *) _dqw_log "act: DEQUEUE_WATCH_ACT='$act' is not 0 or 1, observing only"; act=0 ;; esac
  want="$action"; [ "$act" = 1 ] || want=observe
  DQW_A_CLASS="$class"
  kind="$action"; [ -n "$solo" ] && kind=requeue-solo

  # BH-9557: one kill flag per action kind, checked before the claim, so a
  # killed action owns nothing and the watchdog still pages the head.
  if [ "$act" = 1 ] && _dqw_killed "$kind"; then
    _dqw_log "act: KILLED_$(printf '%s' "$kind" | tr '[:lower:]-' '[:upper:]_') $slug#$num ${head:0:12} $class"
    case " ${_DQW_KILL_WARNED:-} " in
      *" $kind "*) ;;
      *) _DQW_KILL_WARNED="${_DQW_KILL_WARNED:-} $kind"
         _dqw_alert --severity warn --id "dqw-kill:$kind" dequeue-watch \
           "dequeue-watch did not $kind $slug#$num and will not $kind any PR while lane.dequeue-watch.dequeue_watch_act_$(printf '%s' "$kind" | tr '-' '_') is 0." ;;
    esac
    DQW_A_OUTCOME=killed
    return 0
  fi

  if ! ans=$(dqw_action_claim "$slug" "$num" "$head" "$class" "$want" "$P" 2>/dev/null) \
     || ! claimed=$(printf '%s' "$ans" | jq -er '.claimed | if type == "boolean" then tostring else error("x") end' 2>/dev/null); then
    _dqw_log "act: $slug#$num ${head:0:12} $class claim-unreadable, nothing done this tick"
    DQW_A_OUTCOME=unread
    return 0
  fi
  if [ "$claimed" != true ]; then
    row_action=$(printf '%s' "$ans" | jq -r '.row.action // ""' 2>/dev/null)
    row_note=$(printf '%s' "$ans" | jq -r '.row.note // "" | tostring' 2>/dev/null)
    if [ "$act" = 1 ] && [ "$row_action" = observe ]; then
      dqw_action_set "$slug" "$num" "$head" "$class" claimed "" "" "$action" >/dev/null 2>&1 \
        || { _dqw_log "act: $slug#$num ${head:0:12} $class observe row could not be taken over for $action, nothing done"; DQW_A_OUTCOME=owned; return 0; }
      _dqw_log "act: $slug#$num ${head:0:12} $class observe row taken over for $action"
    elif [ "$act" = 1 ] && { [ "$action" = fix-round ] || [ "$action" = hold ]; } && [ "$row_action" = requeue ] \
         && [ "$(_dqw_solo_run "$row_note")" != "" ] && [ "$(_dqw_solo_run "$row_note")" != "$run" ]; then
      # BH-9557: the second red on this (pr, head, class). The solo row holds
      # the key; it becomes the cause action, once (its action is no longer
      # requeue). When the fix-round bound is spent or the class is held, the
      # cause action is the hold, so the PR is never left with no owner.
      np="solo-red run=${run:--}"
      dqw_action_set "$slug" "$num" "$head" "$class" claimed "" "$np" "$action" >/dev/null 2>&1 \
        || { _dqw_log "act: $slug#$num ${head:0:12} $class solo row could not be taken over for $action, nothing done"; DQW_A_OUTCOME=owned; return 0; }
      _dqw_log "act: $slug#$num ${head:0:12} $class solo row taken over for $action (run ${run:-?})"
    else
      _dqw_log "act: $slug#$num ${head:0:12} $class already-owned (${row_action:-?}), nothing done"
      DQW_A_OUTCOME=owned
      return 0
    fi
  fi
  if [ "$act" != 1 ]; then
    case "$rq" in cap|dead) kind=dead-letter ;; esac
    _dqw_log "act: $slug#$num ${head:0:12} $class WOULD_$(printf '%s' "$kind" | tr '[:lower:]-' '[:upper:]_')${reason:+ ($reason)}"
    DQW_A_OUTCOME=would
    return 0
  fi

  DQW_A_OUTCOME=acted
  local suite wf run_url
  suite=$(printf '%s' "$ctx" | jq -r '.suite // ""')
  run_url=$(printf '%s' "$ctx" | jq -r '.run_url // ""')
  wf=$(printf '%s' "$ctx" | jq -r '.workflow // "unknown" | if . == "" then "unknown" else . end')
  case "$action" in
    requeue)
      if [ -n "$solo" ]; then _dqw_requeue_solo "$slug" "$num" "$url" "$head" "$class" "$suite" "$wf" "$run"
      else _dqw_requeue "$slug" "$num" "$url" "$head" "$class" "$suite" "$wf" ""
      fi ;;
    lead-request)  _dqw_lead "$slug" "$num" "$head" "$class" "run ${run_url:-unknown}" "" ;;
    main-red-wait) _dqw_set "$slug" "$num" "$head" "$class" waiting "" "verdict=${verdict:-none}${tkey:+ ticket=$tkey}" ;;
    fix-round)     _dqw_fix "$P" "$slug" "$num" "$url" "$head" "$class" "$ctx" "$np" ;;
    hold)
      case "$rq" in
        cap|dead) dqw_rq_deadletter "$P" "$slug" "$num" "$url" "$head" "$class" "$tkey" "$rq" "$n" "$np" ;;
        *)        _dqw_hold "$P" "$slug" "$num" "$url" "$head" "$class" "$ctx" "$reason" "$np" ;;
      esac ;;
  esac
  return 0
}

# _dqw_requeue <slug> <num> <url> <head> <class> <suites> <wf> <set-action> [note-prefix]
# Conductor mark first, then the one requeue. Never retried on that head.
# A note prefix (BH-9557: `solo run=<id>`) leads every note this writes, so the
# solo try stays readable on the row after the requeue answered.
# BH-10651: when the caller's requeue gate said `go`, DQW_RQ_KEY/DQW_RQ_N/
# DQW_RQ_P (the caller's locals) name the custody row. The count is written
# after the conductor mark check and before the conductor record and the
# requeue: a count that is not written is no requeue.
_dqw_requeue() {
  local slug="$1" num="$2" url="$3" head="$4" class="$5" suites="$6" wf="$7" sa="$8" np="${9:+$9: }" s out rc
  if ! declare -F mc_requeue_mergify >/dev/null || ! declare -F mc_requeued_mark >/dev/null \
     || ! declare -F mc_requeued_record >/dev/null; then
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}conductor libs not loaded" "$sa"
    return 0
  fi
  if [ -n "$(mc_requeued_mark "$slug#$num" "$head" 2>/dev/null)" ]; then
    _dqw_set "$slug" "$num" "$head" "$class" "done" "" "${np}already requeued by the conductor" "$sa"
    return 0
  fi
  if [ -n "${DQW_RQ_KEY:-}" ]; then
    dqw_rq_spend "${DQW_RQ_P:-}" "$DQW_RQ_KEY" "$num" "$head" "${DQW_RQ_N:-0}"; rc=$?
    if [ "$rc" != 0 ]; then
      _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}requeue count could not be written (rc $rc)" "$sa"
      return 0
    fi
  fi
  if [ "$class" = flake ]; then
    local -
    set -f
    for s in $suites; do
      if ! declare -F metric_flake >/dev/null; then _dqw_log "act: $slug#$num metric_flake not loaded, flake $s not recorded"; break; fi
      metric_flake "$slug" "$wf" "$s" "$head" "" flake >/dev/null 2>&1 \
        || _dqw_log "act: $slug#$num metric_flake $s failed, requeueing anyway"
    done
    set +f
  fi
  if ! mc_requeued_record "$slug#$num" "$head" >/dev/null 2>&1; then
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}the conductor requeued mark could not be written" "$sa"
    return 0
  fi
  out=$(mc_requeue_mergify "$slug" "$url" "$head" 2>/dev/null); rc=$?
  case "$rc" in
    0) _dqw_set "$slug" "$num" "$head" "$class" "done" "" "${np}requeued" "$sa" ;;
    2) _dqw_set "$slug" "$num" "$head" "$class" "done" "" "${np}merged meanwhile" "$sa" ;;
    3) _dqw_set "$slug" "$num" "$head" "$class" waiting "" "${np}requeue posted, no queue ack yet" "$sa" ;;
    *) _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}${out:-mc_requeue_mergify rc $rc}" "$sa" ;;
  esac
  return 0
}

# _dqw_solo_run <note> — the run id of a `solo run=<id>[ ...][: ...]` note, else "".
_dqw_solo_run() {
  case "${1:-}" in "solo run="*) ;; *) return 0 ;; esac
  local r="${1#solo run=}"
  r="${r%%[ :]*}"
  printf '%s' "${r:--}"
}

# _dqw_solo_tried <slug> <num> <head> <run> — prints `same-run` (a solo row of
# THIS run), `tried` (a solo row of an earlier run, or the conductor's
# batchvictim mark) or `no`. rc 1 = the row list is unreadable (D9).
_dqw_solo_tried() {
  local slug="$1" num="$2" head="$3" run="${4:-}" list ids id hit=no
  list=$(dqw_actions_list "$slug" "$num" "$head" 2>/dev/null) || return 1
  printf '%s' "$list" | jq -e '.rows | type == "array"' >/dev/null 2>&1 || return 1
  ids=$(printf '%s' "$list" | jq -r '.rows[] | (.note // "") | tostring | select(startswith("solo run="))' 2>/dev/null) || return 1
  while IFS= read -r id; do
    [ -n "$id" ] || continue
    id=$(_dqw_solo_run "$id")
    if [ -n "$run" ] && [ "$id" = "$run" ]; then printf 'same-run'; return 0; fi
    hit=tried
  done <<<"$ids"
  if [ "$hit" = no ] && declare -F mc_attempt_has >/dev/null \
     && mc_attempt_has "batchvictim $slug#$num $head" 2>/dev/null; then
    hit=tried
  fi
  printf '%s' "$hit"
}

# _dqw_killed <kind> — rc 0 when DEQUEUE_WATCH_ACT_<KIND> is 0 (BH-9557). The
# fallback is 1 (on); rows lane.dequeue-watch.dequeue_watch_act_<kind>.
_dqw_killed() {
  local var v
  case "$1" in
    requeue)      var=DEQUEUE_WATCH_ACT_REQUEUE;      v="${DEQUEUE_WATCH_ACT_REQUEUE:-1}" ;;
    requeue-solo) var=DEQUEUE_WATCH_ACT_REQUEUE_SOLO; v="${DEQUEUE_WATCH_ACT_REQUEUE_SOLO:-1}" ;;
    fix-round)    var=DEQUEUE_WATCH_ACT_FIX_ROUND;    v="${DEQUEUE_WATCH_ACT_FIX_ROUND:-1}" ;;
    lead-request) var=DEQUEUE_WATCH_ACT_LEAD_REQUEST; v="${DEQUEUE_WATCH_ACT_LEAD_REQUEST:-1}" ;;
    hold)         var=DEQUEUE_WATCH_ACT_HOLD;         v="${DEQUEUE_WATCH_ACT_HOLD:-1}" ;;
    *) return 1 ;;   # main-red-wait has no side effect, so no flag
  esac
  case "$v" in
    0) return 0 ;;
    1) return 1 ;;
  esac
  _dqw_log "act: $var='$v' is not 0 or 1, acting"
  return 1
}

# _dqw_requeue_solo <slug> <num> <url> <head> <class> <suites> <wf> <run> —
# BH-9557: requeue a PR whose cause is unknown ALONE, once per head. The row
# note `solo run=<run>` and the conductor's `batchvictim <slug>#<num> <head>`
# mark are written BEFORE the label and the requeue, so a crash spends the try
# and never loops. The label is the repo's solo_label= from
# config/mergify/repos/<repo>.conf (the source qr_enqueue_step reads); with no
# such line the one try is a plain requeue, noted `no-solo-queue`.
_dqw_requeue_solo() {
  local slug="$1" num="$2" url="$3" head="$4" class="$5" suites="$6" wf="$7" run="${8:-}" np conf label=""
  np="solo run=${run:--}"
  conf="$(_dqw_root)/config/mergify/repos/${slug#*/}.conf"
  if [ -r "$conf" ] && grep -qx "slug=$slug" "$conf" 2>/dev/null; then
    label=$(sed -n 's/^solo_label=\([a-z0-9][a-z0-9-]*\)[[:space:]]*$/\1/p' "$conf" | tail -1)
  fi
  [ -n "$label" ] || np="$np no-solo-queue"
  if ! dqw_action_set "$slug" "$num" "$head" "$class" claimed "" "$np" requeue >/dev/null 2>&1; then
    _dqw_log "act: $slug#$num ${head:0:12} $class the solo note could not be written, nothing requeued"
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "the solo note could not be written"
    return 0
  fi
  if ! declare -F mc_attempt_put >/dev/null || ! mc_attempt_put "batchvictim $slug#$num $head" >/dev/null 2>&1; then
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "$np: the batchvictim mark could not be written"
    return 0
  fi
  if [ -z "$label" ]; then
    _dqw_log "act: $slug#$num ${head:0:12} $class no-solo-queue: no solo_label= for $slug, the one solo try is a plain requeue"
    _dqw_requeue "$slug" "$num" "$url" "$head" "$class" "$suites" "$wf" "" "$np"
    return 0
  fi
  if ! declare -F mc_label_add >/dev/null || ! mc_label_add "$slug" "$num" "$label" >/dev/null 2>&1; then
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "$np: solo label $label not added"
    return 0
  fi
  QR_KEEP_SOLO=1 _dqw_requeue "$slug" "$num" "$url" "$head" "$class" "$suites" "$wf" "" "$np"
  return 0
}

# _dqw_lead <slug> <num> <head> <class> <why> <set-action> — rc 0 or a 409 (a
# request already open) is done.
_dqw_lead() {
  local slug="$1" num="$2" head="$3" class="$4" why="$5" sa="$6" err rc
  err=$("$(_dqw_root)/bin/lead-verdict.sh" request "$slug" "$num" "$head" \
        --notes "dequeue-watch: $class on ${head:0:12}, $why" 2>&1 >/dev/null); rc=$?
  if [ "$rc" = 0 ]; then
    _dqw_set "$slug" "$num" "$head" "$class" "done" "" "lead verdict requested" "$sa"
  elif grep -q 'HTTP 409' <<<"$err"; then
    _dqw_set "$slug" "$num" "$head" "$class" "done" "" "lead verdict already requested (409)" "$sa"
  else
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "lead-verdict request rc $rc: $(head -1 <<<"$err")" "$sa"
  fi
  return 0
}

_dqw_fix() {
  local P="$1" slug="$2" num="$3" url="$4" head="$5" class="$6" ctx="$7" np="${8:+$8: }"
  local h box rec tkey out id
  h=$(_dqw_root)
  box=$("$h/bin/box-for.sh" "$P" 2>/dev/null)
  if [ -z "$box" ] || [ "$box" = local ] || { declare -F is_hub_box >/dev/null && is_hub_box "$box"; }; then
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}no non-hub box owns $P (box-for.sh answered '${box:--}')"
    _dqw_alert --severity warn --id "dqw-nobox:$P" dequeue-watch \
      "$P: dequeue-watch cannot queue fix rounds, no non-hub box owns it (box-for.sh answered '${box:--}'). $url was left without one."
    return 0
  fi
  if ! declare -F mc_attempt_put >/dev/null || ! declare -F fix_round_enqueue >/dev/null; then
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}conductor or fix-round libs not loaded"
    return 0
  fi
  if ! mc_attempt_put "dqwculprit $slug#$num $head" >/dev/null 2>&1; then
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}the dqwculprit mark could not be written"
    return 0
  fi
  rec=$(printf '%s' "$ctx" | jq -c --arg pr "$num" --arg head "$head" --arg class "$class" \
    '{dequeue: {pr: ($pr | tonumber), head: $head, class: $class, rule_id, suite, fail_lines, hint, brief, run_id, run_url, draft}}')
  tkey=$(_dqw_ticket "$(printf '%s' "$ctx" | jq -r '.head_ref // ""')")
  if out=$(fix_round_enqueue "$P" "dqw-$num-${head:0:12}-$class" "$box" 0 "$rec" \
             "$P" "dqw-$num-${head:0:12}" queue-dequeued "$url" - "${tkey:--}" 2>/dev/null); then
    id=$(printf '%s' "$out" | jq -r '.id // ""' 2>/dev/null)
    _dqw_set "$slug" "$num" "$head" "$class" "done" "$id" "${np}fix round queued on $box"
  else
    _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}fix_round_enqueue failed"
    _dqw_alert --severity warn --id "dqw-enqueue-failed:$P:$num" dequeue-watch \
      "$P: dequeue-watch could not queue a fix round for $url ($class on ${head:0:12}). It will not retry this head."
  fi
  return 0
}

_dqw_hold() {
  local P="$1" slug="$2" num="$3" url="$4" head="$5" class="$6" ctx="$7" reason="$8" np="${9:+$9: }"
  local h ref tkey issue="" suite fail1 fp rc=1 line extra=""
  h=$(_dqw_root)
  ref=$(printf '%s' "$ctx" | jq -r '.head_ref // ""')
  tkey=$(_dqw_ticket "$ref"); [ -n "$tkey" ] && issue=${tkey##*-}
  suite=$(printf '%s' "$ctx" | jq -r '.suite // ""')
  fail1=$(printf '%s' "$ctx" | jq -r '.fail_lines // "" | if type == "array" then (.[0] // "") else . end' | grep -m1 . )
  if [ -z "$issue" ]; then
    extra=" no ticket issue, so no hold was placed."
  elif ! declare -F nh_fingerprint >/dev/null || ! fp=$(nh_fingerprint "dequeue-watch $class $suite") || [ -z "$fp" ]; then
    extra=" hold NOT placed (the needs-human lib is not loaded)."
  else
    "$h/bin/needs-human-hold.sh" "$P" "$issue" "$fp" \
      "dequeue-watch stopped on $url: $class in ${suite:-an unknown suite}, $reason. Fix it or re-queue it by hand." \
      dequeue-watch >/dev/null 2>&1; rc=$?
    [ "$rc" = 0 ] || extra=" hold NOT placed (rc $rc)."
  fi
  line="$url was dequeued on ${head:0:12} and dequeue-watch stopped: $class, $reason. Suite: ${suite:-unknown}. First FAIL: ${fail1:-none}.$extra"
  _dqw_alert --severity critical --id "dqw-hold:$P:$num:$class" dequeue-watch "$line"
  if [ "$rc" = 0 ]; then _dqw_set "$slug" "$num" "$head" "$class" "done" "" "${np}held: $reason"
  else _dqw_set "$slug" "$num" "$head" "$class" failed "" "${np}hold not placed: $reason${extra}"
  fi
  return 0
}

dqw_mainred_recheck() {
  local h; h=$(_dqw_root)
  [ -n "$h" ] || return 1
  local P="$1" slug="$2" list rows pr head note verdict url tkey rq n
  local DQW_RQ_P="$P" DQW_RQ_KEY DQW_RQ_N
  if ! list=$(dqw_actions_list "$slug" "" "" main-red main-red-wait waiting 2>/dev/null) \
     || ! rows=$(printf '%s' "$list" | jq -ce '.rows | if type == "array" then . else error("x") end' 2>/dev/null); then
    _dqw_log "recheck: $slug main-red-wait rows unreadable, nothing rechecked"
    return 0
  fi
  [ "$(printf '%s' "$rows" | jq 'length')" -gt 0 ] || return 0
  declare -F main_red_flag >/dev/null || { _dqw_log "recheck: $slug main_red_flag not loaded, nothing rechecked"; return 0; }
  main_red_flag "$P" "$slug" >/dev/null 2>&1 && return 0
  while IFS=$'\t' read -r pr head note; do
    [[ "$pr" =~ ^[0-9]+$ ]] && [[ "$head" =~ ^[0-9a-f]{40}$ ]] || { _dqw_log "recheck: $slug skipped a malformed row ($pr ${head:0:12})"; continue; }
    url="https://github.com/$slug/pull/$pr"
    verdict=$(printf '%s' "$note" | sed -n 's/.*verdict=\([A-Z-]*\).*/\1/p')
    if _dqw_standing "$verdict"; then
      # BH-10651: the requeue cap, keyed by ticket=<KEY> from the row note.
      DQW_RQ_KEY="" DQW_RQ_N=""
      tkey=$(printf '%s' "$note" | sed -n 's/.*ticket=\([A-Za-z0-9._-]*\).*/\1/p')
      if [ -z "$tkey" ]; then
        _dqw_log "recheck: $slug#$pr ${head:0:12} no ticket in the row note, requeue cap not applied"
        rq=unbounded n=0
      elif ! declare -F dqw_rq_gate >/dev/null; then
        rq=unread n=0
      else
        read -r rq n <<<"$(dqw_rq_gate "$P" "$slug" "$pr" "$head" "$tkey" "$verdict")"
      fi
      case "$rq" in
        go) DQW_RQ_KEY="$tkey" DQW_RQ_N="$n"; _dqw_requeue "$slug" "$pr" "$url" "$head" main-red "" "" requeue ;;
        unbounded) _dqw_requeue "$slug" "$pr" "$url" "$head" main-red "" "" requeue ;;
        cap|dead) dqw_rq_deadletter "$P" "$slug" "$pr" "$url" "$head" main-red "$tkey" "$rq" "$n" ;;
        *) _dqw_log "recheck: $slug#$pr ${head:0:12} requeue ${rq:-unread} (${n:-0}), left waiting" ;;
      esac
    else
      _dqw_lead "$slug" "$pr" "$head" main-red "main is green again" lead-request
    fi
  done < <(printf '%s' "$rows" | jq -r '.[] | [(.pr | tostring), (.head // ""), (.note // "")] | @tsv')
  return 0
}

dqw_watchdog() {
  local h; h=$(_dqw_root)
  [ -n "$h" ] || return 1
  local P="$1" slug="$2" num="$3" head="$4" age="$5" url="$6" class="${7:-}" min list owned id
  [[ "$age" =~ ^[0-9]+$ ]] || { _dqw_log "watchdog: $slug#$num age '$age' is not seconds, nothing checked"; return 1; }
  min="${DEQUEUE_WATCH_UNOWNED_MIN:-30}"
  if ! [[ "$min" =~ ^[0-9]+$ ]] || [ "$min" -lt 1 ]; then
    _dqw_log "watchdog: DEQUEUE_WATCH_UNOWNED_MIN='$min' is not a positive integer, using 30"
    min=30
  fi
  if ! list=$(dqw_actions_list "$slug" "$num" "$head" 2>/dev/null) \
     || ! owned=$(printf '%s' "$list" | jq -r --arg c "$class" \
          '.rows | if type == "array" then (map(select(.status != "failed" and ($c == "" or .class == $c))) | length > 0) else error("x") end' 2>/dev/null) \
     || { [ "$owned" != true ] && [ "$owned" != false ]; }; then
    _dqw_log "watchdog: $slug#$num ${head:0:12} watchdog-unreadable, nothing paged or resolved"
    return 0
  fi
  id="dqw-unowned:$P:$num:${head:0:12}"
  if [ "$owned" = true ]; then
    _dqw_alert --resolve --id "$id" dequeue-watch "$url on ${head:0:12} is owned by a dequeue-watch action now"
  elif [ "$age" -gt $((min * 60)) ]; then
    _dqw_alert --severity critical --id "$id" dequeue-watch \
      "$url was dequeued on ${head:0:12} $((age / 60)) minutes ago and no dequeue-watch action owns it."
  fi
  return 0
}
