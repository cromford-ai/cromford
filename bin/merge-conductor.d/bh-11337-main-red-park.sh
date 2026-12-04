# shellcheck shell=bash
# bin/merge-conductor.d/bh-11337-main-red-park.sh - A RED MAIN PARKS THE READY
# ROWS IT HOLDS, AND THE FIRST GREEN TICK UNPARKS THEM (BH-11337, slice C0;
# #9557 item 7). Sourced by bin/merge-conductor.sh (the BH-7453 fragment block).
# It defines functions only and sets no variable at source time.
#
# Why (#9557 forensics): "A main-red freeze leaves rows READY with no park, so a
# long red main gives only READY TTL alerts." The READY arm already HELD a row
# on a red main (mainredhold), but mc_stuck_check had no exit for it, so every
# held READY PR sent one STUCK page per head after 20 min (mc_ttl READY), for
# the whole freeze. The detector's one critical page for the red main is the
# person's signal; the per-PR pages were noise about a wait that is by design.
#
# Call sites:
#   - bin/merge-conductor.sh, READY arm, freeze hold branch (fragment
#     config/merge-conductor.d/3300-...txt): mc_main_red_park
#   - bin/merge-conductor.sh, READY arm, on the freeze block's closing `fi`
#     line: mc_main_red_unpark (when MAIN_RED is empty)
# Each call is ONE line with its note as a trailing comment: a comment block
# added there would move the `--cut` points of the split goldens
# (tests/mc-classify-split.bh-10648-test.sh P3, merge-conductor-split C2).
#   - bin/lib/mc/classify.sh, mc_stuck_check, after mc_identity_blocked and
#     before the marker (fragment config/mc-classify.d/2600-...txt):
#     mc_main_red_parked
# Each call site is guarded (declare -F / command -v): with this file absent the
# conductor behaves as before.
#
# Attempt kinds (the conductor attempt store, mc_attempt_put: pr-state row plus
# the attempts.txt file twin), one line per (PR, head):
#   mainredpark <owner/repo>#<n> <head>     the row was parked by a red main
#   mainredunpark <owner/repo>#<n> <head>   the first green tick unparked it
#
# Knob: MC_MAIN_RED_PARK (row lane.merge-conductor.mc_main_red_park), int 0..1,
# default 1. 0 = off: no park row, the STUCK page as before. Not 0 or 1 reads
# as 1, with one log line a tick.

# _mrp_on — rc 0 when the knob is on. Code fallback 1: the documented default
# of row lane.merge-conductor.mc_main_red_park.
_mrp_on() {
  local v="${MC_MAIN_RED_PARK:-1}" m
  case "$v" in
    0) return 1 ;;
    1) return 0 ;;
  esac
  if [ -n "${MC_TICK_ID:-}" ] && [ -n "${MC_TICK_DIR:-}" ]; then
    mkdir -p "$MC_TICK_DIR" 2>/dev/null
    m="$MC_TICK_DIR/$(mc_safe_name "$MC_TICK_ID").mrp-badknob"
    ( set -C; : > "$m" ) 2>/dev/null \
      && mc_log "MC_MAIN_RED_PARK='$v' is not 0 or 1 — read as 1 (row lane.merge-conductor.mc_main_red_park)"
  elif [ -z "${_MRP_BAD_LOGGED:-}" ]; then
    _MRP_BAD_LOGGED=1
    mc_log "MC_MAIN_RED_PARK='$v' is not 0 or 1 — read as 1 (row lane.merge-conductor.mc_main_red_park)"
  fi
  return 0
}

# mc_main_red_park <key> <head> <flag> — the READY arm holds this row for a red
# main: write one mainredpark row per (PR, head), then one PARKED line. rc 0.
mc_main_red_park() {
  local key="${1:-}" head="${2:-}" flag="${3:-}"
  [ -n "$key" ] && [ -n "$head" ] || return 0
  _mrp_on || return 0
  mc_attempt_has "mainredpark $key $head" 2>/dev/null && return 0
  mc_attempt_put "mainredpark $key $head"
  mc_log "$key PARKED reason=main-red on ${head:0:8} — deadline: main green (flags/$flag); no STUCK page while the flag is up"
  return 0
}

# mc_main_red_parked <key> <state> <head> — rc 0 when mc_stuck_check must not
# page this row: state READY, the knob on, and either
#   - MAIN_RED is set and the row is not exempt on this head (no mainredpass).
#     This covers the first freeze tick too: pr_worker runs the stuck check
#     before the READY arm writes the park row; or
#   - MAIN_RED is empty, mainredpark is on this head and mainredunpark is not:
#     the unpark tick. The READY arm of this tick merges or enqueues; the page
#     waits one tick.
# Else rc 1 (the page as before).
mc_main_red_parked() {
  local key="${1:-}" st="${2:-}" head="${3:-}"
  [ "$st" = READY ] && [ -n "$key" ] && [ -n "$head" ] || return 1
  _mrp_on || return 1
  if [ -n "${MAIN_RED:-}" ]; then
    mc_attempt_has "mainredpass $key $head" 2>/dev/null && return 1
    return 0
  fi
  mc_attempt_has "mainredpark $key $head" 2>/dev/null || return 1
  mc_attempt_has "mainredunpark $key $head" 2>/dev/null && return 1
  return 0
}

# mc_main_red_unpark <key> <head> — main is green: a row parked on this head
# and not yet unparked gets one mainredunpark row FIRST, then one UNPARKED
# line. Not gated on the knob, so a park written before a switch-off still gets
# its unpark. rc 0 always.
mc_main_red_unpark() {
  local key="${1:-}" head="${2:-}"
  [ -n "$key" ] && [ -n "$head" ] && [ -z "${MAIN_RED:-}" ] || return 0
  mc_attempt_has "mainredpark $key $head" 2>/dev/null || return 0
  mc_attempt_has "mainredunpark $key $head" 2>/dev/null && return 0
  mc_attempt_put "mainredunpark $key $head"
  mc_log "$key UNPARKED reason=main-red on ${head:0:8} — main is green; this tick's READY arm goes on to merge"
  return 0
}
