#!/bin/bash
# bin/issue-state-ledger.sh — hub cron (*/15), BH-938: record the open/closed
# state of every GitHub issue of the GitHub-issues projects in harness-jobs
# ledgers(kind=issue_state, key=<project>#<n>, status=closed|open).
#
# The console's DEAD column counted build rows whose issue had long since
# closed (project-5: dead_failed=29, every issue merged or superseded). The
# worker that builds that column is not in this repo, so the Pages Function
# console-ui/functions/api/dash/kanban/pipeline.js joins these rows at read
# time and holds back dead build cards whose issue is closed. This lane is the
# half that knows which issues are closed.
#
# Projects (BH-11451): the tracker contract (bin/lib/tracker.sh) names each
# project's adapter through tracker_kind; this lane never reads fleet.conf
# column 4 itself. Every project whose adapter is github-issues (with a repo)
# or linear is read. A board-API project's "closed" is a board status, not an
# issue state, so it is out of scope and never read. A Jira project is skipped
# too: it can read several project keys, and ABC-12 and XYZ-12 would share
# one <project>#12 row.
#
# Per project, each tick:
#   - watermark = ledgers(kind=issue_state_wm, key=<project>).status, an ISO
#     updated_at. Absent -> ISSUE_STATE_BACKFILL_DAYS back. A ledger OUTAGE
#     skips the project: the watermark is never guessed.
#   - github-issues: page repos/<repo>/issues?state=all&since=<wm>&sort=updated
#     &direction=asc through the adapter's trk_gh_issues_since_page (every
#     issue, every label). Any non-0 (rc 75 = rate limited, not "nothing
#     there") stops the project. A pull request in the list is skipped on
#     purpose.
#   - linear: tracker_list --state all --since <wm>, which is scoped to the
#     project's build label (TRK_LINEAR_LABEL, else ai-build) and at most 10
#     pages of 100 (rc 1 above that: STOP, watermark held). A project with no
#     tracker context (no LINEAR_API_KEY, ...) is SKIPPED, never read from
#     GitHub. Rows are taken in updatedAt order. The row key is
#     <project>#<number of the identifier> (CRO-12 -> <project>#12), the key
#     console-ui/functions/api/dash/kanban/pipeline.js closedIssueKey joins on.
#     An identifier with no -<number> is a SKIPROW: no row, and the watermark
#     may pass it.
#   - PUT each issue's row.
#   - WRITE BEFORE ADVANCE: the watermark moves only past items that were
#     written (or deliberately skipped), contiguously, and is itself written
#     once when the project stops for any reason. A failed PUT stops the
#     project there. `since` is inclusive, so the boundary item is re-read and
#     re-PUT next tick, which is a harmless upsert.
# Bounds: ISSUE_STATE_MAX_PUTS puts per tick (all projects) and
# ISSUE_STATE_MAX_PAGES pages per project. Hitting either persists the
# watermark and logs "DEFERRED <project> at <wm>"; the next tick resumes.
set -uo pipefail
H="${HARNESS:-/root/harness}"
. "${HARNESS:-/root/harness}/bin/lib/env-path.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "${1:-${HARNESS:-/root/harness}}/env"; }; HENV=$(harness_env_dir "$H")
set -a; . "$HENV/global.env" 2>/dev/null; set +a

# >>> lane gate (BH-1165) — one off-switch and one source of numbers for this
# lane. lane_gate_or_exit exits 0 when flags/all-off, flags/lane-off-issue-state-ledger
# (or a pause_flags row driving either) is set; lane_env_apply then puts this
# lane's settings rows into the environment its own ${KNOB:-default} reads use.
# Both fail OPEN: an unreachable worker leaves the lane exactly as it is today.
# Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off issue-state-ledger.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit issue-state-ledger
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    issue-state-ledger

mkdir -p "$H/locks" "$H/logs" || exit 1
LOG=$H/logs/issue-state-ledger.log
log() { echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') $*" >> "$LOG"; }

# Dedupe, never a wait: a tick that finds the previous one still reading leaves.
exec 9>"$H/locks/issue-state-ledger.lock"
flock -n 9 || exit 0

DAYS=${ISSUE_STATE_BACKFILL_DAYS:-14}; case "$DAYS" in ''|*[!0-9]*) DAYS=14 ;; esac
MAXPUTS=${ISSUE_STATE_MAX_PUTS:-300};  case "$MAXPUTS" in ''|*[!0-9]*) MAXPUTS=300 ;; esac
MAXPAGES=${ISSUE_STATE_MAX_PAGES:-10}; case "$MAXPAGES" in ''|*[!0-9]*) MAXPAGES=10 ;; esac

# Nothing is read from a tracker without somewhere to write it.
# shellcheck source=bin/jobs-client.sh
[ -r "$H/bin/jobs-client.sh" ] && . "$H/bin/jobs-client.sh"
if ! command -v job_ledger_put >/dev/null 2>&1 || ! command -v job_ledger_get >/dev/null 2>&1; then
  log "no jobs client ($H/bin/jobs-client.sh) — nothing read, nothing written"
  exit 0
