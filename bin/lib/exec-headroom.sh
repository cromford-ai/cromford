#!/bin/bash
# shellcheck shell=bash
# bin/lib/exec-headroom.sh — the dollar-headroom pre-flight for a project
# pinned to its own claude account. Sourced by bin/agent-call.sh, never run.
#
# WHY. On 2026-11-24 (10:19-10:31Z) 17 own:project-3 execute sessions died on
# "You've hit your org's monthly spend limit", and 7 more on 11-25: 24 rows,
# $194.09. Every one of them started before the first death, so a fleet
# "account capped" marker set at the first death would not have saved one.
# Only a check of the account's dollar headroom BEFORE the start can. See
# docs/notes/2026-11-28-BH-10764-rc1-spend.md.
#
# ehp_check <project> <stage> <pin-label>
#   rc 1 and one reason line on stdout: refuse the call (nothing is called).
#   rc 0: run the call.
#   It checks only when EXEC_HEADROOM is 1, the stage is in
#   EXEC_HEADROOM_STAGES and the pin label starts with `own:`. Then it reads
#   the newest extra-usage snapshot of the account's meter with ONE jobs call:
#     GET /api/metrics/extra-usage?box=<meter-label>&limit=1
#   It refuses when status is ok AND (spend_limit_reached is 1, OR in_overage
#   is 1 and extra_limit_usd - extra_used_usd < EXEC_HEADROOM_MIN_USD).
#   FAIL OPEN: no jobs client, a failed read, no row, a status other than ok
#   (no-login included), a snapshot older than EXEC_HEADROOM_MAX_AGE_S or a
#   missing number runs the call, and writes one line to
#   logs/exec-headroom.log (`<ts> <project> <stage> <label> unread:<why>`).
#
# Meter label: the catalog/cost-accounts.json account (its key) whose
# auth_accounts hold an alias of the pin in catalog/account-aliases.json
# (own:project-3 -> claude:project-3-dedicated -> project-3), else the pin without `own:`.
#
# Knobs, rows in catalog/lanes.d/_lib.exec-headroom.json (settings rows
# lib.exec-headroom.<env lowercased>). Each fallback below names its row.
# EHP_NOW (epoch seconds) is a test seam for the clock, read only when
# HARNESS_TEST_SANDBOX=1.

_ehp_root() { printf '%s' "${HARNESS:-${H:-}}"; }

_ehp_log() { # _ehp_log <project> <stage> <label> <why>
  local root; root=$(_ehp_root); [ -n "$root" ] || return 0
  mkdir -p "$root/logs" 2>/dev/null
  printf '%s %s %s %s unread:%s\n' "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$1" "$2" "$3" "$4" \
    >> "$root/logs/exec-headroom.log" 2>/dev/null || true
}

