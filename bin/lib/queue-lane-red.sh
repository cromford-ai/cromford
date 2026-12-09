#!/bin/bash
# bin/lib/queue-lane-red.sh — THE PER-LANE RED FALLBACK (BH-10987, part of BH-9424).
# Sourced, never executed. bin/lib/queue-partition.sh loads it lazily, and only
# on an effective parallel queue (queue_mode=parallel AND the settings row
# queue_partition.lanes=on). If this file is missing, nothing changes.
#
#   qlr_red_lanes <slug>               `<lane>\t<pct>\t<red>\t<n>` per red lane,
#                                      sorted by lane; nothing when none is red
#   qlr_hit <slug> <impact-file>       the first scope of a `lane=scoped` impact
#                                      file that is a red lane, as
#                                      `<lane> <pct>% of <n>`; nothing otherwise
#   qlr_alert_once <slug> <hit>        one LANE_RED alert per (slug, lane, UTC
#                                      day); <hit> is qlr_hit's line
#
# A LANE is one Mergify scope: one impact suite name, as the PARTITION-SCOPES
# line writes it (qp_scopes_json's sanitised name).
#
# THE RED RATE of lane L = the heads with a FAILED_BATCH_RECORDED line / the
# heads enqueued on L, over the last QP_LANE_RED_WINDOW_H hours. An enqueued
# head is a `PARTITION-SCOPES <slug>#<n>@<head12> <a>,<b>` line that names L
# (writer: qp_enqueue_step). A failed head is a `FAILED_BATCH_RECORDED
# <slug>#<n> <head40> …` line (writer: _mc_fbh_read). The join is on
# <slug>#<n> and the first 12 characters of the head. Both come from
# merge-conductor.log and its rotation merge-conductor.log.1.
# L is red when rate > QP_LANE_RED_PCT percent AND the enqueued heads are at
# least QP_LANE_RED_MIN (so 1 red head of 1 is not 100%).
#
# FAIL-OPEN: an unreadable log or a failed awk prints nothing, so no lane is
# red and the PR keeps its scopes. The rate is recomputed from the log each
# tick and memoized per tick (MC_TICK_DIR + MC_TICK_ID); nothing is stored.
[ -n "${_QLR_LOADED:-}" ] && return 0
_QLR_LOADED=1

