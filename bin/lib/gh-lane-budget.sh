#!/bin/bash
# bin/lib/gh-lane-budget.sh — the per-lane GitHub quota budget (BH-9595,
# BH-9555 scope 5). Sourced by bin/lib/gh-rest-ledger.sh, never executed.
# Function definitions only: no `set -e`, no `exit`, no side effect at source
# time, no `gh` call, and no HTTP in the gate or the counter.
#
# THE RULE. Each lane gets a share of the hourly GitHub REST ceiling:
#   cap = floor(ceiling x share_pct / 100)
# A non-essential GET or HEAD of a lane whose spend this UTC hour is >= cap
# is refused before the request: gh_rest answers rc 75 with
# GH_REST_REASON=lane-budget, and no ledger line and no spend line are written.
# A non-essential read is also refused when the live bucket reading shows
# used >= floor(ceiling x (100 - reserve_pct) / 100): the last reserve_pct of
# the bucket is kept for essential reads (merge, repair).
#
# NEVER REFUSED: a write (POST, PUT, PATCH, DELETE: counted, never gated); an
# essential read (GH_REST_ESSENTIAL=1 or the row gh.lane_budget.<lane>.essential
# =1); a call with no lane; any call while the ceiling is unknown; any call while
# the kill row is off.
#
# THE LANE is GH_REST_LANE, else the catalog id part of LANE_GATE_RUN
# (`<id>/<project>`, exported by bin/lib/lane-gate.sh for every gated lane).
#
# THE SPEND of a lane this hour is the fleet value from the last push
# (state/gh-lane-budget/fleet.tsv, written by glb_push from GET
# /api/gh-lane-budget) plus this box's lines not yet pushed. When fleet.tsv is
# for an older hour, only this box's lines count.
#
# FILES (all under $HARNESS/state):
#   gh-rest-ledger/lanes/<YYYY-MM-DDTHH>.tsv  one lane id per charged call
#       (glb_count). It sits in the ledger's own store: it is a per-lane copy of
#       the ledger line gh_ledger_append writes for the same call.
#   gh-lane-budget/fleet.tsv            `#hour<TAB>h` then `h<TAB>lane<TAB>calls`
#   gh-lane-budget/deferred/<lane>.<pgid>  refusals of this tick (glb_gate)
#   gh-lane-budget.sent                 `h<TAB>lane<TAB>count` already pushed
#
# SETTINGS (state/settings-cache.json, one jq per process). Each code fallback
# below names its row. Doc: docs/GH-REST.md `## BH-9555.6 lane budget`.

# Fallback of gh.lane_budget.<lane>.share_pct (a lane with no row).
_GLB_SHARE_DEFAULT=10
# Fallback of gh.lane_budget.reserve_pct (the ticket said 20; the quota sim needs >= 28).
_GLB_RESERVE_DEFAULT=35
# Fallback of gh.lane_budget.local_keep_h (hours a local hour file is kept).
_GLB_KEEP_H_DEFAULT=48
# Fallback of gh.lane_budget.max_rows (rows per POST; the route's own fallback).
_GLB_MAX_ROWS_DEFAULT=500
# The route refuses a row with calls above this (worker/jobs/src/routes/gh-lane-budget.js).
_GLB_ROW_CALLS_MAX=100000

