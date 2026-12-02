#!/bin/bash
# bin/builds-retention.sh [--dry-run] — the retention rule for builds/. Every
# box, daily at 04:27Z (cron/lanes/737-builds-retention.cron; the hub behind its
# hub lease). Each box retains its own builds/. No LLM call.
#
# It MOVES settled build-dir groups older than the window from builds/ to
# builds-archive/<YYYYMM>/<dir> (a rename on the same filesystem) and writes
# one row per moved dir to builds-archive/index.tsv (bin/lib/build-archive.sh).
# Nothing is deleted: a restore is one `mv` back plus deleting the index row.
#
# A GROUP is every dir whose name parses to one (project, KEY): <p>-<K>-<ts>,
# pool-, fly-, -remote<ts>[-n], -r2-/-rerun- (ba_parse). A group moves only
# whole and only when every rule holds; the first rule that fails is the
# group's kept reason in the run line:
#   no-stamp     a dir name with no build stamp (a hand-made dir). Kept with no
#                end: the name gives no age and no group, and a hand delete
#                under builds/ is an operator's call, not this lane's
#   young        a name stamp, or the mtime of a RESULT or COMMENTED, is newer
#                than cut = now - (window_days + 1) days
# RULE 1, a group with a dir whose RESULT line 1 starts PR_MERGED:
#   unswept      a dir with RESULT and no COMMENTED, RELAYED or DEFERRED, line
#                1 not QUEUED_FLY/BUILD_DEFERRED: it waits for the results
#                sweep or bin/orphan-reconcile.sh to write the close-out marker.
#                Kept with no end: an unswept dir is a close-out comment still
#                owed to a client, and a move would hide that debt from the sweep
#   remote-json  state/remote-results/<p>/<K>.json exists: it waits for staging
#                to consume the json (rrc_json_consume). Kept with no end: the
#                build dir and its -remote dir are the dedupe evidence staging
#                reads (bin/lib/rt/staging.sh), and a move could let a later
#                stage post a second close-out comment
#   live         locks/build-key-<p>-<K>.lock is held
#   collision    a dir already archived (index row or archive path); +1 error
#   relay-parked a pool- dir's sent relay json is still owed to its box: the
#                rr-relay row is parked and no rr-consumed row exists
#                (bin/lib/rr-relay.sh rrr_open; BH-8364). The LAST check, so a
#                read goes only to a group no other rule keeps. An outage, no
#                row or no lib is no keep
#   relay-deferred  relay_reads_max reads were spent before a pool- dir of the
#                group was read; a later run reads it, oldest group first
# RULE 2, `settled`, a group with no PR_MERGED dir (BH-7931):
#   not-merged   settled_window_days is 0 (rule 2 off)
#   unswept      as rule 1, but a SUPERSEDED or TERMINAL custody marker also
#                closes a dir out
#   settled-young  a name stamp, or the mtime of any dir of the group or any
#                file at depth 1 in it, is newer than now - (settled_window_days
#                + 1) days
#   remote-json, collision  as rule 1
#   live         as rule 1, or a claim file state/claims/<p>/<K> exists
#   then the group moves when ONE of these holds:
#     superseded    a dir has a SUPERSEDED marker, or another group of the
#                   same project has the same job.json ticket_id (not `-`) and
#                   a newer name stamp
#     all-terminal  every dir has a RESULT whose line 1 starts FAILED,
#                   BUILD_DEFERRED, CLOSED or NEEDS_HUMAN_VERDICT
#     closed        the ticket is closed (bin/lib/ticket-state.sh tks_state,
#                   through the tracker contract; one read per ticket per run)
#   else it is kept:
#     settled-open        the ticket is open
#     tracker-unreadable  a failed read or a rate limit (after the first rc
#                         75 the run reads no more tickets; the group is read
#                         again next run), or no ticket id and a newest name
#                         stamp younger than unreadable_age_days + 1. An older
#                         no-id group moves (no-ticket-aged in the ends line)
#     tracker-budget      tracker_reads_max reads were already spent this run
#   and a group that would move is last checked for relay-parked and
#   relay-deferred, as rule 1
#
# Settings rows (setting_get; a missing row, an outage or a bad value uses the
# code default, named in the run line as `(default)`):
#   builds_retention.window_days          14    days (rule 1)
#   builds_retention.settled_window_days  30    days (rule 2); 0 = rule 2 off
#   builds_retention.dry_run              1     1 = list only; --dry-run forces 1
#   builds_retention.max_dirs             2000  dirs per run; the run stops
#                                               between groups (capped=1) and
#                                               the next day drains the rest
#   builds_retention.tracker_reads_max    200   tracker reads per run (rule 2)
#   builds_retention.relay_reads_max      200   rr-relay reads per run
#                                               (relay-parked); 0 = no reads
#   builds_retention.unreadable_age_days  30    days; 0 = no age end
#   builds_retention.growth_moved_min     10    growth alert; 0 = off
#   builds_retention.growth_span_days     4     growth alert window
# The flip of dry_run is an operator step: docs/HARNESS-COORDINATION.md.
#
# Per dir: the index row first, then `mv -T -n`, then a check that the source
# is gone and the destination is a dir. A failed move appends a tombstone row
# (result1 MOVE_FAILED) and counts an error; the live dir stays.
# Dry run: logs/builds-retention-dryrun.txt (<dir> TAB <relpath>), no move.
#
# One line per run in logs/builds-retention.log:
#   <ts> run dry=<0|1> window=<d>[(default)] cut=<YYYYMMDDHHMM> dirs=<n>
#   groups=<n> eligible_groups=<n> moved=<n> would_move=<n> kept no-stamp=<n>
#   young=<n> not-merged=<n> unswept=<n> remote-json=<n> live=<n>
#   collision=<n> settled-open=<n> settled-young=<n> tracker-unreadable=<n>
#   tracker-budget=<n> capped=<0|1> errors=<n> settled=<d>[(default)]
#   tracker_reads=<n> wall=<s>s
# and, just before it:
#   <ts> ends no-ticket-aged=<n> unreadable_age_days=<d>[(default)]
#   (eligible groups only)
# and, between the two when the rr-relay lib is loaded:
#   <ts> relay relay-parked=<n> relay_reads=<n> relay_deferred=<n> relay_reads_max=<n>
#   relay_deferred_dirs=<n> relay_days=<n|->
# relay_deferred counts groups, relay_deferred_dirs their unread pool- dirs, and
# relay_days = ceil(relay_deferred_dirs / relay_reads_max), the daily runs the
# backlog needs at the cap (`-` when the cap is 0).
#   | <ts> already running | <ts> cross-fs (no move)
#
# Exit 0 on every path. Alerts (bin/lane-alert.sh, warn):
#   builds-retention:cross-fs  builds/ and builds-archive/ on two filesystems
#   builds-retention:errors    errors > 0; a clean run resolves it
#   builds-retention:drain     a real run hit max_dirs and the previous run
#                              line (less than 48 h old) was also real and
#                              capped; a real run that is not capped resolves
#                              it, a dry run does neither
#   builds-retention:growth    the last 3 run lines are real, at most
#                              growth_span_days old, `dirs` strictly rises and
#                              each `moved` is under growth_moved_min; a real
#                              run where that is false resolves it, a dry run
#                              does neither
#
# Env (test seams, not settable): BUILDS_RETENTION_NOW (epoch seconds for the
# clock), BUILDS_RETENTION_FORCE_XFS=1 (act as if cross-filesystem),
# BUILDS_RETENTION_TICKET_STATE_FILE (the ticket-state fake, bin/lib/ticket-state.sh).
# OFF: flags/lane-off-builds-retention (bin/harness-ctl.sh off builds-retention).
# Registry: catalog/lanes.d/builds-retention.json.
# Doc: docs/notes/2026-10-19-BH-7437-builds-retention.md,
#      docs/notes/2026-10-22-BH-7931-builds-retention-settled.md,
#      docs/notes/2026-11-30-BH-11154-cleanup-lane-ends.md.
set -uo pipefail
H="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"