# _ehp_meter_label <pin> — prints the meter label for the pin.
_ehp_meter_label() {
  local pin="$1" root ca al lbl=""
  root=$(_ehp_root)
  ca="${COST_ACCOUNTS_FILE:-${root:+$root/catalog/cost-accounts.json}}"
  al="${ACCOUNT_ALIASES_CATALOG:-${root:+$root/catalog/account-aliases.json}}"
  if [ -n "$ca" ] && [ -r "$ca" ] && [ -n "$al" ] && [ -r "$al" ]; then
    lbl=$(jq -r --arg p "$pin" --slurpfile al "$al" '
      (($al[0][$p] // []) + [$p]) as $names
      | [(.accounts // {}) | to_entries[]
         | select(.key | startswith("_") | not)
         | select(((.value.auth_accounts // []) - ($names)) != (.value.auth_accounts // []))
         | .key] | first // empty' "$ca" 2>/dev/null)
  fi
  [ -n "$lbl" ] || lbl="${pin#own:}"
  printf '%s' "$lbl" | tr -cd 'A-Za-z0-9._@:-'
}

ehp_check() {
  local project="${1:-}" stage="${2:-}" pin="${3:-}"
  # Fallback 1 names its row: lib.exec-headroom.exec_headroom.
  [ "${EXEC_HEADROOM:-1}" = 1 ] || return 0
  case "$pin" in own:?*) ;; *) return 0 ;; esac
  # Fallback "execute" names its row: lib.exec-headroom.exec_headroom_stages.
  local stages="${EXEC_HEADROOM_STAGES-execute}" st hit=0
  for st in ${stages//,/ }; do [ "$st" = "$stage" ] && hit=1; done
  [ "$hit" = 1 ] || return 0
  local label; label=$(_ehp_meter_label "$pin")
  [ -n "$label" ] || { _ehp_log "$project" "$stage" "$pin" no-label; return 0; }
  command -v _jobs_req >/dev/null 2>&1 || { _ehp_log "$project" "$stage" "$label" no-jobs-client; return 0; }
  # Fallbacks name their rows: lib.exec-headroom.exec_headroom_timeout_s,
  # .exec_headroom_max_age_s and .exec_headroom_min_usd.
  local to="${EXEC_HEADROOM_TIMEOUT_S:-5}" maxage="${EXEC_HEADROOM_MAX_AGE_S:-3600}" minusd="${EXEC_HEADROOM_MIN_USD:-25}"
  case "$to" in ''|*[!0-9]*) to=5 ;; esac
  case "$maxage" in ''|*[!0-9]*) maxage=3600 ;; esac
  case "$minusd" in ''|*[!0-9.]*|*.*.*) minusd=25 ;; esac
  local resp
  if ! resp=$(JOBS_TIMEOUT="$to" JOBS_RETRIES=0 _jobs_req GET "/api/metrics/extra-usage?box=$label&limit=1" 2>/dev/null); then
    _ehp_log "$project" "$stage" "$label" read-failed; return 0
  fi
  local row
  row=$(printf '%s' "$resp" | jq -c --arg l "$label" '[.snapshots[]? | select(.box == $l)] | first // empty' 2>/dev/null)
  [ -n "$row" ] || { _ehp_log "$project" "$stage" "$label" no-row; return 0; }
  local status ts slr ovr lim used
  IFS=$'\t' read -r status ts slr ovr lim used < <(printf '%s' "$row" | jq -r '
    [(.status // "-"), (.ts // "-"), (.spend_limit_reached // "-"), (.in_overage // "-"),
     (.extra_limit_usd // "-"), (.extra_used_usd // "-")] | map(tostring) | @tsv' 2>/dev/null)
  [ "${status:-}" = ok ] || { _ehp_log "$project" "$stage" "$label" "status=${status:--}"; return 0; }
  local now te
  now=$(date -u +%s)
  [ -n "${EHP_NOW:-}" ] && [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && now="$EHP_NOW"
  te=""; case "$ts" in ''|-|null) ;; *) [ -n "$ts" ] && te=$(date -u -d "$ts" +%s 2>/dev/null) ;; esac
  [ -n "$te" ] || { _ehp_log "$project" "$stage" "$label" bad-ts; return 0; }
  [ $(( now - te )) -le "$maxage" ] || { _ehp_log "$project" "$stage" "$label" "stale=$(( now - te ))s"; return 0; }
  case "$slr" in 1|true)
    printf 'pinned account %s: the spend limit is reached (meter %s at %s)\n' "$pin" "$label" "$ts"
    return 1 ;;
  esac
  case "$ovr" in 1|true) ;; *) return 0 ;; esac
  case "$lim" in ''|-|null) _ehp_log "$project" "$stage" "$label" no-limit; return 0 ;; esac
  case "$used" in ''|-|null) _ehp_log "$project" "$stage" "$label" no-used; return 0 ;; esac
  local head
  head=$(awk -v l="$lim" -v u="$used" 'BEGIN{printf "%.2f", l-u}' 2>/dev/null) || return 0
  if awk -v h="$head" -v m="$minusd" 'BEGIN{exit !(h+0 < m+0)}' 2>/dev/null; then
    printf 'pinned account %s: in overage with $%s headroom, under $%s (meter %s at %s)\n' "$pin" "$head" "$minusd" "$label" "$ts"
    return 1
  fi
  return 0
}
