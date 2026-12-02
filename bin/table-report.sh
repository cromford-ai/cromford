#!/bin/bash
# bin/table-report.sh --project P [--box B] [--dry-run]
# BH-11259 (BH-9925 slice C2, scope items 9 and 11): the weekly table report of
# one project, from the project's own read-only database query. Called once a
# week per project by the hot-files lane (bin/hot-files-fleet.sh, knob
# TABLE_REPORT_WEEKDAY); it is not a lane of its own and has no cron line.
#
# Four sections, each stored with its state (ok, not-configured, no-dsn,
# no-driver, no-checkout, timeout, error) by PUT /api/table-report:
#   empty-table        tables with 0 rows older than TABLE_REPORT_EMPTY_AGE_DAYS
#   wide-table         tables with more than TABLE_REPORT_WIDE_COLUMNS columns
#   idle-cron          crons that wrote 0 rows on every run for TABLE_REPORT_IDLE_DAYS
#   dry-run-retention  retention jobs in dry run TABLE_REPORT_DRYRUN_DAYS after release
# A section that is not ok keeps its last good rows. Readers: the console
# TABLE REPORT section on /p/<project> and the daily digest block. It files no
# ticket and drops nothing.
#
# THE REGISTRY ROW. One file per project, catalog/table-report.d/<project>.json.
# No row = every section `not-configured`. The file holds env NAMES and SQL
# text, never a value; it is parsed with jq, never sourced:
#   {"project": "<project>",                  must equal the file name
#    "engine": "postgres",                    the only engine
#    "dsn_env": "TABLE_REPORT_DATABASE_URL",  [A-Z][A-Z0-9_]{0,63}; the value is
#                                             read with ss_token (the env, else
#                                             <env-dir>/<project>.env); use a
#                                             role with SELECT only
#    "schemas": ["public"],                   schemas the catalog read lists
#    "migrations": ["prisma/migrations/*/migration.sql"],  git pathspecs on
#                                             origin/main; a table's age is the
#                                             add date of the earliest file that
#                                             creates it (no match = unknown age)
#    "cron_runs_sql": "SELECT job, runs, rows_written, first_run_at FROM ... WHERE started_at >= $1 GROUP BY job",
#    "retention_sql": "SELECT job, dry_run, released_at FROM ..."}
# cron_runs_sql and retention_sql are optional (absent = that section is
# `not-configured`). Each is ONE SELECT or WITH statement; cron_runs_sql gets
# $1 = the start of the idle window (ISO). A bad row makes every section
# `error` naming the field.
#
# THE READ runs in node (bin/lib/table-report.mjs, the one seam to a project
# database) in ${REPOS_ROOT:-/root/repos}/<project>, under
# `timeout TABLE_REPORT_TIMEOUT_S` and `nice -n 19`, in ONE read-only
# transaction with SET LOCAL statement_timeout. The DSN goes to node through
# the environment, never argv, and never reaches a log.
#
# THE ALERT (item 11). After a stored PUT whose idle-cron section is ok: N > 0
# idle crons send ONE warn lane-alert for the project, id
# table-report-idle-crons:<project> (lane-alert.sh keeps it open and counts a
# repeat, it does not re-send it); N = 0 resolves that id. A section that did
# not read neither opens nor resolves. --dry-run alerts nothing.
#
# --project P  the project (rc 2 when missing or not a project name).
# --box B      the box name stored with the report (default: this box).
# --dry-run    print the PUT body on stdout; send nothing, alert nothing.
# rc 0 stored (any section state) | 1 not stored (PUT failed, or the reader
# printed no report) | 2 usage.
#
# Knobs (lane_knob hot-files-fleet <ENV> <project>, catalog/lanes.d/hot-files-fleet.knobs.d/):
#   TABLE_REPORT_EMPTY_AGE_DAYS (30) 1..3650   TABLE_REPORT_WIDE_COLUMNS (40) 1..1600
#   TABLE_REPORT_IDLE_DAYS (7) 1..365          TABLE_REPORT_DRYRUN_DAYS (7) 1..365
#   TABLE_REPORT_TIMEOUT_S (600) 30..7200      TABLE_REPORT_STATEMENT_TIMEOUT_MS (30000) 1000..600000
#   TABLE_REPORT_BATCH (100) 1..1000           TABLE_REPORT_PUT_ROWS_MAX (500) 1..500
# An explicit value outside its range makes every section `error` naming the
# knob; it is never clamped.
set -uo pipefail
H="${HARNESS:-/root/harness}"
LOG="$H/logs/hot-files.log"
LANE=hot-files-fleet
P=""; BOX=""; DRY=0
usage() { echo "usage: table-report.sh --project P [--box B] [--dry-run]" >&2; exit 2; }
while [ $# -gt 0 ]; do
  case "$1" in
    --project) [ $# -ge 2 ] || usage; P=$2; shift 2 ;;
    --box) [ $# -ge 2 ] || usage; BOX=$2; shift 2 ;;
    --dry-run) DRY=1; shift ;;
    *) usage ;;
  esac
