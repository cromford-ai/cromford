#!/bin/bash
# bin/lib/signal-keys.sh — the client read of the D1 signal-key store
# (worker/jobs/src/routes/signal-keys.js, BH-9800). Sourced, never executed;
# set -u safe; defines functions only. This header is the contract (BH-9840).
#
#   sk_read <project> <kind>
#     Sets SK_VALUE (the secret) and SK_FIELDS (compact JSON of the non-secret
#     fields). Call it directly, never in $( ): the value must stay in this
#     shell. Both are empty on every rc but 0.
#     The mode, first match wins:
#       LANE  LANE_RUN_ID (^[1-9][0-9]{0,15}$), WEB_VAULT_RUN_TOKEN and a
#             machine (WEB_VAULT_MACHINE, else FLY_MACHINE_ID), from the
#             environment only: POST /api/signal-keys/read {project, kind,
#             run_id, machine} with the x-web-vault-run-token header.
#       HUB   ENVELOPE_HUB_TOKEN (trimmed, not empty): POST
#             /api/signal-keys/hub-read {project, kind} with the
#             x-envelope-hub-token header.
#       else  rc 3 and no request.
#     JOBS_URL, HARNESS_SECRET and ENVELOPE_HUB_TOKEN come from the environment,
#     else from the last NAME= line of <env-dir>/global.env (parsed, never
#     sourced). No JOBS_URL or HARNESS_SECRET: rc 3, no request. A credential
#     with ", \, CR or LF: rc 3, no request.
#     rc 0  200 with a string .value and an object .fields.
#     rc 1  a refusal (`signal-keys: refused <why>`), another HTTP code
#           (`signal-keys: http <code>`), a curl failure (`signal-keys: worker
#           unreachable`) or a 200 with no value (`signal-keys: answer has no
#           value`): one stderr line, never a value or a token.
#     rc 2  bad arguments.
#     rc 3  no store row (404 no_entry, silent), or not configured as above.
#   Every token goes to curl in a `-K <(...)` config written by printf (a
#   builtin), so no token is on a process argv. The answer is held in a local
#   variable and goes to jq through a pipe, never through a file.
#
# Knob: SIGNAL_KEYS_TIMEOUT_S (catalog/lanes.d/_lib.signal-keys.json), applied
# by the caller with lib_env_apply signal-keys.

[ "$(type -t harness_env_dir)" = function ] || . "${BASH_SOURCE[0]%/*}/env-path.sh" 2>/dev/null

