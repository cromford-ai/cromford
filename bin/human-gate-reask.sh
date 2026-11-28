#!/bin/bash
# gh-identity: app-token
# bin/human-gate-reask.sh — BH-9581 (BH-9559 part B): review dates for HOLD and
# undated parked items. Hourly (cron/lanes/782-human-gate-reask.cron). Registry:
# catalog/lanes.d/human-gate-reask.json. Doc: docs/human-gates/review-dates.md.
#
# THE TICK, in this order:
#   1. lane_gate_or_exit human-gate-reask. The kill flag, settings row
#      human_gate.reask.enabled=0: exit 0 before any other read.
#   2. flock -n on locks/human-gate-reask.lock (a held lock skips the tick).
#   3. For each issues-board project of fleet.conf (board_prefix "-", a repo
#      slug, a key prefix): the open issues and PRs with the label `hold`, and
#      with the label exactly `parked` (a dated `parked-until-*` label has its
#      own date and is not read). A new item gets one gate (hg_ask, lane and
#      reason hold or parked, default "keep the hold") and then its first
#      review date (POST /review-date: now + human_gate.hold_review_days). A
#      marker state/human-gate-reask/<project>/<KEY>-<lane> stops the next
#      tick from asking it again. An item that lost its label (or was closed):
#      POST /api/human-gates/close {repo, key, lane} closes its open gate (no
#      comment, nothing released), then the marker goes; a failed close keeps
#      the marker, so the next tick tries again. At most
#      human_gate.reask_max_per_tick new items per tick.
#   4. GET /api/human-gates/reask-due: for each due gate, read the issue first.
#      Still open with the label: post one comment that asks again (as the
#      App), then POST /reasked (the next date moves one window). The label is
#      gone or the issue is closed: POST /close, no comment. An unreadable
#      issue or a failed post: no /reasked, retried next tick. The comment
#      asks the person to remove the label when the reason is gone; a hold
#      gate is not answered on the thread (bin/human-gate-sweep.sh does not
#      read hold/parked gates), and the console answer `Gate g-<id> ...`
#      keeps it open and moves its review date.
#   5. One summary line in logs/human-gate-reask.log.
# THIS LANE NEVER REMOVES A LABEL. It only reads labels and writes comments.
set -uo pipefail
H="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=bin/lib/env-path.sh
. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$SELF/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }
# shellcheck disable=SC1091
{
  . "$H/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
  . "$SELF/lib/gh-app-auth.sh" 2>/dev/null || true
  . "$SELF/lib/preplan-lib.sh" 2>/dev/null || true
}
# shellcheck source=bin/lib/human-gate.sh
. "$SELF/lib/human-gate.sh" || { echo "human-gate-reask: cannot load bin/lib/human-gate.sh" >&2; exit 1; }
# shellcheck source=bin/lib/tracker.sh
. "$SELF/lib/tracker.sh" || { echo "human-gate-reask: cannot load bin/lib/tracker.sh" >&2; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "human-gate-reask: jq is required" >&2; exit 1; }
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit human-gate-reask
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply human-gate-reask

mkdir -p "$H/logs" "$H/locks" 2>/dev/null
LOG="$H/logs/human-gate-reask.log"
log() { printf '%s human-gate-reask: %s\n' "$(date -u +%FT%TZ)" "$*" >> "$LOG" 2>/dev/null; }
[ "$(_hg_setting human_gate.reask.enabled)" = 0 ] && { log "kill flag human_gate.reask.enabled is 0; nothing read"; exit 0; }
exec 9>"$H/locks/human-gate-reask.lock" || exit 0
flock -n 9 || exit 0
JC=$(_hg_client) || { log "no jobs client (bin/jobs-client.sh); nothing done"; exit 0; }
# Fallback 20 of the settings row human_gate.reask_max_per_tick.
CAP=$(_hg_setting human_gate.reask_max_per_tick) || CAP=""
[[ "$CAP" =~ ^[0-9]{1,3}$ ]] && [ "$CAP" -ge 1 ] || CAP=20
MARKS="$H/state/human-gate-reask"

