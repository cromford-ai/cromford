# shellcheck shell=bash
# bin/merge-conductor.d/bh-11635-restamp-stuck.sh - A READY ROW THAT WAITS FOR
# ITS RESTAMP REBASE FOR HOURS RAISES ONE ALERT (BH-11635 item 6). Sourced by
# bin/merge-conductor.sh (the BH-7453 fragment block); no side effect at source
# time.
#
# THE DEFECT. #10524 and #11391 sat READY with the ready-why `stale schema
# stamp on <head>: the restamp rebase waits (mergify-queue); asked next tick`
# for five days, and nothing paged. A person found them by hand.
#
# mc_pq_restamp_stuck <key> <head> — mc_pq_restamp_rebase
# (bh-9243-restamp-rebase.sh) calls it first, on every tick that handles a
# READY row whose prequeue answer is a restamp `rebase`. Each path after that
# call writes a `prequeue-restamp` ready-why or spawns the rebase, and the
# push of a spawned rebase moves the head.
#   The first call for (key, head) writes `pqrestampsince <key> <head> <epoch>`.
#   A later call, when the epoch is MC_PQ_RESTAMP_STUCK_S or more seconds old
#   and no `pqrestampstuck <key> <head>` mark exists: the mark first, then one
#   warn mc_alert RESTAMP_STUCK and one log line. It never changes the row.
#   rc 0 always.
#
# Knob MC_PQ_RESTAMP_STUCK_S (row catalog/lanes.d/merge-conductor.knobs.d/
# MC_PQ_RESTAMP_STUCK_S.json): the code fallback is 21600 (6 h); 0 = off.
# Tests: tests/mc-noreq-wait.bh-11635-test.sh (G1-G5).
mc_pq_restamp_stuck() {
  local key="${1:-}" head="${2:-}" max="${MC_PQ_RESTAMP_STUCK_S:-21600}" now since f why age
  case "$max" in ''|*[!0-9]*) max=21600 ;; esac
  [ "$max" != 0 ] && [ -n "$key" ] && [ -n "$head" ] || return 0
  now=$(mc_now)
  f=$(mktemp "${TMPDIR:-/tmp}/pq-restamp-stuck.XXXXXX") || return 0
  mc_attempt_lines pqrestampsince "$key" "$f"
  since=$(awk -v h="$head" '$3 == h { print $4; exit }' "$f" 2>/dev/null)
  rm -f "$f"
  if [ -z "$since" ]; then
    mc_attempt_put "pqrestampsince $key $head $now"
    return 0
  fi
  case "$since$now" in *[!0-9]*) return 0 ;; esac
  age=$((now - since))
  [ "$age" -ge "$max" ] || return 0
  mc_attempt_has "pqrestampstuck $key $head" 2>/dev/null && return 0
  mc_attempt_put "pqrestampstuck $key $head"
  why=$(mc_ready_why_last "$key" "$head" 2>/dev/null)
  mc_alert "$key" RESTAMP_STUCK "${head:0:8} has waited $((age / 3600))h for its restamp rebase: ${why:-no ready-why recorded}. The conductor does not change the row. Read the $key lines in logs/merge-conductor.log."
  mc_log "$key RESTAMP_STUCK ${head:0:8} — READY for $((age / 3600))h with a prequeue-restamp ready-why; one alert (BH-11635)"
  return 0
}