# Lowest CPU and IO priority. Re-exec once; the pid stays the same.
if [ -z "${BUILDS_RETENTION_NICED:-}" ]; then
  export BUILDS_RETENTION_NICED=1
  if command -v ionice >/dev/null 2>&1 && ionice -c3 true 2>/dev/null; then
    exec nice -n 19 ionice -c3 "$0" "$@"
  fi
  exec nice -n 19 "$0" "$@"
fi

FORCE_DRY=0
[ "${1:-}" = "--dry-run" ] && FORCE_DRY=1

. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$SELF/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }

# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit builds-retention
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply builds-retention

# shellcheck source=bin/lib/build-archive.sh
. "$SELF/lib/build-archive.sh" || exit 0
# shellcheck source=bin/lib/ticket-state.sh
. "$SELF/lib/ticket-state.sh" 2>/dev/null || true

mkdir -p "$H/logs" "$H/locks" 2>/dev/null
LOG="$H/logs/builds-retention.log"
NOW="${BUILDS_RETENTION_NOW:-}"
[[ $NOW =~ ^[0-9]+$ ]] || NOW=$(date -u +%s)
BA_NOW_ISO=$(date -u -d "@$NOW" +%FT%TZ)
line() { printf '%s %s\n' "$BA_NOW_ISO" "$1" >> "$LOG"; }
alert() { "$SELF/lane-alert.sh" "$@" >/dev/null 2>&1 || true; }