fi
# shellcheck source=bin/lib/gh-rest.sh
. "$H/bin/lib/gh-rest.sh" 2>/dev/null || { log "no $H/bin/lib/gh-rest.sh — nothing read, nothing written"; exit 1; }
# shellcheck source=bin/lib/gh-app-auth.sh
[ -r "$H/bin/lib/gh-app-auth.sh" ] && . "$H/bin/lib/gh-app-auth.sh"
# shellcheck source=bin/lib/tracker.sh
. "$H/bin/lib/tracker.sh" 2>/dev/null || . "$(dirname "${BASH_SOURCE[0]}")/lib/tracker.sh" 2>/dev/null \
  || { log "no tracker seam ($H/bin/lib/tracker.sh) — nothing read, nothing written"; exit 1; }

iso_ok() { [[ "${1:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]]; }

PUTS=0; CLOSED=0; OPEN=0; DEFERRED=0; SKIPPED=0; STOPPED=0; NPROJ=0; SKIPROWS=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/issue-state.XXXXXX") || exit 1
trap 'rm -rf "$TMP"' EXIT

# The per-project state the helpers below share: WM is the watermark reached,
# START_WM the one read at the start, STOP empty | STOP | DEFERRED.
WM=""; START_WM=""; STOP=""

# wm_read <project> — the watermark, or rc 1 after a SKIP line. Absent is the
# backfill window; an outage or a value that is not an ISO time is never guessed.
wm_read() {
  local p=$1 rc
  STOP=""
  WM=$(job_ledger_get issue_state_wm "$p"); rc=$?
  case "$rc" in
    0) if ! iso_ok "$WM"; then log "SKIP $p watermark [$WM] is not an ISO time"; SKIPPED=$((SKIPPED + 1)); return 1; fi ;;
    2) WM=$(date -u -d "@$(( $(date +%s) - DAYS * 86400 ))" '+%Y-%m-%dT%H:%M:%SZ') ;;
    *) log "SKIP $p watermark read failed (ledger rc $rc) — not guessed"; SKIPPED=$((SKIPPED + 1)); return 1 ;;
  esac
  START_WM=$WM
  return 0
}

# put_row <project> <n> <state> <note> <updated> — PUT one issue_state row,
# then (only then) move WM to <updated>. rc 1 sets STOP (a bad state, a failed
# PUT) or DEFERRED (the per-tick put cap) and moves nothing.
put_row() {
  local p=$1 num=$2 state=$3 note=$4 upd=$5
  case "$state" in closed|open) ;; *) log "STOP $p #$num state [$state] — watermark held at $WM"; STOP=STOP; return 1 ;; esac
  if [ "$PUTS" -ge "$MAXPUTS" ]; then STOP=DEFERRED; return 1; fi
  if ! job_ledger_put issue_state "$p#$num" "$state" "$note"; then
    log "STOP $p PUT $p#$num failed — watermark held at $WM"; STOP=STOP; return 1
  fi
  PUTS=$((PUTS + 1)); WM=$upd
  if [ "$state" = closed ]; then CLOSED=$((CLOSED + 1)); else OPEN=$((OPEN + 1)); fi
  return 0
}

# finish <project> — write the watermark reached (once, only when it moved) and
# count the way the project ended. rc 0 when it was read to the end.
finish() {
  local p=$1
  if [ "$WM" != "$START_WM" ]; then
    job_ledger_put issue_state_wm "$p" "$WM" "issue-state-ledger" \
      || log "STOP $p watermark PUT failed at $WM — next tick re-reads from $START_WM"
  fi
  if [ "$STOP" = DEFERRED ]; then log "DEFERRED $p at $WM"; DEFERRED=$((DEFERRED + 1)); fi
  if [ "$STOP" = STOP ]; then STOPPED=$((STOPPED + 1)); fi
  [ -z "$STOP" ]
}

