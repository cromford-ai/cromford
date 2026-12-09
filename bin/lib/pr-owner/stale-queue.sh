#!/bin/bash
# bin/lib/pr-owner/stale-queue.sh — BH-11379 W2 (#9557 item 6): the READY and
# QUEUED rungs of the age ladder. Sourced by bin/lib/pr-owner/stale.sh, never
# executed; nothing runs at source time.
#
# _po_stale_queue_rung <state> <row> — called by po_stale for a conductor row
#   in READY or QUEUED, after po_stale's eligibility checks and the lazy load.
#   rc 0 = acted, rc 2 = declined. THE AGE is now minus the row's `since`
#   (field 3: when the row entered this state).
#
#   READY older than ready_merge_minutes -> one keyed conductor run for the PR,
#     once per (PR, head) (pr_attempts kind `stalerdy`, written BEFORE the
#     spawn). The key joins PO_ENROLLED_KEYS, so bin/pr-owner-sweep.sh's one
#     keyed spawn per tick runs it: the conductor merge path with every gate.
#     The rung never merges by itself. A repo-scoped sweep (PO_ENROLL_LIVE=0)
#     spawns nothing, so the rung declines there and writes no row.
#   QUEUED older than queued_hours -> mc_requeue_mergify (no push, no rebase:
#     the operator, #9557 7187313552 fault 1), at most queued_requeue_max per head
#     (pr_attempts kind `staleq`, sha "<head> <n>", written BEFORE the requeue).
#     The tick after the last one sends ONE alert `stale-queued-<slug>-<num>`
#     (kind `staleqalert`, sha <head>). A new head misses every row, so its
#     count starts at 0.
#   Never a close, a re-plan or a push for a READY or QUEUED row.
#
# NOT ACTED ON: a draft; a CONFLICTING PR; a PR labelled hold or parked; a PR or
#   its hold that hold_check reports held or cannot read; an unreadable row
#   `since`; an unreadable attempt ledger. Each skip is one STALE_RUNG line.
# THE KNOBS (shell vars, unset = off, the same as the other rungs' vars).
#   bin/pr-owner-sweep.sh reads each once per run with ph_knob (the settings
#   row, then the env, then the default; seed rows in
#   worker/jobs/schema.d/202612052215-bh-11379-stale-queue-knobs.sql):
#   PO_STALE_READY_RUNG (pr_stale.ready_rung),
#   PO_STALE_QUEUED_RUNG (pr_stale.queued_rung), PO_STALE_READY_MIN
#   (pr_stale.ready_merge_minutes), PO_STALE_QUEUED_H (pr_stale.queued_hours),
#   PO_STALE_QUEUED_MAX (pr_stale.queued_requeue_max). A threshold of 0 turns
#   its rung off.
# Status lines: `STALE_RUNG ready-kick|queued-requeue|queued-alert …`, and the
#   sweep's one `APPROVED_NOT_QUEUED n=…` tick line (_po_stale_approved_not_queued).
# Tests: tests/pr-stale-queue-ladder.bh-11379-test.sh.

# _po_stale_qnum <value> <fallback> — a non-negative integer, else the fallback.
_po_stale_qnum() { case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$((10#$1))" ;; esac; }

# _po_stale_queue_on <state> — rc 0 when the rung for <state> is switched on.
#   Read by po_stale before any GitHub read, and by the rung itself.
_po_stale_queue_on() {
  case "${1:-}" in
    READY)  [ "$(_po_stale_qnum "${PO_STALE_READY_RUNG:-}" 0)" = 1 ] && [ "$(_po_stale_qnum "${PO_STALE_READY_MIN:-}" 0)" -gt 0 ] ;;
    QUEUED) [ "$(_po_stale_qnum "${PO_STALE_QUEUED_RUNG:-}" 0)" = 1 ] && [ "$(_po_stale_qnum "${PO_STALE_QUEUED_H:-}" 0)" -gt 0 ] \
              && [ "$(_po_stale_qnum "${PO_STALE_QUEUED_MAX:-}" 0)" -gt 0 ] ;;
    *) return 1 ;;
  esac
}

# _po_stale_queue_min_s — the smallest enabled READY/QUEUED threshold in
#   seconds, or 0 when both rungs are off (po_stale's cheap early-out).
_po_stale_queue_min_s() {
  local m=0 s
  if _po_stale_queue_on READY; then m=$(( $(_po_stale_qnum "$PO_STALE_READY_MIN" 0) * 60 )); fi
  if _po_stale_queue_on QUEUED; then
    s=$(( $(_po_stale_qnum "$PO_STALE_QUEUED_H" 0) * 3600 ))
    { [ "$m" = 0 ] || [ "$s" -lt "$m" ]; } && m=$s
  fi
  printf '%s' "$m"
}

