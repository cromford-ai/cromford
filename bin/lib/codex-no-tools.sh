#!/bin/bash
# shellcheck shell=bash
# bin/lib/codex-no-tools.sh — BH-11928: a codex CLI session with no tool at all, and the
# proof of it before each call. Sourced by bin/agent-call.sh for AGENT_CALL_NO_TOOLS=1
# with AGENT_CALL_NO_TOOLS_CODEX=1 on the runners codex, openrouter and fireworks.
#
# The CLI has no "no tools" flag. The features alone are not enough: the model catalog
# decides too, and codex 0.180.0 with every feature off still offers `exec`. So the call
# gets a catalog of one model with each tool field off. A later CLI can add a tool that
# this file does not know, so cnt_probe asks the installed CLI each time. There is no
# cache: a CLI update counts at the next call.
#
#   cnt_begin <model>
#       Makes the scratch directory CNT_DIR, then cnt_args and cnt_probe. rc 1 with
#       CNT_WHY, and nothing left on disk, when one of them fails. No paid call.
#   cnt_args <model> <dir>
#       Writes <dir>/catalog.json and makes the empty directory <dir>/cwd. Fills the
#       array CNT_ARGS with the arguments of `codex exec` (no model, no provider, no
#       output file). A model that the CLI does not know gets the CLI's first entry with
#       its name replaced. rc 1 with CNT_WHY when the catalog cannot be read.
#   cnt_probe <model> <dir>
#       rc 0 only when the installed codex, with CNT_ARGS, sent a request that offers no
#       tool (bin/lib/codex-no-tools-probe.mjs, on loopback, with a cleared environment
#       and an empty login). Else rc 1 with CNT_WHY. AGENT_CALL_NO_TOOLS_PROBE_S is its
#       time limit in seconds; the caller reads it from the settings row
#       review.specialists.no_tools_probe_s, and 30 is the code fallback of that row.
#   cnt_end
#       Removes CNT_DIR. Safe to call twice.

CNT_ARGS=(); CNT_DIR=""; CNT_WHY=""
_CNT_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
_CNT_FEATURES="shell_tool unified_exec apps plugins hooks multi_agent multi_agent_v2 goals image_generation view_image tool_suggest sleep_tool skill_mcp_dependency_install browser_use computer_use memories"

cnt_args() {
  local model="$1" d="$2" f
  CNT_ARGS=(); CNT_WHY=""
  # The path goes into a TOML string.
  [[ "$d" =~ ^/[A-Za-z0-9._/-]+$ ]] || { CNT_WHY="the scratch directory has an odd name"; return 1; }
  mkdir -p "$d/cwd" "$d/home" || { CNT_WHY="no scratch directory"; return 1; }
  if ! env -i PATH="$PATH" HOME="$d/home" CODEX_HOME="$d/home" codex debug models < /dev/null 2>/dev/null | jq -e --arg m "$model" '
      (first(.models[] | select(.slug == $m)) // (.models[0] | .slug = $m))
      | .shell_type = "disabled" | .apply_patch_tool_type = null | .experimental_supported_tools = []
      | .supports_search_tool = false | .use_responses_lite = false | .tool_mode = "direct" | .multi_agent_version = "disabled"
      | {models: [.]}' > "$d/catalog.json" 2>/dev/null; then
    CNT_WHY="the model catalog of codex could not be read"; return 1
  fi
  CNT_ARGS=(--ignore-user-config --ignore-rules --skip-git-repo-check -s read-only --no-subagents -C "$d/cwd"
    -c "model_catalog_json=\"$d/catalog.json\"" -c 'web_search="disabled"'
    -c 'tools.experimental_request_user_input={enabled=false}')
  for f in $_CNT_FEATURES; do CNT_ARGS+=(-c "features.$f=false"); done
}

cnt_probe() {
  local model="$1" d="$2" s="${AGENT_CALL_NO_TOOLS_PROBE_S:-}" out
  # Row review.specialists.no_tools_probe_s; 30 is its code fallback.
  [[ "$s" =~ ^[1-9][0-9]{0,3}$ ]] || s=30
  CNT_WHY=""
  [ "${#CNT_ARGS[@]}" -gt 0 ] || { CNT_WHY="no arguments to probe"; return 1; }
  out=$(env -i PATH="$PATH" HOME="$d/home" CODEX_HOME="$d/home" node "$_CNT_LIB/codex-no-tools-probe.mjs" "$s" "$model" "${CNT_ARGS[@]}" 2>/dev/null) && return 0
  CNT_WHY="${out:-the probe did not run}"
  return 1
}

cnt_begin() {
  cnt_end
  CNT_DIR=$(mktemp -d "${TMPDIR:-/tmp}/codex-no-tools.XXXXXX" 2>/dev/null) && CNT_DIR=$(cd "$CNT_DIR" && pwd -P) \
    || { CNT_DIR=""; CNT_WHY="no scratch directory"; return 1; }
  cnt_args "$1" "$CNT_DIR" && cnt_probe "$1" "$CNT_DIR" && return 0
  cnt_end
  return 1
}

cnt_end() { [ -z "$CNT_DIR" ] || rm -rf "$CNT_DIR"; CNT_DIR=""; }