exec 8>>"$H/locks/builds-retention.lock"
flock -n 8 || { line "already running"; exit 0; }

# shellcheck source=bin/jobs-client.sh
. "$SELF/jobs-client.sh" >/dev/null 2>&1 || true
set -uo pipefail
# shellcheck source=bin/lib/rr-relay.sh
. "$SELF/lib/rr-relay.sh" 2>/dev/null || true
# knob <key> <default> <pattern> — the row value when it matches, else the
# default with `(default)` in KNOB_TAG.
knob() {
  local v=""
  KNOB_TAG=""
  command -v setting_get >/dev/null 2>&1 && v=$(setting_get "$1" 2>/dev/null | tr -d '[:space:]')
  if [[ $v =~ $3 ]]; then KNOB="$v"; else KNOB="$2"; KNOB_TAG="(default)"; fi
}
knob builds_retention.window_days 14 '^[1-9][0-9]{0,3}$'; WIN="$KNOB"; WIN_TAG="$KNOB_TAG"
knob builds_retention.dry_run 1 '^[01]$'; DRY="$KNOB"
knob builds_retention.max_dirs 2000 '^[1-9][0-9]{0,6}$'; MAX="$KNOB"
knob builds_retention.settled_window_days 30 '^(0|[1-9][0-9]{0,3})$'; SWIN="$KNOB"; SWIN_TAG="$KNOB_TAG"
knob builds_retention.tracker_reads_max 200 '^[1-9][0-9]{0,4}$'; TRMAX="$KNOB"
# 200 is the documented fallback of the settings row builds_retention.relay_reads_max.
knob builds_retention.relay_reads_max 200 '^(0|[1-9][0-9]{0,4})$'; RRMAX="$KNOB"
# 30 is the documented fallback of the settings row builds_retention.unreadable_age_days.
knob builds_retention.unreadable_age_days 30 '^(0|[1-9][0-9]{0,3})$'; UAGE="$KNOB"; UAGE_TAG="$KNOB_TAG"
# 10 is the documented fallback of the settings row builds_retention.growth_moved_min.
knob builds_retention.growth_moved_min 10 '^(0|[1-9][0-9]{0,5})$'; GMMIN="$KNOB"
# 4 is the documented fallback of the settings row builds_retention.growth_span_days.
knob builds_retention.growth_span_days 4 '^[1-9][0-9]{0,2}$'; GSPAN="$KNOB"
[ "$FORCE_DRY" = 1 ] && DRY=1

B="$H/builds"
AR=$(ba_root "$H")
CUT_E=$(( NOW - (WIN + 1) * 86400 ))
CUT=$(date -u -d "@$CUT_E" +%Y%m%d%H%M%S)
[ -d "$B" ] || { line "run dry=$DRY window=$WIN$WIN_TAG cut=${CUT:0:12} dirs=0 (no builds/)"; exit 0; }
mkdir -p "$AR" 2>/dev/null

# ── cross-filesystem refusal: a move must be a rename ───────────────────────
if [ "${BUILDS_RETENTION_FORCE_XFS:-0}" = 1 ] \
   || [ "$(stat -c %d "$B" 2>/dev/null)" != "$(stat -c %d "$AR" 2>/dev/null)" ]; then
  alert --id builds-retention:cross-fs --severity warn builds-retention \
    "builds/ and builds-archive/ are on different filesystems. builds-retention moved nothing. Put builds-archive/ on the builds/ filesystem."
  line "cross-fs (no move) dry=$DRY window=$WIN$WIN_TAG"
  exit 0