# ingest_gh <project> <repo> — the github-issues arm: every issue of the repo,
# paged through the adapter (TRK_SLUG is set by tracker_context).
ingest_gh() {
  local p=$1 repo=$2 rc since page=1 item num state reason upd count
  wm_read "$p" || return 1
  since=$WM
  command -v gh_default_auth_for_slug >/dev/null 2>&1 && { gh_default_auth_for_slug "$repo" >/dev/null 2>&1 || true; }
  while :; do
    if [ "$page" -gt "$MAXPAGES" ]; then STOP=DEFERRED; break; fi
    rc=0
    trk_gh_issues_since_page "$since" "$page" > "$TMP/page" || rc=$?
    if [ "$rc" != 0 ]; then
      log "STOP $p page $page gh rc $rc status ${GH_REST_STATUS:-?} ${GH_REST_REASON:-} — watermark held at $WM"
      STOP=STOP; break
    fi
    if ! jq -c '.[] | [.number, .state, (.state_reason // "-"), .updated_at, has("pull_request")]' "$TMP/page" > "$TMP/items" 2>/dev/null; then
      log "STOP $p page $page is not an issue list — watermark held at $WM"
      STOP=STOP; break
    fi
    count=$(grep -c . "$TMP/items")
    while IFS= read -r item; do
      num=$(jq -r '.[0]' <<<"$item"); state=$(jq -r '.[1]' <<<"$item")
      reason=$(jq -r '.[2]' <<<"$item"); upd=$(jq -r '.[3]' <<<"$item")
      if ! iso_ok "$upd"; then log "STOP $p item #$num has no usable updated_at — watermark held at $WM"; STOP=STOP; break; fi
      # A pull request is not an issue; skipping it is a decision, so the
      # watermark may pass it (a PR-heavy window would otherwise pin it).
      if [ "$(jq -r '.[4]' <<<"$item")" = true ]; then WM=$upd; continue; fi
      put_row "$p" "$num" "$state" "issue-state-ledger: $reason" "$upd" || break
    done < "$TMP/items"
    [ -n "$STOP" ] && break
    [ "$count" -lt 100 ] && break
    page=$((page + 1))
  done
  finish "$p"
}

# ingest_list <project> — the linear arm: tracker_list --state all --since, in
# updatedAt order. The row key is the number of the identifier (CRO-12 -> 12,
# CRO-012 -> 12), as pipeline.js issueNumber reads a card's ticket.
ingest_list() {
  local p=$1 rc why item key state status upd num
  wm_read "$p" || return 1
  rc=0
  tracker_list --state all --since "$WM" > "$TMP/list" 2> "$TMP/list.err" || rc=$?
  if [ "$rc" != 0 ]; then
    why=""; [ "$rc" = 75 ] && why=" (rate limited)"
    log "STOP $p tracker_list rc $rc$why $(head -1 "$TMP/list.err" 2>/dev/null) — watermark held at $WM"
    STOP=STOP
  elif ! jq -c 'if type == "array" then sort_by(.updatedAt // "") | .[] | [(.key // ""), (.state // ""), (.status // "-"), (.updatedAt // "")] else error("not a list") end' \
         "$TMP/list" > "$TMP/items" 2>/dev/null; then
    log "STOP $p tracker_list answer is not a list — watermark held at $WM"
    STOP=STOP
  else
    while IFS= read -r item; do
      key=$(jq -r '.[0]' <<<"$item"); state=$(jq -r '.[1]' <<<"$item")
      status=$(jq -r '.[2]' <<<"$item"); upd=$(jq -r '.[3]' <<<"$item")
      if ! iso_ok "$upd"; then log "STOP $p $key has no usable updatedAt — watermark held at $WM"; STOP=STOP; break; fi
      if [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*-([0-9]{1,18})$ ]]; then
        num=${BASH_REMATCH[1]}; num=${num#"${num%%[!0]*}"}; [ -n "$num" ] || num=0
      else
        # No ticket number, so no key the console can join on: skipping it is
        # a decision, and the watermark may pass it.
        log "SKIPROW $p $key — no <letters>-<number> key"; SKIPROWS=$((SKIPROWS + 1)); WM=$upd; continue
      fi
      put_row "$p" "$num" "$state" "issue-state-ledger: linear $status" "$upd" || break
    done < "$TMP/items"
  fi
  finish "$p"
}

PROJECTS=$("$H/bin/fleet-conf.sh" --projects) || { log "fleet-conf.sh --projects failed — nothing read"; exit 1; }
for p in $PROJECTS; do
  # tracker_kind in this shell first, so the per-process cache is warm.
  tracker_kind "$p" >/dev/null 2>&1 || continue
  kind=$(tracker_kind "$p" 2>/dev/null) || continue
  case "$kind" in
    github-issues)
      tracker_context "$p" issue-state-ledger 2>/dev/null || continue
      case "$TRK_SLUG" in ''|-) continue ;; esac
      NPROJ=$((NPROJ + 1))
      ingest_gh "$p" "$TRK_SLUG" ;;
    linear)
      if ! tracker_context "$p" issue-state-ledger 2> "$TMP/ctx.err"; then
        log "SKIP $p no tracker context ($TRK_CTX_MISSING) $(head -1 "$TMP/ctx.err" 2>/dev/null)"
        SKIPPED=$((SKIPPED + 1)); continue
      fi
      NPROJ=$((NPROJ + 1))
      ingest_list "$p" ;;
    *) continue ;;   # board: a board status is not an issue state; jira: see the header
  esac
  # The put cap is per tick: once spent, the rest wait for the next one.
  if [ "$PUTS" -ge "$MAXPUTS" ]; then break; fi
done

log "projects=$NPROJ puts=$PUTS closed=$CLOSED open=$OPEN deferred=$DEFERRED skipped=$SKIPPED stopped=$STOPPED skiprows=$SKIPROWS"
exit 0
