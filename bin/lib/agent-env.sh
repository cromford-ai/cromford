#!/bin/bash
# bin/lib/agent-env.sh — which credentials a stage session does not get
# (BH-11952 F229). Sourced by bin/agent-call.sh, never executed: functions only.
#
# agent-call.sh runs with the box's whole environment, and every CLI it starts
# inherited all of it: a session that reads web text or a client's ticket held
# the deploy, payment and board credentials of every project. Now each launch
# line puts `env -u <name>` in front of the CLI for the names printed here.
# agent-call.sh keeps its own environment (cost rows, settings, alerts).
#
#   agent_env_unset <stage> <runner> [project] [no-tools]
#       prints the names to unset, one on a line. Names only, never a value.
#       rc 1 (and no output) when it was not given a stage and a runner.
#   agent_env_row_note <stage> [project]
#       prints why a stage has no names of its own, or nothing when it has a row.
#
# A NAME IS A CREDENTIAL when it looks like one (the pattern of scrub_env_names in
# bin/prompt-eval.sh, and a few more), or when its value is a URL that holds a
# password. It is not one when it names a file, a fingerprint or an id of a
# credential, or when it holds a number (GH_USE_PAT=1, MAX_THINKING_TOKENS): the
# gh shim and the CLIs read those. A plain GH_ knob is not one either.
#
# A SESSION KEEPS:
#   1. the credential of its own runner
#   2. the names in its rows, catalog/agent-env.d/*.tsv:
#      <stage>[/<project>] TAB <ENV name> TAB <why>. `-` is "needs nothing";
#      *_INTERNAL_API_TOKEN is the one glob; any other glob is ignored
#   3. the names in AGENT_ENV_PASS_EXTRA (settings row
#      lib.agent-env.agent_env_pass_extra, fallback empty), for a need that no row
#      has yet. It is for every stage, so move the name to a row
# A no-tools call keeps 1 only. No runner but claude ever keeps claude's own.
# No row, or no catalog, is "2 is empty": the session runs with less, and
# agent-call.sh logs the names.

_AE_NAME='TOKEN|SECRET|PASSWORD|PASSWD|CREDENTIAL|WEBHOOK|DATABASE_URL|(^|_)PAT$|APIKEY|API_KEY|(^|_)CI_KEY$|_SERVICE_ROLE_KEY|(^|_)DB_URL|POSTGRES_(PRISMA_)?URL|PRIVATE_KEY|(ACCESS|SIGNING|ENCRYPTION|MASTER|ADMIN|SERVICE|PROVISIONING|RECONCILE)_KEY|_DSN$|^MYSQL_PWD$'
_AE_NOT='_(FILE|PATH|PATHS|DIR|FP|INSTALLATION_ID|TIMEOUT_S|TTL_S)$'

_ae_dir() { # the catalog beside this lib, else the box's
  local d
  for d in "$(dirname "${BASH_SOURCE[0]}")/../../catalog/agent-env.d" ${HARNESS:+"$HARNESS/catalog/agent-env.d"}; do
    [ -d "$d" ] && { printf '%s' "$d"; return 0; }
  done
  return 1
}

_ae_rows() { # _ae_rows <stage> [project] -> the ENV names of its rows
  local d; d=$(_ae_dir) || return 0
  cat "$d"/*.tsv 2>/dev/null | awk -F'\t' -v s="$1" -v p="$1/${2:-}" \
    '$1 !~ /^#/ && ($1 == s || $1 == p) && ($2 == "-" || $2 == "*_INTERNAL_API_TOKEN" || $2 ~ /^[A-Za-z_][A-Za-z0-9_]*$/) {print $2}'
}

agent_env_row_note() {
  if ! _ae_dir >/dev/null; then printf 'catalog/agent-env.d is missing on this box'
  elif [ -z "$(_ae_rows "$1" "${2:-}")" ]; then printf 'no row for this stage in catalog/agent-env.d'; fi
}

_ae_is_secret() { # _ae_is_secret <name> <value>
  if [[ $1 =~ $_AE_NAME ]] && ! [[ $1 =~ $_AE_NOT ]]; then
    # A number is a knob, but a password can be all digits.
    [[ $2 =~ ^[0-9]{0,9}$ ]] && ! [[ $1 =~ PASSW|SECRET|_PWD ]] || return 0
  fi
  case "$1" in *_PROXY|*_proxy) return 1 ;; esac
  [[ $2 =~ ://[^/@[:space:]]*:[^/@[:space:]]+@ ]]
}

agent_env_unset() {
  local stage="${1:-}" runner="${2:-}" proj="${3:-}" bare="${4:-}" keep n x
  [ -n "$stage" ] && [ -n "$runner" ] || return 1
  case "$runner" in
    claude)     keep="CLAUDE_CODE_OAUTH_TOKEN ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN" ;;
    codex)      keep="CODEX_API_KEY OPENAI_API_KEY" ;;
    openrouter) keep="OPENROUTER_API_KEY" ;;
    fireworks)  keep="FIREWORKS_API_KEY" ;;
    grok)       keep="XAI_API_KEY GROK_CODE_XAI_API_KEY" ;;
    gemini)     keep="GEMINI_API_KEY GOOGLE_API_KEY" ;;
    *)          keep="" ;;
  esac
  [ "$bare" = no-tools ] || keep="$keep $(_ae_rows "$stage" "$proj" | tr '\n' ' ') ${AGENT_ENV_PASS_EXTRA:-}"
  # Words, not globs: a `*` in a row or in the knob must not become file names.
  local -a K=(); read -r -d '' -a K <<<"${keep//,/ }" || true
  while IFS= read -r n; do
    _ae_is_secret "$n" "${!n-}" || continue
    case "$runner:$n" in
      claude:*) ;;
      *:ANTHROPIC_API_KEY|*:ANTHROPIC_AUTH_TOKEN|*:CLAUDE_CODE_OAUTH_TOKEN) printf '%s\n' "$n"; continue ;;
    esac
    for x in ${K[@]+"${K[@]}"}; do
      [ "$x" = "$n" ] && continue 2
      [ "$x" = '*_INTERNAL_API_TOKEN' ] && [[ $n == *_INTERNAL_API_TOKEN ]] && continue 2
    done
    printf '%s\n' "$n"
  done < <(compgen -e)
  return 0
}
