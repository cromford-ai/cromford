#!/bin/bash
# bin/lib/wake-class-client-approval.sh — BH-1034 wake class `client-approval`
# (BH-11645, BH-9887 scope 3: the board's notify call).
#
# ON BY DEFAULT. wc_client_approval_default_on answers 0, so bin/wake-loop.sh
# arms this class with no `wake-lanes-client-approval` flag (the pr-lead
# shape). flags/wake-lanes-off still beats it. The feature switch is the C0
# per-repo settings row client_approval_board.<owner>.<name>, which
# bin/client-approval-notify.sh reads before it asks anything.
#
# WHAT RINGS IT. POST /webhooks/board (worker/jobs/src/routes/board-webhooks.js)
# with change `approval.decided` writes one wake row: kind client-approval,
# key = the board ticket key, event board.approval.decided. The armed hub
# claims that kind for every repo (the C0 markers and the conductor live on
# the hub only). bin/wake-loop.sh hands the row here from its early `case` and
# acks it on every box; no box starts a triage from it.
#
# WHAT IT LAUNCHES. On the hub only: bin/client-approval-notify.sh <project>
# <ticket_key>, once per (project, key) per drain, cooled per pair
# (`ca-notify-<project>-<key>` fleet, WAKE_COOLDOWN_S), at most
# WAKE_CLIENT_APPROVAL_MAX launches per drain (knob, default 5, 0 = none, a
# value that is not a number is 5 with one line). A pair over the cap gets one
# `held N` line per drain; the conductor poll (bh-9900 fragment) still asks
# for it on its own tick. A launch is STARTED only: the take script writes
# the answer.
#
# SOURCE-TIME RULE. wake-loop.sh sources this file BEFORE it defines say(),
# cooled() and launch(), so nothing here calls them at source time.
# shellcheck shell=bash

# Accumulator, initialised at source time (the loop runs under `set -u`).
WC_CA_PAIRS=""   # "<project>\t<key>" lines, deduped

# wc_client_approval_default_on — rc 0: arm this class with no class flag.
wc_client_approval_default_on() { return 0; }

# wc_client_approval_row <project> <kind> <key> <event> <repo> <id>
wc_client_approval_row() {
  local p="${1:-}" kind="${2:-}" key="${3:-}" ev="${4:-}" e
  [ "$kind" = client-approval ] || return 0
  [ "$ev" = board.approval.decided ] || return 0
  [[ "$p" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  [[ "$key" =~ ^[A-Za-z0-9._-]{1,48}$ ]] || return 0
  e="$p"$'\t'"$key"
  case $'\n'"$WC_CA_PAIRS" in *$'\n'"$e"$'\n'*) return 0 ;; esac
  WC_CA_PAIRS+="$e"$'\n'
  return 0
}

# _wc_ca_cool_kind <project> <key> — the cooldown kind for one pair. The
# worker takes a kind of at most 64 chars; a longer pair is hashed.
_wc_ca_cool_kind() {
  local k="ca-notify-$1-$2"
  if [ "${#k}" -gt 64 ]; then
    k="ca-notify-$(printf '%s\t%s' "$1" "$2" | sha256sum | cut -c1-32)"
  fi
  printf '%s' "$k"
}

# wc_client_approval_dispatch — once per non-empty drain; resets the accumulator.
wc_client_approval_dispatch() {
  local pairs="$WC_CA_PAIRS" cap p key n=0 held=0
  WC_CA_PAIRS=""
  [ "$IS_HUB" = 1 ] || return 0
  [ -n "$pairs" ] || return 0
  cap="${WAKE_CLIENT_APPROVAL_MAX:-5}"
  case "$cap" in ''|*[!0-9]*) say "WAKE_CLIENT_APPROVAL_MAX='$cap' is not a number — using 5"; cap=5 ;; esac
  while IFS=$'\t' read -r p key; do
    [ -n "$p" ] && [ -n "$key" ] || continue
    if [ "$n" -ge "$cap" ]; then
      held=$((held+1))
      continue
    fi
    cooled "$(_wc_ca_cool_kind "$p" "$key")" fleet "$COOLDOWN" || continue
    n=$((n+1))
    launch "client-approval notify ($p $key)" "$SELF/client-approval-notify.sh" "$p" "$key"
  done <<<"$pairs"
  [ "$held" -gt 0 ] && say "client-approval: held $held notify launch(es), per-drain cap $cap (WAKE_CLIENT_APPROVAL_MAX); the conductor poll covers them"
  return 0
}
