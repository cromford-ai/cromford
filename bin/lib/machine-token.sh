#!/bin/bash
# shellcheck shell=bash
# bin/lib/machine-token.sh — make and probe a one-project machine token
# (BH-11971). The one reader is worker/jobs/src/lib/machine-token.js; what the
# token opens is worker/jobs/src/lib/machine-token-policy.js.
#
# Sourced, never executed. Functions only.
#
#   mt_mint <project> <key> <role> <ttl_s> [owner/repo]
#     Prints one token, hmt1.<base64url JSON {p,k,r,repo?,iat,exp}>.<hex HMAC>.
#     The repo is the one the worker lets the token name; with none the worker
#     asks its registry. Reads
#     HARNESS_SECRET from the environment. role is build or lane, ttl_s is 1 to
#     86400. rc 2 and no output on bad input, no secret or no openssl. The worker
#     refuses a life over 24 h on ITS clock, so a ttl of 86400 fails on a machine
#     whose clock is ahead: a caller uses less.
#   mt_ready <project> <key> <role>
#     rc 0 only when $JOBS_URL/api/machine-token/self answers 200 with the same
#     three claims. It asks once per process and repeats that answer (one
#     process is one tick). Anything else is rc 1.
#
# The secret and the key made from it never reach an argument. Every openssl
# form with a built-in HMAC takes its key as an argument, so the HMAC is done
# here (RFC 2104) with `openssl dgst` on stdin. Do not call these under `set -x`.
# shellcheck source=bin/lib/curl-auth.sh
. "$(dirname "${BASH_SOURCE[0]}")/curl-auth.sh" 2>/dev/null || true

_mt_hex()   { od -An -v -tx1 | tr -d ' \n'; }                    # bytes on stdin -> hex
_mt_bytes() { printf '%b' "$(sed 's/../\\x&/g' <<<"$1")"; }      # hex -> bytes (printf is a builtin)
_mt_sha()   { local o; o=$(openssl dgst -sha256 -r 2>/dev/null) || return 1; printf '%s' "${o%% *}"; }

# _mt_hmac <key hex> — HMAC-SHA256 of stdin, as hex.
_mt_hmac() {
  local k=$1 i b ipad='' opad='' inner
  [ "${#k}" -le 128 ] || k=$(_mt_bytes "$k" | _mt_sha)
  while [ "${#k}" -lt 128 ]; do k+=00; done
  for ((i = 0; i < 128; i += 2)); do
    printf -v b '%02x' $((16#${k:i:2} ^ 0x36)); ipad+=$b
    printf -v b '%02x' $((16#${k:i:2} ^ 0x5c)); opad+=$b
  done
  inner=$({ _mt_bytes "$ipad"; cat; } | _mt_sha)
  { _mt_bytes "$opad"; _mt_bytes "$inner"; } | _mt_sha
}

mt_mint() {
  local LC_ALL=C s="${HARNESS_SECRET:-}" name='^[A-Za-z0-9._-]{1,64}$' slug='^[A-Za-z0-9._-]{1,64}/[A-Za-z0-9._-]{1,100}$' repo='' iat part key sig
  # The worker trims the secret too.
  s=${s#"${s%%[![:space:]]*}"}; s=${s%"${s##*[![:space:]]}"}
  { [ "$#" -eq 4 ] || [ "$#" -eq 5 ]; } && [ -n "$s" ] && [[ "$1" =~ $name ]] && [[ "$2" =~ $name ]] || return 2
  case "$3" in build|lane) ;; *) return 2 ;; esac
  [[ "$4" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$4" -le 86400 ] || return 2
  if [ "$#" -eq 5 ]; then [[ "$5" =~ $slug ]] || return 2; repo="\"repo\":\"$5\","; fi
  command -v openssl >/dev/null 2>&1 || return 2
  iat=$(date +%s) || return 2
  # Checked names and whole numbers only: nothing here needs JSON quoting.
  part=$(printf '{"p":"%s","k":"%s","r":"%s",%s"iat":%d,"exp":%d}' "$1" "$2" "$3" "$repo" "$iat" $((iat + $4)) \
    | openssl base64 -A | tr '+/' '-_' | tr -d '=')
  key=$(printf 'machine-token-v1' | _mt_hmac "$(printf '%s' "$s" | _mt_hex)")
  [[ "$key" =~ ^[0-9a-f]{64}$ ]] || return 2
  sig=$(printf 'hmt1.%s' "$part" | _mt_hmac "$key")
  [ -n "$part" ] && [[ "$sig" =~ ^[0-9a-f]{64}$ ]] || return 2
  printf 'hmt1.%s.%s\n' "$part" "$sig"
}

_mt_probe() {
  local tok out
  [ -n "${JOBS_URL:-}" ] && command -v curl_auth >/dev/null 2>&1 || return 1
  tok=$(mt_mint "$1" "$2" "$3" 60) || return 1   # one request's worth of life
  out=$(curl_auth "$tok" -sS -m "${JOBS_TIMEOUT:-8}" --connect-timeout 3 -w '\n%{http_code}' \
    "$JOBS_URL/api/machine-token/self" 2>/dev/null) || return 1
  [ "${out##*$'\n'}" = 200 ] || return 1
  jq -e --arg p "$1" --arg k "$2" --arg r "$3" 'type == "object" and .p == $p and .k == $k and .r == $r' \
    >/dev/null 2>&1 <<<"${out%$'\n'*}"
}

mt_ready() {
  local q="${1:-} ${2:-} ${3:-}"
  if [ "${_MT_READY_FOR:-}" != "$q" ]; then
    _MT_READY_RC=1
    _mt_probe "${1:-}" "${2:-}" "${3:-}" && _MT_READY_RC=0
    _MT_READY_FOR=$q
  fi
  return "$_MT_READY_RC"
}
