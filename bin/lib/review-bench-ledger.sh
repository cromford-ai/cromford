# owner: BH-10210.4
# shellcheck shell=bash
# bin/lib/review-bench-ledger.sh — the review-bench cell ledger seam (BH-10223, BH-10210.0).
#
# MINIMAL WORKING LEDGER: one box-local file per cell fingerprint at
# $RB_STATE/review-bench/cells/<fp>.json. It is the dedup before the spend: a
# cell with the same fingerprint inside REVIEW_BENCH_REUSE_DAYS is reused, not
# bought again. BH-10210.4 replaces the body and keeps the signatures.
# Sourced; functions only.

# The root is RB_STATE, else $HARNESS/state (or $H/state). No root at all is a
# refusal: get and put return 1, and nothing is written.
_rb_ledger_dir() {
  local st="${RB_STATE:-}" h="${HARNESS:-${H:-}}"
  [ -n "$st" ] || { [ -n "$h" ] && st="$h/state"; }
  [ -n "$st" ] || return 1
  printf '%s/review-bench/cells' "$st"
}

# rb_ledger_get <fp> — prints the cell and returns 0 when the file exists,
# parses, and is younger than REVIEW_BENCH_REUSE_DAYS days (knob, lane
# review-bench; 30 is the documented fallback). 0 days = never reuse. Else 1.
rb_ledger_get() {
  local d f days age
  d=$(_rb_ledger_dir) || return 1
  f="$d/${1:-none}.json"
  [ -n "${1:-}" ] && [ -f "$f" ] || return 1
  days="${REVIEW_BENCH_REUSE_DAYS:-30}"
  case "$days" in ''|*[!0-9]*) days=30 ;; esac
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
  mkdir -p "$d" || return 1
  tmp=$(mktemp "$d/.$1.XXXXXX") || return 1
  cp "$2" "$tmp" && mv -f "$tmp" "$d/$1.json" || { rm -f "$tmp"; return 1; }
}
