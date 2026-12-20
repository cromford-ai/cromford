#!/bin/bash
# bin/lib/mc-prequeue.d/driver-size.sh — A DRIVER-SIZE PARK NAMES THE COUNT AND
# THE ROW (BH-11816). Sourced by bin/lib/mc-prequeue.sh's hook loop, never
# executed; no side effect at source time.
#
# WHY. tests/br-split-layout.bh-5241-test.sh (B3a, B3b) and
# tests/br-driver-unjoin.bh-8626-test.sh (U2) fail when bin/blocked-resolver.sh
# grows past a row of tests/br/driver-ceiling.tsv. A head that adds driver
# lines can pass alone and fail once it is merged onto a main that also grew.
# The prequeue-red park then names only the suites, and the fix round has to
# find the count and the cap again by itself.
#
# THE RULE (no knob: two suite names, no limit). The conductor's red arm calls
# pq_driver_size_note after the BH-11379 main-red split, with the FINAL parked
# suite list. When EVERY suite in it is one of the two driver-size suites, the
# hook reads the driver and the ceiling file from the tree the gate tested:
# `git merge-tree --write-tree <main> <head>` in the local clone (label
# `on the merged tree`), else the head commit (label `at head <h8>`). Local
# objects only: no fetch, no git lock, no network. When the driver is over a
# row, it sets PQ_SIZE_NOTE:
#   driver size: bin/blocked-resolver.sh is N lines <label>, over the lines row
#   L of tests/br/driver-ceiling.tsv by K[, and defines F br_* functions, over
#   the br_fns row B]
# ("under the lines row L" when only br_fns is over). The text holds no tab,
# no newline, no ` on main ` and no `(`, so every reader of the park reason
# (br_prequeue_brief, pq_rerun_quarantined, the BH-11225 parser) still reads
# the suites and the sha. One PREQUEUE_SIZE_NOTE mc_log line per call that
# matched the suites. rc 1 and no note on every other path: the park itself
# never depends on this hook.
#
#   pq_driver_size_note <slug> <head> <main> <suites>

pq_driver_size_note() {
  local slug="${1:-}" head="${2:-}" main="${3:-}" suites="${4:-}" s n=0 c tree label kind
  local drv ceil lines fns rl rb out rc
  PQ_SIZE_NOTE=""
  for s in $(tr ',' ' ' <<<"$suites"); do
    case "$s" in
      tests/br-split-layout.bh-5241-test.sh|tests/br-driver-unjoin.bh-8626-test.sh) n=$((n + 1)) ;;
      *) return 1 ;;
    esac
  done
  [ "$n" -gt 0 ] || return 1
  if ! command -v _pq_rc_clone >/dev/null 2>&1 || ! c=$(_pq_rc_clone "$slug"); then
    mc_log "PREQUEUE_SIZE_NOTE $slug ${head:0:12} skipped (no clone)" 2>/dev/null; return 1
  fi
  local -a g=(env GIT_TERMINAL_PROMPT=0 git -c credential.helper= -C "$c")
  if [ -z "$head" ] || ! "${g[@]}" cat-file -e "$head^{commit}" 2>/dev/null; then
    mc_log "PREQUEUE_SIZE_NOTE $slug ${head:0:12} skipped (head not in the clone)" 2>/dev/null; return 1
  fi
  tree="$head"; label="at head ${head:0:8}"; kind=head
  if [ -n "$main" ] && "${g[@]}" cat-file -e "$main^{commit}" 2>/dev/null; then
    rc=0; out=$("${g[@]}" merge-tree --write-tree "$main" "$head" 2>/dev/null) || rc=$?
    [ "$rc" = 0 ] && { tree=$(head -n1 <<<"$out"); label="on the merged tree"; kind=merged; }
  fi
  drv=0; "${g[@]}" cat-file -e "$tree:bin/blocked-resolver.sh" 2>/dev/null && drv=1
  ceil=$("${g[@]}" show "$tree:tests/br/driver-ceiling.tsv" 2>/dev/null) || ceil=""
  rl=$(awk -F'\t' '$1=="lines"{print $2; exit}' <<<"$ceil")
  rb=$(awk -F'\t' '$1=="br_fns"{print $2; exit}' <<<"$ceil")
  if [ "$drv" != 1 ] || ! [[ "$rl" =~ ^[0-9]+$ ]] || ! [[ "$rb" =~ ^[0-9]+$ ]]; then
    mc_log "PREQUEUE_SIZE_NOTE $slug ${head:0:12} skipped (no driver or no ceiling row)" 2>/dev/null; return 1
  fi
  # The suites' own measures: wc -l (B3a, U2) and column-0 `br_*() {` (B3b).
  lines=$("${g[@]}" show "$tree:bin/blocked-resolver.sh" 2>/dev/null | wc -l | tr -d ' ')
  fns=$("${g[@]}" show "$tree:bin/blocked-resolver.sh" 2>/dev/null | grep -cE '^br_[A-Za-z0-9_]*[(][)] [{]')
  [[ "$lines" =~ ^[0-9]+$ ]] || lines=0; [[ "$fns" =~ ^[0-9]+$ ]] || fns=0
  if [ "$lines" -le "$rl" ] && [ "$fns" -le "$rb" ]; then
    mc_log "PREQUEUE_SIZE_NOTE $slug ${head:0:12} skipped (driver $lines lines, row $rl: not over)" 2>/dev/null; return 1
  fi
  if [ "$lines" -gt "$rl" ]; then
    PQ_SIZE_NOTE="driver size: bin/blocked-resolver.sh is $lines lines $label, over the lines row $rl of tests/br/driver-ceiling.tsv by $((lines - rl))"
  else
    PQ_SIZE_NOTE="driver size: bin/blocked-resolver.sh is $lines lines $label, under the lines row $rl of tests/br/driver-ceiling.tsv"
  fi
  [ "$fns" -gt "$rb" ] && PQ_SIZE_NOTE="$PQ_SIZE_NOTE, and defines $fns br_* functions, over the br_fns row $rb"
  mc_log "PREQUEUE_SIZE_NOTE $slug ${head:0:12} lines=$lines row=$rl br_fns=$fns row=$rb tree=$kind" 2>/dev/null
  return 0
}
