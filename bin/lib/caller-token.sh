#!/bin/bash
# shellcheck shell=bash
# bin/lib/caller-token.sh — BH-11974: the signed caller token a machine sends to
# the jobs worker instead of the shared HARNESS_SECRET. Sourced by
# bin/lib/jobs/req.sh (soft: with this file absent, req.sh sends
# HARNESS_SECRET), never executed. Function definitions only.
#
#   caller_token [purpose]   print the token, or rc 1 when there is none
#
# WHERE THE TOKEN COMES FROM, first hit wins:
#   1. HARNESS_CALLER_TOKEN
#   2. the cache, $HARNESS/state/caller-token (a purpose has its own file,
#      state/caller-token.<purpose>): one line `<iat> <exp> <token>`, mode 600
#   3. a mint, POST /api/caller/tokens, only where ENVELOPE_HUB_TOKEN is set
#      (the hub)
# A cached token with less than a quarter of its life left is minted again; if
# that mint fails, the cached one is used until `exp`. No token at all is rc 1
# and the caller sends HARNESS_SECRET, as before this file.
#
# A FAILED MINT writes state/caller-token.wait (the epoch second), and no mint
# is tried again for CALLER_TOKEN_RETRY_S seconds, so a worker that cannot mint
# costs one request a window, not one per call. `wait` is therefore not a
# purpose name.
#
# NO FORK ON A CACHE HIT (the BH-7432 pool-tick budget): _caller_token_set
# leaves its answer in _CALLER_TOKEN and reads the file and the clock with
# builtins. NO SECRET ON ARGV OR IN A LOG: the mint sends both hub secrets on
# curl's fd 3 (the req.sh form), and the one log line names the http code only.
# bin/state-backup.sh leaves state/caller-token* out of the off-box copy.

# A transport knob like the JOBS_* ones in req.sh: env only, because a settings
# row would have to be read through the request this file authenticates.
CALLER_TOKEN_RETRY_S="${CALLER_TOKEN_RETRY_S:-60}"

_CALLER_TOKEN=""      # the answer of the last _caller_token_set / _caller_token_refused
_CALLER_TOKEN_SRC=""  # env | cache | mint
_CALLER_TOKEN_IAT=0

# The three helpers below answer in the variable named by $1 (no fork). Their own
# locals are __ct_*: a local with the caller's name would take the answer.
# _caller_token_now <var> — the epoch second, with no fork on bash >= 4.2.
_caller_token_now() {
  local __ct_n=""
  printf -v __ct_n '%(%s)T' -1 2>/dev/null  # bash32-ok: bash 3.2 fails and unsets the variable; the next line calls date
  [[ "${__ct_n:-}" =~ ^[0-9]+$ ]] || __ct_n=$(date +%s)
  printf -v "$1" '%s' "$__ct_n"
}

# _caller_token_path <var> <purpose> — rc 1 when there is no harness root.
_caller_token_path() {
  local __ct_root="${JOBS_HARNESS:-${HARNESS:-${H:-}}}"
  [ -n "$__ct_root" ] || return 1
  printf -v "$1" '%s' "$__ct_root/state/caller-token${2:+.$2}"
}

_caller_token_ok() { [[ "$1" =~ ^hc1\.[A-Za-z0-9_-]+\.[0-9a-f]{64}$ ]]; }

_caller_token_window() { # <var>
  local __ct_w="${CALLER_TOKEN_RETRY_S:-60}"
  [[ "$__ct_w" =~ ^(0|[1-9][0-9]{0,5})$ ]] || __ct_w=60
  printf -v "$1" '%s' "$__ct_w"
}

# _caller_token_waiting <now> — rc 0 inside the window after a failed mint.
_caller_token_waiting() {
  local f="" at="" w=""
  _caller_token_path f wait || return 1
  [ -r "$f" ] || return 1
  read -r at < "$f" 2>/dev/null
  _caller_token_window w
  [[ "$at" =~ ^[1-9][0-9]{0,11}$ ]] && [ "$1" -ge "$at" ] && [ $(($1 - at)) -lt "$w" ]
}

# _caller_token_put <file> <line> — mode 600 from the first byte, then a rename.
_caller_token_put() {
  local tmp="$1.$$.$RANDOM.tmp"
  { ( umask 077; printf '%s\n' "$2" > "$tmp" ) && mv -f "$tmp" "$1"; } 2>/dev/null \
    || { rm -f "$tmp" 2>/dev/null; return 1; }
}

_caller_token_wait() { # _caller_token_wait <now> <why>
  local f="" w=""
  _caller_token_path f wait && _caller_token_put "$f" "$1"
  _caller_token_window w
  if declare -F _jobs_root_writable >/dev/null 2>&1 && _jobs_root_writable; then
    { echo "$(date -u '+%Y-%m-%d %H:%M:%SZ') [jobs-client] caller token: $2; no new mint for ${w}s" \
      >> "$JOBS_HARNESS/logs/jobs-client.log"; } 2>/dev/null
  fi
  return 0
}

