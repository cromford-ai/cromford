#!/bin/bash
# gh-identity: app-token
# bin/prr-after-report.sh — the hub numbers 24 h after the read-on-change work
# of #10351, posted ONCE on #11082 (BH-11082, item 4 of its body).
#
#   prr-after-report.sh              the hub lane (hourly, cron/lanes/787-prr-after-report.cron)
#   prr-after-report.sh --dry-run    print the verdict and the comment body; no
#                                    thread read, no POST, no state write
#
# THE LANE, in order (each step can stop it):
#   1. state/prr-after-report/posted exists -> log `done: posted <url>`, exit 0, no call.
#   2. due = SINCE + PRR_AFTER_REPORT_WINDOW_H hours. now < due -> log
#      `not due until <ISO>`, exit 0, no call.
#   3. bin/gh-ledger-report.sh --last <W>h --top 0 (and again with --by-reason)
#      as subprocesses on the clock of this lane. A non-zero rc, or fewer than
#      <W> hour files in the window -> no post, go to 7.
#   4. Per lane of the six: the COUNTED reads whose CALLER is the lane id
#      exactly and whose ENDPOINT is a GET on a PR path
#      (`GET repos/<o>/<r>/pulls`, `pulls/N`, `pulls/N/reviews`, ...), divided
#      by <W> and rounded. The top 3 reasons of the --by-reason rows per lane
#      (every GET read of the lane, not only PR reads).
#   5. Every page of the #11082 thread: a comment with the hidden marker means
#      it already posted -> write `posted` with that URL, exit 0. A failed read
#      or the page cap -> no post, go to 7.
#   6. POST one comment. Only an answer with html_url writes `posted` (and
#      clears `alerted`). The send comes before the stamp.
#   7. One ALERTS line `prr-after-report: due since <ISO>, not posted: <why>`,
#      only while state/prr-after-report/alerted is absent.
#
# It reads files and the #11082 thread only, and makes no model call. Exit 0
# on every lane path. OFF: flags/lane-off-prr-after-report
# (bin/harness-ctl.sh off prr-after-report). Registry:
# catalog/lanes.d/prr-after-report.json. Re-arm: delete
# state/prr-after-report/posted AND the #11082 comment.
#
# gh-rest: no-graphql
set -uo pipefail
H="${HARNESS:-/root/harness}"
SELF="$(cd "$(dirname "$0")" && pwd)"
MARKER='<!-- harness-status: prr-after-report-bh-11082 -->'

# Facts, not tunables:
# SINCE: GitHub's merged_at of PR #10816, the last merged slice of #10351.
SINCE_ISO=2026-11-30T11:37:17Z
SINCE=1796038637   # = SINCE_ISO in epoch seconds (tests/prr-after-report.bh-11082-test.sh A1 checks it)
# TARGET: the issue that carries the rest of #10351 (#11082).
TARGET=11082
# BEFORE: the hub, 06:00Z to 07:00Z on 2026-11-27, GitHub reads per hour per
# lane, from the #10351 body and #9926 comment 7212436767.
LANES="merge-conductor tickets-snapshot-push wake-loop scheduler pr-state-reconcile blocked-resolver"
declare -A BEFORE=([merge-conductor]=316 [tickets-snapshot-push]=174 [wake-loop]=94
  [scheduler]=70 [pr-state-reconcile]=98 [blocked-resolver]=327)
BEFORE_HOUR="2026-11-27 06Z"

DRY=0
case "${1:-}" in
  --dry-run) DRY=1 ;;
  "") ;;
  *) echo "usage: prr-after-report.sh [--dry-run]" >&2; exit 1 ;;
esac

# ---- the lane header (the size-remeasure pattern) ---------------------------
. "$H/bin/lib/env-path.sh" 2>/dev/null || . "$SELF/lib/env-path.sh" 2>/dev/null \
  || harness_env_dir() { printf '%s\n' "${1:-$H}/env"; }
HENV=$(harness_env_dir "$H")
# shellcheck disable=SC1091
[ -r "$HENV/global.env" ] && { set -a; . "$HENV/global.env" 2>/dev/null; set +a; }

# shellcheck disable=SC1091
. "$H/bin/lib/lane-gate.sh" 2>/dev/null || . "$SELF/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit prr-after-report
command -v lane_env_apply >/dev/null 2>&1 && lane_env_apply prr-after-report

WH="${PRR_AFTER_REPORT_WINDOW_H:-24}"        # lane.prr-after-report.prr_after_report_window_h
MAXP="${PRR_AFTER_REPORT_MAX_PAGES:-30}"     # lane.prr-after-report.prr_after_report_max_pages
# The ledger hour files are swept after 48 h, so a window must stay under it.
if ! [[ "$WH" =~ ^[1-9][0-9]*$ ]] || [ "$WH" -gt 47 ]; then WH=24; fi
if ! [[ "$MAXP" =~ ^[1-9][0-9]*$ ]] || [ "$MAXP" -gt 100 ]; then MAXP=30; fi
NOW="${PRR_AFTER_REPORT_NOW:-0}"             # lane.prr-after-report.prr_after_report_now (test seam, not settable)
[[ "$NOW" =~ ^[1-9][0-9]*$ ]] || NOW=$(date +%s)
REPORT="${PRR_AFTER_REPORT_LEDGER_REPORT:-$SELF/gh-ledger-report.sh}"  # test seam, not settable
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
DUE=$((SINCE + WH * 3600))