done
[[ $P =~ ^[a-z0-9][a-z0-9._-]{0,63}$ ]] || usage
mkdir -p "$H/logs" 2>/dev/null
# shellcheck source=bin/lib/std/log.sh
. "$H/bin/lib/std/log.sh" || exit 1   # log <msg>: `<ISO time> <msg>` to $LOG
# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" || exit 1
# shellcheck source=bin/lib/lane-gate.sh
. "$H/bin/lib/lane-gate.sh" || exit 1
# shellcheck source=bin/lib/signal-source.sh
. "$H/bin/lib/signal-source.sh" || exit 1
if [ -z "$BOX" ]; then
  # shellcheck source=bin/lib/hub-box.sh
  . "$H/bin/lib/hub-box.sh" || exit 1
  BOX=$(local_box_name)
fi

W=$(mktemp -d "${TMPDIR:-/tmp}/table-report.XXXXXX") || exit 1
trap 'rm -rf "$W"' EXIT

# knob <ENV> <default> <min> <max> — the value on stdout, rc 1 when it is not
# a whole number inside [min,max].
knob() {
  local v
  v=$(lane_knob "$LANE" "$1" "$P" 2>/dev/null)
  v=${v:-$2}
  printf '%s' "$v"
  [[ "$v" =~ ^[0-9]+$ ]] && [ "$v" -ge "$3" ] && [ "$v" -le "$4" ]
}

# all_sections <state> <detail> — the four sections in one state; a registry
# SQL section the row does not carry stays not-configured.
all_sections() {
  jq -n --arg st "$1" --arg d "$2" --argjson cron "${HAS_CRON:-false}" --argjson ret "${HAS_RET:-false}" '
    def s($n; $has): if $has then {section: $n, state: $st, detail: (if $d == "" then null else $d end)}
                     else {section: $n, state: "not-configured", detail: null} end;
    {sections: [s("empty-table"; true), s("wide-table"; true), s("idle-cron"; $cron), s("dry-run-retention"; $ret)]}'
}

ERR=""
EMPTY_AGE=$(knob TABLE_REPORT_EMPTY_AGE_DAYS 30 1 3650) || ERR="TABLE_REPORT_EMPTY_AGE_DAYS=$EMPTY_AGE is not a whole number in 1..3650"
WIDE=$(knob TABLE_REPORT_WIDE_COLUMNS 40 1 1600) || ERR="TABLE_REPORT_WIDE_COLUMNS=$WIDE is not a whole number in 1..1600"
IDLE=$(knob TABLE_REPORT_IDLE_DAYS 7 1 365) || ERR="TABLE_REPORT_IDLE_DAYS=$IDLE is not a whole number in 1..365"
DRYRUN=$(knob TABLE_REPORT_DRYRUN_DAYS 7 1 365) || ERR="TABLE_REPORT_DRYRUN_DAYS=$DRYRUN is not a whole number in 1..365"
TIMEOUT_S=$(knob TABLE_REPORT_TIMEOUT_S 600 30 7200) || ERR="TABLE_REPORT_TIMEOUT_S=$TIMEOUT_S is not a whole number in 30..7200"
STMT_MS=$(knob TABLE_REPORT_STATEMENT_TIMEOUT_MS 30000 1000 600000) || ERR="TABLE_REPORT_STATEMENT_TIMEOUT_MS=$STMT_MS is not a whole number in 1000..600000"
BATCH=$(knob TABLE_REPORT_BATCH 100 1 1000) || ERR="TABLE_REPORT_BATCH=$BATCH is not a whole number in 1..1000"
ROWS_MAX=$(knob TABLE_REPORT_PUT_ROWS_MAX 500 1 500) || ERR="TABLE_REPORT_PUT_ROWS_MAX=$ROWS_MAX is not a whole number in 1..500"

