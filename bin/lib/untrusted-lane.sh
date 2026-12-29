#!/bin/bash
# bin/lib/untrusted-lane.sh — the policy of a call that reads outside text
# (BH-11966). Sourced; defines functions only, prints nothing at source time.
#
# bin/agent-call.sh reads AGENT_CALL_UNTRUSTED=<id> and applies the policy file
# catalog/untrusted-lanes.d/<id>.json: which tools the session gets, which
# environment names survive, and the hook that judges each tool call. A fault
# is always rc 1 and the launcher refuses the call (rc 78): an unreadable
# policy, allow-list or hook is never an open session. No knob turns it off.
#
# POLICY KEYS (an unknown key is a fault)
#   tools        "none", or a comma list of tool names            (required)
#   egress       none | stage | required                          (required)
#   env_extra    names the session also keeps, each with an optional trailing
#                `*`; needs a non-empty env_reason
#   read_roots, write_roots   absolute paths, or `{NAME}/...`; the caller
#                exports UL_ROOT_NAME=<absolute path>
#   commands     Bash rules; ["*"] (any command) only with egress stage|required
#
#   ul_policy_load <id>   sets UL_POLICY_FILE, UL_TOOLS, UL_EGRESS and
#                         UL_ENV_EXTRA (space-separated); rc 1 leaves them empty
#   ul_env_drop           prints each environment name that must go, one a line
#   ul_env_args <n>       fills UL_ENV_ARGS with `-u <name>` words for `env`.
#                         <n> = the word count of the egress wrapper: with one,
#                         the proxy names it sets are kept
#   ul_fence <source>     stdin -> ui_wrap's block; rc 1 = spend nothing
#   ul_call_check         the launcher's one entry; UL_WHY says what failed.
#                         With tools it sets UL_HOOK_SETTINGS
#
# Root: ${HARNESS:-${H:-}} only (BH-2613). An empty root is rc 1.
# shellcheck shell=bash

UL_POLICY_FILE=""; UL_TOOLS=""; UL_EGRESS=""; UL_ENV_EXTRA=""
UL_WHY=""; UL_HOOK_SETTINGS=""; UL_ENV_ARGS=()

# shellcheck disable=SC2016  # jq program, not shell
_UL_JQ='
  def names: type == "array" and all(.[]; type == "string" and test("\\A[A-Za-z_][A-Za-z0-9_]*\\*?\\z"));
  def roots: type == "array" and all(.[]; type == "string" and test("\\A(/|\\{[A-Z][A-Z0-9_]*\\}(/|\\z))"));
  if length != 1 then error("not one document") else .[0] end
  | if type != "object" then error("not an object") else . end
  | if (keys - ["tools", "egress", "env_extra", "env_reason", "read_roots", "write_roots", "commands"]) != [] then error("unknown key") else . end
  | if (.tools | type == "string" and test("\\A[A-Za-z][A-Za-z0-9_]*(,[A-Za-z][A-Za-z0-9_]*)*\\z")) then . else error("tools") end
  | if (.egress | IN("none", "stage", "required")) then . else error("egress") end
  | if has("env_extra") | not then .env_extra = [] else . end
  | if (.env_extra | names) then . else error("env_extra") end
  | if .env_extra == [] or (.env_reason | type == "string" and test("\\S")) then . else error("env_reason") end
  | if ([.read_roots, .write_roots] | all(.[]; . == null or roots)) then . else error("roots") end
  | if has("commands") | not then .commands = [] else . end
  | if (.commands | type == "array" and all(.[]; type == "string" and length > 0)) then . else error("commands") end
  | if (.commands | any(.[]; . == "*")) and (.commands != ["*"] or .egress == "none") then error("commands *") else . end
  | "\(.tools)\n\(.egress)\n\(.env_extra | join(" "))"'

ul_policy_load() {
  local id="${1:-}" root="${HARNESS:-${H:-}}" f out
  UL_POLICY_FILE=""; UL_TOOLS=""; UL_EGRESS=""; UL_ENV_EXTRA=""
  [ -n "$root" ] && [[ $id =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || return 1
  f="$root/catalog/untrusted-lanes.d/$id.json"
  [ -r "$f" ] && out=$(jq -rs "$_UL_JQ" "$f" 2>/dev/null) || return 1
  UL_POLICY_FILE="$f"
  { IFS= read -r UL_TOOLS; IFS= read -r UL_EGRESS; IFS= read -r UL_ENV_EXTRA; } <<<"$out"
  return 0
}

# _ul_allow — the allow-list, one checked name a line. rc 1 when it is
# unreadable, empty or holds a line that is not a name.
_ul_allow() {
  local root="${HARNESS:-${H:-}}" list
  [ -n "$root" ] || return 1
  list=$(sed -E 's/#.*$//; s/[[:space:]]+$//; s/^[[:space:]]+//; /^$/d' "$root/catalog/untrusted-env-allow.txt" 2>/dev/null) || return 1
  [ -n "$list" ] || return 1
  if grep -qvE '^[A-Za-z_][A-Za-z0-9_]*\*?$' <<<"$list"; then return 1; fi
  printf '%s\n' "$list"
}

# The names come from `env -0`, not from bash: that is what the child would
# inherit, exported functions and names bash cannot hold included.
ul_env_drop() {
  local list kv n p keep seen=0; local -a allow extra=()
  list=$(_ul_allow) || return 1
  mapfile -t allow <<<"$list"
  read -ra extra <<<"${UL_ENV_EXTRA:-}"
  while IFS= read -r -d '' kv; do
    seen=1; n="${kv%%=*}"; keep=""
    case "$n" in ''|*$'\n'*) return 1 ;; esac
    for p in "${allow[@]}" ${extra[@]+"${extra[@]}"}; do
      case "$p" in
        *'*') [[ $n == "${p%'*'}"* ]] && keep=1 ;;
        *)    [ "$n" = "$p" ] && keep=1 ;;
      esac
      [ -z "$keep" ] || break
    done
    [ -n "$keep" ] || printf '%s\n' "$n"
  done < <(env -0)
  [ "$seen" = 1 ]
}

