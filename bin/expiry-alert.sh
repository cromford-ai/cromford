#!/bin/bash
# bin/expiry-alert.sh — BH-11924: one alert 7 days and one alert 1 day before a
# stored expiry date. bin/claude-auth-check.sh runs it once an hour on the hub.
#
# A stored date is a line `<NAME>_EXPIRES=<v>` or `<NAME>_EXPIRES_AT=<v>` in an
# *.env file of the env dir, its accounts.d or its tokens.d. <v> is an epoch (10
# digits) or an ISO date. Any other value is one log line with the name only. No
# other line of a file is read into this script, and no value is printed.
#
# The alert is the SMALLEST day count of EXPIRY_ALERT_DAYS that is crossed, so a
# credential first seen 12 hours before its end gives one alert, not two. Once
# means once: the shared once-ledger holds `expiry-alert` rows with the key
# <NAME>:<epoch>:<days>. No row: alert, then write the row. Ledger down: no
# alert, one log line, and the next hour decides. A new date is a new key; the
# old alert ids (expiry-<NAME>-<days>d) resolve.
#
# A name in accounts.d or tokens.d is `<file>.<NAME>`: each account file may
# hold the same variable.
#
# Knobs (rows lane.claude-auth-check.*): EXPIRY_ALERT (1; 0 = off, and the
# test-host token's own alert in bin/lib/pool-testhost-route.sh works again),
# EXPIRY_ALERT_DAYS (`7,1`). Clock seam: EXPIRY_NOW. rc 0 always.
# Tests: tests/expiry-alert.bh-11924-test.sh.
set -uo pipefail
H="${HARNESS:-/root/harness}"
[ "${EXPIRY_ALERT:-1}" != 0 ] || exit 0
BIN="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=bin/lib/env-path.sh
. "$BIN/lib/env-path.sh" 2>/dev/null || exit 0
# shellcheck source=bin/jobs-client.sh
. "$BIN/jobs-client.sh" 2>/dev/null || true
# shellcheck source=bin/lib/std/log.sh
. "$BIN/lib/std/log.sh" 2>/dev/null || exit 0
E=$(harness_env_dir "$H"); LOG="$H/logs/expiry-alert.log"; mkdir -p "$H/logs" 2>/dev/null
case "${EXPIRY_NOW:-}" in ''|*[!0-9]*) now=$(date +%s) ;; *) now=$EXPIRY_NOW ;; esac

# The day counts, smallest first. Fallback of the row expiry_alert_days: 7,1.
days=$(printf '%s' "${EXPIRY_ALERT_DAYS:-7,1}" | tr ', ' '\n\n' | grep -xE '[0-9]{1,3}' | sort -nu)
[ -n "$days" ] || days=$'1\n7'

for f in "$E"/*.env "$E"/accounts.d/*.env "$E"/tokens.d/*.env; do
  [ -r "$f" ] || continue
  pre=""; case "$f" in "$E"/accounts.d/*|"$E"/tokens.d/*) pre="${f##*/}"; pre="${pre%.env}." ;; esac
  while IFS='=' read -r name v; do
    name="$pre${name#export }"
    v=$(printf '%s' "$v" | tr -d "\"' \r")
    if [[ "$v" =~ ^[0-9]{10}$ ]]; then exp=$v
    elif [ -n "$v" ] && [[ "$v" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}(T[0-9]{2}:[0-9]{2}(:[0-9]{2}(\.[0-9]+)?)?(Z|[+-][0-9]{2}:?[0-9]{2})?)?$ ]] && exp=$(date -u -d "$v" +%s 2>/dev/null); then :
    else log "$name is not an epoch or an ISO date: not checked"; continue
    fi
    left=$((exp - now)); due=""
    for d in $days; do [ "$left" -le $((d * 86400)) ] && { due=$d; break; }; done
    if [ -z "$due" ]; then
      # Far away: an alert that an older date opened is over. Silent on an id never opened.
      for d in $days; do "$H/bin/lane-alert.sh" --resolve --id "expiry-$name-${d}d" expiry-alert "$name has a new expiry date" >/dev/null 2>&1 || true; done
      continue
    fi
    rc=1; command -v job_ledger_get >/dev/null 2>&1 && { job_ledger_get expiry-alert "$name:$exp:$due" >/dev/null 2>&1; rc=$?; }
    case "$rc" in
      0) continue ;;
      2) ;;
      *) log "the once-ledger did not answer: no expiry alert this hour, the next run decides"; exit 0 ;;
    esac
    when=$(date -u -d "@$exp" '+%Y-%m-%d %H:%MZ')
    if [ "$left" -le 0 ]; then text="$name expired on $when. Renew the credential now."
    else text="$name expires on $when (in $(( (left + 3599) / 3600 )) hours). Renew the credential before then."
    fi
    # The id may be open from an older date: a repeat of an open id is not sent.
    "$H/bin/lane-alert.sh" --resolve --id "expiry-$name-${due}d" expiry-alert "$name has a new expiry date" >/dev/null 2>&1 || true
    "$H/bin/lane-alert.sh" --severity warn --id "expiry-$name-${due}d" expiry-alert "$text docs/KEY-ROTATION.md has the steps." >/dev/null 2>&1 \
      || { log "$name: the alert was not sent; the next run tries again"; continue; }
    job_ledger_put expiry-alert "$name:$exp:$due" sent >/dev/null 2>&1 || log "$name: alert sent, its once row was not written"
  done < <(sed -nE 's/^(export )?([A-Z][A-Z0-9_]*_EXPIRES(_AT)?)=/\2=/p' "$f" 2>/dev/null)
done
exit 0
