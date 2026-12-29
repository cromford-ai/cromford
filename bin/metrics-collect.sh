#!/bin/bash
# SCALE-PLAN wave 6a — per-build metrics. Hourly cron per box: walks build
# dirs with a RESULT, derives lifecycle timestamps + outcome from artifacts
# (no run-build.sh edits — deterministic post-hoc parse), and keeps one CSV row
# per build in logs/metrics.csv. The console org view (6b, local CC) ingests
# this via a `metrics` beat or scp.
# CSV: build_dir,project,key,started,pr_at,merged_at,result_kind,size,fix_rounds,conflict_defers,duration_min
#
# THREE MODES (BH-5944, the per-project runner bin/lib/project-lanes.sh):
#   metrics-collect.sh --dispatch   the cron line. Starts one detached
#       `metrics-collect.sh <project>` per fleet project (pl_lane_dispatch, a
#       600 s window), writes the rows of builds no project owns, then
#       rebuilds logs/metrics.csv once.
#   metrics-collect.sh <project>    one project's run: the builds whose dir
#       names that project (bin/project-of.sh --prefix's rule: `pool-` cut,
#       longest name first, so p1-os builds are not p1's). Each new build is
#       ONE row in state/metrics-collect/<project>/rows.csv and one line in
#       <project>/seen.txt; then it rebuilds logs/metrics.csv. A build is
#       recorded ONE time (BH-11921): its id is looked up in the rows
#       themselves, the seen files (append-only, never cut) and legacy.csv
#       (mc_load_ids), so a lost seen file adds no row. Its lock is
#       locks/metrics-collect-<project>.lock plus locks/metrics-collect.lock
#       SHARED; either held = one `busy` line, exit 0.
#   metrics-collect.sh              the whole-fleet run (hand runs): the
#       exclusive locks/metrics-collect.lock, then every project, the builds no
#       project owns, and the rebuild.
#
# THE AGGREGATE (mc_aggregate, under locks/metrics-collect-agg.lock, waited for
# 30 s at most): logs/metrics.csv = the header + state/metrics-collect/legacy.csv
# + every <project>/rows.csv (sorted by project) + unresolved.csv, written
# tmp + mv. The rows files are the source: an aggregate skipped on a busy lock
# (one log line) is rebuilt by the next run. ONE-TIME CUTOVER: when legacy.csv
# is absent, the body of the logs/metrics.csv the pre-BH-5944 lane wrote
# becomes legacy.csv, and the old state/metrics-seen.txt is only read from then
# on, so no build is written twice. Log: logs/metrics-collect.log.
#
# THE ONE-TIME ROTATION (mc_rotate_once, BH-11921). Before BH-11921 each run
# recorded the older builds again, so the CSV of a busy box was almost only
# duplicate lines. The first aggregate keeps the old CSV as
# state/metrics-collect/archive/metrics-pre-bh-11921.csv.gz and removes the
# exact duplicate lines from the rows files. That file name is the "done"
# marker. If the archive cannot be written, logs/metrics.csv stays as it is,
# one alert (metrics-collect:rotate) names the free space, and the next run
# tries again; the project rows are still collected.
set -uo pipefail
HARNESS="${HARNESS:-/root/harness}"
H="$HARNESS"
usage() { echo "usage: metrics-collect.sh [--dispatch | <project>]" >&2; exit 2; }
RUN_MODE=fleet; ONLY_P=""
case "$#" in
  0) ;;
  1) case "$1" in --dispatch) RUN_MODE=dispatch ;; -*|''|.*|*[!A-Za-z0-9._-]*) usage ;; *) RUN_MODE=project; ONLY_P=$1 ;; esac ;;
  *) usage ;;
esac
# shellcheck source=bin/lib/project-lanes.sh
. "$HARNESS/bin/lib/project-lanes.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/project-lanes.sh" 2>/dev/null || true
if [ "$RUN_MODE" != fleet ] && ! command -v pl_lane_lock >/dev/null 2>&1; then
  echo "metrics-collect: bin/lib/project-lanes.sh is missing; only the whole-fleet run works" >&2; exit 1
fi
if [ "$RUN_MODE" = project ] && ! pl_project_known "$ONLY_P"; then
  echo "metrics-collect: fleet.conf names no project '$ONLY_P'" >&2; exit 2
