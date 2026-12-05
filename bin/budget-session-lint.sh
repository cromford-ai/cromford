#!/bin/bash
# bin/budget-session-lint.sh — BH-11381: report a settings pair where the
# execute call cap is under the split session limit.
#
# A split execute (bin/lib/execute-steps.sh) makes one `execute` call per
# session, up to lib.execute-steps.execute_step_max_sessions. The cap row
# budget.stage.execute.max_calls (else budget.stage._default.max_calls) under
# that limit stopped split builds before their last session. bin/lib/budget-stop.sh
# now raises the cap for a split build (row + N), so this lint is a report on
# the rows, not the guard.
#
#   bin/budget-session-lint.sh [--settings <json>] [--registry <json>]
#     --settings  the settings cache (default $HARNESS/state/settings-cache.json)
#     --registry  the lib registry (default <repo>/catalog/lanes.d/_lib.execute-steps.json)
#
# Cap: the execute row, else the _default row; `off` on the execute row or no
# row = pass. Session limit: the settings row, else the registry default, else
# 8; under 2 reads as 2 (as es_knobs and es_groups do).
# Exit: 0 pass (silent; one `no settings cache` line when the file is absent) |
# 1 the cap is under the limit (one line that names both keys) | 2 a junk value
# or bad usage (one line).
set -uo pipefail
REPO=$(cd "$(dirname "$0")/.." 2>/dev/null && pwd)
SETTINGS="${HARNESS:-${H:-}}/state/settings-cache.json"
REGISTRY="$REPO/catalog/lanes.d/_lib.execute-steps.json"
ME="budget-session-lint"
SKEY="lib.execute-steps.execute_step_max_sessions"

while [ $# -gt 0 ]; do
  case "$1" in
    --settings) SETTINGS="${2:-}"; shift 2 || { echo "$ME: --settings needs a path"; exit 2; } ;;
    --registry) REGISTRY="${2:-}"; shift 2 || { echo "$ME: --registry needs a path"; exit 2; } ;;
    -h|--help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "$ME: unknown argument $1"; exit 2 ;;
  esac
done
command -v jq >/dev/null 2>&1 || { echo "$ME: jq is required"; exit 2; }
if [ ! -e "$SETTINGS" ]; then echo "$ME: no settings cache at $SETTINGS, nothing to check"; exit 0; fi
jq -e '.values|type=="object"' "$SETTINGS" >/dev/null 2>&1 || { echo "$ME: settings cache $SETTINGS is unreadable"; exit 2; }

# val <key> — the row's value with blanks removed; rc 1 when the row is absent.
val() {
  jq -e --arg k "$1" '.values|has($k)' "$SETTINGS" >/dev/null 2>&1 || return 1
  jq -r --arg k "$1" '.values[$k]|if type=="string" then . else tojson end' "$SETTINGS" 2>/dev/null | tr -d '[:space:]'
}

ckey="budget.stage.execute.max_calls"
if cap=$(val "$ckey"); then
  [ "$cap" = off ] && exit 0
else
  ckey="budget.stage._default.max_calls"
  cap=$(val "$ckey") || exit 0
  [ "$cap" = off ] && exit 0
fi
case "$cap" in ''|*[!0-9]*) echo "$ME: $ckey=$cap is not a whole number"; exit 2 ;; esac

if lim=$(val "$SKEY"); then
  case "$lim" in ''|*[!0-9]*) echo "$ME: $SKEY=$lim is not a whole number"; exit 2 ;; esac
else
  lim=$(jq -r '[.libs[]?.knobs[]? | select(.env=="EXECUTE_STEP_MAX_SESSIONS") | .default][0] // empty' "$REGISTRY" 2>/dev/null)
  case "$lim" in ''|*[!0-9]*) lim=8 ;; esac
fi
cap=$((10#$cap)); lim=$((10#$lim))
[ "$lim" -lt 2 ] && lim=2

if [ "$cap" -lt "$lim" ]; then
  echo "$ME: $ckey=$cap is under $SKEY=$lim; bin/lib/budget-stop.sh raises it for a split build, set the row to at least $lim"
  exit 1
fi
exit 0
