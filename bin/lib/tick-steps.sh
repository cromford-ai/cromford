# shellcheck shell=bash
# bin/lib/tick-steps.sh — the TICK-STEPS clock of a triage tick (BH-10303).
#
# bin/run-triage.sh arms it right after it takes the project lock, its stage
# files (bin/lib/rt/*.sh, bin/lib/triage-state.sh) call tick_step <name> at each
# step boundary, and the EXIT trap writes ONE line to the project log:
#   <UTC> [<project>] TICK-STEPS <project> total=<s> <step>=<s> ... rest=<s>
# Seconds carry one decimal. A field is the time from the previous boundary to
# this one; a name seen twice is summed into its first position, so the fields
# keep the order the steps first ran. `rest` is the last boundary to exit, so
# the fields sum to `total`. A step that did not run this tick has no field.
#
# One clock read per boundary: $EPOCHREALTIME (a bash 5 builtin, no fork);
# `date +%s%6N` only where the builtin is missing. The boundaries go to one
# mktemp file for the life of the tick, because the scope arms run inside
# command substitutions and shell variables cannot carry a mark out of one.
# TICK_STEPS_FILE is a shell variable, never exported: a child script or a
# detached shard never sees it, and a subshell's EXIT does not fire the trap.
#
# Off switch: TICK_STEPS_ON=0 (settings row lane.run-triage TICK_STEPS_ON,
# catalog/lanes.d/run-triage.knobs.d/TICK_STEPS_ON.json; fallback 1 = on).
# Defines functions only; nothing runs on source. Every function is rc 0 and
# writes nothing to stdout, so a failure here never changes a tick.

# _tick_us [EPOCHREALTIME value] -> microseconds since the epoch, digits only
_tick_us() {
  local t="${1-${EPOCHREALTIME:-}}"
  t=${t//[!0-9]/}
  [ -n "$t" ] || t=$(date +%s%6N 2>/dev/null)
  case "$t" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s' "$t"
}

# tick_steps_begin <project> <t0>  — t0 is the tick's start ($EPOCHREALTIME
# read at the top of bin/run-triage.sh). Arms the marks file, chains the EXIT
# trap, and marks `setup` (script start to lock held).
tick_steps_begin() {
  [ "${TICK_STEPS_ON:-1}" = 0 ] && return 0
  [ -z "${TICK_STEPS_FILE:-}" ] || return 0
  local t0 f old
  t0=$(_tick_us "${2:-}") || return 0
  f=$(mktemp "${TMPDIR:-/tmp}/tick-steps.XXXXXX" 2>/dev/null) || return 0
  printf 'start\t%s\n' "$t0" > "$f" 2>/dev/null || { rm -f "$f"; return 0; }
  TICK_STEPS_FILE=$f
  TICK_STEPS_PROJECT="${1:-${PROJECT:-}}"
  # Chain, never replace: an EXIT trap already set keeps running after ours.
  old=$(trap -p EXIT)
  TICK_STEPS_OLD_TRAP=""
  if [ -n "$old" ]; then
    old=${old#trap -- }; old=${old% EXIT}
    eval "TICK_STEPS_OLD_TRAP=$old"
  fi
  # shellcheck disable=SC2154
  trap 'tick_steps_end; [ -n "${TICK_STEPS_OLD_TRAP:-}" ] && eval "$TICK_STEPS_OLD_TRAP"' EXIT
  tick_step setup
  return 0
}

# tick_step <name> — one boundary: <name> TAB <µs>. A no-op when not armed.
tick_step() {
  [ -n "${TICK_STEPS_FILE:-}" ] || return 0
  local t
  t=$(_tick_us) || return 0
  printf '%s\t%s\n' "${1:-step}" "$t" >> "$TICK_STEPS_FILE" 2>/dev/null
  return 0
}

# tick_steps_end — once per tick (the EXIT trap). Writes the line, removes the
# file. Any failure: no line, rc 0; the tick's own exit code is kept.
tick_steps_end() {
  local f="${TICK_STEPS_FILE:-}" now line p
  [ -n "$f" ] || return 0
  TICK_STEPS_FILE=""
  p="${TICK_STEPS_PROJECT:-${PROJECT:-}}"
  now=$(_tick_us) || { rm -f "$f"; return 0; }
  line=$(awk -F'\t' -v now="$now" '
    NR == 1 { if ($1 != "start" || $2 !~ /^[0-9]+$/) exit 1; start = $2; prev = $2; ok = 1; next }
    $2 !~ /^[0-9]+$/ || $1 == "" { next }
    { d = $2 - prev; if (d < 0) d = 0
      if (!($1 in sum)) ord[++n] = $1
      sum[$1] += d; prev = $2 }
    END {
      if (!ok) exit 1
      r = now - prev; if (r < 0) r = 0
      t = now - start; if (t < 0) t = 0
      out = sprintf("total=%.1f", t / 1e6)
      for (i = 1; i <= n; i++) out = out sprintf(" %s=%.1f", ord[i], sum[ord[i]] / 1e6)
      print out sprintf(" rest=%.1f", r / 1e6)
    }' "$f" 2>/dev/null) || line=""
  rm -f "$f" 2>/dev/null
  [ -n "$line" ] && [ -n "$p" ] || return 0
  # The driver's $LOG; else the project log under the harness root; no root, no line.
  local log="${LOG:-}" r="${HARNESS:-${H:-}}"
  [ -n "$log" ] || { [ -n "$r" ] && log="$r/logs/$p.log"; } || return 0
  printf '%s [%s] TICK-STEPS %s %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "$p" "$p" "$line" >> "$log" 2>/dev/null
  return 0
}
