#!/bin/bash
# bin/hot-files-fleet.sh [--project P] [--dry-run]
# BH-9925 (slice C0): measure every project's hot files and hot SQL functions
# daily, on the box that owns it, and store the list as rows.
#
# For each project fleet.conf puts on THIS box (fleet-conf.sh --projects-on-box,
# the bin/conflict-hotspots-fleet.sh pattern), one at a time:
#   1. ${REPOS_ROOT:-/root/repos}/<project> must be a git checkout, else the run
#      is `no-checkout`.
#   2. `git fetch --prune --no-tags origin` (never --unshallow) under the
#      HOT_FILES_FETCH_TIMEOUT_S wall clock, else
#      `fetch-failed`: nothing is measured on stale refs.
#   3. bin/hot-files.sh -C <checkout> --ref origin/main --project P --kinds
#      under `timeout` and `nice -n 19`. The measurer applies its own knobs
#      (HOT_FILES_DAYS, HOT_FILES_SHARE_PCT, HOT_FILES_EXCLUDE: settings rows
#      lib.hot-files[.<project>].*). rc 3 is `shallow`, rc 124 `timeout`, any
#      other nonzero rc `error` with its first stderr line (rc 2 names the bad
#      knob); output with no TSV header and footer is `error` too, never an
#      empty list.
#   4. PUT /api/hot-files (worker/jobs/src/routes/hot-files.js): status ok
#      carries the first TOP rows plus the totals, and replaces the project's
#      list in one batch; any other status carries no rows, so the last good
#      list stays. A PUT that does not answer 2xx with the same run.status is
#      logged FAILED (put-failed), never stored.
# One line per project and one summary line per run go to logs/hot-files.log;
# any project that did not end stored gets ONE warn lane-alert per run naming
# it (a daily measurement, not a page).
#
# --project P   only P, which must be one of this box's projects (rc 2 if not).
# --dry-run     print each PUT body on stdout and send nothing (a weekly
#               table-report body goes to stderr).
#
# Knobs (lane_knob hot-files-fleet <ENV> <project>, catalog/lanes.d/hot-files-fleet.json):
#   HOT_FILES_TOP (200)        rows stored per project, 1..500
#   HOT_FILES_TIMEOUT_S (900)  the measurer's wall clock, 60..86400
#   HOT_FILES_FETCH_TIMEOUT_S (300)  the `git fetch` wall clock, 10..3600
# An explicit value outside its range makes that project's run `error`, naming
# the knob; it is never clamped.
#   TABLE_REPORT_WEEKDAY (1)  the UTC weekday of the weekly table report, 0..7, 0 = off
#     (BH-11259; bin/table-report.sh reads the other TABLE_REPORT_* knobs)
# Dedupe, not a queue: a run already holding locks/hot-files.lock makes this
# one log `skip: already running` and exit 0.
set -uo pipefail
H="${HARNESS:-/root/harness}"
LOG="$H/logs/hot-files.log"
LANE=hot-files-fleet
ONLY=""; DRY=0
usage() { echo "usage: hot-files-fleet.sh [--project P] [--dry-run]" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --project) [ $# -ge 2 ] || usage; ONLY=$2; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) usage ;;
  esac
done
mkdir -p "$H/logs" "$H/locks" 2>/dev/null
# shellcheck source=bin/lib/std/log.sh
. "$H/bin/lib/std/log.sh" || exit 0   # log <msg>: `<ISO time> <msg>` to $LOG

# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" || exit 0
# shellcheck source=bin/lib/lane-gate.sh
. "$H/bin/lib/lane-gate.sh" || exit 0
lane_gate_or_exit hot-files-fleet
lane_env_apply hot-files-fleet
# shellcheck source=bin/lib/hub-box.sh
. "$H/bin/lib/hub-box.sh" || exit 0

exec 8>"$H/locks/hot-files.lock"
if ! flock -n 8; then log "skip: already running"; exit 0; fi

BOX=$(local_box_name)
[ -n "$BOX" ] || { log "skip: this box has no fleet name"; exit 0; }
export FLEET_CONF="${FLEET_CONF:-$H/fleet.conf}"
PROJECTS=$("$H/bin/fleet-conf.sh" --projects-on-box "$BOX" 2>/dev/null)
if [ -n "$ONLY" ]; then
  grep -qxF -- "$ONLY" <<<"$PROJECTS" \
    || { echo "hot-files-fleet: $ONLY is not a project on box $BOX" >&2; exit 2; }
  PROJECTS=$ONLY
fi
[ -n "$PROJECTS" ] || { log "box=$BOX projects=0: nothing to measure"; exit 0; }

W=$(mktemp -d "${TMPDIR:-/tmp}/hot-files-fleet.XXXXXX") || exit 1
trap 'rm -rf "$W"' EXIT

# knob <ENV> <project> <default> <min> <max> — the value on stdout, rc 1 when
# it is not a whole number inside [min,max].
knob() {
  local v
  v=$(lane_knob "$LANE" "$1" "$2" 2>/dev/null)
  v=${v:-$3}
  printf '%s' "$v"
  [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge "$4" ] && [ "$v" -le "$5" ]
}

# footer <key> — one key=value from the measurer's `# ref=…` footer line.
footer() { sed -n '/^# ref=/{s/.* '"$1"'=\([^ ]*\).*/\1/p;q}' "$W/out"; }

N=0; NOK=0; NFAIL=0; NSKIP=0; BADLIST=""
while IFS= read -r P; do
  [ -n "$P" ] || continue
  N=$((N+1))
  if lane_paused "$LANE" "$P"; then
    NSKIP=$((NSKIP+1)); log "box=$BOX project=$P skip: ${LANE_PAUSED_WHY:-paused}"; continue
  fi
  REPO_DIR="${REPOS_ROOT:-/root/repos}/$P"
  STATUS=""; DETAIL=""
  TOP=$(knob HOT_FILES_TOP "$P" 200 1 500) || { STATUS=error; DETAIL="HOT_FILES_TOP=$TOP is not a whole number in 1..500"; }
  TIMEOUT_S=$(knob HOT_FILES_TIMEOUT_S "$P" 900 60 86400) || { STATUS=error; DETAIL="HOT_FILES_TIMEOUT_S=$TIMEOUT_S is not a whole number in 60..86400"; }
  FETCH_S=$(knob HOT_FILES_FETCH_TIMEOUT_S "$P" 300 10 3600) || { STATUS=error; DETAIL="HOT_FILES_FETCH_TIMEOUT_S=$FETCH_S is not a whole number in 10..3600"; }
  if [ -z "$STATUS" ] && ! git -C "$REPO_DIR" rev-parse --git-dir >/dev/null 2>&1; then
    STATUS=no-checkout; DETAIL="$REPO_DIR is not a git checkout"
  fi
  if [ -z "$STATUS" ] && ! timeout "$FETCH_S" git -C "$REPO_DIR" fetch --quiet --prune --no-tags origin 2>"$W/err"; then
    STATUS=fetch-failed; DETAIL=$(head -1 "$W/err" | cut -c1-200)
  fi
  if [ -z "$STATUS" ]; then
    # HARNESS points the measurer's lane-gate at this harness for its knob rows.
    HARNESS="$H" timeout "$TIMEOUT_S" nice -n 19 "$H/bin/hot-files.sh" -C "$REPO_DIR" --ref origin/main \
      --project "$P" --kinds >"$W/out" 2>"$W/err"
    rc=$?
    case "$rc" in
      0) if [ "$(head -1 "$W/out")" = "$(printf 'kind\tname\tchanged_prs\tpr_merges')" ] && grep -q '^# ref=' "$W/out"; then
           STATUS=ok
         else
           STATUS=error; DETAIL="hot-files.sh printed no TSV header and footer"
         fi ;;
      3)   STATUS=shallow; DETAIL=$(head -1 "$W/err" | cut -c1-200) ;;
      124) STATUS=timeout; DETAIL="hot-files.sh ran past ${TIMEOUT_S}s" ;;
      *)   STATUS=error; DETAIL="rc=$rc $(head -1 "$W/err" | cut -c1-200)" ;;
    esac
  fi

  if [ "$STATUS" = ok ]; then
    # Data rows only; the LAST two tab fields are the counts, so a path that
    # itself holds a tab stays whole.
    awk 'NR > 1 && !/^# ref=/ && NF' "$W/out" | head -n "$TOP" | jq -R -s '
      split("\n") | map(select(length > 0) | split("\t")
        | { kind: .[0], name: (.[1:-2] | join("\t")), changed_prs: (.[-2] | tonumber) })' \
      > "$W/rows.json" || { STATUS=error; DETAIL="hot-files.sh printed a row that does not parse"; }
  fi
  if [ "$STATUS" = ok ]; then
    SHA=$(git -C "$REPO_DIR" rev-parse --verify -q origin/main 2>/dev/null || true)
    REPO=$("$H/bin/fleet-conf.sh" "$P" repo 2>/dev/null || true)
    jq -n --arg project "$P" --arg repo "$REPO" --arg box "$BOX" --arg sha "$SHA" \
      --arg since "$(footer since)" --arg until "$(footer until)" --arg days "$(footer days)" \
      --arg pct "$(footer share_pct)" --arg prm "$(footer pr_merges)" --arg oth "$(footer other_commits)" \
      --arg ft "$(footer files_total)" --arg fn "$(footer functions_total)" --arg ex "$(footer excluded)" \
      --slurpfile rows "$W/rows.json" '
      def n: if test("^[0-9]+$") then tonumber else null end;
      { project: $project, repo: (if $repo == "" then null else $repo end), box: $box, status: "ok", detail: null,
        window_days: ($days | n), share_pct: ($pct | n), since: $since, until: $until,
        ref_sha: (if $sha == "" then null else $sha end),
        pr_merges: ($prm | n), other_commits: ($oth | n), files_total: ($ft | n), functions_total: ($fn | n),
        excluded: ($ex | n), rows: $rows[0] }' > "$W/body.json"
  else
    jq -n --arg project "$P" --arg box "$BOX" --arg status "$STATUS" --arg detail "$DETAIL" \
      '{ project: $project, box: $box, status: $status, detail: (if $detail == "" then null else $detail end) }' > "$W/body.json"
  fi

  if [ "$DRY" = 1 ]; then
    cat "$W/body.json"
    log "box=$BOX project=$P status=$STATUS dry-run: not sent"
    [ "$STATUS" = ok ] && NOK=$((NOK+1)) || { NFAIL=$((NFAIL+1)); BADLIST="$BADLIST $P=$STATUS"; }
    continue
  fi
  if _jobs_req_file PUT /api/hot-files "$W/body.json" > "$W/resp" \
     && [ "$(jq -r '.run.status // empty' "$W/resp" 2>/dev/null)" = "$STATUS" ]; then
    log "box=$BOX project=$P status=$STATUS stored=$(jq -r '.stored' "$W/resp") ${DETAIL:+detail=$DETAIL}"
    if [ "$STATUS" = ok ]; then NOK=$((NOK+1)); else NFAIL=$((NFAIL+1)); BADLIST="$BADLIST $P=$STATUS"; fi
  else
    log "box=$BOX project=$P status=$STATUS FAILED: PUT /api/hot-files http=${JOBS_HTTP:-none} $(head -c 200 "$W/resp" 2>/dev/null)"
    NFAIL=$((NFAIL+1)); BADLIST="$BADLIST $P=put-failed"
  fi