# _po_stale_queue_guard <tag> — rc 0 when the PR may be acted on: not a draft,
#   not CONFLICTING, not labelled hold/parked, not held. Reads the PR (one REST
#   read, cached) and hold_check only when a rung is due.
_po_stale_queue_guard() {
  local tag="$1" labels hrc
  if [ "${PO_DRAFT:-0}" = 1 ]; then _po_stale_say "STALE_RUNG skip $tag reason=draft"; return 1; fi
  if [ "${PO_MERGEABLE:-}" = CONFLICTING ]; then _po_stale_say "STALE_RUNG skip $tag reason=the head conflicts with main"; return 1; fi
  if ! _po_stale_pull || ! labels=$(printf '%s' "$_PO_STALE_PULL" | jq -er '[.labels[]? | (.name // "") | ascii_downcase] | join(" ")' 2>/dev/null); then
    _po_stale_say "STALE_RUNG skip $tag reason=the PR's labels could not be read"
    return 1
  fi
  case " $labels " in *" hold "*|*" parked "*)
    _po_stale_say "STALE_RUNG skip $tag reason=labelled hold/parked"
    return 1 ;;
  esac
  hold_check "$PO_SLUG" "$PO_NUM" >/dev/null 2>&1 </dev/null; hrc=$?
  if [ "$hrc" != 0 ]; then
    _po_stale_say "STALE_RUNG skip $tag reason=$([ "$hrc" = 1 ] && echo 'the PR is held' || echo 'its hold could not be read')"
    return 1
  fi
  return 0
}

_po_stale_queue_rung() { # <state> <row>
  local st="${1:-}" row="${2:-}" pr="$PO_SLUG#$PO_NUM" since now age arc
  _po_stale_queue_on "$st" || return 2
  now="${PO_STALE_NOW:-$(date -u +%s)}"
  since=$(printf '%s' "$row" | cut -f3)
  case "$since" in ''|*[!0-9]*)
    _po_stale_say "STALE_RUNG skip $pr ${PO_HEAD:0:12} state=$st reason=the row's since could not be read — no rung this tick"
    return 2 ;;
  esac
  age=$((now - since))
  case "$st" in
    READY)
      local minm; minm=$(_po_stale_qnum "$PO_STALE_READY_MIN" 0)
      [ "$age" -ge $((minm * 60)) ] || return 2
      local tag="$pr ${PO_HEAD:0:12} state=READY age=$((age / 60))m"
      pr_attempt_has "$PO_SLUG" "$PO_NUM" stalerdy "$PO_HEAD"; arc=$?
      case "$arc" in
        0) return 2 ;;
        2) ;;
        *) _po_stale_say "STALE_RUNG skip $tag rung=ready-kick reason=the pr_attempts ledger could not be read — nothing done this tick"; return 2 ;;
      esac
      if [ "${PO_ENROLL_LIVE:-0}" != 1 ]; then
        _po_stale_say "STALE_RUNG skip $tag rung=ready-kick reason=repo-scoped run, no keyed spawn this tick"
        return 2
      fi
      _po_stale_queue_guard "$tag rung=ready-kick" || return 2
      _po_stale_take || return 2
      if _po_stale_dry; then
        _po_stale_say "DRY-RUN would: STALE_RUNG ready-kick $tag (keyed conductor run MC_ONLY_PR=$pr)"
        return 0
      fi
      if ! pr_attempt_put "$PO_SLUG" "$PO_NUM" stalerdy "$PO_HEAD"; then
        _po_stale_say "STALE_RUNG skip $tag rung=ready-kick reason=the attempt row could not be written — nothing done this tick"
        return 2
      fi
      case ",${PO_ENROLLED_KEYS:-}," in
        *",$pr,"*) ;;
        *) PO_ENROLLED_KEYS="${PO_ENROLLED_KEYS:+$PO_ENROLLED_KEYS,}$pr" ;;
      esac
      _po_stale_say "STALE_RUNG ready-kick $tag reason=READY past ready_merge_minutes=$minm — one keyed conductor run this tick (its gates decide the merge)"
      return 0 ;;
    QUEUED)
      local qh qmax n=1 tag rc out
      qh=$(_po_stale_qnum "$PO_STALE_QUEUED_H" 0); qmax=$(_po_stale_qnum "$PO_STALE_QUEUED_MAX" 0)
      [ "$age" -ge $((qh * 3600)) ] || return 2
      tag="$pr ${PO_HEAD:0:12} state=QUEUED age=$((age / 3600))h"
      # The first requeue number this head has not spent yet.
      while [ "$n" -le "$qmax" ]; do
        pr_attempt_has "$PO_SLUG" "$PO_NUM" staleq "$PO_HEAD $n"; arc=$?
        case "$arc" in
          0) n=$((n + 1)) ;;
          2) break ;;
          *) _po_stale_say "STALE_RUNG skip $tag rung=queued-requeue reason=the pr_attempts ledger could not be read — nothing done this tick"; return 2 ;;
        esac
      done
      if [ "$n" -gt "$qmax" ]; then
        pr_attempt_has "$PO_SLUG" "$PO_NUM" staleqalert "$PO_HEAD"; arc=$?
        case "$arc" in
          0) return 2 ;;
          2) ;;
          *) _po_stale_say "STALE_RUNG skip $tag rung=queued-alert reason=the pr_attempts ledger could not be read — nothing done this tick"; return 2 ;;
        esac
        _po_stale_take || return 2
        if _po_stale_dry; then _po_stale_say "DRY-RUN would: STALE_RUNG queued-alert $tag requeues=$qmax"; return 0; fi
        if ! pr_attempt_put "$PO_SLUG" "$PO_NUM" staleqalert "$PO_HEAD"; then
          _po_stale_say "STALE_RUNG skip $tag rung=queued-alert reason=the attempt row could not be written — nothing done this tick"
          return 2
        fi
        local root; root=$(_po_stale_root)
        [ -n "$root" ] && [ -x "$root/bin/lane-alert.sh" ] && "$root/bin/lane-alert.sh" --id "stale-queued-${PO_SLUG//\//-}-$PO_NUM" pr-owner-sweep/stale \
          "$pr is still QUEUED after $((age / 3600))h on head ${PO_HEAD:0:12}, and the sweep requeued it $qmax times on this head. Needed: read the merge queue for $pr (Mergify dashboard or the PR's queue checks) and requeue, fix or close it." \
          >/dev/null 2>&1 </dev/null
        _po_stale_say "STALE_RUNG queued-alert $tag reason=QUEUED past queued_hours=$qh after $qmax requeues on this head — one alert"
        return 0
      fi
      if ! command -v mc_requeue_mergify >/dev/null 2>&1; then
        _po_stale_say "STALE_RUNG skip $tag rung=queued-requeue reason=mc_requeue_mergify is not loaded"
        return 2
      fi
      _po_stale_queue_guard "$tag rung=queued-requeue" || return 2
      _po_stale_take || return 2
      if _po_stale_dry; then _po_stale_say "DRY-RUN would: STALE_RUNG queued-requeue $tag n=$n/$qmax"; return 0; fi
      if ! pr_attempt_put "$PO_SLUG" "$PO_NUM" staleq "$PO_HEAD $n"; then
        _po_stale_say "STALE_RUNG skip $tag rung=queued-requeue reason=the attempt row could not be written — nothing done this tick"
        return 2
      fi
      local url; url=$(printf '%s' "$row" | cut -f8)
      case "$url" in https://github.com/*) ;; *) url="https://github.com/$PO_SLUG/pull/$PO_NUM" ;; esac
      rc=0; out=$(mc_requeue_mergify "$PO_SLUG" "$url" "$PO_HEAD" 2>/dev/null </dev/null) || rc=$?
      out=${out%%$'\n'*}
      _po_stale_say "STALE_RUNG queued-requeue $tag n=$n/$qmax reason=QUEUED past queued_hours=$qh — mc_requeue_mergify rc=$rc${out:+ ($out)}"
      return 0 ;;
  esac
  return 2
}