# _caller_token_mint <purpose> <file> <now> — rc 0 with _CALLER_TOKEN set and
# cached. rc 1 with nothing written when this machine cannot mint (no hub token,
# or nowhere to cache: an uncached mint would be one mint per call). A mint that
# was tried and failed is rc 1 plus the wait file.
_caller_token_mint() {
  local hub="${ENVELOPE_HUB_TOKEN:-}" dir="${2%/*}" body out rc code iat exp tok
  hub="${hub#"${hub%%[![:space:]]*}"}"; hub="${hub%"${hub##*[![:space:]]}"}"
  [ -n "$hub" ] && [[ "$hub" != *[[:cntrl:]]* ]] || return 1
  [ -n "${JOBS_URL:-}" ] && [ -n "${HARNESS_SECRET:-}" ] || return 1
  _caller_token_waiting "$3" && return 1
  [ -d "$dir" ] || mkdir -p "$dir" 2>/dev/null || return 1
  [ -w "$dir" ] || return 1
  body='{"kind":"hub","name":"hub","projects":["*"]'"${1:+,\"job\":\"$1\"}"'}'
  out=$(curl -sS -m "${JOBS_TIMEOUT:-8}" --connect-timeout 3 -w $'\n%{http_code}' \
    -X POST -H @/dev/fd/3 -H "content-type: application/json" --data-binary "$body" \
    "$JOBS_URL/api/caller/tokens" 2>/dev/null \
    3<<<"authorization: Bearer $HARNESS_SECRET"$'\n'"x-envelope-hub-token: $hub")
  rc=$?
  if [ "$rc" -ne 0 ]; then _caller_token_wait "$3" "mint failed, curl rc=$rc"; return 1; fi
  code="${out##*$'\n'}"
  if [ "$code" != 201 ]; then _caller_token_wait "$3" "mint failed, http=$code"; return 1; fi
  [[ "$out" =~ \"token\":\"([^\"]+)\" ]] && tok="${BASH_REMATCH[1]}" && _caller_token_ok "$tok" \
    && [[ "$out" =~ \"iat\":([1-9][0-9]{0,11})[,}] ]] && iat="${BASH_REMATCH[1]}" \
    && [[ "$out" =~ \"exp\":([1-9][0-9]{0,11})[,}] ]] && exp="${BASH_REMATCH[1]}" \
    || { _caller_token_wait "$3" "mint answered 201 with no usable token"; return 1; }
  _caller_token_put "$2" "$iat $exp $tok" || { _caller_token_wait "$3" "cannot write the token cache"; return 1; }
  _CALLER_TOKEN="$tok"; _CALLER_TOKEN_SRC=mint; _CALLER_TOKEN_IAT="$iat"
}

# _caller_token_set [purpose] — rc 0 with _CALLER_TOKEN set, else rc 1 with it empty.
_caller_token_set() {
  local LC_ALL=C p="${1:-}" f="" now="" iat="" exp="" tok="" num='^[1-9][0-9]{0,11}$'
  _CALLER_TOKEN=""; _CALLER_TOKEN_SRC=""; _CALLER_TOKEN_IAT=0
  [ -z "$p" ] || { [[ "$p" =~ ^[a-z0-9-]{1,64}$ ]] && [ "$p" != wait ]; } || return 1
  if _caller_token_ok "${HARNESS_CALLER_TOKEN:-}"; then
    _CALLER_TOKEN="$HARNESS_CALLER_TOKEN"; _CALLER_TOKEN_SRC=env; return 0
  fi
  _caller_token_path f "$p" || return 1
  _caller_token_now now
  if [ -r "$f" ]; then read -r iat exp tok < "$f" 2>/dev/null; fi
  if ! { [[ "$iat" =~ $num && "$exp" =~ $num ]] && _caller_token_ok "$tok" && [ "$exp" -gt "$now" ]; }; then tok=""; fi
  if [ -z "$tok" ] || [ $(((exp - now) * 4)) -lt $((exp - iat)) ]; then
    _caller_token_mint "$p" "$f" "$now" && return 0
  fi
  [ -n "$tok" ] || return 1
  _CALLER_TOKEN="$tok"; _CALLER_TOKEN_SRC=cache; _CALLER_TOKEN_IAT="$iat"
}

caller_token() {
  _caller_token_set "${1:-}" || return 1
  printf '%s\n' "$_CALLER_TOKEN"
}

# _caller_token_for <method> <path> [purpose] — _caller_token_set, except on a
# route of an open family (OPEN_FAMILIES in worker/jobs/src/lib/route-families.js):
# those compare HARNESS_SECRET themselves and know no caller token.
# GET /api/suite-results/* is the gated suite-reuse-saved family.
_caller_token_for() {
  case "$1 $2" in
    "GET /api/suite-results"*) ;;
    *" /webhooks/"*|*" /api/ci/suite-durations"*|*" /api/ci/test-tiers"*|*" /api/suite-results"*|*" /api/hosted-board/"*)
      _CALLER_TOKEN=""; _CALLER_TOKEN_SRC=""; return 1 ;;
  esac
  _caller_token_set "${3:-}"
}

# _caller_token_refused [purpose] — the worker answered 401 to _CALLER_TOKEN.
# Drops it and leaves the bearer for ONE more try in _CALLER_TOKEN; empty means
# HARNESS_SECRET. A token younger than the retry window is not replaced by a
# mint: a worker that refuses every token would get one mint per call.
_caller_token_refused() {
  local bad="$_CALLER_TOKEN" src="$_CALLER_TOKEN_SRC" born="$_CALLER_TOKEN_IAT" f="" now="" w="" a="" b="" cur=""
  _CALLER_TOKEN=""; _CALLER_TOKEN_SRC=""
  [ "$src" != env ] && _caller_token_path f "${1:-}" || return 0
  # Another process may have replaced it since: that token is not the bad one.
  if [ -r "$f" ]; then read -r a b cur < "$f" 2>/dev/null; fi
  if [ -z "$cur" ] || [ "$cur" = "$bad" ]; then
    rm -f "$f" 2>/dev/null
    _caller_token_now now; _caller_token_window w
    if [ $((now - born)) -lt "$w" ]; then _caller_token_wait "$now" "a new token was refused (http 401)"; return 0; fi
  fi
  _caller_token_set "${1:-}" || :
}
