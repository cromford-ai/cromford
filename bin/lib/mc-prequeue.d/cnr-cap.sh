#!/bin/bash
# bin/lib/mc-prequeue.d/cnr-cap.sh — THE COULD-NOT-RUN TRY CAP (BH-10645).
# Sourced by bin/lib/mc-prequeue.sh's hook loop, never executed; no side effect
# at source time.
#
# WHY. BH-9919 made a pre-queue `could-not-run` record a hold: the head is not
# queue-ready, and after MC_PREQUEUE_CNR_RETRY_S the gate asks again for the
# same (PR, head, main). A test host that stays full, or a main that keeps
# moving, then holds that head on every tick, with no end.
#
# THE CAP. Knob MC_PREQUEUE_CNR_RETRY_MAX (default 3, 0 = off; row
# lane.merge-conductor.mc_prequeue_cnr_retry_max, fragment
# catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_CNR_RETRY_MAX.json). The
# gate (pq_gate's could-not-run arm, before the BH-9919 retry check) asks
# pq_cnr_cap on each cached could-not-run record. The retries of a (PR, head)
# are its could-not-run records minus the first, on every main:
#   retries < max   rc 1: BH-9919 as on main (hold; a stale record is asked
#                   again). One `PREQUEUE_CNR hold` log line per hold.
#   retries >= max  rc 0: PQ_VERDICT=proceed. On a Mergify project the
#                   queue-solo label goes on first (a refused label write is
#                   rc 1, a hold, asked next tick). ONE warn alert, id
#                   `pqcnr:<slug>#<n>@<head12>`, the first time only. One
#                   `PREQUEUE_CNR proceed-solo` log line.
# With the knob at 0, or MC_PREQUEUE_CNR_HOLD at 0, it answers rc 1 at once,
# writes nothing and logs nothing: BH-9919 as it is on main.
#
# THE LEDGER (the try count). $MC_STATE_DIR/prequeue/cnr-tries/<owner_repo>_<num>_<head>:
#   try <record> <mtime>   one per could-not-run record the gate read: <record>
#                          is the cache file name (it names the main), <mtime>
#                          its write time. The same record read on many ticks
#                          counts once; a BH-9919 retry that writes the record
#                          again counts again.
#   capped <epoch>         the label and the warn went out.
# Written tmp + mv. pq_prune's 7-day find under prequeue/ deletes it. A ledger
# that is not a plain readable file, has a line it cannot parse, or cannot be
# written is rc 1 (a hold, fail closed) with `ledger=unreadable` on the line.

# _pq_cnrc_file <slug> <num> <head> -> the ledger path.
_pq_cnrc_file() { printf '%s/prequeue/cnr-tries/%s_%s_%s' "${MC_STATE_DIR:-}" "${1//\//_}" "$2" "$3"; }

# _pq_cnrc_ok <file> — rc 0 when the ledger is absent, or a readable plain file
#   whose every line is `try <record> <mtime>` or `capped <epoch>`.
_pq_cnrc_ok() {
  [ -e "$1" ] || return 0
  [ -f "$1" ] && [ -r "$1" ] || return 1
  ! grep -vqE '^(try [^ ]+ [0-9]+|capped [0-9]+)$' "$1" 2>/dev/null
}

# _pq_cnrc_add <file> <line> — append <line> once (tmp + mv). rc 1 on a failed write.
_pq_cnrc_add() {
  local t="$1.tmp.$$"
  [ -f "$1" ] && grep -qxF "$2" "$1" 2>/dev/null && return 0
  mkdir -p "${1%/*}" 2>/dev/null || return 1
  { { [ ! -e "$1" ] || cat "$1"; } && printf '%s\n' "$2"; } > "$t" 2>/dev/null && mv -f "$t" "$1" 2>/dev/null \
    || { rm -f "$t" 2>/dev/null; return 1; }
}

# pq_cnr_cap <slug> <num> <url> <head> <path> — see THE CAP above. <path> is
#   the could-not-run cache record of (PR, head, PQ_MAIN).
pq_cnr_cap() {
  local slug="$1" num="$2" url="$3" head="$4" path="$5" max f mt why n retries ln
  # fallback 3: settings row lane.merge-conductor[.<project>].mc_prequeue_cnr_retry_max (catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_CNR_RETRY_MAX.json); not in PQ_KNOB_DEFAULTS for the reason MC_PREQUEUE_CNR_HOLD is not.
  max=$(pq_knob MC_PREQUEUE_CNR_RETRY_MAX); [ -n "$max" ] || max=3
  [ "$max" -gt 0 ] 2>/dev/null || return 1
  [ "$(pq_knob MC_PREQUEUE_CNR_HOLD)" != 0 ] || return 1
  read -r _ _ why _ <<<"$(pq_cache_get "$path")"; why="${why:-unknown}"
  ln="$slug#$num PREQUEUE_CNR"
  f=$(_pq_cnrc_file "$slug" "$num" "$head")
  mt=$(stat -c %Y "$path" 2>/dev/null || stat -f %m "$path" 2>/dev/null)
  if [ -z "${MC_STATE_DIR:-}" ] || [[ ! "$mt" =~ ^[0-9]+$ ]] || ! _pq_cnrc_ok "$f" \
     || ! _pq_cnrc_add "$f" "try ${path##*/} $mt"; then
    mc_log "$ln hold head=${head:0:12} main=${PQ_MAIN:0:12} try=? retry_max=$max ledger=unreadable why=$why" 2>/dev/null
    return 1
  fi
  n=$(grep -c '^try ' "$f" 2>/dev/null); retries=$((n - 1))
  if [ "$retries" -lt "$max" ]; then
    mc_log "$ln hold head=${head:0:12} main=${PQ_MAIN:0:12} try=$n retry_max=$max why=$why" 2>/dev/null
    return 1
  fi
  if ! grep -q '^capped ' "$f" 2>/dev/null; then
    if [ "${PROVIDER:-}" = mergify ] && ! pq_call -w label mc_label_add "$slug" "$num" queue-solo; then
      mc_log "$ln hold head=${head:0:12} main=${PQ_MAIN:0:12} try=$n retry_max=$max label=refused why=$why" 2>/dev/null
      return 1
    fi
    if ! _pq_cnrc_add "$f" "capped $(date +%s)"; then
      mc_log "$ln hold head=${head:0:12} main=${PQ_MAIN:0:12} try=$n retry_max=$max ledger=unreadable why=$why" 2>/dev/null
      return 1
    fi
    [ -x "${MC_H:-}/bin/lane-alert.sh" ] && "$MC_H/bin/lane-alert.sh" --severity warn --id "pqcnr:$slug#$num@${head:0:12}" merge-conductor \
      "$slug#$num prequeue gate could not run $n times on head ${head:0:12} (last: $why, main ${PQ_MAIN:0:12}): retry cap $max spent, it proceeds to the queue solo: $url" >/dev/null 2>&1
  fi
  mc_log "$ln proceed-solo head=${head:0:12} main=${PQ_MAIN:0:12} try=$n retry_max=$max why=$why" 2>/dev/null
  PQ_VERDICT=proceed
  PQ_WHY="prequeue gate could not run $n times on head ${head:0:8} (retry cap $max spent): proceeds solo"
  return 0
}
