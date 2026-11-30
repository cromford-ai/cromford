#!/bin/bash
# bin/rc1-spend-alert.sh — BH-10764: one alert per UTC day per rc 1 spend group
# that is still above RC1_SPEND_ALERT_USD in the trailing 7 days.
#
# Daily at 06:20Z on the hub (cron/lanes/788-rc1-spend-alert.cron).
#
# THE READ. One jobs call:
#   GET /api/metrics/rc-spend?rc=1&since=<S>&until=<now>
# S is the later of now - 7 days and RC1_SPEND_ALERT_FROM: rows from before the
# fix shipped do not count as "still above after the fix". The route groups the
# rc 1 cost rows by project, stage, rc and the `end=` reason that
# bin/lib/cli-end-reason.sh writes on the row note.
#
# THE ALERT. For each group with usd > RC1_SPEND_ALERT_USD (strict), one
#   bin/alert-line.sh --severity warn --id rc1-spend-<project>-<stage>-<sha8 of reason>-<YYYYMMDD> --project <project> <text>
# The text names the project, stage, reason, rows, USD and the window.
# ONCE PER ID: state/rc1-spend-alert/<id> is written only AFTER alert-line.sh
# returns 0, so a second run on the same UTC day sends nothing, and a failed
# send is tried again on the next run. Stamps older than 8 days are deleted in
# the same run (the id carries the day, so an older stamp guards nothing).
#
# A failed or unreadable read sends no alert and writes one line to
# logs/rc1-spend-alert.log. Every path exits 0.
#
# Knobs (catalog/lanes.d/rc1-spend-alert.json; settings rows via lane_env_apply):
#   RC1_SPEND_ALERT_USD   50                     dollars over 7 days (strict >)
#   RC1_SPEND_ALERT_FROM  2026-11-30T00:00:00Z   the earliest row the read counts
#   RC1_SPEND_ALERT_NOW   (test seam)            ISO time used as "now", only with HARNESS_TEST_SANDBOX=1
# Note: docs/notes/2026-11-28-BH-10764-rc1-spend.md.
set -uo pipefail
H="${HARNESS:-/root/harness}"

# >>> lane gate. Registry: catalog/lanes.json. Operator: bin/harness-ctl.sh off rc1-spend-alert.
# shellcheck disable=SC1091
. "${HARNESS:-/root/harness}/bin/lib/lane-gate.sh" 2>/dev/null || true
command -v lane_gate_or_exit >/dev/null 2>&1 && lane_gate_or_exit rc1-spend-alert
command -v lane_env_apply    >/dev/null 2>&1 && lane_env_apply    rc1-spend-alert
# <<< lane gate
# The switch, read here too through lane_switch (a settings row first, then the
# file), so the lane stops even where lane-gate.sh is not on the box.
# shellcheck source=bin/lib/lane-switch.sh
. "$H/bin/lib/lane-switch.sh" 2>/dev/null || true
command -v lane_switch >/dev/null 2>&1 || lane_switch() { [ -f "$H/flags/$1" ]; }   # no lib: the file
lane_switch lane-off-rc1-spend-alert && exit 0

LOG="$H/logs/rc1-spend-alert.log"
SD="$H/state/rc1-spend-alert"
mkdir -p "$H/logs" 2>/dev/null
_rsa_say() { printf '%s %s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$*" >> "$LOG" 2>/dev/null || true; }

# Fallbacks name their rows: lane.rc1-spend-alert.rc1_spend_alert_usd and
# lane.rc1-spend-alert.rc1_spend_alert_from (catalog/lanes.d/rc1-spend-alert.json).
USD_MIN="${RC1_SPEND_ALERT_USD:-50}"
case "$USD_MIN" in ''|*[!0-9.]*|*.*.*) _rsa_say "RC1_SPEND_ALERT_USD=$USD_MIN is not a number, using 50"; USD_MIN=50 ;; esac
FROM="${RC1_SPEND_ALERT_FROM:-2026-11-30T00:00:00Z}"
FROM_S=""; [ -n "$FROM" ] && FROM_S=$(date -u -d "$FROM" +%s 2>/dev/null)
[ -n "$FROM_S" ] || { _rsa_say "RC1_SPEND_ALERT_FROM=$FROM is not a time, using 2026-11-30T00:00:00Z"; FROM_S=$(date -u -d 2026-11-30T00:00:00Z +%s); }