_glb_root() { printf '%s' "${HARNESS:-${H:-}}"; }
# The same root and lane as variables, for the hot path (no subshell per call).
_glb_ids() {
  _GLB_ROOT=${HARNESS:-${H:-}}
  if [ -n "${GH_REST_LANE:-}" ]; then _GLB_LANE=$GH_REST_LANE
  elif [ -n "${LANE_GATE_RUN:-}" ]; then _GLB_LANE=${LANE_GATE_RUN%%/*}
  else _GLB_LANE=; fi
}

# _glb_hour — the current UTC hour, `YYYY-MM-DDTHH`, into _GLB_HOUR. ONE `date`
# fork per process per hour: the hour is kept until $SECONDS passes the next
# hour boundary. Plain bash 3.2 (this file is in the lead-verdict closure,
# tests/lead-verdict-bash32.bh-3565-test.sh). GH_LANE_BUDGET_HOUR pins it (tests).
_glb_hour() {
  local t ms m s
  if [ -n "${GH_LANE_BUDGET_HOUR:-}" ]; then _GLB_HOUR=$GH_LANE_BUDGET_HOUR; _GLB_HOUR_UNTIL=0; return 0; fi
  if [ -n "${_GLB_HOUR:-}" ] && [ "$SECONDS" -lt "${_GLB_HOUR_UNTIL:-0}" ]; then return 0; fi
  _GLB_HOUR=; _GLB_HOUR_UNTIL=0
  t=$(date -u '+%Y-%m-%dT%H %M %S' 2>/dev/null) || return 0
  case "$t" in
    [0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]T[0-9][0-9]' '[0-9][0-9]' '[0-9][0-9]) ;;
    *) return 0 ;;
  esac
  _GLB_HOUR=${t%% *}; ms=${t#* }; m=${ms%% *}; s=${ms#* }
  # Re-read one second early: never count a call into the hour that just ended.
  _GLB_HOUR_UNTIL=$((SECONDS + 3600 - 10#$m * 60 - 10#$s - 1))
  return 0
}

# glb_lane — the lane id of this call, or nothing.
glb_lane() {
  if [ -n "${GH_REST_LANE:-}" ]; then printf '%s' "$GH_REST_LANE"; return 0; fi
  [ -n "${LANE_GATE_RUN:-}" ] && printf '%s' "${LANE_GATE_RUN%%/*}"
  return 0
}

# _glb_rows_load — ONE jq per process: every gh.lane_budget.* and lib.gh-budget.*
# row as `key<TAB>value` lines in _GLB_ROWS. No file or no jq: no rows, and
# every reader uses its code fallback.
_glb_rows_load() {
  [ "${_GLB_ROWS_LOADED:-0}" = 1 ] && return 0
  _GLB_ROWS_LOADED=1; _GLB_ROWS=
  local f
  _glb_ids
  f="$_GLB_ROOT/state/settings-cache.json"
  [ -n "$_GLB_ROOT" ] && [ -r "$f" ] && command -v jq >/dev/null 2>&1 || return 0
  _GLB_ROWS=$(jq -r '((.seeded // {}) + (.values // {})) | to_entries[]
    | select((.key | startswith("gh.lane_budget.")) or (.key | startswith("lib.gh-budget.")))
    | select(.value != null) | "\(.key)\t\(.value | tostring)"' "$f" 2>/dev/null) || _GLB_ROWS=
  return 0
}

# _glb_row <key> <var> — the row's value into <var>; rc 1 when there is no row.
_glb_row() {
  local s rest
  _glb_rows_load
  s=$'\n'"$_GLB_ROWS"$'\n'
  case "$s" in
    *$'\n'"$1"$'\t'*)
      rest=${s#*$'\n'"$1"$'\t'}
      printf -v "$2" '%s' "${rest%%$'\n'*}"; return 0 ;;
  esac
  printf -v "$2" '%s' ''
  return 1
}

# _glb_int <key> <fallback> <max> <var> — a row that is an integer 0..max, else the fallback.
_glb_int() {
  local v
  _glb_row "$1" v
  case "$v" in ''|*[!0-9]*) v=$2 ;; esac
  [ "${#v}" -le 9 ] && [ "$v" -le "$3" ] || v=$2
  printf -v "$4" '%s' "$((10#$v))"
}

# 0, off, false or no, in any case. No subprocess (bash 3.2 has no ${v,,}).
_glb_off_word() {
  case "${1:-}" in 0|[oO][fF][fF]|[fF][aA][lL][sS][eE]|[nN][oO]) return 0 ;; esac
  return 1
}

# glb_on — rc 0 when the lane budget is on. Env GH_LANE_BUDGET wins over the
# kill row lib.gh-budget.gh_lane_budget; no row = on (fallback 1).
glb_on() {
  local v
  if [ -n "${GH_LANE_BUDGET:-}" ]; then _glb_off_word "$GH_LANE_BUDGET" && return 1; return 0; fi
  _glb_row lib.gh-budget.gh_lane_budget v
  _glb_off_word "$v" && return 1
  return 0
}

# glb_ceiling — the hourly ceiling into _GLB_CEIL, or empty (unknown). Env
# GH_HOURLY_CEILING (>0), else the row lib.gh-budget.gh_hourly_ceiling (>0,
# fallback 0 = use the bucket), else the cached bucket limit of the token in
# scope, only when it is > 100 (a smaller limit is a search bucket).
glb_ceiling() {
  local v
  _GLB_CEIL=
  v=${GH_HOURLY_CEILING:-}
  case "$v" in ''|*[!0-9]*) v= ;; esac
  if [ -z "$v" ] || [ "$((10#$v))" -le 0 ]; then
    _glb_row lib.gh-budget.gh_hourly_ceiling v
    case "$v" in ''|*[!0-9]*) v= ;; esac
    [ -n "$v" ] && [ "$((10#$v))" -le 0 ] && v=
  fi
  if [ -z "$v" ] && command -v _gh_quota_read >/dev/null 2>&1; then
    _gh_quota_read
    case "${_GHQ_LIM:-}" in ''|*[!0-9]*) ;; *) [ "$_GHQ_LIM" -gt 100 ] && v=$_GHQ_LIM ;; esac
  fi
  [ -n "$v" ] && _GLB_CEIL=$((10#$v))
  return 0
}

# glb_essential <lane> — rc 0 when this read may use the reserve.
glb_essential() {
  local v
  [ "${GH_REST_ESSENTIAL:-0}" = 1 ] && return 0
  _glb_row "gh.lane_budget.${1:-}.essential" v || return 1
  [ "$v" = 1 ] || [ "$v" = true ]
}

# glb_count <counted> <resource> <path-class> [hour] — called by
# gh_ledger_append for every ledger row. One line per CHARGED, non-GraphQL call
# of a known lane. No subprocess on this path: a bash append only. Returns 0.
glb_count() {
  local lane root hour
  [ "${1:-}" = 1 ] || return 0
  [ "${2:-}" = graphql ] && return 0
  [ "${3:-}" = graphql ] && return 0
  if [ -n "${GH_REST_LANE:-}" ]; then lane=$GH_REST_LANE
  elif [ -n "${LANE_GATE_RUN:-}" ]; then lane=${LANE_GATE_RUN%%/*}
  else return 0; fi
  [ -n "$lane" ] || return 0
  root=${HARNESS:-${H:-}}
  [ -n "$root" ] || return 0
  hour=${GH_LANE_BUDGET_HOUR:-${4:-}}
  [ -n "$hour" ] || { _glb_hour; hour=$_GLB_HOUR; }
  [ -n "$hour" ] || return 0
  printf '%s\n' "$lane" 2>/dev/null >> "$root/state/gh-rest-ledger/lanes/$hour.tsv" && return 0
  mkdir -p "$root/state/gh-rest-ledger/lanes" 2>/dev/null || return 0
  printf '%s\n' "$lane" 2>/dev/null >> "$root/state/gh-rest-ledger/lanes/$hour.tsv"
  return 0
}

# _glb_spend <lane> <hour> — the lane's spend this hour into _GLB_SPEND.
# = max(fleet, pushed) + unpushed local lines when fleet.tsv is this hour's;
# = all local lines otherwise.
_glb_spend() {
  local d files=()
  d="$_GLB_ROOT/state/gh-lane-budget"
  _GLB_SPEND=0
  [ -f "$_GLB_ROOT/state/gh-rest-ledger/lanes/$2.tsv" ] && files+=("$_GLB_ROOT/state/gh-rest-ledger/lanes/$2.tsv")
  [ -f "$d/fleet.tsv" ] && files+=("$d/fleet.tsv")
  [ -f "$d/../gh-lane-budget.sent" ] && files+=("$d/../gh-lane-budget.sent")
  [ "${#files[@]}" -gt 0 ] || return 0
  _GLB_SPEND=$(awk -F'\t' -v l="$1" -v h="$2" '
    FNR == 1 { k = (FILENAME ~ /\/fleet\.tsv$/) ? "f" : (FILENAME ~ /\.sent$/) ? "s" : "l" }
    k == "l" { if ($0 == l) loc++; next }
    k == "f" { if ($1 == "#hour") { fresh = ($2 == h) } else if ($1 == h && $2 == l && $3 ~ /^[0-9]+$/) fleet = $3 + 0; next }
    k == "s" { if ($1 == h && $2 == l && $3 ~ /^[0-9]+$/) sent = $3 + 0 }
    END {
      if (!fresh) { print loc + 0; exit }
      un = loc - sent; if (un < 0) un = 0
      base = (fleet > sent) ? fleet : sent
      print base + un
    }' ${files[@]+"${files[@]}"} 2>/dev/null)
  case "$_GLB_SPEND" in ''|*[!0-9]*) _GLB_SPEND=0 ;; esac
  return 0
}

# _glb_pgid — this process group (the lane's tick and its subshells), no fork on Linux.
_glb_pgid() {
  local pg
  if [ -r "/proc/${BASHPID:-$$}/stat" ] && read -r _ _ _ _ pg _ < "/proc/${BASHPID:-$$}/stat" 2>/dev/null \
     && [[ "$pg" =~ ^[0-9]+$ ]]; then printf '%s' "$pg"; return 0; fi
  pg=$(ps -o pgid= -p "$$" 2>/dev/null | tr -dc '0-9')
  printf '%s' "${pg:-$$}"
}

# _glb_refuse <lane> <spend> <cap> — the refusal branch: the reason, the tick
# counter +1, and the stderr line with the running count read back.
_glb_refuse() {
  local d f n=0
  _GH_GATE_REASON='lane-budget'
  d="$_GLB_ROOT/state/gh-lane-budget/deferred"
  # The process group, read once per process (no subshell per refusal).
  if [ "${_GLB_PGID_PID:-}" != "${BASHPID:-$$}" ]; then _GLB_PGID=$(_glb_pgid); _GLB_PGID_PID=${BASHPID:-$$}; fi
  f="$d/$1.$_GLB_PGID"
  [ -r "$f" ] && read -r n < "$f" 2>/dev/null
  case "$n" in ''|*[!0-9]*) n=0 ;; esac
  n=$((n + 1))
  { [ -d "$d" ] || mkdir -p "$d" 2>/dev/null; } && printf '%s\n' "$n" > "$f" 2>/dev/null
  printf 'gh-budget: deferred %s non-essential reads (lane %s at %s/%s)\n' "$n" "$1" "$2" "$3" >&2
  return 1
}

# glb_gate <method> — rc 0 PROCEED, rc 1 REFUSE (sets _GH_GATE_REASON=lane-budget).
glb_gate() {
  local lane share reserve cap floor_used used
  case "${1:-}" in GET|HEAD) ;; *) return 0 ;; esac
  _glb_ids
  lane=$_GLB_LANE
  [ -n "$lane" ] || return 0
  [ -n "$_GLB_ROOT" ] || return 0
  glb_on || return 0
  glb_essential "$lane" && return 0
  glb_ceiling
  [ -n "$_GLB_CEIL" ] || return 0
  _glb_int "gh.lane_budget.$lane.share_pct" "$_GLB_SHARE_DEFAULT" 100 share
  cap=$(( _GLB_CEIL * share / 100 ))
  _glb_hour
  [ -n "$_GLB_HOUR" ] || return 0
  # A lane refused on its cap stays refused for the hour: no further file read.
  if [ "${_GLB_MEMO:-}" = "$_GLB_HOUR|$lane|$cap" ]; then
    _glb_refuse "$lane" "$_GLB_MEMO_SPEND" "$cap"; return 1
  fi
  _glb_spend "$lane" "$_GLB_HOUR"
  if [ "$_GLB_SPEND" -ge "$cap" ]; then
    _GLB_MEMO="$_GLB_HOUR|$lane|$cap"; _GLB_MEMO_SPEND=$_GLB_SPEND
    _glb_refuse "$lane" "$_GLB_SPEND" "$cap"; return 1
  fi
  # The reserve: judged on the live reading of the bucket this call spends.
  _glb_int gh.lane_budget.reserve_pct "$_GLB_RESERVE_DEFAULT" 100 reserve
  command -v _gh_quota_read >/dev/null 2>&1 || return 0
  _gh_quota_read
  # Unknown never gates: no reading, no limit, no reset, or a reset that passed.
  [[ "${_GHQ_REM:-}" =~ ^[0-9]+$ && "${_GHQ_LIM:-}" =~ ^[0-9]+$ && "${_GHQ_RESET:-}" =~ ^[0-9]+$ ]] || return 0
  [ "${_GHQ_STALE:-0}" = 0 ] || return 0
  [ "$_GHQ_LIM" -gt 100 ] || return 0
  used=$(( _GHQ_LIM - _GHQ_REM ))
  floor_used=$(( _GLB_CEIL * (100 - reserve) / 100 ))
  if [ "$used" -ge "$floor_used" ]; then
    _glb_refuse "$lane" "$_GLB_SPEND" "$cap"; return 1
  fi
  return 0
}

# gh_lane_budget_summary [lane] — print this tick's refusal total once, then
# forget it. A tick with no refusal prints nothing.
gh_lane_budget_summary() {
  local lane f n=
  lane=${1:-$(glb_lane)}
  [ -n "$lane" ] && [ -n "$(_glb_root)" ] || return 0
  f="$(_glb_root)/state/gh-lane-budget/deferred/$lane.$(_glb_pgid)"
  [ -r "$f" ] || return 0
  read -r n < "$f" 2>/dev/null
  rm -f "$f" 2>/dev/null
  case "$n" in ''|*[!0-9]*|0) return 0 ;; esac
  _glb_hour
  printf 'gh-budget: deferred %s non-essential reads (lane %s, hour %s)\n' "$n" "$lane" "$_GLB_HOUR"
  return 0
}

_glb_log() {
  local root
  root=$(_glb_root)
  [ -n "$root" ] || return 0
  mkdir -p "$root/logs" 2>/dev/null
  printf '%s [%s] gh-lane-budget: %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "${GLB_BOX:-?}" "$1" >> "$root/logs/gh-ledger-push.log" 2>/dev/null
  return 0
}

# glb_push <box> — called by bin/gh-ledger-push.sh under its flock with
# bin/jobs-client.sh loaded. Returns 0 always: the gh_ledger push never depends
# on it.
#   1. drop local hour files and deferred counters older than local_keep_h (mtime)
#   2. POST the per-(hour, lane) deltas against gh-lane-budget.sent, in chunks of
#      max_rows; .sent advances only when EVERY chunk got a 2xx (a lost 2xx
#      re-sends once: stricter, never looser)
#   3. GET this hour's fleet spend into fleet.tsv
glb_push() {
  local root d sp sent sin keep max work n chunk f ok=1 body
  GLB_BOX=${1:-}
  root=$(_glb_root)
  [ -n "$root" ] && [ -n "$GLB_BOX" ] || return 0
  d="$root/state/gh-lane-budget"; sent="$root/state/gh-lane-budget.sent"
  sp="$root/state/gh-rest-ledger/lanes"
  [ -d "$sp" ] || [ -d "$d" ] || return 0
  command -v _jobs_req >/dev/null 2>&1 || { _glb_log "jobs client not loaded; nothing pushed"; return 0; }
  _glb_int gh.lane_budget.local_keep_h "$_GLB_KEEP_H_DEFAULT" 8760 keep
  [ "$keep" -ge 2 ] || keep=2
  _glb_int gh.lane_budget.max_rows "$_GLB_MAX_ROWS_DEFAULT" 2000 max
  [ "$max" -ge 1 ] || max=$_GLB_MAX_ROWS_DEFAULT
  [ -d "$sp" ] && find "$sp" -maxdepth 1 -type f -name '????-??-??T??.tsv' \
    -mmin "+$((keep * 60))" -delete 2>/dev/null
  [ -d "$d/deferred" ] && find "$d/deferred" -maxdepth 1 -type f \
    -mmin "+$((keep * 60))" -delete 2>/dev/null
  work=$(mktemp -d "${TMPDIR:-/tmp}/glb-push.XXXXXX") || { _glb_log "mktemp failed"; return 0; }
  # counts.tsv: hour lane count, for every hour file on disk now.
  : > "$work/counts.tsv"
  for f in "$sp"/????-??-??T??.tsv; do
    [ -f "$f" ] || continue
    awk -v h="$(basename "$f" .tsv)" 'NF { c[$0]++ } END { for (l in c) printf "%s\t%s\t%d\n", h, l, c[l] }' "$f" >> "$work/counts.tsv" 2>/dev/null
  done
  # deltas.tsv: hour lane delta (> 0), split so no row passes the route's calls max.
  sin=/dev/null; [ -f "$sent" ] && sin=$sent
  awk -F'\t' -v mx="$_GLB_ROW_CALLS_MAX" '
    FILENAME == ARGV[1] { s[$1 "\t" $2] = $3 + 0; next }
    { dl = $3 - s[$1 "\t" $2]; while (dl > 0) { p = (dl > mx) ? mx : dl; printf "%s\t%s\t%d\n", $1, $2, p; dl -= p } }
  ' "$sin" "$work/counts.tsv" > "$work/deltas.tsv" 2>/dev/null
  n=$(grep -c . "$work/deltas.tsv" 2>/dev/null); n=${n:-0}
  if [ "$n" -gt 0 ]; then
    split -l "$max" "$work/deltas.tsv" "$work/chunk." 2>/dev/null
    for chunk in "$work"/chunk.*; do
      [ -s "$chunk" ] || continue
      body=$(jq -R -s -c --arg box "$GLB_BOX" '{box: $box, rows: [split("\n")[] | select(length > 0) | split("\t")
        | {hour: .[0], lane: .[1], calls: (.[2] | tonumber)}]}' "$chunk" 2>/dev/null) || { ok=0; break; }
      _jobs_req POST /api/gh-lane-budget/spend "$body" > /dev/null || { ok=0; break; }
    done
    if [ "$ok" = 1 ]; then
      cp "$work/counts.tsv" "$sent.tmp.$$" 2>/dev/null && mv -f "$sent.tmp.$$" "$sent"
      _glb_log "pushed $n lane-hour delta row(s)"
    else
      _glb_log "push FAILED (http=${JOBS_HTTP:-}); $n delta row(s) still owed, .sent unchanged"
    fi
  fi
  # 3. The fleet view of this hour.
  _glb_hour
  if body=$(_jobs_req GET "/api/gh-lane-budget?hour=$_GLB_HOUR") \
     && jq -r --arg h "$_GLB_HOUR" 'if (.lanes | type) == "array" then ("#hour\t" + $h), (.lanes[] | "\($h)\t\(.lane)\t\(.calls)") else error("shape") end' \
        <<<"$body" > "$work/fleet.tsv" 2>/dev/null; then
    mkdir -p "$d" 2>/dev/null; mv -f "$work/fleet.tsv" "$d/fleet.tsv" 2>/dev/null
  else
    _glb_log "fleet read FAILED (http=${JOBS_HTTP:-}); fleet.tsv kept"
  fi
  rm -rf "$work"
  return 0
}
