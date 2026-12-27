#!/bin/bash
# bin/lib/hub-load-scan.sh — the R1 scan of the hub-load ratchet (BH-11803), for
# the pre-push gate. A sourceable lib (hls_list, hls_scan, hls_check) with a CLI
# main guard.
#
#   bin/lib/hub-load-scan.sh [repo]
#     repo   the checkout (default: the current directory). Reads
#            <repo>/catalog/suite-hubs.txt and
#            <repo>/tests/fixtures/suite-hub-allowlist.txt.
#
#   rc 0  every suite that runs or sources a hub is excused or listed
#   rc 1  a new hub loader: the R1 hint line, then one
#         `ratchet: NEW <suite>: <line>` line per new hub loader (stdout)
#   rc 2  the hub list or the allowlist cannot be read
#   A listed suite that loads no hub now is a NOTE on stderr, never a failure.
#
# WHY A COPY. tests/suite-hub-load-ratchet.bh-11460-test.sh runs in 220 s on a
# 2-CPU box; its R1 scan alone runs in under 1 s, and the other cases test the
# scan, not the branch. So the pre-push set (catalog/prepush-fast-lints.d/) runs
# this file, and the ratchet suite keeps its own copy. The functions and the two
# regexes are that suite's shl_* code with the prefix renamed shl_ -> hls_ and
# SHL_ -> HLS_; tests/prepush-rounds.bh-11803-test.sh C0 pins them equal. Change
# both copies together.

# The read and run verbs, copied from bin/test-impact.sh (via the ratchet suite).
HLS_READ_RE='(^|[^A-Za-z0-9_.-])(grep|egrep|fgrep|rg|sed|awk|gawk|mawk|diff|cmp|cat|wc|jq|head|tail|sort|comm|cut|md5sum|sha1sum|sha256sum|shasum)([ \t]|$)|open[(]'
HLS_RUN_RE='(^|[^A-Za-z0-9_.-])(source|bash|sh|exec|cp|install|ln|chmod|python|python3)[ \t]|^[ \t]*[.][ \t]|>[ \t]*"?[$]'

# hls_list <file> — its lines, comments and blank lines dropped.
hls_list() { sed -e 's/[[:space:]]*$//' "$1" | grep -vE '^[[:space:]]*(#|$)'; }

