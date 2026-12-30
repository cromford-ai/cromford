#!/bin/bash
# bin/lib/wake-class-board-intake.sh — BH-1034 wake class `board-intake`
# (BH-8922: the hosted board's copy of a connected tracker).
#
# ON BY DEFAULT. wc_board_intake_default_on answers 0, so bin/wake-loop.sh arms
# this class with no `wake-lanes-board-intake` flag (the client-approval shape).
# flags/wake-lanes-off still beats it.
#
# WHAT RINGS IT.
#   board-intake  a person's write on a mirrored ticket. The worker records it
#                 as pending and writes one wake row, key = the write id
#                 (writeStmts, worker/jobs/src/lib/hosted-board-intake.js).
#   issue         a change on the tracker (its webhook). It counts only while
#                 the settings row tracker_mirror.<project> is 1.
# The loop hands this class only the rows of projects that this box owns. The
# tracker credentials are on that box, so the hub does not claim other rows.
#
# WHAT IT LAUNCHES. bin/hosted-board-intake.sh <project>, once per project per
# drain. The lane reads the switch row again and holds its own lock per project.
#
# COOLDOWN (WAKE_COOLDOWN_S). For a write it is `board-intake-<write id>`, so a
# second write is never held back by the first. For an issue row it is
# `board-intake`, so a busy tracker starts one tick per window.
#
# A row that starts nothing (cooled, class off, worker down) is covered by the
# poll: cron/lanes/791-board-intake.cron, every 10 minutes.
#
# SOURCE-TIME RULE. wake-loop.sh sources this file BEFORE it defines say(),
# cooled() and launch(), so nothing here calls them at source time.
# shellcheck shell=bash

# Accumulators, initialised at source time (the loop runs under `set -u`).
WC_BI_WRITES=""    # "<project>\t<write id>" lines
WC_BI_ISSUES=" "   # " <project> <project> ", deduped

# wc_board_intake_default_on — rc 0: arm this class with no class flag.
wc_board_intake_default_on() { return 0; }

# wc_board_intake_row <project> <kind> <key> <event> <repo> <id>
wc_board_intake_row() {
  local p="${1:-}" kind="${2:-}" key="${3:-}"
  [[ "$p" =~ ^[a-z0-9][a-z0-9-]{0,62}$ ]] || return 0
  case "$kind" in
    board-intake)
      # The id goes into a cooldown kind, which the worker takes at 64 chars.
      [[ "$key" =~ ^[A-Za-z0-9][A-Za-z0-9-]{0,49}$ ]] && WC_BI_WRITES+="$p"$'\t'"$key"$'\n' ;;
    issue)
      case "$WC_BI_ISSUES" in *" $p "*) ;; *) WC_BI_ISSUES+="$p " ;; esac ;;
  esac
  return 0
}

# _wc_bi_mirror_on <project> — rc 0 only when the switch row reads 1.
_wc_bi_mirror_on() {
  local v
  v=$(JOBS_ALERT=0 setting_get "tracker_mirror.$1" 2>/dev/null) || return 1
  [ "$v" = 1 ]
}

# _wc_bi_launch <project> — fd 9 is the wake loop's lock. A tick can take
# minutes, so the lane must not hold it.
_wc_bi_launch() { ( exec 9>&-; launch "board-intake[$1]" "$SELF/hosted-board-intake.sh" "$1" ); }

# wc_board_intake_dispatch — once per non-empty drain; resets the accumulators.
wc_board_intake_dispatch() {
  local writes="$WC_BI_WRITES" issues="$WC_BI_ISSUES" started=" " p id
  WC_BI_WRITES=""; WC_BI_ISSUES=" "
  while IFS=$'\t' read -r p id; do
    [ -n "$p" ] && [ -n "$id" ] || continue
    case "$started" in *" $p "*) continue ;; esac
    cooled "board-intake-$id" "$p" || continue
    started+="$p "
    _wc_bi_launch "$p"
  done <<<"$writes"
  for p in $issues; do
    case "$started" in *" $p "*) continue ;; esac
    _wc_bi_mirror_on "$p" || continue
    cooled board-intake "$p" || continue
    _wc_bi_launch "$p"
  done
  return 0
}
