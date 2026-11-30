#!/bin/bash
# bin/lib/lane-starts.sh — one lane_starts row per lane start: was this start
# an EVENT (a wake launched it) or a TIMER (cron claimed a scheduled tick)?
# Design: docs/EVENTS.md and docs/notes/2026-11-27-BH-10421-event-starts.md.
#
# CALLED FROM ONE PLACE: the `ran` branch of lane_gate_or_exit
# (bin/lib/lane-gate.sh), after the liveness post, as
#   ls_record <lane> <project> <outer>
# where <outer> is the LANE_GATE_RUN the gate saw at entry (empty = this
# process tree had no gated run above it).
#
# WHICH STARTS. A start is recorded only when it is one of these two:
#   event  WAKE_LAUNCH is exactly 1, and <outer> is empty (pool-wake-poll) or
#          wake-loop/* (bin/wake-loop.sh's launch). A gated helper a
#          wake-started lane calls inherits WAKE_LAUNCH=1 but has another lane
#          as <outer>, so it records nothing.
#   timer  the single-run guard claimed a scheduled tick (_LG_SR_LINE is set)
#          and WAKE_LAUNCH is not 1.
# Any other run (a hand run, a helper call inside a lane) records nothing.
#
# WHICH LANES. Only the lanes in the lib knob LANE_STARTS_LANES (settings row
# lib.lane-starts.lane_starts_lanes; space or comma separated), and every lane
# with a catalog/lane-wakes.d/<lane>.json. The value `none` turns the writer
# off. The default is the lanes the wake loop can start (the knob file).
#
# MISSED (timer starts only). The lane-wake gate's verdict for this tick
# (LWG_VERDICT, set by lwg_take): `run webhook=<id>` means a webhook row past
# the watermark waited for this timer tick, which an event start should have
# run, so missed=1. Any other verdict is missed=0. A lane with no lane-wakes.d
# file, or a tick where the gate gave no verdict (mode off, fail-open), has no
# answer: missed=null. Event starts are always missed=null.
#
# NEVER BLOCKS A LANE. rc 0 on every path. The POST is detached, with the
# lane's lock fds closed, JOBS_RETRIES=0 and JOBS_ALERT=0: the lane does not
# wait for it, and a lost post is a lost count, never a stopped lane. With no
# jobs client or no jq nothing is posted. While the gate's own transport
# throttle (state/lane-gate/.post-miss) is armed, nothing is posted either.
#
# Bash 3.2 safe (lane-gate.sh runs in the macOS lead-post closure): no
# associative arrays, no ${x,,}.
# shellcheck shell=bash

# The body the last ls_record call sent, "" when it sent none. Set BEFORE the
# detach, so a caller (and tests/lane-starts.bh-10421-test.sh) can read the
# decision exactly.
LS_LAST=""

# Code fallback of the knob LANE_STARTS_LANES (catalog/lanes.d/
# _lib.lane-starts.knobs.d/LANE_STARTS_LANES.json; settings row
# lib.lane-starts.lane_starts_lanes). Used only when the registry is unreadable.
LS_LANES_FALLBACK="merge-conductor deploy-train postmerge-qa run-triage fly-pool-tick fly-dispatch blocked-resolver lead-review lead-review-land reconcile-prs check-migration-prs alerts-groom pipeline-health"

# _ls_lanes — the lane list, read once per process.
_LS_LANES=""
_ls_lanes() {
  local v=""
  if [ -z "$_LS_LANES" ]; then
    if command -v lane_knob >/dev/null 2>&1; then
      v=$(_LG_KIND=libs lane_knob lane-starts LANE_STARTS_LANES 2>/dev/null) || v=""
    fi
    [ -n "$v" ] || v="${LANE_STARTS_LANES:-$LS_LANES_FALLBACK}"
    _LS_LANES=" $(printf '%s' "$v" | tr ',' ' ') "
  fi
  printf '%s' "$_LS_LANES"
}

ls_record() {
  local lane="${1:-}" p="${2:-}" outer="${3:-}" src missed=null h gated=0 lanes body box
  LS_LAST=""
  case "$lane" in ''|*[!a-z0-9._-]*) return 0 ;; esac
  if [ "${WAKE_LAUNCH:-}" = 1 ]; then
    case "$outer" in
      ''|wake-loop/*) src=event ;;
      *) return 0 ;;
    esac
  elif [ -n "${_LG_SR_LINE:-}" ]; then
    src=timer
  else
    return 0
  fi
  h="${HARNESS:-${H:-}}"
  [ -n "$h" ] && [ -f "$h/catalog/lane-wakes.d/$lane.json" ] && gated=1
  lanes=$(_ls_lanes)
  case "$lanes" in *" none "*) return 0 ;; esac
  case "$lanes" in
    *" $lane "*) ;;
    *) [ "$gated" = 1 ] || return 0 ;;
  esac
  if [ "$src" = timer ] && [ "$gated" = 1 ]; then
    case "${LWG_VERDICT:-}" in
      '') missed=null ;;
      "run webhook="[0-9]*) missed=1 ;;
      *) missed=0 ;;
    esac
  fi
  case "$p" in ''|*[!A-Za-z0-9._-]*) p=- ;; esac
  command -v jq >/dev/null 2>&1 || return 0
  command -v _lg_ensure_client >/dev/null 2>&1 && _lg_ensure_client >/dev/null 2>&1
  command -v _jobs_req >/dev/null 2>&1 || return 0
  command -v _lg_post_throttled >/dev/null 2>&1 && _lg_post_throttled && return 0
  if command -v _lg_box >/dev/null 2>&1; then box=$(_lg_box); else box="${JOBS_BOX:-$(hostname -s 2>/dev/null)}"; fi
  body=$(jq -nc --arg l "$lane" --arg p "$p" --arg s "$src" --arg b "$box" --argjson m "$missed" \
    '{lane:$l, project:$p, source:$s, box:$b, missed:$m}' 2>/dev/null) || return 0
  LS_LAST=$body
  # JOBS_RETRIES=0 is a correctness constant, not a knob: a retry after a lost
  # answer could write the start twice.
  ( JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_ALERT=0 \
      _jobs_req POST /api/lane-starts "$body" </dev/null >/dev/null 2>&1 9>&- 8>&- 7>&- 6>&- & ) 2>/dev/null
  return 0
}