# _qlr_knob <name> <fallback> <min> <max> — an int knob in range, else the
# fallback. The knob files are catalog/lanes.d/merge-conductor.knobs.d/<name>.json
# (settings rows lane.merge-conductor.<name, lower case>).
_qlr_knob() {
  local v="${!1:-}"
  case "$v" in ''|*[!0-9]*) printf '%s' "$2"; return 0 ;; esac
  v=$((10#$v))
  if [ "$v" -lt "$3" ] || [ "$v" -gt "$4" ]; then printf '%s' "$2"; else printf '%s' "$v"; fi
}
# Fallbacks: QP_LANE_RED_PCT 40 (1..100), QP_LANE_RED_WINDOW_H 24 (1..168),
# QP_LANE_RED_MIN 3 (1..100). Each names its knob file above.
_qlr_pct()    { _qlr_knob QP_LANE_RED_PCT 40 1 100; }
_qlr_window() { _qlr_knob QP_LANE_RED_WINDOW_H 24 1 168; }
_qlr_min()    { _qlr_knob QP_LANE_RED_MIN 3 1 100; }

_qlr_now() { if command -v mc_now >/dev/null 2>&1; then mc_now; else date -u +%s; fi; }
_qlr_log() { command -v mc_log >/dev/null 2>&1 && mc_log "$*"; return 0; }

# _qlr_compute <slug> — the uncached qlr_red_lanes. rc 0, or rc 1 when the
# read failed (nothing printed).
_qlr_compute() {
  local slug="$1" root log now start pct win min files=()
  root="${HARNESS:-${H:-}}"
  log="${MC_LOG:-${root:+$root/logs/merge-conductor.log}}"
  [ -n "$log" ] || return 1
  [ -r "$log.1" ] && files+=("$log.1")
  [ -r "$log" ] && files+=("$log")
  [ "${#files[@]}" -gt 0 ] || return 1
  pct=$(_qlr_pct); win=$(_qlr_window); min=$(_qlr_min)
  now=$(_qlr_now)
  start=$(date -u -d "@$((now - win * 3600))" '+%Y-%m-%d %H:%M:%SZ' 2>/dev/null) || return 1
  { grep -hE '^[0-9-]+ [0-9:]+Z (PARTITION-SCOPES|FAILED_BATCH_RECORDED) ' "${files[@]}" 2>/dev/null || true; } \
  | awk -v slug="$slug" -v start="$start" -v pct="$pct" -v min="$min" '
      function keyok(k,   rest) {
        if (index(k, slug "#") != 1) return 0
        rest = substr(k, length(slug) + 2)
        return rest ~ /^[0-9]+$/
      }
      ($1 " " $2) < start { next }
      $3 == "PARTITION-SCOPES" {
        at = index($4, "@"); if (!at) next
        k = substr($4, 1, at - 1); h = substr($4, at + 1)
        if (!keyok(k) || length(h) < 12) next
        p = k "@" substr(h, 1, 12)
        ns = split($5, sc, ",")
        for (i = 1; i <= ns; i++) if (sc[i] != "") sp[sc[i] SUBSEP p] = 1
        next
      }
      $3 == "FAILED_BATCH_RECORDED" {
        if (!keyok($4) || length($5) < 12) next
        failed[$4 "@" substr($5, 1, 12)] = 1
      }
      END {
        for (x in sp) {
          split(x, a, SUBSEP)
          n[a[1]]++
          if (a[2] in failed) r[a[1]]++
        }
        for (l in n) {
          rd = r[l] + 0
          if (n[l] >= min && rd * 100 > pct * n[l])
            printf "%s\t%d\t%d\t%d\n", l, int(rd * 100 / n[l]), rd, n[l]
        }
      }' | LC_ALL=C sort
  [ "${PIPESTATUS[1]}" = 0 ] || return 1
  return 0
}

# qlr_red_lanes <slug> — see the header. Always rc 0.
qlr_red_lanes() {
  local slug="${1:-}" memo="" out rc=0
  [ -n "$slug" ] || return 0
  if [ -n "${MC_TICK_DIR:-}" ] && [ -n "${MC_TICK_ID:-}" ]; then
    memo="$MC_TICK_DIR/$(printf '%s' "$MC_TICK_ID" | tr -c 'A-Za-z0-9._-' '_').qlr.$(printf '%s' "$slug" | tr -c 'A-Za-z0-9._-' '_')"
    [ -f "$memo" ] && { cat "$memo" 2>/dev/null; return 0; }
  fi
  out=$(_qlr_compute "$slug") || rc=$?
  if [ "$rc" != 0 ]; then
    out=""
    _qlr_log "LANE_RED $slug: the conductor log could not be read; no lane is red this tick"
  fi
  if [ -n "$memo" ]; then
    mkdir -p "$MC_TICK_DIR" 2>/dev/null && printf '%s' "${out:+$out$'\n'}" > "$memo" 2>/dev/null
  fi
  [ -n "$out" ] && printf '%s\n' "$out"
  return 0
}

# qlr_hit <slug> <impact-file> — see the header. Always rc 0.
qlr_hit() {
  local slug="$1" f="$2" red s l p r n
  [ "$(head -1 "$f" 2>/dev/null)" = lane=scoped ] || return 0
  red=$(qlr_red_lanes "$slug")
  [ -n "$red" ] || return 0
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    # The same name qp_scopes_json uploads and PARTITION-SCOPES logs.
    # _qp_scope_name (BH-11464) keeps a hash on a name over 100 chars.
    if command -v _qp_scope_name >/dev/null 2>&1; then s=$(_qp_scope_name "$s")
    else s=$(printf '%s' "$s" | tr -c 'A-Za-z0-9._-' '_'); s="${s:0:100}"; fi
    while IFS=$'\t' read -r l p r n; do
      [ "$l" = "$s" ] && { printf '%s %s%% of %s\n' "$l" "$p" "$n"; return 0; }
    done <<<"$red"
  done < <(tail -n +2 "$f")
  return 0
}

# qlr_alert_once <slug> <hit> — page LANE_RED once per (slug, lane, UTC day),
# the cit_alert_once rule: the check and the append of
# `lanered <slug> <cksum of lane> <YYYYMMDD>` in $MC_ATTEMPTS are one critical
# section under the mc-attempts lock. Mark-then-send: a failed send loses that
# day's alert, never doubles it. No $MC_ATTEMPTS: no dedup store, no alert.
qlr_alert_once() {
  local slug="$1" hit="$2" lane day ck own
  lane="${hit%% *}"
  [ -n "$slug" ] && [ -n "$lane" ] && [ -n "${MC_ATTEMPTS:-}" ] || return 0
  command -v std_lock_fd >/dev/null 2>&1 \
    || { [ -r "${BASH_SOURCE[0]%/*}/std/lock.sh" ] && . "${BASH_SOURCE[0]%/*}/std/lock.sh"; }
  day=$(date -u -d "@$(_qlr_now)" +%Y%m%d 2>/dev/null)
  [[ "$day" =~ ^[0-9]{8}$ ]] || return 0
  ck=$(printf '%s' "$lane" | cksum | cut -d' ' -f1)
  own=$( ( std_lock_fd 9 mc-attempts || exit $?
    grep -qxF "lanered $slug $ck $day" "$MC_ATTEMPTS" 2>/dev/null && exit 0
    echo "lanered $slug $ck $day" >> "$MC_ATTEMPTS"; printf 1
  ) 9>>"$MC_ATTEMPTS.lock" 2>/dev/null )
  [ "$own" = 1 ] || return 0
  command -v mc_alert >/dev/null 2>&1 || return 0
  mc_alert "$slug" LANE_RED "$lane red: ${hit#"$lane" } heads in $(_qlr_window)h failed a batch; its PRs go to the serial lane (all_scopes) until it is under $(_qlr_pct)%. Rollback: queue_partition.lanes=off"
  return 0
}