ul_env_args() {
  local wrapped="${1:-0}" names n
  UL_ENV_ARGS=()
  names=$(ul_env_drop) || { echo "untrusted policy: the environment allow-list could not be applied, the session was not started" >&2; return 1; }
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    # These `-u` words run after the egress wrapper, which replaced the box's
    # own proxy values with its own: removing them would cut the session off.
    if [ "$wrapped" != 0 ]; then
      case "$n" in HTTPS_PROXY|HTTP_PROXY|https_proxy|http_proxy|npm_config_https_proxy|npm_config_proxy|NO_PROXY|no_proxy) continue ;; esac
    fi
    UL_ENV_ARGS+=(-u "$n")
  done <<<"$names"
  return 0
}

ul_fence() {
  if ! command -v ui_wrap >/dev/null 2>&1; then
    # shellcheck source=bin/lib/untrusted-input.sh
    [ -r "$(dirname "${BASH_SOURCE[0]}")/untrusted-input.sh" ] && . "$(dirname "${BASH_SOURCE[0]}")/untrusted-input.sh"
  fi
  command -v ui_wrap >/dev/null 2>&1 || return 1
  ui_wrap "${1:-}"
}

# _ul_hook_settings <id> — the --settings file that puts the tool hook in front
# of every tool. `|| exit 2`: only exit 2 is a deny to the CLI, so a python that
# is missing or dies must not read as "allowed". 30 s is the iron-law hook's
# value: the CLI runs the tool when it kills a hook on its timeout.
_ul_hook_settings() {
  local root="${HARNESS:-${H:-}}" d f
  d="$root/state/untrusted-hook-settings"; f="$d/$1.json"
  mkdir -p "$d" 2>/dev/null \
    && jq -n --arg g "$root/bin/untrusted-tool-guard.py" --arg p "$UL_POLICY_FILE" \
      '{hooks: {PreToolUse: [{matcher: "*", hooks: [{type: "command", timeout: 30,
         command: "python3 -I -B \($g | @sh) \($p | @sh) || exit 2"}]}]}}' > "$f.tmp.$$" 2>/dev/null \
    && mv -f "$f.tmp.$$" "$f" 2>/dev/null || { rm -f "$f.tmp.$$" 2>/dev/null; return 1; }
  UL_HOOK_SETTINGS="$f"
}

ul_call_check() {
  local id="${AGENT_CALL_UNTRUSTED:-}" root="${HARNESS:-${H:-}}" nt="${AGENT_CALL_NO_TOOLS:-}" tl="${AGENT_CALL_TOOLS:-}" f
  UL_WHY=""; UL_HOOK_SETTINGS=""
  [[ $id =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]] || { UL_WHY="invalid id"; return 1; }
  ul_policy_load "$id" || { UL_WHY="policy $id is missing, unreadable or malformed (catalog/untrusted-lanes.d/$id.json)"; return 1; }
  if [ "$UL_TOOLS" = none ]; then
    [ "${nt:-1}" = 1 ] && [ -z "$tl" ] || { UL_WHY="policy $id allows no tools and the caller's AGENT_CALL_NO_TOOLS or AGENT_CALL_TOOLS disagrees"; return 1; }
  else
    [ "$nt" != 1 ] && [ "${tl:-$UL_TOOLS}" = "$UL_TOOLS" ] \
      || { UL_WHY="policy $id allows $UL_TOOLS and the caller's AGENT_CALL_NO_TOOLS or AGENT_CALL_TOOLS disagrees"; return 1; }
  fi
  _ul_allow >/dev/null || { UL_WHY="policy $id: catalog/untrusted-env-allow.txt is missing or malformed"; return 1; }
  [ "$UL_TOOLS" != none ] || return 0
  command -v python3 >/dev/null 2>&1 || { UL_WHY="policy $id allows tools and python3, which runs the tool hook, is missing"; return 1; }
  for f in untrusted-tool-guard.py lib/ul-guard/commands.py lib/ul-guard/paths.py; do
    [ -r "$root/bin/$f" ] || { UL_WHY="policy $id allows tools and the hook file bin/$f is missing"; return 1; }
  done
  _ul_hook_settings "$id" || { UL_WHY="policy $id: the hook settings file could not be written"; return 1; }
}
