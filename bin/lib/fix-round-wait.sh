# shellcheck shell=bash
# bin/lib/fix-round-wait.sh — BH-10089: the fix-round wait signal. Sourced by
# bin/fix-round-claim.sh, never run. Defines functions only; nothing runs and
# nothing is written on source.
#
# WHY. On 2026-11-25 cromford had no placement row, so every fix round
# ran on one box under FIX_ROUND_RUN_MAX 1. The claim log said `held back: 1 of
# 1 running` for hours and nothing told an operator that rounds waited.
#
#   frw_check <box> <runmax> <running> <may_wait 0|1>
#     Called by frc_tick after its claim loop, under the claim pass lock.
#     may_wait 1: the pass may leave rows queued (held back by the run limit,
#       or the claim max reached). ONE read of this box's queued rows
#       (GET /api/fix-rounds?box=<box>&status=queued&limit=500, index
#       fix_round_jobs_box(box, status)). A row counts when its enqueued_at is
#       older than FIX_ROUND_WAIT_ALERT_MIN minutes. A row with no parseable
#       enqueued_at is not counted. A row of another box is not counted.
#     may_wait 0: the claim answered "none", so no row of this box is queued.
#       No read; every open marker is resolved.
#     For each project with counted rows and no marker
#       state/fix-round-wait/<project>: ONE bin/lane-alert.sh alert, id
#       frc-wait:<box>:<project>, that names the count, the oldest age, the
#       placement (frp_placed and FRP_WHY) and the run limit. The marker is
#       written only after lane-alert.sh answers 0, so a failed send is sent
#       again by the next pass. A project with a marker: nothing (no second
#       alert). A marker whose project has no counted row: ONE --resolve, then
#       the marker is removed.
#     A failed read, or an answer that is not a list: one log line, no alert
#     and no marker change (an outage is never "0 waiting"). A cut list
#     (truncated) says 500+ and resolves no marker. FIX_ROUND_WAIT_ALERT_MIN 0: off, no read, open
#     markers are left alone. Always rc 0: the claim pass result never changes.
# Knob: lane.fix-round-claim.FIX_ROUND_WAIT_ALERT_MIN (fallback 120).
# Clock: FRW_NOW (epoch seconds) when set, else the wall clock.
# Log: the caller's frc_log.

_frw_log() { if command -v frc_log >/dev/null 2>&1; then frc_log "$*"; else printf '%s\n' "$*" >&2; fi; }

# _frw_resolve <root> <box> <project> <lim> — close the open alert, drop the marker.
_frw_resolve() {
  "$1/bin/lane-alert.sh" --resolve --id "frc-wait:$2:$3" fix-round-claim \
    "$3: no fix round waits on $2 past $4 min" >/dev/null 2>&1
  rm -f "$1/state/fix-round-wait/$3"
}

frw_check() {
  local box="${1:-}" runmax="${2:-?}" running="${3:-?}" may="${4:-1}"
  local root="${HARNESS:-${H:-}}" lim now resp tsv tr p n old m pl why text mdir
  local -A seen=()
  [ -n "$root" ] || return 0
  [[ $box =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  mdir="$root/state/fix-round-wait"
  # FIX_ROUND_WAIT_ALERT_MIN: lane.fix-round-claim.FIX_ROUND_WAIT_ALERT_MIN (fallback 120)
  lim=""
  command -v lane_knob >/dev/null 2>&1 && lim=$(lane_knob fix-round-claim FIX_ROUND_WAIT_ALERT_MIN)
  case "$lim" in ''|*[!0-9]*) lim=120 ;; esac
  [ "$lim" = 0 ] && return 0
  if [ "$may" = 0 ]; then
    for m in "$mdir"/*; do
      [ -f "$m" ] && _frw_resolve "$root" "$box" "${m##*/}" "$lim"
    done
    return 0
  fi
  now="${FRW_NOW:-$(date -u +%s)}"
  case "$now" in ''|*[!0-9]*) now=$(date -u +%s) ;; esac
  if ! command -v _jobs_req >/dev/null 2>&1 \
     || ! resp=$(_jobs_req GET "/api/fix-rounds?box=$box&status=queued&limit=500" 2>/dev/null) \
     || ! tsv=$(jq -r --arg b "$box" --argjson now "$now" --argjson lim "$lim" '
          if (.fix_round_jobs | type) != "array" then error("no list") else
            "T\t\(.truncated == true)",
            ([.fix_round_jobs[] | select(type == "object" and .box == $b and .status == "queued")
              | {p: (.project // "" | tostring),
                 t: (.enqueued_at | if type == "string"
                       then (try (sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdateiso8601) catch null)
                       else null end)}
              | select(.t != null and ($now - .t) > ($lim * 60))
              | .age = ((($now - .t) / 60) | floor)]
             | group_by(.p)[] | "P\t\(.[0].p)\t\(length)\t\(map(.age) | max)")
          end' <<<"$resp" 2>/dev/null); then
    _frw_log "wait check: queue read failed, no alert change"
    return 0
  fi
  tr=false
  while IFS=$'\t' read -r m p n old; do
    case "$m" in
      T) tr="$p"; continue ;;
      P) ;;
      *) continue ;;
    esac
    case "$p" in ''|.|..|*[!A-Za-z0-9._-]*) continue ;; esac
    seen[$p]=1
    [ -f "$mdir/$p" ] && continue
    if ! command -v frp_placed >/dev/null 2>&1; then
      # shellcheck source=lane-placement.sh
      . "$root/bin/lib/lane-placement.sh" 2>/dev/null
      # shellcheck source=fix-round-pool.sh
      . "$root/bin/lib/fix-round-pool.sh" 2>/dev/null
    fi
    if command -v frp_placed >/dev/null 2>&1; then
      if frp_placed "$p"; then pl=pool; else pl=box; fi
      why="${FRP_WHY:-}"
    else
      pl=unknown; why="lib missing"
    fi
    text="$p: $n fix round(s) queued on $box for more than $lim min (oldest $old min)."
    [ "$tr" = true ] && text="$text The list was cut at 500 rows: 500+ fix rounds are queued on $box."
    text="$text Placement: $pl ($why). Run limit: FIX_ROUND_RUN_MAX=$runmax, $running running. Kill knob for the pool: lane_placement.blocked-resolver-fix.$p=box."
    if "$root/bin/lane-alert.sh" --id "frc-wait:$box:$p" fix-round-claim "$text" >/dev/null 2>&1; then
      mkdir -p "$mdir" 2>/dev/null
      printf '%s %s\n' "$now" "$n" > "$mdir/.$p.tmp" 2>/dev/null && mv -f "$mdir/.$p.tmp" "$mdir/$p" 2>/dev/null
      _frw_log "wait check: $p: $n row(s) queued past $lim min, alert sent"
    else
      _frw_log "wait check: $p: bin/lane-alert.sh failed, no marker; the next pass sends again"
    fi
  done <<<"$tsv"
  # A cut list does not show every project, so it resolves nothing: a project
  # past row 500 is not "no longer waiting".
  [ "$tr" = true ] && return 0
  for m in "$mdir"/*; do
    [ -f "$m" ] || continue
    p="${m##*/}"
    [ -n "${seen[$p]+x}" ] || _frw_resolve "$root" "$box" "$p" "$lim"
  done
  return 0
}
