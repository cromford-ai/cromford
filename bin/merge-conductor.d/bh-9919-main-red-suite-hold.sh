# shellcheck shell=bash
# bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh - A SUITE RED ON MAIN
# HOLDS THE ENQUEUE OF EVERY PR WHOSE BATCH WOULD SELECT IT (BH-9919, cause
# `main-red` of #9410). Sourced by bin/merge-conductor.sh (the BH-7453
# fragment block), after bin/lib/mc-prequeue.sh. It only defines functions;
# pq_gate_after (below) is the gate's hook.
#
# WHY. The main-red freeze reads only flags/$MAIN_RED, set when main's CI is
# red as a whole. The hub's hourly prime (bin/selection-gate-prime.sh) finds
# single suites red on the main tip, and nothing read that: a PR whose
# pre-queue verdict was reused from an older main went into a batch that
# selected the red suite, and the batch went red. With Mergify the conductor's
# enqueue is what puts a PR in a batch, so this gate holds the enqueue.
#
# THE CALL SITE is pq_gate's after hook (bin/lib/mc-prequeue.sh): this file
# defines pq_gate_after, not an edit of bin/merge-conductor.sh (comment
# 7122644808: that driver is BH-9438's), and never redefines pq_gate (a
# fragment must not shadow a driver function, BH-7453). The gate asks the hook
# once after its verdict and keeps its own rc. Only when the verdict is
# `proceed`, and the conductor globals SLUG and HEAD are the gate's arguments 1
# and 4, it asks mc_mrs_hold; a hold sets PQ_VERDICT=hold and PQ_WHY
# `main-red-suite: <MC_MRS_WHY>` and echoes `hold`. Both callers already handle
# hold: pr_worker's READY arm (ready-why prequeue-pending, the row stays READY,
# no gh write, no budget) and ec_requeue_gate (EC_PQ_WORD=wait: an ejected head
# is not requeued into a batch that selects the red suite).
#
# mc_mrs_hold - with P KEY HEAD SLUG NUM URL RAWLBL PQ_MAIN PQ_PATH in scope.
# rc 0 = HELD (MC_MRS_WHY says why), rc 1 = go on. Cheapest first:
#   1 knob MC_MAIN_RED_SUITE_HOLD 0, no pq_gate in this shell, a slug that is
#     not HARNESS_REPO (the prime and the impact map are the harness repo's),
#     or PQ_MAIN not 40 hex: go on, nothing read.
#   2 R, the suites red on main: files under state/selection-gate/baseline/
#     <sha>/ that read `red` (name with / as _, mapped back), plus prime.tsv
#     rows `<sha> TAB <suite> TAB red`. <sha> is PQ_MAIN when it has a dir or a
#     row; else the newest sha whose .primed is younger than
#     MC_MAIN_RED_SUITE_WINDOW_S (0 = PQ_MAIN only). Only
#     ^tests/(mc/)?[A-Za-z0-9._-]+\.sh$ counts. R empty: go on. Local files,
#     no network.
#   3 A suite the head's pre-queue verdict ran green on PQ_MAIN (the PQ_PATH
#     entry `green ... <suites>`) leaves R. R empty: go on.
#   4 main_red_exempt (the fix-main-red label, or a tests-only diff): go on,
#     one MAIN_RED_SUITE_EXEMPT line per (PR, head, main).
#   5 The reach: mc_pr_files -> bim_reach (bin/test-impact.sh select in batch
#     mode, always-suites included) on the impact map, built once per tick by
#     pq_ir_map. `*` reaches every suite. A file list or a map that cannot be
#     read: go on, one MAIN_RED_SUITE_UNREAD line per (PR, head, main). A
#     missing proof never holds.
#   6 Hit = R and the reach. Empty: go on. Else HELD: MC_MRS_WHY set, one
#     MAIN_RED_SUITE_HOLD line per (PR, head, main), and
#     one MAIN_RED_SUITE_QUEUE_HELD line per (repo, main).
# Every mark carries the main, so a new main asks again; a later prime that
# finds the suite green clears it.
#
# Knobs (lane merge-conductor, per project): MC_MAIN_RED_SUITE_HOLD (1 on, 0
# off), MC_MAIN_RED_SUITE_WINDOW_S (seconds, default 7200, the value of
# CI_BATCH_RED_MAINRED_WINDOW_S). Test seam only: MC_MAIN_RED_SUITE_MAP, the
# impact map under HARNESS_TEST_SANDBOX=1.
# Tests: tests/merge-conductor-main-red-suite-hold.bh-9919-test.sh.

