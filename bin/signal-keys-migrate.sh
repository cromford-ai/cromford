#!/bin/bash
# bin/signal-keys-migrate.sh — BH-9840: copy one project's env-file Sentry and
# PostHog keys into the D1 signal-key store (worker/jobs/src/routes/signal-keys.js,
# POST /api/signal-keys/set). A one-time operator script. Run it on the hub.
# Operator steps: docs/KEY-ROTATION.md, "One-time copy into the store".
#
# For each kind (sentry, posthog) of catalog/signal-sources.d/<project>.json:
#   - the non-secret fields come from the registry row (org, project; host,
#     project_id), the secret from the env name the row gives (the environment,
#     else env/<project>.env) through ss_sentry_env / ss_posthog_env. It never
#     reads the store value;
#   - a kind that the store already has (GET /api/signal-keys?project=) is
#     skipped unless --force, so a re-run never writes an old env key over a
#     key that was rotated on the console;
#   - the secret goes printf -> jq -> curl through a pipe, and both tokens go to
#     curl in a `-K <(wv_curl_cfg admin)` config, so no secret is on a process
#     argv. Nothing here prints a value.
#
# Env: JOBS_URL, HARNESS_SECRET and WEB_VAULT_ADMIN_TOKEN, from the environment
# or else from env/global.env. The env files are never written. Each call's
# curl -m is SIGNAL_KEYS_TIMEOUT_S (lib_env_apply signal-keys, fallback 8).
#
# usage: bin/signal-keys-migrate.sh [--force] [project]   (project default project-6-os)
#          prints one line per kind:
#            stored <project> <kind> key_id=<n> (value not shown)
#            skip <kind>: <why>
#            refused <kind>: <http code> <error> [field <f>]
# exit:  0 every kind is stored or already in the store
#        1 a kind was skipped (no registry block, bad row, value unset), refused,
#          or the store list could not be read or was cut (then nothing is set)
#        2 usage | 3 not-configured: <NAME> (no request sent)
set -uo pipefail
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HARNESS="${HARNESS:-$(cd "$SELF_DIR/.." && pwd)}"
# shellcheck source=bin/lib/env-path.sh
. "$SELF_DIR/lib/env-path.sh" || { echo "signal-keys-migrate: bin/lib/env-path.sh did not load" >&2; exit 1; }
# shellcheck source=bin/lib/web-vault.sh
. "$SELF_DIR/lib/web-vault.sh" || { echo "signal-keys-migrate: bin/lib/web-vault.sh did not load" >&2; exit 1; }
# shellcheck source=bin/lib/signal-source.sh
. "$SELF_DIR/lib/signal-source.sh" || { echo "signal-keys-migrate: bin/lib/signal-source.sh did not load" >&2; exit 1; }

usage() { sed -n '/^# usage:/,/^#        2 usage/p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }

FORCE=0; P=""
for a in "$@"; do
  case "$a" in
    --force) FORCE=1 ;;
    -*) usage ;;
    *) [ -z "$P" ] || usage; P=$a ;;
  esac
done
P=${P:-project-6-os}
[[ $P =~ ^[a-z0-9-]+$ ]] || usage

# conf <NAME>: the env value, else the last NAME= line of global.env (parsed).
ENV_FILE="$(harness_env_dir "$HARNESS")/global.env"
conf() {
  local name=$1 v="${!1:-}"
  if [ -z "$v" ]; then v=$(ss_env_value "$ENV_FILE" "$name") || v=""; fi
  [ -n "$v" ] || { echo "not-configured: $name" >&2; exit 3; }
  printf -v "$name" '%s' "$v"
  export "${name?}"
}
conf JOBS_URL; conf HARNESS_SECRET; conf WEB_VAULT_ADMIN_TOKEN

