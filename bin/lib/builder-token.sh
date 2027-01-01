#!/bin/bash
# shellcheck shell=bash
# bin/lib/builder-token.sh — the credential steps that every launcher of a
# builder shares (BH-11972): the pool, the dispatcher, the rollout smoke and the
# docker host. A builder runs repository code, so it gets a one-project machine
# token (bin/lib/machine-token.sh) and never the fleet bearer.
#
# Sourced, never executed. Functions only. The root is ${HARNESS:-${H:-}}; with
# no root bt_mint refuses. Do not call these under `set -x`.
#
#   bt_ttl [project]
#     Prints the life of a builder's token in seconds: the fly-pool knob
#     POOL_MACHINE_TOKEN_TTL_S, 43200 for a value outside 1..86400, and at most
#     82800. Always rc 0.
#   bt_mint <project> <key> [head]
#     Mints a token with the project's repo from fleet.conf, and asks the worker
#     once that it takes tokens for this project and key. The key gives the role.
#     An LR- key gives role lead, for the review of that PR at <head>, the full
#     40-hex commit (BH-12116); with no such head or no repo it is rc 1, never a
#     build token. Every other key gives role build: the head is not used, and no
#     repo = no repo claim (the worker asks its registry). rc 0 sets BT_TOKEN.
#     rc 1 leaves BT_TOKEN empty and sets BT_WHY, which never holds a value. Call
#     it in the shell that uses the answer, not in $(...). There is no fallback:
#     the caller starts no machine.
#   bt_apply <global.env>
#     Replaces HARNESS_SECRET with BT_TOKEN, and CONSOLE_URL with the relay on
#     the jobs worker (a machine token is no console credential). Then reads the
#     file back. rc 1 = do not ship this file.
#   bt_app_token_ok <expiry> [token]
#     rc 0 when `gh-token.sh --expires-at` gave a timestamp. A PAT has none. The
#     two answers are two calls: a mint that failed on the first one and worked on
#     the second gives a PAT with an expiry, so a token with the prefix of a
#     person's token is refused too.
#   bt_alert_once <project> <kind> <text> [severity]
#     One alert per project, kind and UTC day on this box, through
#     bin/alert-line.sh. rc 0 = sent, 1 = already sent today, 2 = no mark could
#     be written, so nothing was sent.
BT_TOKEN=""; BT_WHY=""