# _sk_conf <NAME>: the env value, else the last NAME= line of global.env.
_sk_conf() {
  local n=$1 r d line v
  if [ -n "${!n:-}" ]; then printf '%s' "${!n}"; return 0; fi
  r="${HARNESS:-${H:-}}"
  [ -n "$r" ] || return 0
  command -v harness_env_dir >/dev/null 2>&1 || return 0
  d=$(harness_env_dir "$r") || return 0
  [ -r "$d/global.env" ] || return 0
  line=$(grep -E "^[[:space:]]*(export[[:space:]]+)?$n=" "$d/global.env" 2>/dev/null | tail -n 1)
  [ -n "$line" ] || return 0
  v=${line#*"$n"=}
  v=${v%$'\r'}
  if [[ $v =~ ^\"(.*)\"[[:space:]]*$ ]] || [[ $v =~ ^\'(.*)\'[[:space:]]*$ ]]; then v=${BASH_REMATCH[1]}
  else v=${v%%[[:space:]]#*}; v=${v%"${v##*[![:space:]]}"}; fi
  printf '%s' "$v"
}

_sk_trim() { local s=$1; s="${s#"${s%%[![:space:]]*}"}"; printf '%s' "${s%"${s##*[![:space:]]}"}"; }
_sk_cfg_ok() { case "$1" in *'"'*|*\\*|*$'\n'*|*$'\r'*) return 1 ;; esac; return 0; }

# _sk_cfg <url> <bearer> <header name> <header value>: the curl config.
_sk_cfg() {
  printf 'url = "%s"\n' "$1"
  printf 'header = "authorization: Bearer %s"\n' "$2"
  printf 'header = "%s: %s"\n' "$3" "$4"
}

sk_read() {
  local p=${1:-} k=${2:-} url sec hub run tok mach route hname hval body out code why t
  SK_VALUE=""; SK_FIELDS=""
  if [ "$#" -ne 2 ] || ! [[ $p =~ ^[a-z0-9-]+$ ]] || ! [[ $k =~ ^[a-z0-9][a-z0-9_-]{0,31}$ ]]; then
    echo "signal-keys: usage: sk_read <project> <kind>" >&2; return 2
  fi
  run=${LANE_RUN_ID:-}; tok=${WEB_VAULT_RUN_TOKEN:-}; mach=${WEB_VAULT_MACHINE:-${FLY_MACHINE_ID:-}}
  url=$(_sk_conf JOBS_URL); sec=$(_sk_conf HARNESS_SECRET)
  if [[ $run =~ ^[1-9][0-9]{0,15}$ ]] && [ -n "$tok" ] && [ -n "$mach" ]; then
    route=read; hname=x-web-vault-run-token; hval=$tok
    body=$(jq -nc --arg project "$p" --arg kind "$k" --argjson run_id "$run" --arg machine "$mach" \
      '{project:$project, kind:$kind, run_id:$run_id, machine:$machine}') || return 2
  else
    hub=$(_sk_trim "$(_sk_conf ENVELOPE_HUB_TOKEN)")
    [ -n "$hub" ] || return 3
    route=hub-read; hname=x-envelope-hub-token; hval=$hub
    body=$(jq -nc --arg project "$p" --arg kind "$k" '{project:$project, kind:$kind}') || return 2
  fi
  [ -n "$url" ] && [ -n "$sec" ] || return 3
  _sk_cfg_ok "$url" && _sk_cfg_ok "$sec" && _sk_cfg_ok "$hval" || return 3
  # Fallback of the settings row lib.signal-keys.signal_keys_timeout_s.
  t=${SIGNAL_KEYS_TIMEOUT_S:-8}
  if ! [[ $t =~ ^[0-9]+$ ]] || [ "$((10#$t))" -lt 1 ] || [ "$((10#$t))" -gt 60 ]; then t=8; fi
  t=$((10#$t))
  out=$(printf '%s' "$body" \
    | curl -sS -m "$t" -w $'\n%{http_code}' \
        -K <(_sk_cfg "$url/api/signal-keys/$route" "$sec" "$hname" "$hval") \
        -H 'content-type: application/json' -X POST --data-binary @- 2>/dev/null) \
    || { unset out; echo "signal-keys: worker unreachable" >&2; return 1; }
  code="${out##*$'\n'}"; out="${out%$'\n'*}"
  if [ "$code" = 200 ]; then
    if printf '%s' "$out" | jq -e '(.value | type) == "string" and (.fields | type) == "object"' >/dev/null 2>&1; then
      SK_VALUE=$(printf '%s' "$out" | jq -j '.value')
      SK_FIELDS=$(printf '%s' "$out" | jq -c '.fields')
      unset out
      return 0
    fi
    unset out
    echo "signal-keys: answer has no value" >&2; return 1
  fi
  why=$(printf '%s' "$out" | jq -r '.why // empty | tostring' 2>/dev/null)
  unset out
  [[ $why =~ ^[a-z_]{1,40}$ ]] || why=""
  if [ "$code" = 404 ] && [ "$why" = no_entry ]; then return 3; fi
  if [ -n "$why" ]; then echo "signal-keys: refused $why" >&2; return 1; fi
  [[ $code =~ ^[0-9]{3}$ ]] || code=000
  echo "signal-keys: http $code" >&2
  return 1
}
