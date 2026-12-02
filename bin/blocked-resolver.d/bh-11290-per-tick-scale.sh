# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11290-per-tick-scale.sh — BH-11290 (#9557 item 4):
# the rung budget of a tick scales with the parks the last budget tick left
# waiting, and a saturated tick records how many PRs it left waiting.
#
# WHY. The #9557 forensics: six PRs were red on CI and parked to this lane, and
# the ci-red ladder already starts a fix round for them. The round never
# reached them: every tick ended `reason=budget` with the same fixed
# BR_PER_TICK, and the saturation file held only a streak, so nothing measured
# or answered the backlog behind the break.
#
# Call sites in bin/blocked-resolver.sh, each one guarded `command -v` line:
#   brps_scale       right after EFF_PER_TICK=$(( PER_TICK + CARRY_IN )), above
#                    the discovery (br_from_rebuilds bounds its output by it)
#   brps_wait_line   inside the saturated arm's group write to $SAT_TMP
#
# THE FILE LINE. $ST/.saturation.tsv (a project run: .saturation-<project>.tsv)
# gets one more line on a saturated tick: `waiting<TAB><n><TAB><stopreason>`.
# The driver's read loop ignores the key. Any other tick end rewrites the file
# without it.
#
# THE SCALE. Only when the previous tick of the same scope stopped on `budget`
# (rung-bound). A `tick-budget` stop is wall-bound: more rungs buy latency there
# (BH-1457), and the carry already covers it. Added rungs are
# ceil(waiting / BR_PER_TICK_SCALE_PER), capped so that
# EFF_PER_TICK <= BR_PER_TICK * BR_PER_TICK_SCALE_X. The scale never lowers
# EFF_PER_TICK. No scale on BR_PER_TICK=0 (a no-op lane) or a one-PR run.
#
# KNOBS (lane blocked-resolver):
#   BR_PER_TICK_SCALE_X    row lane.blocked-resolver.br_per_tick_scale_x,
#                          fallback 3, 0..10, 0 = off (the kill row)
#   BR_PER_TICK_SCALE_PER  row lane.blocked-resolver.br_per_tick_scale_per,
#                          fallback 2, 1..50
# Log lines: PER_TICK_SCALE (a tick whose budget rose) and SATURATED_WAIT (a
# saturated tick).

# brps_knob <env> <fallback> <min> [max] — the knob's whole-number value, else
#   the fallback and one `say` line. brps_scale reads each knob once per tick,
#   so a bad value writes one line per knob per tick.
brps_knob() {
  local name="$1" fb="$2" min="$3" max="${4:-}" v
  v="${!name:-$fb}"
  case "$v" in
    ''|*[!0-9]*) ;;
    *) v=$((10#$v))
       if [ "$v" -ge "$min" ] && { [ -z "$max" ] || [ "$v" -le "$max" ]; }; then
         printf '%s' "$v"; return 0
       fi ;;
  esac
  say "PER_TICK_SCALE: $name='${!name}' is not a whole number in $min..${max:-any}; the value is $fb"
  printf '%s' "$fb"
}

# brps_scale — may raise EFF_PER_TICK from the last tick's `waiting` line.
#   Reads PER_TICK, CARRY_IN, EFF_PER_TICK, ST, ONLY, BR_ONLY_PR. Sets
#   BRPS_ADDED (0 when nothing was added). Always rc 0.
brps_scale() {
  local x per f key w why line old cap add new
  BRPS_ADDED=0
  [ -z "${BR_ONLY_PR:-}" ] || return 0
  case "${PER_TICK:-}" in ''|*[!0-9]*) return 0 ;; esac
  [ "$PER_TICK" -gt 0 ] || return 0
  case "${EFF_PER_TICK:-}" in ''|*[!0-9]*) return 0 ;; esac
  x=$(brps_knob BR_PER_TICK_SCALE_X 3 0 10)  # fallback of row lane.blocked-resolver.br_per_tick_scale_x
  [ "$x" -gt 0 ] || return 0
  per=$(brps_knob BR_PER_TICK_SCALE_PER 2 1 50)  # fallback of row lane.blocked-resolver.br_per_tick_scale_per
  f="${ST:-}/.saturation${ONLY:+-$ONLY}.tsv"
  [ -n "${ST:-}" ] && [ -r "$f" ] || return 0
  w=""; why=""
  while IFS=$'\t' read -r key line why; do
    [ "$key" = waiting ] && { w="$line"; break; }
  done < "$f"
  case "$w" in ''|*[!0-9]*) return 0 ;; esac
  w=$((10#$w))
  [ "$w" -gt 0 ] && [ "$why" = budget ] || return 0
  old="$EFF_PER_TICK"
  cap=$(( PER_TICK * x ))
  add=$(( (w + per - 1) / per ))
  new=$(( old + add ))
  [ "$new" -le "$cap" ] || new="$cap"
  [ "$new" -gt "$old" ] || return 0
  EFF_PER_TICK="$new"
  BRPS_ADDED=$(( new - old ))
  say "PER_TICK_SCALE: the last tick left $w park(s) waiting (reason=budget); rung budget $old -> $new (BR_PER_TICK=$PER_TICK, carry ${CARRY_IN:-0}, +$BRPS_ADDED, cap ${x}x)"
  return 0
}

# brps_wait_line — prints `waiting<TAB><n><TAB><stopreason>`: the distinct
#   <project>/<rkey> of CANDS[BREAKAT..end] that are not in DONE_KEYS (the set
#   oldest_untouched reads; a row with no rkey is skipped as the loop skips it).
#   Writes one SATURATED_WAIT line through `say`. Always rc 0.
brps_wait_line() {
  local i xp xk seen=" " n=0
  case "${BREAKAT:-}" in
    ''|*[!0-9]*) ;;
    *) for ((i = BREAKAT; i < ${#CANDS[@]}; i++)); do
         IFS=$'\t' read -r _ xp xk _ <<<"${CANDS[$i]}"
         [ -n "${xk:-}" ] || continue
         case "${DONE_KEYS:- }" in *" $xp/$xk "*) continue ;; esac
         case "$seen" in *" $xp/$xk "*) continue ;; esac
         seen="$seen$xp/$xk "
         n=$((n + 1))
       done ;;
  esac
  printf 'waiting\t%s\t%s\n' "$n" "${STOPREASON:--}"
  say "SATURATED_WAIT: waiting=$n reason=${STOPREASON:--} rungs=${N:-0}/${EFF_PER_TICK:-0} streak=${SAT_STREAK:-0}"
  return 0
}