# The timeout is the knob of bin/lib/signal-keys.sh (settings row
# lib.signal-keys.signal_keys_timeout_s), applied with lib_env_apply signal-keys.
# shellcheck disable=SC1091
. "$SELF_DIR/lib/lane-gate.sh" 2>/dev/null || true
{ command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply signal-keys; } >/dev/null 2>&1 || true
# Fallback of the settings row lib.signal-keys.signal_keys_timeout_s.
TMO=${SIGNAL_KEYS_TIMEOUT_S:-8}
if ! [[ $TMO =~ ^[0-9]+$ ]] || [ "$((10#$TMO))" -lt 1 ] || [ "$((10#$TMO))" -gt 60 ]; then TMO=8; fi
TMO=$((10#$TMO))

curl_wv() {
  curl -sS -m "$TMO" -w $'\n%{http_code}' -K <(wv_curl_cfg admin) "$@" 2>/dev/null
}

# 1. What the store already has for this project.
out=$(curl_wv -X GET "$JOBS_URL/api/signal-keys?project=$P") || { echo "signal-keys-migrate: worker unreachable; nothing set" >&2; exit 1; }
code="${out##*$'\n'}"; LIST="${out%$'\n'*}"
if [ "$code" != 200 ] || ! printf '%s' "$LIST" | jq -e '(.rows | type) == "array"' >/dev/null 2>&1; then
  echo "signal-keys-migrate: the store list answered $code; nothing set" >&2; exit 1
fi
# The list is capped (signal_keys.list_limit). A cut list could hide a row
# already in the store, so set nothing rather than overwrite it without --force.
if printf '%s' "$LIST" | jq -e '.more == true' >/dev/null 2>&1; then
  echo "signal-keys-migrate: the store list is cut (more: true); nothing set" >&2; exit 1
fi

RC=0
for kind in sentry posthog; do
  src=0
  if [ "$kind" = sentry ]; then ss_sentry_env "$P" 2>/dev/null || src=$?; secret=$SS_TOKEN; envname=$SS_TOKEN_ENV
  else ss_posthog_env "$P" 2>/dev/null || src=$?; secret=$SS_KEY; envname=$SS_KEY_ENV; fi
  case "$src" in
    0) ;;
    3) echo "skip $kind: no registry block"; RC=1; continue ;;
    *) echo "skip $kind: bad registry row"; RC=1; continue ;;
  esac
  if [ -z "$secret" ]; then echo "skip $kind: $envname unset"; RC=1; continue; fi
  have=$(printf '%s' "$LIST" | jq -r --arg p "$P" --arg k "$kind" \
    'first(.rows[] | select(.project == $p and .kind == $k) | "updated_at \(.updated_at // "-") by \(.updated_by // "-")") // empty' 2>/dev/null)
  if [ -n "$have" ] && [ "$FORCE" != 1 ]; then
    echo "skip $kind: already in the store ($have); --force replaces it"; continue
  fi
  if [ "$kind" = sentry ]; then
    f='{project: $project, kind: $kind, fields: {org: $a, project: $b, token: .}}'; a=$SS_ORG; b=$SS_SLUG
  else
    f='{project: $project, kind: $kind, fields: {host: $a, project_id: $b, key: .}}'; a=$SS_HOST; b=$SS_PID
  fi
  out=$(printf '%s' "$secret" | jq -Rsc --arg project "$P" --arg kind "$kind" --arg a "$a" --arg b "$b" "$f" \
        | curl_wv -H 'content-type: application/json' -X POST --data-binary @- "$JOBS_URL/api/signal-keys/set") \
    || { unset secret; echo "refused $kind: 000 worker unreachable"; RC=1; continue; }
  unset secret
  code="${out##*$'\n'}"; body="${out%$'\n'*}"
  if [ "$code" = 200 ] && printf '%s' "$body" | jq -e '.stored == true' >/dev/null 2>&1; then
    printf '%s' "$body" | jq -r --arg p "$P" --arg k "$kind" '"stored \($p) \($k) key_id=\(.key_id) (value not shown)"'
  else
    printf 'refused %s: %s %s\n' "$kind" "$code" \
      "$(printf '%s' "$body" | jq -r '[(.error // "no error text" | tostring), (if .field then "field \(.field)" else empty end)] | join(" ")' 2>/dev/null)"
    RC=1
  fi
done
exit "$RC"