# hls_scan <tree> <hubs-file> — `<suite>\t<line>` for the first hub-loading
# line of every suite under <tree>/tests that is not excused, sorted.
hls_scan() {
  local tree="$1" hubs="$2" re
  # bin/a.sh bin/b.sh -> (bin/a\.sh|bin/b\.sh)
  re=$(hls_list "$hubs" | sed 's/[.]/[.]/g' | paste -sd'|' -)
  [ -n "$re" ] || return 1
  ( cd "$tree" && find tests -maxdepth 1 -name '*.sh' -type f; cd "$tree" && find tests/mc -maxdepth 1 -name '*.sh' -type f 2>/dev/null ) \
    | LC_ALL=C sort | ( cd "$tree" && xargs -r awk -v HUB="(^|[/\"' =(])($re)([^A-Za-z0-9_.-]|\$)" -v RR="$HLS_READ_RE" -v XR="$HLS_RUN_RE" '
      function flush() { if (cur != "" && hit != "" && !excused) print cur "\t" hit }
      FNR == 1 { flush(); cur = FILENAME; hit = ""; excused = 0 }
      /^[ \t]*#[ \t]*hub-load:/ {
        r = $0; sub(/^[ \t]*#[ \t]*hub-load:[ \t]*/, "", r); sub(/[ \t]+$/, "", r)
        if (length(r) >= 3) excused = 1
        next }
      /^[ \t]*#/ { next }
      hit == "" && $0 ~ HUB && !($0 ~ RR && $0 !~ XR) { h = $0; sub(/^[ \t]+/, "", h); hit = h }
      END { flush() }' ) | LC_ALL=C sort
}

# hls_check <tree> <hubs-file> <allowlist> — rc 0 when every loader is listed.
hls_check() {
  local tree="$1" hubs="$2" list="$3" scan files listed p rc=0
  scan=$(hls_scan "$tree" "$hubs") || { echo "ratchet: the hub list $hubs is empty or unreadable"; return 1; }
  files=$(printf '%s\n' "$scan" | cut -f1 | grep . | LC_ALL=C sort -u)
  listed=$(hls_list "$list" | LC_ALL=C sort -u)
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    grep -qxF -- "$p" <<<"$listed" && continue
    printf 'ratchet: NEW %s: %s\n' "$p" "$(printf '%s\n' "$scan" | awk -F'\t' -v p="$p" '$1 == p { print $2; exit }')"
    rc=1
  done <<<"$files"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    grep -qxF -- "$p" <<<"$files" || printf 'ratchet: %s loads no hub now; remove its line\n' "$p"
  done <<<"$listed"
  return "$rc"
}

# hls_fast_check <tree> <hubs-file> <allowlist> — the output and rc of
# hls_check, from one awk pass. hls_check runs one grep per scanned suite: 23 s
# over the 2,318 rows of this repo on 2026-12-15, against 0.8 s for the scan.
# The CLI uses this one; tests/prepush-rounds.bh-11803-test.sh C0 pins the two
# equal on scratch trees.
hls_fast_check() {
  local tree="$1" hubs="$2" list="$3" scan
  scan=$(hls_scan "$tree" "$hubs") || { echo "ratchet: the hub list $hubs is empty or unreadable"; return 1; }
  LC_ALL=C awk -F'\t' '
    FILENAME == ARGV[1] { if (!($0 in listed)) { listed[$0] = 1; lorder[++nl] = $0 }; next }
    $0 != "" && !($1 in seen) { seen[$1] = 1; first[$1] = $2; order[++nf] = $1 }
    END {
      # The scan rows are LC_ALL=C sorted with one row per suite, and a tab sorts
      # before every path character, so this is the sort -u order of hls_check.
      rc = 0
      for (i = 1; i <= nf; i++) if (!(order[i] in listed)) { printf "ratchet: NEW %s: %s\n", order[i], first[order[i]]; rc = 1 }
      for (i = 1; i <= nl; i++) if (!(lorder[i] in seen)) printf "ratchet: %s loads no hub now; remove its line\n", lorder[i]
      exit rc
    }' <(hls_list "$list" | LC_ALL=C sort -u) <(printf '%s\n' "$scan")
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  # No pipefail: hls_scan's `find tests/mc` fails in a tree with no tests/mc/,
  # and under pipefail that reads as an unreadable hub list. The ratchet suite
  # never sees it (this repo has tests/mc/). The scan's rc is its last stage.
  set -u
  [ $# -le 1 ] || { echo "usage: hub-load-scan.sh [repo]" >&2; exit 2; }
  case "${1:-}" in -*) echo "usage: hub-load-scan.sh [repo]" >&2; exit 2 ;; esac
  tree="${1:-.}"
  hubs="$tree/catalog/suite-hubs.txt" allow="$tree/tests/fixtures/suite-hub-allowlist.txt"
  for f in "$hubs" "$allow"; do
    [ -r "$f" ] || { echo "hub-load-scan: cannot read $f" >&2; exit 2; }
  done
  out=$(hls_fast_check "$tree" "$hubs" "$allow"); rc=$?
  grep 'loads no hub now' <<<"$out" | sed 's/^/NOTE: /' >&2
  if grep -q '^ratchet: the hub' <<<"$out"; then
    grep '^ratchet: the hub' <<<"$out" >&2; exit 2
  fi
  if [ "$rc" != 0 ]; then
    echo "hub-load-scan: a new suite runs or sources a hub script. Source the bin/lib/<x>.sh file it tests (rule D74), or add one '# hub-load: <reason>' line:"
    grep '^ratchet: NEW' <<<"$out"
    exit 1
  fi
  echo "hub-load-scan: 0 new hub loaders (tests/suite-hub-load-ratchet.bh-11460-test.sh R1)" >&2
  exit 0
fi
