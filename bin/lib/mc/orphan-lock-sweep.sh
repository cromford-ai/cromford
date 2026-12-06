#!/bin/bash
# bin/lib/mc/orphan-lock-sweep.sh — PER-PR LOCKS HELD ONLY BY ORPHANED
# PREQUEUE FAST-RUN PROCESSES (BH-11456). Sourced by bin/lib/mc/tick-scope.sh
# (mc_tick_main_red), never executed; no side effect at source time.
#
# WHY. From 2026-11-24 to 2026-12-05 five processes left by the prequeue fast
# lint run (ppid 1, cwd `<w>/repo (deleted)`) held the per-PR locks of two PRs
# on the hub. Every conductor tick skipped those PRs ("lock held") and nothing
# said why. The run now closes the lock fds and reaps what it leaves
# (bin/lib/mc-prequeue.d/fast-lints.sh, THE REAP). This sweep makes any lock
# that is still held that way visible.
#
# mc_orphan_lock_sweep — on a fleet-sweep tick (the caller checks
#   MC_FLEET_SWEEPS=1). One find over /proc/*/fd for links to
#   $MC_LOCK_DIR/merge-conductor-*.lock. A per-PR lock
#   (merge-conductor-<slug>-<num>.lock; not -merge, -git, -fulltick) is
#   reported when EVERY holder's cwd is a deleted prequeue fast-run work dir:
#   `/tmp/prequeue-fast.*` or `$MC_H/tmp/prequeue-fast/*`, with ` (deleted)`.
#   One log line per reported lock:
#     ORPHAN-LOCK <lock basename> pids=<list> cwd=<first cwd> (alert only, nothing killed)
#   and one alert for all of them (bin/lane-alert.sh --id mc-orphan-pr-locks;
#   lane-alert counts a repeat and does not send it again). With none it sends
#   --resolve on that id only when the condition is open (no call otherwise). It NEVER sends a
#   signal: a person stops the pids. Always rc 0.
#   Knob MC_ORPHAN_LOCK_SWEEP (lane merge-conductor): 0 = off.
#   Needs mc_log; lane_knob when present.

# _mc_orphan_lock_alert_open — rc 0 when the mc-orphan-pr-locks condition is
# open. A clean tick resolves only what is open (as bin/lib/tz-check.sh does),
# so a healthy hub makes no lane-alert call every tick (the merge-queue batch of
# #11483: seven conductor suites that count lane-alert calls saw this resolve).
# alert_state_open runs in a subshell so the lib's globals stay out of the
# conductor. No lib: the state file decides (no file or resolved_at set = closed).
_mc_orphan_lock_alert_open() {
  local f r
  if [ -r "$MC_H/bin/lib/alert-state.sh" ]; then
    # shellcheck disable=SC1091
    ( HARNESS="$MC_H" . "$MC_H/bin/lib/alert-state.sh" 2>/dev/null && command -v alert_state_open >/dev/null 2>&1 \
        && alert_state_open mc-orphan-pr-locks ) && return 0
    return 1
  fi
  f="${ALERT_STATE_DIR:-$MC_H/state/alerts}/mc-orphan-pr-locks.json"
  [ -s "$f" ] || return 1
  r=$(jq -r '.resolved_at//0' "$f" 2>/dev/null)
  case "$r" in ''|*[!0-9]*) r=0 ;; esac
  [ "$r" -eq 0 ]
}

mc_orphan_lock_sweep() {
  local on="" line pid tgt base cwd lk all ok n=0 text="" first ld hr
  local -A holders=()
  # Settings row lane.merge-conductor.mc_orphan_lock_sweep, fallback 1 (on).
  command -v lane_knob >/dev/null 2>&1 && on=$(lane_knob merge-conductor MC_ORPHAN_LOCK_SWEEP "" 2>/dev/null)
  [ "$on" = 0 ] && return 0
  [ -d /proc ] && [ -n "${MC_LOCK_DIR:-}" ] && [ -d "$MC_LOCK_DIR" ] || return 0
  # An fd link and a cwd link hold the resolved path: match it too.
  ld=$(readlink -f "$MC_LOCK_DIR" 2>/dev/null); ld=${ld:-$MC_LOCK_DIR}
  hr=""; [ -n "${MC_H:-}" ] && hr=$(readlink -f "$MC_H" 2>/dev/null)
  while read -r line; do
    pid=${line%% *}; tgt=${line#* }
    pid=${pid#/proc/}; pid=${pid%/fd}
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    base=${tgt##*/}
    [[ "$base" =~ ^merge-conductor-.+-[0-9]+\.lock$ ]] || continue
    case " ${holders[$base]:-} " in *" $pid "*) ;; *) holders[$base]="${holders[$base]:+${holders[$base]} }$pid" ;; esac
  done < <(find /proc/[0-9]*/fd -maxdepth 1 \( -lname "$MC_LOCK_DIR/merge-conductor-*.lock" -o -lname "$ld/merge-conductor-*.lock" \) -printf '%h %l\n' 2>/dev/null)
  for lk in "${!holders[@]}"; do
    all=1; first=""
    for pid in ${holders[$lk]}; do
      cwd=$(readlink "/proc/$pid/cwd" 2>/dev/null); ok=0
      case "$cwd" in
        *' (deleted)')
          case "${cwd% (deleted)}" in
            /tmp/prequeue-fast.*) ok=1 ;;
            "${MC_H:-/nonexistent}"/tmp/prequeue-fast/*|"${hr:-/nonexistent}"/tmp/prequeue-fast/*) ok=1 ;;
          esac ;;
      esac
      [ "$ok" = 1 ] || { all=0; break; }
      [ -n "$first" ] || first="$cwd"
    done
    [ "$all" = 1 ] || continue
    n=$((n + 1))
    mc_log "ORPHAN-LOCK $lk pids=${holders[$lk]// /,} cwd=$first (alert only, nothing killed)"
    text="${text:+$text; }$lk pids=${holders[$lk]// /,}"
  done
  if [ "$n" -gt 0 ]; then
    text="conductor: $n PR lock(s) are held only by orphaned prequeue fast-run processes: $text. The conductor killed nothing. Stop these pids by hand."
    if [ -x "${MC_H:-}/bin/lane-alert.sh" ]; then
      "$MC_H/bin/lane-alert.sh" --id mc-orphan-pr-locks merge-conductor "$text" >/dev/null 2>&1 || true
    elif [ -x "${MC_H:-}/bin/alert-line.sh" ]; then
      HARNESS="$MC_H" "$MC_H/bin/alert-line.sh" --id mc-orphan-pr-locks "[merge-conductor] $text" >/dev/null 2>&1 || true
    fi
  elif [ -x "${MC_H:-}/bin/lane-alert.sh" ] && _mc_orphan_lock_alert_open; then
    "$MC_H/bin/lane-alert.sh" --resolve --id mc-orphan-pr-locks merge-conductor \
      "conductor: no PR lock is held by an orphaned prequeue fast-run process" >/dev/null 2>&1 || true
  fi
  return 0
}