fi

REF=$(mktemp "${TMPDIR:-/tmp}/bret-ref.XXXXXX") || { line "run failed (mktemp)"; exit 0; }
SREF=""
trap 'rm -f "$REF" ${SREF:+"$SREF"}' EXIT
touch -d "@$CUT_E" "$REF"
# Rule 2's cut: now - (settled_window_days + 1) days. 0 = rule 2 off.
SCUT=""
if [ "$SWIN" -gt 0 ]; then
  SCUT_E=$(( NOW - (SWIN + 1) * 86400 ))
  SCUT=$(date -u -d "@$SCUT_E" +%Y%m%d%H%M%S)
  SREF=$(mktemp "${TMPDIR:-/tmp}/bret-sref.XXXXXX") || { line "run failed (mktemp)"; exit 0; }
  touch -d "@$SCUT_E" "$SREF"
fi

# The age end of a no-ticket group (unreadable_age_days): its newest name stamp
# is older than now - (N + 1) days. Empty = the end is off (the row is 0).
UCUT=""
[ "$UAGE" -gt 0 ] && UCUT=$(date -u -d "@$(( NOW - (UAGE + 1) * 86400 ))" +%Y%m%d%H%M%S)

# ── the archived names, read once ───────────────────────────────────────────
declare -A INDEXED=()
IDX=$(ba_index "$H")
if [ -r "$IDX" ]; then
  while IFS=$'\t' read -r _ d _ _ _ _ r1; do
    case "$d" in ''|\#*) continue ;; esac
    if [ "$r1" = MOVE_FAILED ]; then unset "INDEXED[$d]"; else INDEXED[$d]=1; fi
  done < "$IDX"
fi

# ── one readdir, grouped by (project, KEY) ──────────────────────────────────
# A name that parses to no key is counted in no-stamp on its own (a hand-made
# dir such as cost-rows-db-20260902). A name with a key and no stamp makes its
# whole group no-stamp.
declare -A GDIRS=() GNEW=() GBAD=() GMAX=()
NDIRS=0; NOSTAMP=0
KRE='^(pool-|fly-)?([a-z0-9][a-z0-9-]*)-([A-Z][A-Z0-9]*-[0-9]+(\.[0-9]+)*)(-|$)'
while IFS= read -r n; do
  [ -n "$n" ] || continue
  NDIRS=$((NDIRS + 1))
  if ba_parse "$n"; then
    g="$BA_P"$'\t'"$BA_K"
    GDIRS[$g]+="$n"$'\t'"$BA_STAMP"$'\n'
    [[ $BA_STAMP < $CUT ]] || GNEW[$g]=1
    [[ ${GMAX[$g]:-} > $BA_STAMP ]] || GMAX[$g]="$BA_STAMP"
  elif [[ $n =~ $KRE ]]; then
    g="${BASH_REMATCH[2]}"$'\t'"${BASH_REMATCH[3]}"
    GDIRS[$g]+=""; GBAD[$g]=1
  else
    NOSTAMP=$((NOSTAMP + 1))
  fi
done < <(find "$B" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null)

# ── rule 2: the ticket id of every dir, one grep pass (no jq, no RESULT) ─────
# TID[<dir>] is job.json's ticket_id. PTMAX[<p> TAB <id>] is the newest group
# stamp (GMAX) of any group of project p that holds ticket id; an older group
# of that ticket is superseded.
declare -A TID=() PTMAX=() TCACHE=()
if [ "$SWIN" -gt 0 ]; then
  while IFS= read -r l; do
    n="${l%%/job.json:*}"; n="${n##*/}"
    [ -z "${TID[$n]+x}" ] || continue
    v="${l#*/job.json:}"; v="${v#*:}"; v="${v//[\"[:space:]]/}"
    TID[$n]="$v"
  done < <(find "$B" -mindepth 2 -maxdepth 2 -name job.json -exec grep -o -H -E '"ticket_id"[[:space:]]*:[[:space:]]*("[^"]*"|[0-9]+)' {} + 2>/dev/null)
  for g in "${!GDIRS[@]}"; do
    [ -n "${GMAX[$g]:-}" ] || continue
    p="${g%%$'\t'*}"
    while IFS=$'\t' read -r n _; do
      v="${TID[$n]:-}"
      case "$v" in ''|-) continue ;; esac
      ck="$p"$'\t'"$v"
      [[ ${PTMAX[$ck]:-} > ${GMAX[$g]} ]] || PTMAX[$ck]="${GMAX[$g]}"
    done <<<"${GDIRS[$g]}"
  done