fi

# >>> lane gate (BH-1165) — one off-switch and one source of numbers for this
# lane. lane_gate_or_exit exits 0 when flags/all-off, flags/lane-off-metrics-collect
# (or a pause_flags row driving either) is set; lane_env_apply then puts this
# lane's settings rows into the environment its own ${KNOB:-default} reads use.
# Both fail OPEN: an unreachable worker leaves the lane exactly as it is today.
# Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off metrics-collect.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit metrics-collect
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    metrics-collect
CSV="$HARNESS/logs/metrics.csv"
SEEN="$HARNESS/state/metrics-seen.txt"
MS="$HARNESS/state/metrics-collect"
HDR="build_dir,project,key,started,pr_at,merged_at,result_kind,size,fix_rounds,conflict_defers,duration_min"
LOG="$HARNESS/logs/metrics-collect.log"
say() { mkdir -p "$HARNESS/logs" 2>/dev/null; echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG"; }

# Refuse on an empty registry. The project match (mc_project_of below) reads
# fleet.conf per run, so an unreadable fleet.conf does not error — it blanks
# the project column on every row written from here on, and those rows are
# marked seen and never revisited.
"$HARNESS/bin/fleet-projects-or-alert.sh" metrics-collect >/dev/null || exit 1

if ! command -v pl_agg_lock >/dev/null 2>&1; then
  # A box mid-sync without the runner lib runs only the whole-fleet run; it
  # takes the same two locks inline.
  pl_lane_lock_all() { mkdir -p "$H/locks" 2>/dev/null; exec 9>"$H/locks/$1.lock" && flock -n 9; }
  pl_agg_lock() { mkdir -p "$H/locks" 2>/dev/null; exec 5>"$H/locks/$1-agg.lock" && flock -w 30 5; }
  pl_agg_unlock() { flock -u 5 2>/dev/null; exec 5>&-; }
fi
# The fleet list once, longest name first: bin/project-of.sh --prefix's rule.
SORTED=$("$HARNESS/bin/fleet-conf.sh" --projects 2>/dev/null | awk 'NF { print length, $0 }' | sort -rn | cut -d' ' -f2-)
# mc_project_of <build dir name> — the project that owns it, or nothing.
mc_project_of() {
  local head="${1#pool-}" p
  for p in $SORTED; do
    case "$head" in "$p"-*) printf '%s' "$p"; return 0 ;; esac
  done
  return 1
}

# mc_row <build dir> <project or empty> — the build's one CSV line.
mc_row() {
  local D="${1%/}" P="$2" B KEY START END PRAT KIND MERGED SIZE FIX DEFER DUR
  B=$(basename "$D")
  KEY="$B"; [ -n "$P" ] && KEY="${B#"$P"-}"
  KEY=$(sed -E 's/-[0-9]{12}$//' <<<"$KEY")
  START=$(head -1 "$D/pipeline.log" 2>/dev/null | grep -oE '^[0-9-]+ [0-9:]+Z' || echo "")
  END=$(tail -1 "$D/pipeline.log" 2>/dev/null | grep -oE '^[0-9-]+ [0-9:]+Z' || echo "")
  PRAT=$(grep -m1 -E '\] PR( |_)' "$D/pipeline.log" 2>/dev/null | grep -oE '^[0-9-]+ [0-9:]+Z' || echo "")
  KIND=$(head -1 "$D/RESULT" | awk '{print $1}')
  MERGED=""; [ "$KIND" = "PR_MERGED" ] && MERGED="$END"
  SIZE=$(grep -oE '^SIZE: [SMLX]+L?' "$D/plan.md" 2>/dev/null | awk '{print $2}' || echo "")
  FIX=$(grep -c "FIX ROUND" "$D/pipeline.log" 2>/dev/null); FIX=${FIX:-0}
  DEFER=$(grep -c "serialized on file overlap" "$D/pipeline.log" 2>/dev/null); DEFER=${DEFER:-0}
  DUR=""
  if [ -n "$START" ] && [ -n "$END" ]; then
    DUR=$(( ($(date -d "$END" +%s 2>/dev/null || echo 0) - $(date -d "$START" +%s 2>/dev/null || echo 0)) / 60 ))
    [ "$DUR" -lt 0 ] && DUR=""
  fi
  echo "$B,$P,$KEY,$START,$PRAT,$MERGED,$KIND,$SIZE,$FIX,$DEFER,$DUR"
}

