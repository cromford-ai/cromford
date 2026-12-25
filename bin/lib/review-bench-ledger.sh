# owner: BH-10210.4
# shellcheck shell=bash
# bin/lib/review-bench-ledger.sh — the review-bench cell ledger seam (BH-10223, BH-10210.0).
#
# One box-local file per cell fingerprint at $RB_STATE/review-bench/cells/<fp>.json.
# It is the dedup before the spend: a cell with the same fingerprint inside
# REVIEW_BENCH_REUSE_DAYS is reused, not bought again. bin/review-bench.sh
# stores a billed call with no verdict as a terminal null cell, so it is not
# bought again either.
# Retention (BH-10224): the first get or put of a process prunes the cells
# older than the reuse window (they can never be reused). It prints the count
# first, then deletes. Window 0 means "never reuse", not "delete all": no prune.
# Sourced; functions only.

# The root is RB_STATE, else $HARNESS/state (or $H/state). No root at all is a
# refusal: get and put return 1, and nothing is written.
_rb_ledger_dir() {
  local st="${RB_STATE:-}" h="${HARNESS:-${H:-}}"
  [ -n "$st" ] || { [ -n "$h" ] && st="$h/state"; }
  [ -n "$st" ] || return 1
  printf '%s/review-bench/cells' "$st"
}

# _rb_ledger_days — the reuse window in days: REVIEW_BENCH_REUSE_DAYS (knob,
# lane review-bench; 30 is the documented fallback, also for a non-integer).
_rb_ledger_days() {
  local days="${REVIEW_BENCH_REUSE_DAYS:-30}"
  case "$days" in ''|*[!0-9]*) days=30 ;; esac
  printf '%s' "$days"
}

# _rb_ledger_prune <dir> — deletes the cell files older than the window. The
# count line goes to stderr (rb_ledger_get's stdout is the cell). The first
# get runs inside $(...), where _RB_PRUNED does not reach the caller, so a
# later call finds 0 files and prints nothing. Never fails the caller.
_rb_ledger_prune() {
  local d="$1" days n
  [ -n "${_RB_PRUNED:-}" ] && return 0
  _RB_PRUNED=1
  days=$(_rb_ledger_days)
  [ "$days" -gt 0 ] && [ -d "$d" ] || return 0
  n=$(find "$d" -maxdepth 1 -type f -name '*.json' -mmin +$(( days * 1440 )) 2>/dev/null | wc -l)
  [ "${n:-0}" -gt 0 ] || return 0
  echo "review-bench: ledger prune: $n cell(s) older than $days day(s)" >&2
  find "$d" -maxdepth 1 -type f -name '*.json' -mmin +$(( days * 1440 )) -delete 2>/dev/null
  return 0
}

# rb_ledger_get <fp> — prints the cell and returns 0 when the file exists,
# parses, and is younger than REVIEW_BENCH_REUSE_DAYS days (knob, lane
# review-bench; 30 is the documented fallback). 0 days = never reuse. Else 1.
rb_ledger_get() {
  local d f days age
  d=$(_rb_ledger_dir) || return 1
  _rb_ledger_prune "$d"
  f="$d/${1:-none}.json"
  [ -n "${1:-}" ] && [ -f "$f" ] || return 1
  days=$(_rb_ledger_days)
  age=$(( $(date +%s) - $(stat -c %Y "$f" 2>/dev/null || echo 0) ))
  [ "$age" -lt $(( days * 86400 )) ] || return 1
  jq -ce . "$f" 2>/dev/null || return 1
}

# rb_ledger_put <fp> <cell-json-file> — stores the cell (tmp + mv). rc 1 on a
# bad fingerprint, an unreadable cell or a failed write.
rb_ledger_put() {
  local d tmp
  case "${1:-}" in ''|*/*|.*) return 1 ;; esac
  jq -e . "${2:-/nonexistent}" >/dev/null 2>&1 || return 1
  d=$(_rb_ledger_dir) || return 1
  _rb_ledger_prune "$d"
  mkdir -p "$d" || return 1
  tmp=$(mktemp "$d/.$1.XXXXXX") || return 1
  cp "$2" "$tmp" && mv -f "$tmp" "$d/$1.json" || { rm -f "$tmp"; return 1; }
}