if [ -n "${RC1_SPEND_ALERT_NOW:-}" ] && [ "${HARNESS_TEST_SANDBOX:-}" = 1 ]; then
  NOW_S=$(date -u -d "$RC1_SPEND_ALERT_NOW" +%s 2>/dev/null) || { _rsa_say "RC1_SPEND_ALERT_NOW is not a time"; exit 0; }
else
  NOW_S=$(date -u +%s)
fi
iso() { date -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ'; }
SINCE_S=$(( NOW_S - 7 * 86400 ))
[ "$FROM_S" -gt "$SINCE_S" ] && SINCE_S="$FROM_S"
SINCE=$(iso "$SINCE_S"); UNTIL=$(iso "$NOW_S"); DAY=$(date -u -d "@$NOW_S" +%Y%m%d)

# Prune the once-a-day stamps older than 8 days (the stamp's day is in its name).
if [ -d "$SD" ]; then
  CUT=$(date -u -d "@$(( NOW_S - 8 * 86400 ))" +%Y%m%d)
  for f in "$SD"/rc1-spend-*; do
    [ -f "$f" ] || continue
    d="${f##*-}"
    case "$d" in [0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]) [ "$d" -lt "$CUT" ] && rm -f "$f" ;; esac
  done
fi

if [ "$SINCE_S" -ge "$NOW_S" ]; then
  _rsa_say "status=before-from from=$FROM now=$UNTIL alerts=0"
  exit 0
fi

# shellcheck disable=SC1091
. "$H/bin/jobs-client.sh" 2>/dev/null || true
if ! command -v _jobs_req >/dev/null 2>&1; then
  _rsa_say "status=unreadable why=no-jobs-client window=$SINCE..$UNTIL alerts=0"; exit 0
fi
RESP=$(_jobs_req GET "/api/metrics/rc-spend?rc=1&since=$SINCE&until=$UNTIL" 2>/dev/null) || {
  _rsa_say "status=unreadable why=read-failed http=${JOBS_HTTP:-none} window=$SINCE..$UNTIL alerts=0"; exit 0; }
if ! printf '%s' "$RESP" | jq -e '(.groups | type) == "array"' >/dev/null 2>&1; then
  _rsa_say "status=unreadable why=bad-body window=$SINCE..$UNTIL alerts=0"; exit 0
fi
TRUNC=$(printf '%s' "$RESP" | jq -r 'if .truncated == true then 1 else 0 end')

SENT=0 SEEN=0 OVER=0 FAILED=0
while IFS=$'\t' read -r P S RC REASON CALLS USD; do
  [ -n "$P" ] || continue
  SEEN=$((SEEN+1))
  [ "$RC" = 1 ] || continue
  awk -v u="$USD" -v m="$USD_MIN" 'BEGIN{exit !(u+0 > m+0)}' || continue
  OVER=$((OVER+1))
  PS=$(printf '%s' "$P" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-40)
  SS=$(printf '%s' "$S" | tr -c 'A-Za-z0-9._-' '_' | cut -c1-24)
  RH=$(printf '%s' "$REASON" | sha256sum | cut -c1-8)
  ID="rc1-spend-$PS-$SS-$RH-$DAY"
  [ -e "$SD/$ID" ] && continue
  RTXT="$REASON"; [ "$RTXT" = "-none-" ] && RTXT="no end reason recorded"
  USD2=$(awk -v u="$USD" 'BEGIN{printf "%.2f", u}')
  TEXT="[rc1-spend] $P/$S: rc 1 runs cost \$$USD2 in $CALLS rows from $SINCE to $UNTIL, above \$$USD_MIN/7d. Reason: $RTXT."
  if HARNESS="$H" "$H/bin/alert-line.sh" --severity warn --id "$ID" --project "$P" "$TEXT" >/dev/null 2>&1; then
    mkdir -p "$SD" 2>/dev/null && : > "$SD/$ID"
    SENT=$((SENT+1))
  else
    FAILED=$((FAILED+1))
    _rsa_say "alert-line failed for $ID; the next run tries again"
  fi
done < <(printf '%s' "$RESP" | jq -r '.groups[] | [(.project // ""), (.stage // ""), (.rc // "" | tostring),
  (if (.reason // "") == "" then "-none-" else .reason end), (.calls // 0 | tostring), (.usd // 0 | tostring)] | @tsv')

_rsa_say "status=ok window=$SINCE..$UNTIL groups=$SEEN over=$OVER sent=$SENT failed=$FAILED truncated=$TRUNC min_usd=$USD_MIN"
exit 0
