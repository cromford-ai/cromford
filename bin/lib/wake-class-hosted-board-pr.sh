#!/bin/bash
# bin/lib/wake-class-hosted-board-pr.sh — BH-1034 wake class `hosted-board-pr`
# (BH-8923: the inbound PR link of the hosted board).
#
# ON BY DEFAULT. wc_hosted_board_pr_default_on answers 0, so bin/wake-loop.sh
# arms this class with no `wake-lanes-hosted-board-pr` flag (the
# client-approval shape). flags/wake-lanes-off still beats it. A fleet with no
# hosted project never sees a row of this kind.
#
# WHAT RINGS IT. POST /webhooks/github with a `pull_request` delivery whose
# title or body has `Fixes <KEY>` / `Closes <KEY>` for a ticket of the hosted
# board of the PR repo's project (worker/jobs/src/lib/hosted-board-pr-link.js)
# writes the link comment, the event and one wake row: kind hosted-board-pr,
# key `<KEY>.pr<n>`, event hosted-board.pr.<opened|merged>. The armed hub
# claims that kind for every repo. bin/wake-loop.sh hands the row here from its
# early `case` and acks it on every box; no box starts a triage from it.
#
# WHAT IT LAUNCHES. On the hub only: bin/hosted-board-pr-link.sh <project>
# <KEY> <n> <opened|merged>, once per (project, key, action) per drain, cooled
# per item (`hbpr-<project>-<KEY>-<n>-<action>`, hashed past 64 chars,
# WAKE_COOLDOWN_S), at most WAKE_HOSTED_BOARD_PR_MAX launches per drain (knob,
# row lane.wake-loop.wake_hosted_board_pr_max, default 10, 0 = none, a value
# that is not a number is 10 with one line). The acked row is not
# seen again, so an item over the cap is written to
# state/hosted-board-pr-deferred/, and the next `hosted-board-pr-link.sh
# --deferred` (bin/hosted-board-deliver.sh, every minute) makes its move; one
# `held N` line per drain. With the cap at 0 the moves are off: nothing is
# queued. The script runs the close-out, which is the only mover.
#
# ORDER. Launches are detached, so an open move and a merge move of one PR in
# one drain could end in either order and leave a merged ticket in review. The
# merge decides the final status, so the open item of that PR and key is
# dropped.
#
# SOURCE-TIME RULE. wake-loop.sh sources this file BEFORE it defines say(),
# cooled() and launch(), so nothing here calls them at source time.
# shellcheck shell=bash

# Accumulator, initialised at source time (the loop runs under `set -u`).
WC_HBPR_ITEMS=""   # "<project>\t<KEY>\t<n>\t<action>" lines, deduped

# wc_hosted_board_pr_default_on — rc 0: arm this class with no class flag.
wc_hosted_board_pr_default_on() { return 0; }

# wc_hosted_board_pr_row <project> <kind> <key> <event> <repo> <id>
wc_hosted_board_pr_row() {
  local p="${1:-}" kind="${2:-}" key="${3:-}" ev="${4:-}" act tk n e
  [ "$kind" = hosted-board-pr ] || return 0
  case "$ev" in
    hosted-board.pr.opened) act=opened ;;
    hosted-board.pr.merged) act=merged ;;
    *) return 0 ;;
  esac
  [[ "$p" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  [[ "$key" =~ ^([A-Za-z0-9]{1,16}-[0-9]{1,9})\.pr([0-9]{1,9})$ ]] || return 0
  tk="${BASH_REMATCH[1]}"; n="${BASH_REMATCH[2]}"
  e="$p"$'\t'"$tk"$'\t'"$n"$'\t'"$act"
  case $'\n'"$WC_HBPR_ITEMS" in *$'\n'"$e"$'\n'*) return 0 ;; esac
  WC_HBPR_ITEMS+="$e"$'\n'
  return 0
}

# _wc_hbpr_cool_kind <project> <KEY> <n> <action> — the cooldown kind for one
# item. The worker takes a kind of at most 64 chars; a longer one is hashed.
_wc_hbpr_cool_kind() {
  local k="hbpr-$1-$2-$3-$4"
  if [ "${#k}" -gt 64 ]; then
    k="hbpr-$(printf '%s\t%s\t%s\t%s' "$1" "$2" "$3" "$4" | sha256sum | cut -c1-32)"
  fi
  printf '%s' "$k"
}

# wc_hosted_board_pr_dispatch — once per non-empty drain; resets the accumulator.
wc_hosted_board_pr_dispatch() {
  local items="$WC_HBPR_ITEMS" cap p tk n act launched=0 held=0 queued=0 f
  WC_HBPR_ITEMS=""
  [ "$IS_HUB" = 1 ] || return 0
  [ -n "$items" ] || return 0
  cap="${WAKE_HOSTED_BOARD_PR_MAX:-10}"
  case "$cap" in ''|*[!0-9]*) say "WAKE_HOSTED_BOARD_PR_MAX='$cap' is not a number — using 10"; cap=10 ;; esac
  while IFS=$'\t' read -r p tk n act; do
    [ -n "$p" ] && [ -n "$tk" ] && [ -n "$n" ] && [ -n "$act" ] || continue
    if [ "$act" = opened ]; then
      case $'\n'"$items" in *$'\n'"$p"$'\t'"$tk"$'\t'"$n"$'\tmerged\n'*) continue ;; esac
    fi
    if [ "$launched" -ge "$cap" ]; then
      held=$((held+1))
      if [ "$cap" -gt 0 ]; then
        f="$H/state/hosted-board-pr-deferred/$p.$tk.$n"
        [ "$act" = opened ] && f="$f.opened"
        mkdir -p "${f%/*}" 2>/dev/null && touch "$f" 2>/dev/null && queued=$((queued+1))
      fi
      continue
    fi
    cooled "$(_wc_hbpr_cool_kind "$p" "$tk" "$n" "$act")" fleet "$COOLDOWN" || continue
    launched=$((launched+1))
    launch "hosted-board pr link ($p $tk #$n $act)" "$SELF/hosted-board-pr-link.sh" "$p" "$tk" "$n" "$act"
  done <<<"$items"
  [ "$held" -gt 0 ] && say "hosted-board-pr: held $held PR-link move(s), per-drain cap $cap (WAKE_HOSTED_BOARD_PR_MAX); their link comments stand, $queued queued for the next hosted-board-deliver run, $((held-queued)) not made"
  return 0
}