# _mc_mrs_knob <ENV> <fallback> - lane.merge-conductor[.<p>].<env>, else the
# env var, else the fallback; not a whole number reads as the fallback.
_mc_mrs_knob() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor "$1" "${P:-}" 2>/dev/null); fi
  [ -n "$v" ] || v="${!1:-}"
  case "$v" in ''|*[!0-9]*) v="$2" ;; esac
  printf '%s' "$v"
}

# _mc_mrs_name <file name> - a baseline file name (/ as _) back to its suite
#   path, or nothing when it is not a suite name.
_mc_mrs_name() {
  local f="$1" s
  case "$f" in
    tests_mc_*) s="tests/mc/${f#tests_mc_}" ;;
    tests_*) s="tests/${f#tests_}" ;;
    *) return 0 ;;
  esac
  [[ "$s" =~ ^tests/(mc/)?[A-Za-z0-9._-]+\.sh$ ]] && printf '%s\n' "$s"
  return 0
}

# _mc_mrs_red <main> - R, the suites red on main (step 2), one a line, sorted.
_mc_mrs_red() {
  local main="$1" root bd tsv sha="" win now d t bt=-1 f s v
  root="${H:-${HARNESS:-}}"; [ -n "$root" ] || return 0
  bd="$root/state/selection-gate/baseline"; tsv="$root/state/selection-gate/prime.tsv"
  if [ -d "$bd/$main" ] || { [ -r "$tsv" ] && grep -q "^$main"$'\t' "$tsv" 2>/dev/null; }; then sha="$main"
  else
    # fallback 7200: settings row lane.merge-conductor[.<project>].mc_main_red_suite_window_s (catalog/lanes.d/merge-conductor.knobs.d/MC_MAIN_RED_SUITE_WINDOW_S.json)
    win=$(_mc_mrs_knob MC_MAIN_RED_SUITE_WINDOW_S 7200)
    if [ "$win" -gt 0 ] && [ -d "$bd" ]; then
      printf -v now '%(%s)T' -1
      for d in "$bd"/*/; do
        d="${d%/}"; [[ "${d##*/}" =~ ^[0-9a-f]{40}$ ]] && [ -f "$d/.primed" ] || continue
        t=$(stat -c %Y "$d/.primed" 2>/dev/null) || continue
        [ $((now - t)) -le "$win" ] && [ "$t" -gt "$bt" ] && { bt="$t"; sha="${d##*/}"; }
      done
    fi
  fi
  [ -n "$sha" ] || return 0
  {
    if [ -d "$bd/$sha" ]; then
      for f in "$bd/$sha"/*; do
        [ -f "$f" ] || continue
        v=""; { read -r v < "$f"; } 2>/dev/null
        [ "$v" = red ] && _mc_mrs_name "${f##*/}"
      done
    fi
    if [ -r "$tsv" ]; then
      while IFS=$'\t' read -r f s v; do
        [ "$f" = "$sha" ] && [ "$v" = red ] && [[ "$s" =~ ^tests/(mc/)?[A-Za-z0-9._-]+\.sh$ ]] && printf '%s\n' "$s"
      done < "$tsv"
    fi
  } | LC_ALL=C sort -u
}

# _mc_mrs_proven <path> <main> - the suites the head's pre-queue verdict ran
#   green on <main> (step 3), one a line. Only an entry for exactly that main.
_mc_mrs_proven() {
  local p="$1" main="$2" st su
  [ -n "$p" ] && [ "${p##*_}" = "$main" ] && [ -r "$p" ] || return 0
  read -r st _ _ su _ < "$p" 2>/dev/null || return 0
  [ "$st" = green ] && [ -n "$su" ] && [ "$su" != - ] && tr ',' '\n' <<<"$su" | sed '/^$/d'
  return 0
}