REG="$H/catalog/table-report.d/$P.json"
REPO_DIR="${REPOS_ROOT:-/root/repos}/$P"
HAS_CRON=false; HAS_RET=false
if [ -n "$ERR" ]; then
  HAS_CRON=true; HAS_RET=true
  all_sections error "$ERR" > "$W/report.json"
elif [ ! -f "$REG" ]; then
  all_sections not-configured "" > "$W/report.json"
else
  # Each field is checked in turn; the first bad one names the run's error.
  BADF=$(jq -r --arg p "$P" '
    def sel: type == "string" and (gsub("^\\s+|;?\\s*$"; "") | (test("^(?i)(select|with)\\b") and (contains(";") | not)));
    if type != "object" then "the row is not a JSON object"
    elif .project != $p then "project (must be \($p), the file name)"
    elif .engine != "postgres" then "engine (only postgres)"
    elif ((.dsn_env | type) != "string") or ((.dsn_env | test("^[A-Z][A-Z0-9_]{0,63}$")) | not) then "dsn_env (an env name, [A-Z][A-Z0-9_]{0,63})"
    elif ((.schemas | type) != "array") or (.schemas | length) == 0
         or (.schemas | all(type == "string" and test("^[A-Za-z_][A-Za-z0-9_$]{0,62}$")) | not) then "schemas (a non-empty list of schema names)"
    elif (has("migrations") and (((.migrations | type) != "array")
         or (.migrations | all(type == "string" and length > 0 and (startswith("/") | not) and (contains("..") | not)) | not))) then "migrations (a list of relative git pathspecs)"
    elif (has("cron_runs_sql") and .cron_runs_sql != null and (.cron_runs_sql | sel | not)) then "cron_runs_sql (one SELECT statement)"
    elif (has("retention_sql") and .retention_sql != null and (.retention_sql | sel | not)) then "retention_sql (one SELECT statement)"
    else "" end' "$REG" 2>/dev/null) || BADF="the row is not valid JSON"
  if [ -n "$BADF" ]; then
    HAS_CRON=true; HAS_RET=true
    all_sections error "catalog/table-report.d/$P.json: bad $BADF" > "$W/report.json"
  else
    [ "$(jq -r '(.cron_runs_sql // "") != ""' "$REG")" = true ] && HAS_CRON=true
    [ "$(jq -r '(.retention_sql // "") != ""' "$REG")" = true ] && HAS_RET=true
    DSN_ENV=$(jq -r .dsn_env "$REG")
    if ! git -C "$REPO_DIR" rev-parse --git-dir >/dev/null 2>&1; then
      all_sections no-checkout "$REPO_DIR is not a git checkout" > "$W/report.json"
    else
      jq -c --arg checkout "$REPO_DIR" --argjson ea "$EMPTY_AGE" --argjson wc "$WIDE" --argjson id "$IDLE" \
        --argjson dd "$DRYRUN" --argjson sm "$STMT_MS" --argjson rm "$ROWS_MAX" --argjson b "$BATCH" '
        {checkout: $checkout, ref: "origin/main", dsn_env: .dsn_env, schemas: .schemas, migrations: (.migrations // []),
         cron_runs_sql: (.cron_runs_sql // null), retention_sql: (.retention_sql // null),
         empty_age_days: $ea, wide_columns: $wc, idle_days: $id, dryrun_days: $dd,
         statement_timeout_ms: $sm, rows_max: $rm, batch: $b}' "$REG" > "$W/cfg.json"
      DSN=$(ss_token "$P" "$DSN_ENV")
      (cd "$REPO_DIR" && TABLE_REPORT_DSN="$DSN" TABLE_REPORT_CONFIG="$(cat "$W/cfg.json")" \
        timeout "$TIMEOUT_S" nice -n 19 node "$H/bin/lib/table-report.mjs") >"$W/node.out" 2>"$W/node.err"
      rc=$?
      unset DSN
      case "$rc" in
        0)   cp "$W/node.out" "$W/report.json" ;;
        124) all_sections timeout "the read ran past ${TIMEOUT_S}s" > "$W/report.json" ;;
        *)   all_sections error "rc=$rc $(head -1 "$W/node.err" | sed -E 's#postgres(ql)?://[^[:space:]]+#<dsn>#g' | cut -c1-200)" > "$W/report.json" ;;
      esac
    fi
  fi