fi
TREADS=0; TRL=0; RRREADS=0; RRDEF=0; RRDEFD=0

declare -A KEPT=([no-stamp]=$NOSTAMP [young]=0 [not-merged]=0 [unswept]=0 [remote-json]=0 [relay-parked]=0 [relay-deferred]=0
                 [live]=0 [collision]=0 [settled-open]=0 [settled-young]=0 [tracker-unreadable]=0 [tracker-budget]=0)
# ENDS counts the eligible groups that a keep with an age end let go. GENDS is
# the list for the group judge() looks at now.
declare -A ENDS=([no-ticket-aged]=0)
GENDS=""
NGROUPS=${#GDIRS[@]}
ELIG=0; MOVED=0; WOULD=0; CAPPED=0; ERRS=0; DONE=0
LIST="$H/logs/builds-retention-dryrun.txt"
[ "$DRY" = 1 ] && : > "$LIST"

# relay_owed <p> <k> <group> — the LAST check before a group moves, so a read
# goes only to a group that no other rule keeps. rc 1 with KEPT_WHY=relay-parked
# when a pool- dir of the group has a sent relay json still owed to its box
# (rrr_open rc 0). rc 1 with KEPT_WHY=relay-deferred when relay_reads_max reads
# were already spent before a pool- dir of the group was read: the group counts
# once in relay_deferred, its pool- dirs that were not read in
# relay_deferred_dirs, and a later run reads it (oldest group first). An
# rrr_open rc 1 or 2, a non-pool dir, no lib or a cap of 0 is rc 0, the answer
# before BH-8364.
relay_owed() {
  local n s unread=0 capped=0
  command -v rrr_open >/dev/null 2>&1 && [ "$RRMAX" -gt 0 ] || return 0
  while IFS=$'\t' read -r n s; do
    case "$n" in pool-*) ;; *) continue ;; esac
    if [ "$capped" = 1 ] || [ "$RRREADS" -ge "$RRMAX" ]; then capped=1; unread=$((unread + 1)); continue; fi
    RRREADS=$((RRREADS + 1))
    if rrr_open "$1" "$2" "$n" </dev/null; then KEPT_WHY=relay-parked; return 1; fi
  done <<<"${GDIRS[$3]}"
  [ "$capped" = 1 ] || return 0
  RRDEF=$((RRDEF + 1)); RRDEFD=$((RRDEFD + unread))
  KEPT_WHY=relay-deferred; return 1
}