ST="$H/state/prr-after-report"
LOG="$H/logs/prr-after-report.log"
[ "$DRY" = 1 ] || mkdir -p "$ST" "$H/logs" 2>/dev/null
lane_note() { # lane mode: one log line on the lane clock; dry-run: stdout
  if [ "$DRY" = 1 ]; then printf '%s\n' "$1"; else printf '%s %s\n' "$(iso "$NOW")" "$1" >> "$LOG"; fi
}

# 1. done check: no call.
if [ -s "$ST/posted" ]; then
  if [ "$DRY" = 1 ]; then lane_note "done: posted $(cat "$ST/posted") (dry-run goes on)"
  else lane_note "done: posted $(cat "$ST/posted")"; exit 0; fi
fi

# 2. the clock gate: no call.
if [ "$NOW" -lt "$DUE" ]; then
  if [ "$DRY" = 1 ]; then lane_note "not due until $(iso "$DUE") (dry-run goes on)"
  else lane_note "not due until $(iso "$DUE")"; exit 0; fi
fi

W=$(mktemp -d "${TMPDIR:-/tmp}/prr-after-report.XXXXXX") || { lane_note "not judged: no temp dir"; exit 0; }
trap 'rm -rf "$W"; command -v gh_auth_reset >/dev/null 2>&1 && gh_auth_reset || true' EXIT

alert_once() {
  [ -e "$ST/alerted" ] && return 0
  "$SELF/alert-line.sh" --id prr-after-report-not-posted --severity warn \
    "prr-after-report: due since $(iso "$DUE"), not posted: $1" >/dev/null 2>&1 || true
  printf '%s\n' "$(iso "$NOW")" > "$ST/alerted"
}
# stop_unposted <why> — log, alert once (never in a dry run), exit 0.
stop_unposted() {
  lane_note "not posted: $1"
  [ "$DRY" = 1 ] || alert_once "$1"
  exit 0
}

# 3. the two ledger reports, subprocesses on this lane's clock.
LDIR="$H/state/gh-rest-ledger"
FAILWHY=""
for kind in ep reason; do
  extra=(); [ "$kind" = reason ] && extra=(--by-reason)
  rc=0
  GH_LEDGER_REPORT_NOW="$NOW" HARNESS="$H" "$REPORT" --last "${WH}h" --top 0 --dir "$LDIR" "${extra[@]}" \
    > "$W/$kind.out" 2> "$W/$kind.err" || rc=$?
  if [ "$rc" != 0 ]; then FAILWHY="ledger report rc $rc"; break; fi
  k=$(sed -n '1s/.* — \([0-9][0-9]*\) hour file(s)$/\1/p' "$W/$kind.out")
  if ! [[ "$k" =~ ^[0-9]+$ ]]; then FAILWHY="ledger report has no hour-file count"; break; fi
  if [ "$k" -lt "$WH" ]; then FAILWHY="ledger incomplete ($k of $WH hour files)"; break; fi
done
[ -z "$FAILWHY" ] || stop_unposted "$FAILWHY"
WIN_FROM=$(iso $((NOW - WH * 3600))); WIN_TO=$(iso "$NOW")
lane_note "ledger: $(head -n 1 "$W/ep.out")"

# 4. the counts. Report rows: RANK CALLS COUNTED UNCOUNTED CALLER METHOD PATH.
# An exact caller and a GET on a repo's pulls path (list, one PR, reviews, files).
declare -A AFTER=() REASONS=()
TOTAL=0
while read -r lane counted; do
  AFTER[$lane]=$counted
