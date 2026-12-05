#!/bin/bash
# bin/hot-files-split-ticket.sh [--project P] [--dry-run]
# BH-11258 (BH-9925 slice C1): a file that stays on the daily hot-files list
# for HOT_FILES_SPLIT_STREAK_DAYS days in a row gets ONE "Split or generate
# <path>" ticket on its project's own tracker (bin/lib/tracker.sh: GitHub
# Issues, board, Jira or Linear), from the ticket template
# catalog/ticket-templates/hot-file-split-ticket.md (a ticket body, not a model
# prompt, so it is not under prompts/). A missing or unreadable template makes
# each project with a candidate `error`, and nothing is filed.
#
# A lane's output is never its own input: this lane reads the STORED list
# (GET /api/hot-files, written by bin/hot-files-fleet.sh at 04:41Z) and never
# runs the measurer.
#
# For each project fleet.conf puts on THIS box, one at a time:
#   1. GET /api/hot-files?project=P&limit=500 (the route caps it at its
#      list-max row). run null or never ok = `never-measured`; a last good run
#      older than yesterday (UTC) = `stale`; a failed read = `read-failed`.
#      None of them file anything.
#   2. Candidates: kind `file`, days_on_list >= STREAK, last_seen_day >= yesterday.
#   3. tracker_context P; no context = `no-tracker`, nothing sent. No readable
#      template = `error`, nothing sent.
#   4. Per candidate, in list order. The once-memory is the shared once-ledger
#      `ledgers`, kind hot_file_ticket, key "<project> <path>", status
#      open|closed, detail {id,key,url,title,filed_at,streak_start,project,path}:
#      a. a ledger read that fails = `failed` (never file on an unknown);
#      b. row `open`: tracker_read <id>. Open = `linked` (nothing written).
#         Closed = the row is set `closed`, then (c) only for a NEW streak
#         (first_seen_day after the filed_at day), else `closed-same-streak`.
#         Row `closed`: the same new-streak rule;
#      c. tracker_search "<marker>": an OPEN hit whose title holds [<marker>]
#         is `reused`. Else tracker_search "<path>": an OPEN hit titled
#         `Split <path>…` or `Split or generate <path>…` (the next character
#         `:`, `[`, a space or the end) is `reused`. A search that fails =
#         `failed`. `reused` writes the ledger row `open` with the hit;
#      d. past HOT_FILES_SPLIT_MAX_PER_RUN creates for P this run = `deferred`;
#      e. tracker_create, title `Split or generate <path> [<marker>]`. Only an
#         answer with an .id counts as filed; then the ledger row `open`. A
#         ledger write that fails leaves the ticket and its marker, and the
#         marker search stops a second create next run.
# One line per project and one summary line per run go to
# logs/hot-files-split-ticket.log. A project that did not end `ok`, or a
# candidate that failed, gets ONE warn lane-alert per run (id
# hot-files-split-ticket); a clean run resolves it.
#
# --project P   only P, which must be one of this box's projects (rc 2 if not).
# --dry-run     reads only: logs `would: file '<title>'`, writes no ticket and
#               no ledger row, sends no alert.
#
# Knobs (lane_knob hot-files-split-ticket <ENV> <project>,
# catalog/lanes.d/hot-files-split-ticket.json):
#   HOT_FILES_SPLIT_STREAK_DAYS (3)   days in a row on the list, 1..30
#   HOT_FILES_SPLIT_MAX_PER_RUN (1)   tickets created per project per run, 0..20 (0 = report only)
# A value outside its range makes that project `error`, naming the knob; it is
# never clamped.
# Test seams, read ONLY under HARNESS_TEST_SANDBOX=1: HOT_FILES_SPLIT_NOW
# (epoch seconds) pins the clock, HOT_FILES_SPLIT_TRACKER_LIB replaces
# bin/lib/tracker.sh with a fake.
# Dedupe, not a queue: a run already holding locks/hot-files-split-ticket.lock
# makes this one log `skip: already running` and exit 0.
set -uo pipefail
H="${HARNESS:-/root/harness}"
LOG="$H/logs/hot-files-split-ticket.log"
LANE=hot-files-split-ticket
TPL="$H/catalog/ticket-templates/hot-file-split-ticket.md"
ONLY=""; DRY=0
usage() { echo "usage: hot-files-split-ticket.sh [--project P] [--dry-run]" >&2; exit 2; }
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
lane_gate_or_exit hot-files-split-ticket
lane_env_apply hot-files-split-ticket
# shellcheck source=bin/lib/hub-box.sh
. "$H/bin/lib/hub-box.sh" || exit 0
TRK_LIB="$H/bin/lib/tracker.sh"
if [ "${HARNESS_TEST_SANDBOX:-0}" = 1 ] && [ -n "${HOT_FILES_SPLIT_TRACKER_LIB:-}" ]; then
  TRK_LIB=$HOT_FILES_SPLIT_TRACKER_LIB