done <<< "$PROJECTS"

# BH-11259 (BH-9925 C2): once a week, on the UTC weekday TABLE_REPORT_WEEKDAY
# (date -u +%u; 0 = off), the same run also stores each project's table report
# (bin/table-report.sh: empty old tables, wide tables, idle crons, dry-run
# retention jobs). Same lock, same log. A report that did not store adds
# `P=table-report` to the one warn alert below.
NTR=0; NTRBAD=0
if TRW=$(knob TABLE_REPORT_WEEKDAY "" 1 0 7); then
  if [ "$TRW" != 0 ] && [ "$TRW" = "$(date -u +%u)" ]; then
    while IFS= read -r P; do
      [ -n "$P" ] || continue
      lane_paused "$LANE" "$P" && continue
      NTR=$((NTR+1))
      TRA=(--project "$P" --box "$BOX"); [ "$DRY" = 1 ] && TRA+=(--dry-run)
      # Under --dry-run its body goes to stderr: stdout stays the hot-files bodies.
      if ! HARNESS="$H" "$H/bin/table-report.sh" "${TRA[@]}" >&2; then
        NTRBAD=$((NTRBAD+1)); BADLIST="$BADLIST $P=table-report"
      fi
    done <<< "$PROJECTS"
  fi
else
  log "box=$BOX table-report: TABLE_REPORT_WEEKDAY=$TRW is not a whole number in 0..7; no table report"
fi
TRSUM=""; [ "$NTR" -gt 0 ] && TRSUM=" table_reports=$NTR table_report_failed=$NTRBAD"

if [ "$DRY" = 1 ]; then log "box=$BOX projects=$N ok=$NOK failed=$NFAIL skipped=$NSKIP$TRSUM dry-run"
else log "box=$BOX projects=$N ok=$NOK failed=$NFAIL skipped=$NSKIP$TRSUM"; fi
if [ -n "$BADLIST" ] && [ "$DRY" = 0 ]; then
  "$H/bin/lane-alert.sh" --severity warn "$LANE" \
    "hot files on $BOX did not store:$BADLIST (logs/hot-files.log)" >/dev/null 2>&1 || true
fi
exit 0