bt_ttl() {
  local root="${HARNESS:-${H:-}}" v=""
  # In a subshell: the globals of lane-gate.sh must not land in the caller.
  [ -n "$root" ] && [ -r "$root/bin/lib/lane-gate.sh" ] \
    && v=$( . "$root/bin/lib/lane-gate.sh" 2>/dev/null && lane_knob fly-pool POOL_MACHINE_TOKEN_TTL_S "${1:-}" 2>/dev/null )
  [ -n "$v" ] || v="${POOL_MACHINE_TOKEN_TTL_S:-}"
  # fallback 43200: settings row lane.fly-pool.pool_machine_token_ttl_s
  { [[ "$v" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$v" -le 86400 ]; } || v=43200
  # Not a tunable: the worker refuses a life over 24 h on ITS clock, so this is
  # that limit less one hour for a clock that is ahead.
  [ "$v" -le 82800 ] || v=82800
  printf '%s' "$v"
}

bt_mint() {
  local root="${HARNESS:-${H:-}}" t repo role=build head=""
  BT_TOKEN=""; BT_WHY=""
  [ -n "$root" ] || { BT_WHY="no harness root"; return 1; }
  # shellcheck source=bin/lib/machine-token.sh
  . "$root/bin/lib/machine-token.sh" 2>/dev/null || { BT_WHY="bin/lib/machine-token.sh is missing"; return 1; }
  [ -n "${JOBS_URL:-}" ] || { BT_WHY="JOBS_URL is empty"; return 1; }
  [ -n "${HARNESS_SECRET:-}" ] || { BT_WHY="HARNESS_SECRET is empty"; return 1; }
  repo=$("$root/bin/fleet-conf.sh" "${1:-}" repo 2>/dev/null) || repo=""
  [[ "$repo" == */* ]] || repo=""
  case "${2:-}" in LR-*)
    [[ "${3:-}" =~ ^[0-9a-f]{40}$ ]] || { BT_WHY="$2 has no full head"; return 1; }
    [ -n "$repo" ] || { BT_WHY="fleet.conf has no repo for ${1:-}"; return 1; }
    role=lead; head=$3 ;;
  esac
  t=$(mt_mint "${1:-}" "${2:-}" "$role" "$(bt_ttl "${1:-}")" ${repo:+"$repo"} ${head:+"$head"}) && [ -n "$t" ] \
    || { BT_WHY="the mint failed"; return 1; }
  mt_ready "${1:-}" "${2:-}" "$role" ${head:+"$repo" "$head"} || { BT_WHY="the jobs worker did not accept the probe of the machine token"; return 1; }
  BT_TOKEN=$t
}

bt_apply() {
  local f="${1:-}" lines
  local names='^[[:space:]]*(export[[:space:]]+)?(HARNESS_SECRET|CONSOLE_URL)='
  [ -f "$f" ] && [ -r "$f" ] || return 1
  # The file is sourced as root on the machine: plain characters only.
  [[ "${BT_TOKEN:-}" =~ ^hmt1\.[A-Za-z0-9._-]+$ ]] || return 1
  [[ "${JOBS_URL:-}" =~ ^https?://[A-Za-z0-9./:_-]+$ ]] || return 1
  # Replace, never append beside: the last line of a name wins when it is sourced.
  ( umask 077
    { grep -vE "$names" "$f"; [ $? -le 1 ] || exit 1
      printf 'HARNESS_SECRET=%s\nCONSOLE_URL=%s/api/machine-token/console\n' "$BT_TOKEN" "$JOBS_URL"
    } > "$f.bt" ) && mv -f "$f.bt" "$f" || { rm -f "$f.bt"; return 1; }
  lines=$(grep -E "$names" "$f") || return 1
  [ "$lines" = "HARNESS_SECRET=$BT_TOKEN"$'\n'"CONSOLE_URL=$JOBS_URL/api/machine-token/console" ]
}

bt_app_token_ok() {
  case "${2:-}" in ghp_*|gho_*|ghu_*|github_pat_*) return 1 ;; esac
  [[ "${1:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}(\.[0-9]+)?(Z|[+-][0-9]{2}:?[0-9]{2})$ ]] || return 1
  [ -n "$1" ] && date -u -d "$1" +%s >/dev/null 2>&1
}

bt_alert_once() {
  local root="${HARNESS:-${H:-}}" p k dir f old
  [ -n "$root" ] || return 2
  p=$(printf '%s' "${1:-}" | tr -cd 'A-Za-z0-9._-'); k=$(printf '%s' "${2:-}" | tr -cd 'A-Za-z0-9._-')
  p=${p:-none}; k=${k:-none}; dir="$root/state/builder-token"
  mkdir -p "$dir" 2>/dev/null || return 2
  # BT_TODAY (YYYYMMDD) is a test seam only. "+" is in no name, so one kind can
  # not match the mark of another.
  f="$dir/alerted-$p+$k+${BT_TODAY:-$(date -u +%Y%m%d)}"
  # The mark is made first, and only one process can make it: spawns run at the
  # same time.
  ( set -C; : > "$f" ) 2>/dev/null || { [ -e "$f" ] && return 1; return 2; }
  HARNESS="$root" "$root/bin/alert-line.sh" ${4:+--severity "$4"} \
    --id "builder-token-$k-$p-$(hostname 2>/dev/null || echo unknown)" --project "$p" "${3:-}" >/dev/null 2>&1 || true
  for old in "$dir/alerted-$p+$k+"*; do
    [ "$old" = "$f" ] || rm -f "$old"
  done
  return 0
}