fi

# The reader's output contract: the four sections, in order, known states,
# rows only on an ok section.
if ! jq -e '(.sections | type) == "array"
    and ([.sections[].section] == ["empty-table", "wide-table", "idle-cron", "dry-run-retention"])
    and all(.sections[]; (.state | IN("ok", "not-configured", "no-dsn", "no-driver", "no-checkout", "timeout", "error"))
        and (if .state == "ok" then ((.rows | type) == "array") and ((.found | type) == "number") else ((.rows // []) | length) == 0 end))' \
    "$W/report.json" >/dev/null 2>&1; then
  log "project=$P table-report FAILED: the reader printed no report ($(head -c 200 "$W/report.json" 2>/dev/null | tr '\n' ' '))"
  exit 1
fi

jq --arg project "$P" --arg box "$BOX" '{project: $project, box: (if $box == "" then null else $box end), sections: .sections}' \
  "$W/report.json" > "$W/body.json"
STATES=$(jq -r '[.sections[].state] | join(",")' "$W/body.json")

if [ "$DRY" = 1 ]; then
  cat "$W/body.json"
  log "project=$P table-report dry-run: not sent sections=$STATES"
  exit 0
fi

if ! _jobs_req_file PUT /api/table-report "$W/body.json" > "$W/resp" \
   || [ "$(jq -r '.project // empty' "$W/resp" 2>/dev/null)" != "$P" ] \
   || [ "$(jq -r '[.sections[]?.state] | join(",")' "$W/resp" 2>/dev/null)" != "$STATES" ]; then
  log "project=$P table-report FAILED: PUT /api/table-report http=${JOBS_HTTP:-none} $(head -c 200 "$W/resp" 2>/dev/null)"
  exit 1
fi
log "project=$P table-report stored=$(jq -r '.stored' "$W/resp") sections=$STATES"

# ONE alert per project for idle crons, only on an ok idle-cron read.
ID="table-report-idle-crons:$P"
if [ "$(jq -r '.sections[] | select(.section == "idle-cron") | .state' "$W/body.json")" = ok ]; then
  N=$(jq -r '.sections[] | select(.section == "idle-cron") | .found' "$W/body.json")
  if [ "$N" -gt 0 ] 2>/dev/null; then
    LIST=$(jq -r '.sections[] | select(.section == "idle-cron") | (.rows | map(.name)) as $n
      | ($n[:3] | join(", ")) + (if .found > 3 then " (+\(.found - 3) more)" else "" end)' "$W/body.json")
    "$H/bin/lane-alert.sh" --severity warn --id "$ID" "$LANE" \
      "$P: $N crons wrote 0 rows on every run for $IDLE days: $LIST" >/dev/null 2>&1 || true
  else
    "$H/bin/lane-alert.sh" --resolve --id "$ID" "$LANE" "$P: no cron wrote 0 rows for $IDLE days" >/dev/null 2>&1 || true
  fi
fi
exit 0