# hgq_close <project> <KEY> <lane> <why> — close the open gate(s) of one lane;
# rc 0 closed (or none open), else the jobs client's rc.
hgq_close() {
  "$JC" human-gate-close "$(jq -nc --arg r "$1" --arg k "$2" --arg l "$3" --arg w "$4" '{repo: $r, key: $k, lane: $l, why: $w}')" >/dev/null 2>&1
}

gh_app() { # gh_app <slug> <gh args...> — one gh call as the App; rc = gh's
  local slug="$1" rc; shift
  command -v gh_auth_for >/dev/null 2>&1 && { gh_auth_for "$slug" || true; }
  gh "$@"; rc=$?
  command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset
  return "$rc"
}

# ── 3. new HOLD and undated parked items ─────────────────────────────────────
NEW=0 SEEN=0
# project-loop-ok: one hourly pass costs 2 label reads per issues-board project; new gate writes share one tick-wide cap (human_gate.reask_max_per_tick, line 92) and section 4 is one global due list, so a per-project runner would split the cap it enforces.
while IFS= read -r P; do
  [ -n "$P" ] || continue
  bp=$(HARNESS="${SELF%/bin}" tracker_board_prefix "$P" 2>/dev/null); slug=$("$SELF/fleet-conf.sh" "$P" repo 2>/dev/null)
  [ "$bp" = - ] && [[ "$slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || continue
  pfx=""; command -v preplan_key_prefix >/dev/null 2>&1 && pfx=$(preplan_key_prefix "$H" "$P" 2>/dev/null)
  [[ "$pfx" =~ ^[A-Z]+$ ]] || continue
  held=""; full=0
  for lane in hold parked; do
    raw=$(gh_app "$slug" api "repos/$slug/issues?state=open&labels=$lane&per_page=100" 2>/dev/null) \
      || { log "$P: the $lane list of $slug is unreadable; skipped this tick"; continue 2; }
    held+=$(jq -r --arg l "$lane" '.[]? | select(any(.labels[]?; (.name // .) == $l)) | "\(.number)\t\($l)"' <<<"$raw" 2>/dev/null)$'\n'
    # A full page (100) may not hold every labelled item: no close this tick.
    [ "$(jq 'length' <<<"$raw" 2>/dev/null)" -lt 100 ] 2>/dev/null || full=1
  done
  mkdir -p "$MARKS/$P" 2>/dev/null
  # An item that lost its label: its gate closes, then its marker goes.
  for m in "$MARKS/$P"/*; do
    [ -e "$m" ] || continue
    b="${m##*/}"; n="${b#"$pfx"-}"; n="${n%-*}"; l="${b##*-}"
    grep -qxF "$n"$'\t'"$l" <<<"$held" && continue
    [ "$full" = 0 ] || continue
    if hgq_close "$P" "$pfx-$n" "$l" "the $l label was removed"; then
      rm -f "$m"; log "$P $pfx-$n ($l): the label is gone; its gate is closed"
    else
      log "$P $pfx-$n ($l): the label is gone; POST /close failed, retried next tick"
    fi
  done
  while IFS=$'\t' read -r n lane; do
    [[ "$n" =~ ^[0-9]+$ ]] || continue
    SEEN=$((SEEN + 1))
    key="$pfx-$n"; m="$MARKS/$P/$key-$lane"
    [ -e "$m" ] && continue
    [ "$NEW" -lt "$CAP" ] || continue
    if [ "$lane" = hold ]; then
      q="$P $key carries the hold label. Is it still on hold?"
    else
      q="$P $key carries the parked label with no date. Is it still parked?"
    fi
    out=$(hg_ask "$P" "$key" "$lane" "$lane" "$q" "yes, keep the $lane label until its reason is gone" \
      "a $lane label with no review date is easy to forget" -- "keep the hold" 2>/dev/null); arc=$?
    if [ "$arc" != 0 ] || [ -z "$out" ]; then log "$P $key ($lane): no gate written (hg_ask rc $arc)"; continue; fi
    if ! "$JC" human-gate-review-date "$(jq -nc --arg r "$P" --arg k "$key" --arg l "$lane" '{repo: $r, key: $k, lane: $l}')" >/dev/null 2>&1; then
      log "$P $key ($lane): POST /review-date failed; asked again next tick"; continue
    fi
    : > "$m"; NEW=$((NEW + 1))
    log "$P $key ($lane): gate written with a review date"
  done <<<"$held"
done < <("$SELF/fleet-conf.sh" --projects 2>/dev/null)

# ── 4. review dates that are due ─────────────────────────────────────────────
DUE=0 ASKED=0 CLOSED=0
due=$("$JC" human-gate-reask-due "$CAP" 2>/dev/null); drc=$?
if [ "$drc" = 2 ]; then
  log "GET /api/human-gates/reask-due answered 404 (not deployed yet)"
elif [ "$drc" != 0 ] || ! jq -e '(.gates | type) == "array"' >/dev/null 2>&1 <<<"$due"; then
  log "GET /api/human-gates/reask-due failed (rc $drc)"
else
  while IFS= read -r g; do
    [ -n "$g" ] || continue
    DUE=$((DUE + 1))
    id=$(jq -r '.id' <<<"$g"); P=$(jq -r '.repo' <<<"$g"); key=$(jq -r '.key' <<<"$g"); lane=$(jq -r '.lane' <<<"$g")
    [[ "$id" =~ ^[0-9]+$ ]] && [[ "$key" =~ ^[A-Z]+-([0-9]+)$ ]] || continue
    n="${BASH_REMATCH[1]}"
    slug=$("$SELF/fleet-conf.sh" "$P" repo 2>/dev/null)
    [[ "$slug" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || { log "gate $id: no repo for $P"; continue; }
    # The label is read again first: a gate whose cause is gone closes, silently.
    iss=$(gh_app "$slug" api "repos/$slug/issues/$n" 2>/dev/null) || iss=""
    st=$(jq -r 'if type == "object" and (.state | type) == "string" then
                  "\(.state) \(any(.labels[]?; (.name // .) == "'"$lane"'"))" else empty end' <<<"$iss" 2>/dev/null)
    if [ -z "$st" ]; then log "gate $id ($P $key): the issue is unreadable; retried next tick"; continue; fi
    if [ "$st" != "open true" ]; then
      if hgq_close "$P" "$key" "$lane" "the $lane label was removed or the issue was closed"; then
        CLOSED=$((CLOSED + 1)); log "gate $id ($P $key): the $lane label is gone ($st); closed, no comment"
      else log "gate $id ($P $key): the $lane label is gone; POST /close failed, retried next tick"; fi
      continue
    fi
    body="This ticket still carries the $lane label, and its review date is today. $(_hg_one "$(jq -r '.question // ""' <<<"$g")")

Recommended answer: $(_hg_one "$(jq -r '.recommended // ""' <<<"$g")")
Remove the $lane label when the reason is gone. If nothing changes, the $lane label stays and we ask again at the next review date."
    if ! jq -nc --arg b "$body" '{body: $b}' | gh_app "$slug" api -X POST "repos/$slug/issues/$n/comments" --input - >/dev/null 2>&1; then
      log "gate $id ($P $key): the re-ask comment failed; retried next tick"; continue
    fi
    if "$JC" human-gate-reasked "$id" >/dev/null 2>&1; then ASKED=$((ASKED + 1))
    else log "gate $id ($P $key): POST /reasked failed after the comment"; fi
  done < <(jq -c '.gates[]' <<<"$due" 2>/dev/null)
fi
log "held items $SEEN, new gates $NEW, due $DUE, asked again $ASKED, closed $CLOSED"
exit 0