fi
# shellcheck source=bin/lib/tracker.sh
. "$TRK_LIB" || { log "skip: cannot load $TRK_LIB"; exit 0; }

exec 8>"$H/locks/hot-files-split-ticket.lock"
if ! flock -n 8; then log "skip: already running"; exit 0; fi

BOX=$(local_box_name)
[ -n "$BOX" ] || { log "skip: this box has no fleet name"; exit 0; }
export FLEET_CONF="${FLEET_CONF:-$H/fleet.conf}"
PROJECTS=$("$H/bin/fleet-conf.sh" --projects-on-box "$BOX" 2>/dev/null)
if [ -n "$ONLY" ]; then
  grep -qxF -- "$ONLY" <<<"$PROJECTS" \
    || { echo "hot-files-split-ticket: $ONLY is not a project on box $BOX" >&2; exit 2; }
  PROJECTS=$ONLY
fi
[ -n "$PROJECTS" ] || { log "box=$BOX projects=0: nothing to check"; exit 0; }

NOW=$(date -u +%s)
if [ "${HARNESS_TEST_SANDBOX:-0}" = 1 ] && [[ "${HOT_FILES_SPLIT_NOW:-}" =~ ^[0-9]+$ ]]; then NOW=$HOT_FILES_SPLIT_NOW; fi
TODAY=$(date -u -d "@$NOW" +%F)
YESTERDAY=$(date -u -d "@$((NOW - 86400))" +%F)
NOW_ISO=$(date -u -d "@$NOW" +%FT%TZ)

W=$(mktemp -d "${TMPDIR:-/tmp}/hot-files-split.XXXXXX") || exit 1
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

# render <out> — the template with every {{KEY}} replaced by ENVIRON["HF_KEY"].
# ENVIRON and index(), never sed or gsub: a path can hold `/`, `&`, `|` or `\`.
# (bin/hotspot-split-ticket.sh's renderer.)
render() {
  awk '{
    line = $0; out = ""
    while ((i = index(line, "{{")) > 0) {
      j = index(substr(line, i + 2), "}}")
      if (j == 0) break
      key = substr(line, i + 2, j - 1)
      out = out substr(line, 1, i - 1) (("HF_" key) in ENVIRON ? ENVIRON["HF_" key] : substr(line, i, j + 3))
      line = substr(line, i + j + 3)
    }
    print out line
  }' "$TPL" > "$1"
}

CHECKS_SCHEMA='- The generated client is identical before and after the split (diff the generated output).
- `prisma migrate diff --exit-code` between the old schema and the split schema is empty.
- The drift check (CI) reads the new folder and fails on a hand edit of the generated file.
- The docs page for the schema is generated from the folder, not edited by hand.'
CHECKS_FILE='- A script generates this file from one small file per change, in a folder.
- CI fails a hand edit of the generated file.
- Two PRs that each add an entry add two files and do not conflict.'