# _mc_mrs_map - the impact map path, or rc 1 (step 5).
_mc_mrs_map() {
  local root
  if [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [ -n "${MC_MAIN_RED_SUITE_MAP:-}" ]; then
    [ -s "$MC_MAIN_RED_SUITE_MAP" ] || return 1
    printf '%s\n' "$MC_MAIN_RED_SUITE_MAP"; return 0
  fi
  declare -F pq_ir_map >/dev/null && declare -F pq_ir_root >/dev/null || return 1
  root=$(pq_ir_root) || return 1
  pq_ir_map "$root"
}

# _mc_mrs_reach - the head's reach (step 5) on stdout, `*` for a full row;
#   rc 1 when it cannot be read.
_mc_mrs_reach() {
  local files map w rc=0 root
  if ! declare -F bim_reach >/dev/null; then
    root="${H:-${HARNESS:-}}"
    # shellcheck source=bin/lib/mc-batch-impact.sh
    [ -n "$root" ] && [ -r "$root/bin/lib/mc-batch-impact.sh" ] && . "$root/bin/lib/mc-batch-impact.sh"
    declare -F bim_reach >/dev/null || return 1
  fi
  command -v mc_pr_files >/dev/null 2>&1 || return 1
  files=$(mc_pr_files "$SLUG" "$NUM" "$URL" "$HEAD") && [ -n "$files" ] || return 1
  map=$(_mc_mrs_map) || return 1
  w=$(mktemp "${TMPDIR:-/tmp}/mc-mrs.XXXXXX") || return 1
  printf '%s\n' "$files" | sed '/^$/d' > "$w"
  bim_reach "$w" "$map" || rc=1
  rm -f "$w" "$w.full"
  return "$rc"
}

# mc_mrs_hold - rc 0 HELD, rc 1 go on. See the header.
mc_mrs_hold() {
  MC_MRS_WHY=""
  [ -n "${KEY:-}" ] && [ -n "${HEAD:-}" ] && [ -n "${SLUG:-}" ] || return 1
  # fallback 1: settings row lane.merge-conductor[.<project>].mc_main_red_suite_hold (catalog/lanes.d/merge-conductor.knobs.d/MC_MAIN_RED_SUITE_HOLD.json)
  [ "$(_mc_mrs_knob MC_MAIN_RED_SUITE_HOLD 1)" = 0 ] && return 1
  declare -F pq_gate >/dev/null || return 1
  [ "$SLUG" = "${HARNESS_REPO:-}" ] || return 1
  local main="${PQ_MAIN:-}" red proven reach hit m12
  [[ "$main" =~ ^[0-9a-f]{40}$ ]] || return 1
  m12="${main:0:12}"
  red=$(_mc_mrs_red "$main")
  [ -n "$red" ] || return 1
  proven=$(_mc_mrs_proven "${PQ_PATH:-}" "$main")
  [ -n "$proven" ] && red=$(grep -vxF -f <(printf '%s\n' "$proven") <<<"$red")
  [ -n "$red" ] || return 1
  if main_red_exempt "$SLUG" "${NUM:-}" "${URL:-}" "$HEAD" "${RAWLBL:-}"; then
    mc_attempt_has "mrsexempt $KEY $HEAD $main" 2>/dev/null \
      || { mc_attempt_put "mrsexempt $KEY $HEAD $main"
           mc_log "MAIN_RED_SUITE_EXEMPT $KEY ${HEAD:0:12} main=$m12 red=$(paste -sd, - <<<"$red"): labelled ${MC_MAIN_RED_LABEL:-fix-main-red} or a tests-only diff; it goes on"; }
    return 1
  fi
  if ! reach=$(_mc_mrs_reach) || [ -z "$reach" ]; then
    mc_attempt_has "mrsunread $KEY $HEAD $main" 2>/dev/null \
      || { mc_attempt_put "mrsunread $KEY $HEAD $main"
           mc_log "MAIN_RED_SUITE_UNREAD $KEY ${HEAD:0:12} main=$m12: the file list or the impact map could not be read; it goes on"; }
    return 1
  fi
  if [ "$reach" = '*' ]; then hit="$red"
  else hit=$(grep -xF -f <(printf '%s\n' "$reach") <<<"$red"); fi
  [ -n "$hit" ] || return 1
  hit=$(paste -sd, - <<<"$hit")
  MC_MRS_WHY="held: $hit red on main $m12; a batch with this PR would select it. It enqueues when main is green for it or a fix-main-red label is on"
  mc_attempt_has "mrshold $KEY $HEAD $main" 2>/dev/null \
    || { mc_attempt_put "mrshold $KEY $HEAD $main"
         mc_log "MAIN_RED_SUITE_HOLD $KEY ${HEAD:0:12} main=$m12 suites=$hit"; }
  mc_attempt_has "mrsqueue $SLUG $main" 2>/dev/null \
    || { mc_attempt_put "mrsqueue $SLUG $main"
         mc_log "MAIN_RED_SUITE_QUEUE_HELD $SLUG main=$m12 red=$(paste -sd, - <<<"$red"): PRs that select these suites are not enqueued"; }
  return 0
}

# pq_gate_after <slug> <num> <url> <head> <pbase> - the gate's after hook
# (see THE CALL SITE in the header). Always rc 0: the gate keeps its own rc.
pq_gate_after() {
  if [ "${PQ_VERDICT:-}" = proceed ] && [ -n "${SLUG:-}" ] && [ "$SLUG" = "${1:-}" ] \
     && [ -n "${HEAD:-}" ] && [ "$HEAD" = "${4:-}" ] && mc_mrs_hold; then
    PQ_VERDICT=hold; PQ_WHY="main-red-suite: $MC_MRS_WHY"
  fi
  return 0
}