done < <(awk -v lanes="$LANES" '
  BEGIN { n = split(lanes, l, " "); for (i = 1; i <= n; i++) want[l[i]] = 1 }
  $1 ~ /^[0-9]+$/ && NF >= 7 && ($5 in want) && $6 == "GET" && $7 ~ /^\/?repos\/[^ ]+\/pulls($|[\/?])/ { s[$5] += $3 }
  END { for (k in s) print k, s[k] }' "$W/ep.out")
# By-reason rows: RANK SPENT LANE REASON, already ranked by SPENT.
while IFS=$'\t' read -r lane txt; do
  REASONS[$lane]=$txt
done < <(awk -v lanes="$LANES" '
  BEGIN { n = split(lanes, l, " "); for (i = 1; i <= n; i++) want[l[i]] = 1 }
  $1 ~ /^[0-9]+$/ && NF >= 4 && ($3 in want) && c[$3] < 3 {
    c[$3]++; r = $4; for (i = 5; i <= NF; i++) r = r " " $i
    t[$3] = t[$3] (c[$3] > 1 ? ", " : "") r " " $2 }
  END { for (k in t) printf "%s\t%s\n", k, t[k] }' "$W/reason.out")
rnd() { echo $(( (2 * $1 + WH) / (2 * WH) )); }  # <sum> -> sum / WH, rounded half up

{
  printf '%s\n' "$MARKER"
  printf 'GitHub PR reads per hour on the hub, before and after the read-on-change work of #10351. Window: %s to %s (%s h, after the merge of #10816 at %s). Source: `bin/gh-ledger-report.sh --last %sh` on the hub.\n\n' \
    "$WIN_FROM" "$WIN_TO" "$WH" "$SINCE_ISO" "$WH"
  printf '| Lane | Before /h (%s) | After /h (%s to %s) | Top reasons |\n|---|---:|---:|---|\n' "$BEFORE_HOUR" "$WIN_FROM" "$WIN_TO"
  bt=0
  for lane in $LANES; do
    a=${AFTER[$lane]:-0}; TOTAL=$((TOTAL + a)); bt=$((bt + BEFORE[$lane]))
    printf '| %s | %s | %s | %s |\n' "$lane" "${BEFORE[$lane]}" "$(rnd "$a")" "${REASONS[$lane]:--}"
  done
  printf '| total | %s | %s | |\n\n' "$bt" "$(rnd "$TOTAL")"
  printf 'After = the counted GET reads on a `repos/<o>/<r>/pulls` path whose ledger caller is the lane, divided by %s. The reasons column counts all GET reads of the lane in the window, not only PR reads.\n' "$WH"
} > "$W/body.md"
lane_note "counts: $(for lane in $LANES; do printf '%s=%s ' "$lane" "${AFTER[$lane]:-0}"; done)total=$TOTAL over ${WH}h"

if [ "$DRY" = 1 ]; then
  printf '\n----- comment body (not posted: dry-run) -----\n'
  cat "$W/body.md"
  exit 0
fi

# 5. the thread check, through the tracker seam (BH-7919, BH-10143).
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$SELF/lib/deployment.sh}" 2>/dev/null || true
SLUG="${HARNESS_REPO:-}"
[[ "$SLUG" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || stop_unposted "no usable harness slug (HARNESS_REPO='$SLUG')"
# shellcheck source=bin/lib/gh-app-auth.sh
[ -r "$SELF/lib/gh-app-auth.sh" ] && . "$SELF/lib/gh-app-auth.sh" || true
command -v gh_auth_for >/dev/null 2>&1 && gh_auth_for "$SLUG" || true
# shellcheck source=bin/lib/gh-rest.sh
. "$SELF/lib/gh-rest.sh" 2>/dev/null
# shellcheck source=bin/lib/tracker.sh
. "$SELF/lib/tracker.sh"
# shellcheck source=bin/lib/tracker/github-issues.sh
. "$SELF/lib/tracker/github-issues.sh"
TRK_ADAPTER=github-issues; TRK_DRY=0; TRK_LOG=""; TRK_SLUG="$SLUG"

FOUND=""; p=1
while :; do
  [ "$p" -le "$MAXP" ] || stop_unposted "thread #$TARGET has more than $MAXP pages; absence not proven"
  rc=0
  trk_gh_comments_page "$TARGET" "$p" > "$W/c.json" 2>/dev/null || rc=$?
  [ "$rc" = 0 ] || stop_unposted "thread #$TARGET page $p read failed (rc $rc)"
  jq -e 'type == "array"' "$W/c.json" >/dev/null 2>&1 || stop_unposted "thread #$TARGET page $p is not a JSON array"
  FOUND=$(jq -r --arg m "$MARKER" '[.[] | select((.body // "") | contains($m)) | .html_url][0] // empty' "$W/c.json")
  [ -n "$FOUND" ] && break
  [ "$(jq length "$W/c.json")" -ge 100 ] || break
  p=$((p + 1))
done
if [ -n "$FOUND" ]; then
  printf '%s %s\n' "$FOUND" "$(iso "$NOW")" > "$ST/posted.tmp.$$" && mv -f "$ST/posted.tmp.$$" "$ST/posted"
  rm -f "$ST/alerted"
  lane_note "posted $FOUND (found on the thread)"; exit 0
fi

# 6. the post. The send comes before the stamp.
rc=0
trk_gh_comment_raw "$TARGET" "$W/body.md" > "$W/post.out" 2>"$W/post.err" || rc=$?
URL=$(jq -r '.html_url // empty' "$W/post.out" 2>/dev/null)
if [ "$rc" = 0 ] && [ -n "$URL" ]; then
  printf '%s %s\n' "$URL" "$(iso "$NOW")" > "$ST/posted.tmp.$$" && mv -f "$ST/posted.tmp.$$" "$ST/posted"
  lane_note "posted $URL"
  if [ -e "$ST/alerted" ]; then
    rm -f "$ST/alerted"
    "$SELF/alert-line.sh" --id prr-after-report-not-posted --severity resolved \
      "prr-after-report: posted $URL" >/dev/null 2>&1 || true
  fi
  exit 0
fi
stop_unposted "POST to #$TARGET answered rc $rc with no html_url"