# judge <group> — rc 0 eligible, else KEPT_WHY names the rule. File reads and
# stats happen only here, for groups whose every name is past the cut.
judge() {
  local g="$1" p="${1%%$'\t'*}" k="${1#*$'\t'}" n s d l merged=0 unsw=0 unsw2=0 term=1 sup=0 lk
  KEPT_WHY=""
  [ -z "${GBAD[$g]:-}" ] || { KEPT_WHY=no-stamp; return 1; }
  [ -z "${GNEW[$g]:-}" ] || { KEPT_WHY=young; return 1; }
  while IFS=$'\t' read -r n s; do
    [ -n "$n" ] || continue
    d="$B/$n"
    if [[ -e $d/RESULT && $d/RESULT -nt $REF ]] || [[ -e $d/COMMENTED && $d/COMMENTED -nt $REF ]]; then
      KEPT_WHY=young; return 1
    fi
  done <<<"${GDIRS[$g]}"
  # unsw2 and term serve rule 2 only: a SUPERSEDED or TERMINAL custody marker
  # (bin/fly-pool.sh pool_custody_sweep) is a close-out there too; term = every
  # dir has a RESULT whose line 1 starts with a terminal word.
  while IFS=$'\t' read -r n s; do
    [ -n "$n" ] || continue
    d="$B/$n"
    [ -f "$d/SUPERSEDED" ] && sup=1
    [ -f "$d/RESULT" ] || { term=0; continue; }
    l=$(head -n 1 "$d/RESULT" 2>/dev/null)
    case "$l" in PR_MERGED*) merged=1 ;; esac
    case "$l" in FAILED*|BUILD_DEFERRED*|CLOSED*|NEEDS_HUMAN_VERDICT*) ;; *) term=0 ;; esac
    [ -f "$d/COMMENTED" ] && continue
    [ -f "$d/RELAYED" ] && continue
    [ -f "$d/DEFERRED" ] && continue
    case "$l" in QUEUED_FLY*|BUILD_DEFERRED*) continue ;; esac
    unsw=1
    [ -f "$d/SUPERSEDED" ] || [ -f "$d/TERMINAL" ] || unsw2=1
  done <<<"${GDIRS[$g]}"
  if [ "$merged" = 0 ]; then
    [ "$SWIN" -gt 0 ] || { KEPT_WHY=not-merged; return 1; }
    settled "$g" "$unsw2" "$term" "$sup"; return
  fi
  [ "$unsw" = 0 ] || { KEPT_WHY=unswept; return 1; }
  [ ! -e "$H/state/remote-results/$p/$k.json" ] || { KEPT_WHY=remote-json; return 1; }
  lk="$H/locks/build-key-$p-$k.lock"
  if [ -e "$lk" ] && ! { flock -n 7 ; } 7<"$lk" 2>/dev/null; then KEPT_WHY=live; return 1; fi
  while IFS=$'\t' read -r n s; do
    [ -n "$n" ] || continue
    if [ -n "${INDEXED[$n]:-}" ] || [ -e "$AR/${s:0:6}/$n" ]; then KEPT_WHY=collision; return 1; fi
  done <<<"${GDIRS[$g]}"
  relay_owed "$p" "$k" "$g"
}

# settled <group> <unswept> <all-terminal> <superseded-marker> — rule 2 for a
# group with no PR_MERGED dir. rc 0 eligible, else KEPT_WHY.
settled() {
  local g="$1" p="${1%%$'\t'*}" k="${1#*$'\t'}" n s v ids="" id ck st rc lk
  local dirs=()
  [ "$2" = 0 ] || { KEPT_WHY=unswept; return 1; }
  [[ ${GMAX[$g]} < $SCUT ]] || { KEPT_WHY=settled-young; return 1; }
  while IFS=$'\t' read -r n s; do [ -n "$n" ] && dirs+=("$B/$n"); done <<<"${GDIRS[$g]}"
  if [ -n "$(find "${dirs[@]}" -maxdepth 1 -newer "$SREF" -print -quit 2>/dev/null)" ]; then
    KEPT_WHY=settled-young; return 1
  fi
  [ ! -e "$H/state/remote-results/$p/$k.json" ] || { KEPT_WHY=remote-json; return 1; }
  [ ! -e "$H/state/claims/$p/$k" ] || { KEPT_WHY=live; return 1; }
  lk="$H/locks/build-key-$p-$k.lock"
  if [ -e "$lk" ] && ! { flock -n 7 ; } 7<"$lk" 2>/dev/null; then KEPT_WHY=live; return 1; fi
  while IFS=$'\t' read -r n s; do
    [ -n "$n" ] || continue
    if [ -n "${INDEXED[$n]:-}" ] || [ -e "$AR/${s:0:6}/$n" ]; then KEPT_WHY=collision; return 1; fi
  done <<<"${GDIRS[$g]}"
  if [ "$4" = 1 ] || [ "$3" = 1 ]; then relay_owed "$p" "$k" "$g"; return; fi
  while IFS=$'\t' read -r n s; do
    v="${TID[$n]:-}"
    case "$v" in ''|-) continue ;; esac
    ck="$p"$'\t'"$v"
    if [[ ${PTMAX[$ck]:-} > ${GMAX[$g]} ]]; then relay_owed "$p" "$k" "$g"; return; fi
    case " $ids " in *" $v "*) ;; *) ids="$ids $v" ;; esac
  done <<<"${GDIRS[$g]}"
  # No ticket id: no read can settle the group, so it ends by age
  # (unreadable_age_days). A group with an id whose read failed or hit a rate
  # limit is not this case: it stays kept and is read again next run.
  if [ -z "$ids" ]; then
    [ -n "$UCUT" ] && [[ ${GMAX[$g]} < $UCUT ]] || { KEPT_WHY=tracker-unreadable; return 1; }
    GENDS+=" no-ticket-aged"
    relay_owed "$p" "$k" "$g"; return
  fi
  for id in $ids; do
    ck="$p"$'\t'"$id"
    st="${TCACHE[$ck]:-}"
    if [ -z "$st" ]; then
      if [ "$TRL" = 1 ]; then
        st=unreadable
      elif [ "$TREADS" -ge "$TRMAX" ]; then
        KEPT_WHY=tracker-budget; return 1
      else
        TREADS=$((TREADS + 1)); rc=0
        if command -v tks_state >/dev/null 2>&1; then st=$(tks_state "$H" "$p" "$id") || rc=$?; else rc=1; fi
        [ "$rc" = 75 ] && TRL=1
        [ "$rc" = 0 ] || st=unreadable
      fi
      TCACHE[$ck]="$st"
    fi
    case "$st" in
      closed) ;;
      open) KEPT_WHY=settled-open; return 1 ;;
      *) KEPT_WHY=tracker-unreadable; return 1 ;;
    esac
  done
  relay_owed "$p" "$k" "$g"
}

