# shellcheck shell=bash
# bin/lib/pool-closed-ticket.sh — a queued pool row whose GitHub ticket is
# closed is closed too (BH-11869).
#
# The HOLD gate already parks such a row, but it runs after the wait gates and
# inside the spawn budget. On 2026-12-24 rows of 5 closed tickets waited on a
# predecessor (.after) and never reached it: they stayed `queued` for up to four
# weeks, and the pool paged "under-used: queued 6, building 0" about them. This
# sweep asks the one question before any of those gates.
#
# Sourced by bin/fly-pool.sh, never executed. It reads the caller's P QDIR PDIR
# PMARKS POOL_SLUG POOL_SLUG_TOK and calls its pool_gates_applicable,
# pool_hold_cache_knobs, pool_hold_list_prime, pool_rest_read, QROW,
# pool_hold_clear and say.
#
# READS. The open ai-build listing is the one the HOLD gate primes, so it adds
# no call. A ticket in it is open. Every other ticket is only a CANDIDATE (the
# label is gone, the listing was cut or did not answer): one read of the issue
# decides, at most POOL_CLOSED_SWEEP_MAX per tick, and the next tick starts
# after the last row read ($PMARKS/_closed-sweep-last).
# Only `200` with state closed, on an issue that is not a pull request, closes a
# row. 404, a 5xx, a cut read and no answer leave it for the next pass.

# pool_closed_ticket_sweep — once per tick, before the queue is counted. rc 0.
pool_closed_ticket_sweep() {
  local max f n k key last="" rows="" ahead="" behind="" out code st tried=0
  # POOL_CLOSED_SWEEP_MAX: catalog/lanes.d/fly-pool.knobs.d/POOL_CLOSED_SWEEP_MAX.json (fallback 20)
  max="${POOL_CLOSED_SWEEP_MAX:-20}"; case "$max" in ''|*[!0-9]*) max=20 ;; esac
  [ "$max" -gt 0 ] && [ -n "${QDIR:-}" ] && [ -n "${PMARKS:-}" ] || return 0
  for f in "$QDIR"/*.json; do
    [ -f "$f" ] || continue
    k="${f##*/}"; k="${k%.json}"
    # Parks are done; lane jobs carry the number of a PR or of a parent ticket.
    case "$k" in *.failed|RB-*|RR-*|LR-*|FXR-*|CP-*|OG-*) continue ;; esac
    n=$(jq -r '.ticket_id // "" | tostring' "$f" 2>/dev/null)
    case "$n" in ''|*[!0-9]*) continue ;; esac   # a board id is not a GitHub issue
    rows="$rows$k"$'\t'"$n"$'\n'
  done
  [ -n "$rows" ] && pool_gates_applicable || return 0
  pool_hold_cache_knobs
  # POOL_HOLD_CACHE_TTL_S=0 turns the listing read off for the whole tick; then
  # every row is a candidate and the single reads decide, inside the same cap.
  # The unblock rank read the listing earlier in this tick. When that read failed
  # (_PAL_OUT is not a 200), do not ask again: the single reads decide.
  if [ "${_PHC_TTL:-0}" != 0 ]; then
    case "${_PAL_OUT:-}" in ''|200*) pool_hold_list_prime ;; esac
  fi
  last=$(cat "$PMARKS/_closed-sweep-last" 2>/dev/null)
  while IFS=$'\t' read -r k n; do
    [ -n "$k" ] && [ -z "${_POOL_HOLD_LKEY[$n]:-}" ] || continue
    if [ -n "$last" ] && [[ ! "$k" > "$last" ]]; then behind="$behind$k"$'\t'"$n"$'\n'; else ahead="$ahead$k"$'\t'"$n"$'\n'; fi
  done <<<"$rows"
  last=""
  while IFS=$'\t' read -r key n; do
    [ -n "$key" ] || continue
    [ "$tried" -lt "$max" ] || break
    tried=$((tried + 1)); last="$key"
    # The same cut as every other hold read (BH-7942, POOL_HOLD_READ_TIMEOUT_S).
    out=$(POOL_GH_READ_TIMEOUT_S="${POOL_HOLD_READ_TIMEOUT_S:-45}" pool_rest_read "repos/$POOL_SLUG/issues/$n" "${POOL_SLUG_TOK:-}")
    code=$(head -n 1 <<<"$out")
    # A read that was cut or got no status line: the next ones would cost the
    # tick a timeout each. The rest waits, and the next tick starts after this row.
    case "$code" in ''|TIMEOUT) say "closed-ticket sweep: the read of issue $n did not answer — stopped for this tick"; break ;; esac
    [ "$code" = 200 ] || continue
    st=$(tail -n +2 <<<"$out" | jq -r 'if type == "object" and ((.pull_request // null) == null) then (.state // "") else "" end' 2>/dev/null)
    [ "$st" = closed ] || continue
    QROW failed "$key" "ticket $n is closed — pool row parked, not retried"
    rm -f "$QDIR/$key.json"
    pool_hold_clear "$key" || true
    [ -n "${PDIR:-}" ] && rm -f "$PDIR/$key.after-since"
    command -v psr_marker_clear >/dev/null 2>&1 && { psr_marker_clear "$P" "$key" after-since || true; }
    say "$key: ticket $n is closed — the queued row is closed, no machine (BH-11869)"
  done <<<"$ahead$behind"
  [ -n "$last" ] && mkdir -p "$PMARKS" 2>/dev/null && printf '%s\n' "$last" > "$PMARKS/_closed-sweep-last"
  return 0
}