# ticket_hit <json-array> <marker> <path> — the first OPEN row that is this
# file's ticket: its title holds [<marker>], or is `Split <path>` / `Split or
# generate <path>` followed by `:`, `[`, a space or nothing. One object or nothing.
ticket_hit() {
  jq -c --arg m "[$2]" --arg p "$3" '
    def after($t; $pre): ($t | startswith($pre))
      and (($t | length) == ($pre | length) or ([":", "[", " "] | index($t[($pre | length):(($pre | length) + 1)])) != null);
    [ .[]? | select((.state // "") == "open") | (.title // "") as $t
      | select(($t | contains($m)) or after($t; "Split " + $p) or after($t; "Split or generate " + $p)) ][0] // empty' <<<"$1" 2>/dev/null
}

# ledger_open <key> <hit-json> <path> <streak-start> — write the row `open` from
# a create answer or a search hit. rc 1 when the write failed.
ledger_open() {
  local d
  d=$(jq -c --arg f "$NOW_ISO" --arg s "$4" --arg pr "$P" --arg pa "$3" '
    {id: (.id | tostring), key: ((.key // .id) | tostring), url: (.url // null), title: (.title // null),
     filed_at: $f, streak_start: $s, project: $pr, path: $pa}' <<<"$2") || return 1
  job_ledger_put hot_file_ticket "$1" open "$d"
}

N=0; NOK=0; NSKIP=0; T_FILED=0; T_FAILED=0; BADLIST=""
while IFS= read -r P; do
  [ -n "$P" ] || continue
  N=$((N+1))
  if lane_paused "$LANE" "$P"; then
    NSKIP=$((NSKIP+1)); log "box=$BOX project=$P skip: ${LANE_PAUSED_WHY:-paused}"; continue
  fi
  STATUS=ok; DETAIL=""; ROWS=0; CAND=0; LINKED=0; REUSED=0; FILED=0; DEFERRED=0; SAME=0; FAILED=0
  STREAK=$(knob HOT_FILES_SPLIT_STREAK_DAYS "$P" 3 1 30) \
    || { STATUS=error; DETAIL="HOT_FILES_SPLIT_STREAK_DAYS=$STREAK is not a whole number in 1..30"; }
  MAXRUN=$(knob HOT_FILES_SPLIT_MAX_PER_RUN "$P" 1 0 20) \
    || { STATUS=error; DETAIL="HOT_FILES_SPLIT_MAX_PER_RUN=$MAXRUN is not a whole number in 0..20"; }
  if [ "$STATUS" = ok ]; then
    if ! _jobs_req GET "/api/hot-files?project=$P&limit=500" > "$W/list.json" 2>/dev/null \
       || ! jq -e '(.hot_files | type) == "array"' "$W/list.json" >/dev/null 2>&1; then
      STATUS=read-failed; DETAIL="GET /api/hot-files http=${JOBS_HTTP:-none}"
    fi
  fi
  if [ "$STATUS" = ok ]; then
    ROWS=$(jq '.hot_files | length' "$W/list.json")
    [ "$(jq -r '.truncated == true' "$W/list.json")" = true ] && log "box=$BOX project=$P note: the list is truncated at $ROWS rows; ranked by changed_prs, so the rows kept are the hottest"
    LASTOK=$(jq -r '.run.last_ok_at // ""' "$W/list.json")
    if [ "$(jq -r '.run == null' "$W/list.json")" = true ] || [ -z "$LASTOK" ]; then
      STATUS=never-measured
    elif [[ "${LASTOK:0:10}" < "$YESTERDAY" ]]; then
      STATUS=stale; DETAIL="last good list ${LASTOK:0:10}"
    fi
  fi
  if [ "$STATUS" = ok ]; then
    jq -c --argjson s "$STREAK" --arg y "$YESTERDAY" '.hot_files[]
      | select(.kind == "file" and (.days_on_list | type) == "number" and .days_on_list >= $s
               and (.last_seen_day // "") >= $y)' "$W/list.json" > "$W/cand.jsonl"
    CAND=$(wc -l < "$W/cand.jsonl" | tr -d ' ')
  fi
  if [ "$STATUS" = ok ] && [ "$CAND" -gt 0 ] && ! { [ -f "$TPL" ] && [ -r "$TPL" ]; }; then
    STATUS=error; DETAIL="no readable ticket template ${TPL#"$H"/}"
  fi
  if [ "$STATUS" = ok ] && [ "$CAND" -gt 0 ]; then
    TRK_CTX_MISSING=""
    tracker_context "$P" "$LANE" >/dev/null 2>&1 || { STATUS=no-tracker; DETAIL="tracker context: ${TRK_CTX_MISSING:-unknown}"; }
  fi
  if [ "$STATUS" = ok ] && [ "$CAND" -gt 0 ]; then
    while IFS= read -r row; do
      path=$(jq -r '.name' <<<"$row"); first=$(jq -r '.first_seen_day // ""' <<<"$row")
      key="$P $path"
      if [ "${#key}" -gt 512 ]; then FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: ledger key longer than 512 characters: ${path:0:120}…"; continue; fi
      lrow=$(job_ledger_row hot_file_ticket "$key"); lrc=$?
      if [ "$lrc" != 0 ] && [ "$lrc" != 2 ]; then FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: ledger read for $path (http=${JOBS_HTTP:-none}); not filed"; continue; fi
      if [ "$lrc" = 0 ]; then
        lst=$(jq -r '.status' <<<"$lrow"); ldet=$(jq -r '.detail' <<<"$lrow")
        jq -e 'type == "object"' >/dev/null 2>&1 <<<"$ldet" || ldet='{}'
        filed_day=$(jq -r '(.filed_at // .streak_start // "")[0:10]' <<<"$ldet")
        if [ "$lst" = open ]; then
          tid=$(jq -r '.id // "" | tostring' <<<"$ldet")
          if [ -z "$tid" ]; then FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: ledger row for $path has no ticket id"; continue; fi
          if ! tracker_read "$tid" > "$W/read.json" 2>/dev/null \
             || ! tst=$(jq -er '.state | select(. == "open" or . == "closed")' "$W/read.json" 2>/dev/null); then
            FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: tracker read of $tid for $path; not filed"; continue
          fi
          if [ "$tst" = open ]; then LINKED=$((LINKED+1)); log "box=$BOX project=$P linked: $path -> $(jq -r '.key // .id' <<<"$ldet") (open)"; continue; fi
          if [ "$DRY" = 1 ]; then log "would: mark the ledger row of $path closed"
          elif ! job_ledger_put hot_file_ticket "$key" closed "$ldet"; then
            FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: ledger write closed for $path"; continue
          fi
        fi
        # Closed: a new ticket only for a NEW streak (the file left the list
        # and came back). A row we cannot date is the same streak.
        if [ -z "$filed_day" ] || [ -z "$first" ] || ! [[ "$first" > "$filed_day" ]]; then
          SAME=$((SAME+1)); log "box=$BOX project=$P closed-same-streak: $path (ticket closed, streak since $first)"; continue
        fi
      fi
      marker="hot-$(printf '%s' "$key" | sha1sum | cut -c1-12)"
      if ! tracker_search "$marker" > "$W/s1.json" 2>/dev/null; then
        FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: tracker search for $marker ($path); not filed"; continue
      fi
      hit=$(ticket_hit "$(cat "$W/s1.json")" "$marker" "$path")
      if [ -z "$hit" ] && [ "${#path}" -le 200 ] && ! [[ "$path" =~ [[:cntrl:]] ]]; then
        if ! tracker_search "$path" > "$W/s2.json" 2>/dev/null; then
          FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: tracker search for $path; not filed"; continue
        fi
        hit=$(ticket_hit "$(cat "$W/s2.json")" "$marker" "$path")
      fi
      if [ -n "$hit" ]; then
        REUSED=$((REUSED+1)); log "box=$BOX project=$P reused: $path -> $(jq -r '.key // .id' <<<"$hit") (open, found by search)"
        if [ "$DRY" = 1 ]; then log "would: write the ledger row of $path open"
        elif ! ledger_open "$key" "$hit" "$path" "$first"; then
          FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: ledger write open for $path"
        fi
        continue
      fi
      if [ "$FILED" -ge "$MAXRUN" ]; then DEFERRED=$((DEFERRED+1)); log "box=$BOX project=$P deferred: $path (HOT_FILES_SPLIT_MAX_PER_RUN=$MAXRUN)"; continue; fi
      title="Split or generate $path [$marker]"
      case "$path" in *.prisma|*schema.sql) checks=$CHECKS_SCHEMA ;; *) checks=$CHECKS_FILE ;; esac
      printf '%s\n' "$title" > "$W/title"
      HF_PROJECT=$P HF_PATH=$path HF_CHANGED=$(jq -r '.changed_prs' <<<"$row") HF_PR_MERGES=$(jq -r '.pr_merges' <<<"$row") \
        HF_SHARE=$(jq -r 'if .pr_merges > 0 then (.changed_prs * 100 / .pr_merges | floor) else "?" end' <<<"$row") \
        HF_DAYS=$(jq -r '.window_days' <<<"$row") HF_STREAK=$(jq -r '.days_on_list' <<<"$row") \
        HF_SINCE=$(jq -r '.since // "?"' <<<"$row") HF_UNTIL=$(jq -r '.until // "?"' <<<"$row") \
        HF_MARKER=$marker HF_CHECKS=$checks render "$W/body"
      if [ ! -s "$W/body" ]; then FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: the ticket body for $path rendered empty; not filed"; continue; fi
      if [ "$DRY" = 1 ]; then FILED=$((FILED+1)); log "would: file '$title'"; continue; fi
      if ! TRK_CREATE_IDEM=$marker TRK_BOARD_ORIGIN=harness_triage tracker_create "$W/title" "$W/body" > "$W/created.json" 2>"$W/created.err" \
         || [ -z "$(jq -r '.id // empty | tostring' "$W/created.json" 2>/dev/null)" ]; then
        FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: create for $path: $(head -c 200 "$W/created.err"); no ledger row without a ticket"; continue
      fi
      FILED=$((FILED+1))
      hit=$(jq -c --arg t "$title" '. + {title: (.title // $t)}' "$W/created.json")
      log "box=$BOX project=$P filed: $(jq -r '.key // .id' <<<"$hit") $title"
      if ! ledger_open "$key" "$hit" "$path" "$first"; then
        FAILED=$((FAILED+1)); log "box=$BOX project=$P failed: ledger write open for $path; the ticket's marker $marker stops a second create"
      fi
    done < "$W/cand.jsonl"
  fi
  log "box=$BOX project=$P status=$STATUS rows=$ROWS candidates=$CAND linked=$LINKED reused=$REUSED filed=$FILED deferred=$DEFERRED closed_same_streak=$SAME failed=$FAILED dry_run=$DRY${DETAIL:+ detail=$DETAIL}"
  T_FILED=$((T_FILED+FILED)); T_FAILED=$((T_FAILED+FAILED))
  if [ "$STATUS" = ok ] && [ "$FAILED" = 0 ]; then NOK=$((NOK+1))
  elif [ "$STATUS" = ok ]; then BADLIST="$BADLIST $P=failed:$FAILED"
  else BADLIST="$BADLIST $P=$STATUS"; fi
done <<< "$PROJECTS"

log "box=$BOX projects=$N ok=$NOK skipped=$NSKIP filed=$T_FILED failed=$T_FAILED dry_run=$DRY"
if [ "$DRY" = 0 ]; then
  if [ -n "$BADLIST" ]; then
    "$H/bin/lane-alert.sh" --severity warn --id "$LANE" "$LANE" \
      "hot-file split tickets on $BOX did not finish:$BADLIST (logs/hot-files-split-ticket.log)" >/dev/null 2>&1 || true
  else
    "$H/bin/lane-alert.sh" --resolve --id "$LANE" "$LANE" "hot-file split tickets on $BOX run clean again." >/dev/null 2>&1 || true
  fi
fi
exit 0