# Oldest group first (its newest stamp), so a capped run settles the oldest.
while IFS=$'\t' read -r _ p k; do
  [ -n "$p" ] || continue
  g="$p"$'\t'"$k"
  if [ "$DONE" -ge "$MAX" ]; then CAPPED=1; break; fi
  GENDS=""
  if ! judge "$g"; then
    KEPT[$KEPT_WHY]=$(( ${KEPT[$KEPT_WHY]} + 1 ))
    [ "$KEPT_WHY" = collision ] && ERRS=$((ERRS + 1))
    continue
  fi
  ELIG=$((ELIG + 1))
  for e in $GENDS; do ENDS[$e]=$(( ${ENDS[$e]} + 1 )); done
  while IFS=$'\t' read -r n s; do
    [ -n "$n" ] || continue
    rel="${s:0:6}/$n"
    DONE=$((DONE + 1))
    if [ "$DRY" = 1 ]; then
      printf '%s\t%s\n' "$n" "$rel" >> "$LIST"; WOULD=$((WOULD + 1)); continue
    fi
    src="$B/$n"; dst="$AR/$rel"
    tid=$(jq -r '.ticket_id // "-" | tostring' "$src/job.json" 2>/dev/null) || tid="-"
    r1=$(head -n 1 "$src/RESULT" 2>/dev/null) || r1=""
    if ! ba_index_append "$H" "$n" "$rel" "$p" "$k" "${tid:--}" "${r1:--}"; then
      ERRS=$((ERRS + 1)); continue   # no row, no move: the dir stays live
    fi
    mkdir -p "$AR/${s:0:6}" 2>/dev/null
    mv -T -n "$src" "$dst" 2>/dev/null
    if [ ! -e "$src" ] && [ -d "$dst" ]; then
      MOVED=$((MOVED + 1))
    else
      ba_index_append "$H" "$n" "$rel" "$p" "$k" "${tid:--}" MOVE_FAILED
      ERRS=$((ERRS + 1))
    fi
  done <<<"${GDIRS[$g]}"
done < <(for g in "${!GDIRS[@]}"; do printf '%s\t%s\n' "${GMAX[$g]:-0}" "$g"; done | sort)

[ "$DRY" = 1 ] && WOULD=$(( $(wc -l < "$LIST" 2>/dev/null || echo 0) ))
PREV=$(tac "$LOG" 2>/dev/null | grep -m 1 ' run ')
# The ends and relay counts ride their own lines: the run line's fields are pinned.
line "ends no-ticket-aged=${ENDS[no-ticket-aged]} unreadable_age_days=$UAGE$UAGE_TAG"
# relay_days: runs (one a day) to read the deferred dirs at relay_reads_max a run.
RDAYS=-
[ "$RRMAX" -gt 0 ] && RDAYS=$(( (RRDEFD + RRMAX - 1) / RRMAX ))
command -v rrr_open >/dev/null 2>&1 && \
  line "relay relay-parked=${KEPT[relay-parked]} relay_reads=$RRREADS relay_deferred=$RRDEF relay_reads_max=$RRMAX relay_deferred_dirs=$RRDEFD relay_days=$RDAYS"