# mc_load_ids <file>... — MC_IDS = every build id already recorded: column 1 of
# the given rows and seen files, of the old seen file and of the legacy rows
# (logs/metrics.csv until the cutover has written legacy.csv).
mc_load_ids() {
  local src id legacy="$MS/legacy.csv"
  local -a files=()
  unset MC_IDS; declare -gA MC_IDS=()
  [ -e "$legacy" ] || legacy="$CSV"
  for src in "$@" "$SEEN" "$legacy"; do [ -r "$src" ] && files+=("$src"); done
  [ "${#files[@]}" -gt 0 ] || return 0
  while IFS= read -r id; do MC_IDS[$id]=1; done < <(awk -F, '$1 != "" && !s[$1]++ { print $1 }' "${files[@]}")
}

# mc_dedupe <file> — remove the exact duplicate lines, first one kept, in order.
# No write when there is none. rc 1 when the new copy could not be put in place.
mc_dedupe() {
  [ -f "$1" ] || return 0
  awk 'seen[$0]++ { f = 1; exit } END { exit !f }' "$1" || return 0
  if awk '!seen[$0]++' "$1" > "$1.dedupe" && mv "$1.dedupe" "$1"; then return 0; fi
  rm -f "$1.dedupe"; return 1
}

# mc_collect <project> — the project's new builds into its own rows.csv.
mc_collect() {
  local P="$1" d="$MS/$1" D B n=0
  mkdir -p "$d" 2>/dev/null || { say "$P: cannot create $d; nothing collected"; return 1; }
  touch "$d/rows.csv" "$d/seen.txt"
  mc_dedupe "$d/rows.csv" || say "$P: the duplicate rows of $d/rows.csv could not be removed"
  mc_load_ids "$d/rows.csv" "$d/seen.txt"
  for D in "$HARNESS/builds/$P"-*/ "$HARNESS/builds/pool-$P"-*/; do
    [ -f "$D/RESULT" ] || continue
    B="${D%/}"; B="${B##*/}"
    [ -z "${MC_IDS[$B]:-}" ] || continue
    [ "$(mc_project_of "$B")" = "$P" ] || continue
    # Row first, then seen: a crash between them loses nothing and adds nothing,
    # because the row is itself a recorded id.
    mc_row "$D" "$P" >> "$d/rows.csv" && echo "$B" >> "$d/seen.txt" && n=$((n + 1))
  done
  [ "$n" = 0 ] || say "$P: $n new build row(s)"
  return 0
}

# mc_unresolved — the builds no fleet project owns, into unresolved.csv (the
# blank-project rows the lane has always written). Under the agg lock.
mc_unresolved() {
  local D B n=0 f="$MS/unresolved.csv" sf="$MS/unresolved.seen.txt"
  mkdir -p "$MS" 2>/dev/null || return 1
  pl_agg_lock metrics-collect || { say "unresolved: the agg lock was not free; the next run writes them"; return 1; }
  touch "$f" "$sf"
  mc_load_ids "$f" "$sf"
  for D in "$HARNESS"/builds/*/; do
    B="${D%/}"; B="${B##*/}"
    case "$B" in ext-*|mq-*) continue ;; esac
    [ -f "$D/RESULT" ] || continue
    [ -z "${MC_IDS[$B]:-}" ] || continue
    mc_project_of "$B" >/dev/null && continue
    mc_row "$D" "" >> "$f" && echo "$B" >> "$sf" && n=$((n + 1))
  done
  pl_agg_unlock
  [ "$n" = 0 ] || say "unresolved: $n build row(s) no project owns"
  return 0
}

ARCHIVE="$MS/archive/metrics-pre-bh-11921.csv.gz"
# mc_cutover — the pre-BH-5944 CSV body becomes legacy.csv, one time.
mc_cutover() {
  [ ! -e "$MS/legacy.csv" ] || return 0
  if [ -s "$CSV" ]; then tail -n +2 "$CSV" > "$MS/legacy.csv.tmp"; else : > "$MS/legacy.csv.tmp"; fi || return 1
  mv "$MS/legacy.csv.tmp" "$MS/legacy.csv" || return 1
  say "cutover: $(grep -c . "$MS/legacy.csv") legacy row(s) kept in state/metrics-collect/legacy.csv"
}