# _po_stale_approved_not_queued <record-file> <now> <window-min> <unread-repos>
#   BH-11379 W2.3 (the operator, #9557 7161314422): the body of the one
#   APPROVED_NOT_QUEUED line bin/pr-owner-sweep.sh says per tick. <record-file>
#   holds the conductor detail rows this tick already read from the PR record
#   (po_mc_read: key state reason head since-epoch, `-` for empty), so the line
#   costs no read of its own and no GitHub read. A READY row is a PR approved on
#   its current head, with green checks and no conflict, that is not queued.
#   n = READY rows; oldest = the READY key with the largest age (minutes);
#   over_window = READY rows aged >= <window-min> (pr_stale.ready_merge_minutes),
#   the count the operator's acceptance wants at 0. no_since=<k> when READY rows have
#   no readable since; unread_repos=<k> when that many repos' records could not
#   be read, so an unread record is never reported as n=0 alone.
#   A missing file is an empty record. Always rc 0.
_po_stale_approved_not_queued() {
  local f="${1:-}" now win unread
  now=$(_po_stale_qnum "${2:-}" 0); win=$(_po_stale_qnum "${3:-}" 0); unread=$(_po_stale_qnum "${4:-}" 0)
  { [ -n "$f" ] && [ -r "$f" ] && cat "$f"; } 2>/dev/null | awk -F'\t' -v now="$now" -v win="$win" -v unread="$unread" '
    $2 == "READY" {
      n++
      if ($5 !~ /^[0-9]+$/) { ns++; next }
      a = now - $5; if (a < 0) a = 0
      if (ok == 0 || a > old) { old = a; okey = $1; ok = 1 }
      if (a >= win * 60) over++
    }
    END {
      printf "APPROVED_NOT_QUEUED n=%d oldest=%s over_window=%d window=%dm", n, (ok ? okey ":" int(old / 60) "m" : "-"), over, win
      if (ns > 0) printf " no_since=%d", ns
      if (unread > 0) printf " unread_repos=%d", unread
      printf "\n"
    }'
  return 0
}