line "run dry=$DRY window=$WIN$WIN_TAG cut=${CUT:0:12} dirs=$NDIRS groups=$NGROUPS eligible_groups=$ELIG moved=$MOVED would_move=$WOULD kept no-stamp=${KEPT[no-stamp]} young=${KEPT[young]} not-merged=${KEPT[not-merged]} unswept=${KEPT[unswept]} remote-json=${KEPT[remote-json]} live=${KEPT[live]} collision=${KEPT[collision]} settled-open=${KEPT[settled-open]} settled-young=${KEPT[settled-young]} tracker-unreadable=${KEPT[tracker-unreadable]} tracker-budget=${KEPT[tracker-budget]} capped=$CAPPED errors=$ERRS settled=$SWIN$SWIN_TAG tracker_reads=$TREADS wall=${SECONDS}s"
# ── the drain alert: two real runs in a row hit max_dirs ────────────────────
# The previous run line must be dry=0 capped=1 and less than 48 h old. A dry
# run neither raises nor resolves it; a real run that was not capped resolves.
if [ "$DRY" = 0 ]; then
  BOX="${BOX_NAME:-$(hostname -s 2>/dev/null || hostname)}"
  if [ "$CAPPED" = 1 ]; then
    pe=$(date -u -d "${PREV%% *}" +%s 2>/dev/null) || pe=0
    if [[ " $PREV " == *" dry=0 "* && " $PREV " == *" capped=1 "* ]] && [ "$pe" -gt 0 ] && [ $(( NOW - pe )) -lt 172800 ]; then
      alert --id builds-retention:drain --severity warn builds-retention \
        "builds-retention hit max_dirs=$MAX two runs in a row on $BOX. The drain did not finish. Read logs/builds-retention.log."
    fi
  else
    alert --resolve --id builds-retention:drain builds-retention "builds-retention drained the backlog on $BOX."
  fi
  # ── the growth alert: dirs rose on 3 real runs in a row, each moving under
  # growth_moved_min, all 3 within growth_span_days of now. The newest run line
  # is the one just written. A dry run neither raises nor resolves it.
  grow=0
  if [ "$GMMIN" -gt 0 ]; then
    mapfile -t RL < <(tac "$LOG" 2>/dev/null | grep -m 3 ' run ')
    if [ "${#RL[@]}" = 3 ]; then
      grow=1; gd=()
      for l in "${RL[@]}"; do
        le=$(date -u -d "${l%% *}" +%s 2>/dev/null) || le=0
        if [[ " $l " == *" dry=0 "* && $l =~ \ dirs=([0-9]+)\  ]] && gd+=("${BASH_REMATCH[1]}") \
           && [[ $l =~ \ moved=([0-9]+)\  ]] && [ "${BASH_REMATCH[1]}" -lt "$GMMIN" ] \
           && [ "$le" -gt 0 ] && [ $(( NOW - le )) -le $(( GSPAN * 86400 )) ]; then
          :
        else
          grow=0; break
        fi
      done
      [ "$grow" = 1 ] && [ "${gd[2]}" -lt "${gd[1]}" ] && [ "${gd[1]}" -lt "${gd[0]}" ] || grow=0
    fi
  fi
  if [ "$grow" = 1 ]; then
    alert --id builds-retention:growth --severity warn builds-retention \
      "builds-retention moved under $GMMIN dirs on 3 runs in a row on $BOX while builds/ grew from ${gd[2]} to ${gd[0]} dirs. Read logs/builds-retention.log."
  else
    alert --resolve --id builds-retention:growth builds-retention "builds-retention moves dirs again on $BOX."
  fi
fi
if [ "$ERRS" -gt 0 ]; then
  alert --id builds-retention:errors --severity warn builds-retention \
    "builds-retention had $ERRS error(s) (a failed move or an already archived dir). See logs/builds-retention.log and builds-archive/index.tsv."
else
  alert --resolve --id builds-retention:errors builds-retention "builds-retention runs clean again."
fi
exit 0