# mc_rotate_once — the one-time rotation (header comment). Under the agg lock,
# before anything writes logs/metrics.csv. The archive takes its final name
# LAST, so a crash at any earlier step repeats every step on the same CSV.
mc_rotate_once() {
  local tmp="$MS/archive/.metrics-pre-bh-11921.csv.gz.tmp" kb
  [ ! -e "$ARCHIVE" ] && [ -s "$CSV" ] || return 0
  if mkdir -p "$MS/archive" 2>/dev/null && gzip -c "$CSV" > "$tmp" 2>/dev/null && gzip -t < "$tmp" 2>/dev/null \
     && mc_cutover && mc_dedupe "$MS/legacy.csv" && mc_dedupe "$MS/unresolved.csv" \
     && mv "$tmp" "$ARCHIVE"; then
    say "rotated: the old logs/metrics.csv is kept in state/metrics-collect/archive/${ARCHIVE##*/}"
    return 0
  fi
  rm -f "$tmp"
  kb=$(du -k "$CSV" 2>/dev/null | cut -f1)
  say "rotate: the archive of logs/metrics.csv could not be written; the file is unchanged and the next run tries again"
  # One alert per run: --dispatch calls the aggregate two times.
  if [ -z "${MC_ROTATE_ALERTED:-}" ]; then
    MC_ROTATE_ALERTED=1
    "$HARNESS/bin/alert-line.sh" --id metrics-collect:rotate --severity warn \
      "[metrics-collect] logs/metrics.csv could not be rotated, so it is not rebuilt and new builds do not reach it. Needs: up to ${kb:-?} KB free on the filesystem of $MS." >/dev/null 2>&1 || true
  fi
  return 1
}

# mc_aggregate — rebuild logs/metrics.csv from the rows (header comment). The
# lines are unique even before each project has cleaned its own rows.
mc_aggregate() {
  local p rc=0
  mkdir -p "$MS" "$HARNESS/logs" 2>/dev/null
  if ! pl_agg_lock metrics-collect; then
    say "aggregate: the agg lock was not free; logs/metrics.csv is unchanged and the next run rebuilds it"
    return 1
  fi
  if ! mc_rotate_once || ! mc_cutover; then pl_agg_unlock; return 1; fi
  {
    echo "$HDR"
    {
      cat "$MS/legacy.csv"
      for p in $(printf '%s\n' "$MS"/*/rows.csv | sort); do
        if [ -f "$p" ]; then cat "$p"; fi
      done
      if [ -f "$MS/unresolved.csv" ]; then cat "$MS/unresolved.csv"; fi
    } | awk '!seen[$0]++'
  } > "$CSV.tmp.$$" && mv "$CSV.tmp.$$" "$CSV" || { rc=1; rm -f "$CSV.tmp.$$"; }
  pl_agg_unlock
  return "$rc"
}

case "$RUN_MODE" in
  dispatch)
    # Before the one-time rotation, one aggregate first: the project runs then
    # read the small legacy file and not the old CSV.
    [ -e "$ARCHIVE" ] || mc_aggregate
    rc=0; line=$(pl_lane_dispatch metrics-collect 600 "$HARNESS/bin/metrics-collect.sh") || rc=$?
    echo "$(date -u +%FT%TZ) $line"
    mc_unresolved
    mc_aggregate
    exit "$rc" ;;
  project)
    pl_lane_lock metrics-collect "$ONLY_P" || { say "$ONLY_P: busy (a run of $ONLY_P, or a whole-fleet run, holds its lock)"; exit 0; }
    mc_collect "$ONLY_P"
    mc_aggregate
    exit 0 ;;
esac

# The whole-fleet run.
pl_lane_lock_all metrics-collect || { say "busy (another run holds locks/metrics-collect.lock)"; exit 0; }
for P in $SORTED; do mc_collect "$P"; done
mc_unresolved
mc_aggregate
exit 0
