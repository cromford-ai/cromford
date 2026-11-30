# shellcheck shell=bash
# bin/lib/stage-rules.sh — which rules file an agent session uses: the full
# ~/.claude/CLAUDE.md, or the stage render of bin/render-rules.sh --stage
# (BH-9048 slice C1, BH-10908; docs/STAGE-RULES.md). Sourced by
# bin/agent-call.sh. No side effect at source time beyond defining functions.
#
#   sr_resolve <stage> <project>
#       Always rc 0. Sets:
#         SR_KIND    full | stage
#         SR_FILE    the file to use (full: $HOME/.claude/CLAUDE.md)
#         SR_REASON  why full (empty for stage)
#         SR_ON      1 when the project's knob row is exactly `1`, else 0
#         SR_HASH    the cache key of the stage file (empty for full)
#       Call it in this shell, not in $(...).
#   sr_exclude_settings <path>...
#       Writes $root/state/stage-rules/exclude-<cksum>.json =
#       {"claudeMdExcludes":[<paths>]} (tmp + mv) and prints its path. rc 1 and
#       no output when it cannot write the file.
#
# THE KNOBS (settings rows, read from the box settings cache):
#   rules.stage_render.<project>.enabled  exactly `1` (one trailing newline
#                                         allowed) turns the switch on. No row,
#                                         or any other value, is off.
#   rules.stage_render.stages             the stages that may use a stage render,
#                                         words split by spaces or commas. No
#                                         row: SR_STAGES_FALLBACK.
#
# A MISS IS THE FULL FILE, never an error. Reasons, in check order:
#   no-settings (no cache, or not a JSON object with .values), no-row, off,
#   stage-not-listed, fleet-canon (state/prompts/_fleet/rules.md is the box
#   canon, so the local topics may not match it), render-failed (no renderer,
#   an old renderer with no --stage, any other render error),
#   not-a-render-stage (renderer: unknown stage), render-empty, too-large,
#   cache-write-failed.
#
# THE CACHE: $root/state/stage-rules/<stage>-<hash16>.md. The hash covers
# rules/topics/*.md (C order), bin/render-rules.sh, bin/lib/render-fragments.sh
# and the box CLAUDE.local.md, names and bytes. A hit runs no renderer. A write
# deletes the other <stage>-<hash16>.md of the same stage, so the directory
# holds at most one file per stage. The file is the stage render plus the box
# CLAUDE.local.md tail, the same tail bin/sync-agent-rules.sh apply puts on the
# full file.
#
# Root: ${HARNESS:-${H:-}} and nothing else (D43). An empty root is a miss.

_SR_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
# THE DOCUMENTED FALLBACK of the settings row rules.stage_render.stages: the
# stages the C2 replay measures. The row is the knob.
SR_STAGES_FALLBACK="plan review"
# A PLATFORM LIMIT, not a business knob: the stage text rides one argv element
# (claude --append-system-prompt), and Linux refuses an element over
# MAX_ARG_STRLEN (131072 bytes). 4096 bytes stay free for the iron laws and the
# caller append that share the element.
SR_MAX_BYTES=$((131072 - 4096))
SR_KIND=full; SR_FILE=""; SR_REASON=""; SR_ON=0; SR_HASH=""

_sr_root() { printf '%s' "${HARNESS:-${H:-}}"; }
_sr_local() { printf '%s' "${RULES_CLAUDE_DIR:-${HOME:-}/.claude}/CLAUDE.local.md"; }
_sr_miss() { SR_KIND=full; SR_FILE="${HOME:-}/.claude/CLAUDE.md"; SR_REASON="$1"; SR_HASH=""; return 0; }

# _sr_hash <root> — the cache key, 16 hex characters.
_sr_hash() {
  local root="$1" f lf LC_ALL=C
  lf=$(_sr_local)
  {
    for f in "$root"/rules/topics/*.md; do
      [ -f "$f" ] || continue
      printf '== %s\n' "${f##*/}"; cat "$f"
    done
    printf '== render-rules.sh\n'; cat "$root/bin/render-rules.sh" 2>/dev/null
    printf '== render-fragments.sh\n'; cat "$root/bin/lib/render-fragments.sh" 2>/dev/null
    printf '== CLAUDE.local.md\n'; [ -f "$lf" ] && cat "$lf"
  } | LC_ALL=C sha256sum | cut -c1-16
}

sr_resolve() {
  local stage="${1:-}" project="${2:-}" root f v w listed=0 words=() dir hash out tmpr tmpc err rc lf g rest
  SR_ON=0
  _sr_miss ""
  root=$(_sr_root)
  [ -n "$root" ] || { _sr_miss no-settings; return 0; }
  if ! command -v _lg_settings_file >/dev/null 2>&1 && [ -r "$_SR_LIB/lane-gate.sh" ]; then
    # shellcheck source=bin/lib/lane-gate.sh
    . "$_SR_LIB/lane-gate.sh" 2>/dev/null || true
  fi
  command -v _lg_settings_refresh >/dev/null 2>&1 && { _lg_settings_refresh >/dev/null 2>&1 || true; }
  if command -v _lg_settings_file >/dev/null 2>&1; then f=$(_lg_settings_file)
  else f="$root/state/settings-cache.json"; fi
  { [ -n "$f" ] && [ -e "$f" ] && jq -e '.values|type=="object"' "$f" >/dev/null 2>&1; } \
    || { _sr_miss no-settings; return 0; }
  jq -e --arg k "rules.stage_render.$project.enabled" '.values|has($k)' "$f" >/dev/null 2>&1 \
    || { _sr_miss no-row; return 0; }
  # $(...) drops trailing newlines; the sentinel keeps them, so only ONE is allowed.
  v=$(jq -j --arg k "rules.stage_render.$project.enabled" '.values[$k]|if type=="string" then . else tojson end' "$f" 2>/dev/null; printf x)
  v="${v%x}"; v="${v%$'\n'}"
  [ "$v" = 1 ] || { _sr_miss off; return 0; }
  SR_ON=1
  if jq -e '.values|has("rules.stage_render.stages")' "$f" >/dev/null 2>&1; then
    v=$(jq -r '.values["rules.stage_render.stages"]|if type=="string" then . else tojson end' "$f" 2>/dev/null) || v=""
  else
    v="$SR_STAGES_FALLBACK"
  fi
  # read -a, never a bare $v: a `*` in the row must not glob against the CWD.
  read -ra words <<< "$(printf '%s' "$v" | tr ',\t\r\n' '    ')"
  for w in ${words[@]+"${words[@]}"}; do [ "$w" = "$stage" ] && listed=1; done
  [ -n "$stage" ] && [ "$listed" = 1 ] || { _sr_miss stage-not-listed; return 0; }
  if [ -r "$_SR_LIB/rules-canon.sh" ]; then
    # shellcheck source=bin/lib/rules-canon.sh
    . "$_SR_LIB/rules-canon.sh" 2>/dev/null || true
  fi
  if command -v rules_canon_source >/dev/null 2>&1 && [ "$(rules_canon_source "$root" "$root")" = fleet ]; then
    _sr_miss fleet-canon; return 0
  fi
  hash=$(_sr_hash "$root")
  [ "${#hash}" = 16 ] || { _sr_miss render-failed; return 0; }
  dir="$root/state/stage-rules"
  out="$dir/$stage-$hash.md"
  if [ -f "$out" ] && [ -s "$out" ] && [ "$(wc -c < "$out")" -le "$SR_MAX_BYTES" ]; then
    SR_KIND=stage; SR_FILE="$out"; SR_REASON=""; SR_HASH="$hash"; return 0
  fi
  [ -x "$root/bin/render-rules.sh" ] || { _sr_miss render-failed; return 0; }
  tmpr=$(mktemp "${TMPDIR:-/tmp}/stage-rules.XXXXXX") || { _sr_miss render-failed; return 0; }
  err=$("$root/bin/render-rules.sh" --root "$root" --stage "$stage" 2>&1 >"$tmpr"); rc=$?
  if [ "$rc" != 0 ]; then
    rm -f "$tmpr"
    case "$rc:$err" in
      2:*"unknown stage"*) _sr_miss not-a-render-stage ;;
      *) _sr_miss render-failed ;;
    esac
    return 0
  fi
  [ -s "$tmpr" ] || { rm -f "$tmpr"; _sr_miss render-empty; return 0; }
  lf=$(_sr_local)
  if [ -f "$lf" ]; then
    { printf '\n\n<!-- box-specific, from %s -->\n\n' "$lf"; cat "$lf"; } >> "$tmpr"
  fi
  [ "$(wc -c < "$tmpr")" -le "$SR_MAX_BYTES" ] || { rm -f "$tmpr"; _sr_miss too-large; return 0; }
  tmpc="$out.tmp.$$"
  if ! { mkdir -p "$dir" 2>/dev/null && cp "$tmpr" "$tmpc" 2>/dev/null && mv -f "$tmpc" "$out" 2>/dev/null; }; then
    rm -f "$tmpr" "$tmpc" 2>/dev/null
    _sr_miss cache-write-failed; return 0
  fi
  rm -f "$tmpr"
  # Prune: the other hashes of THIS stage only. `lead-review-<hash>.md` is not
  # a file of stage `lead`: the rest of the name must be exactly <hash16>.md.
  for g in "$dir/$stage-"*.md; do
    [ -f "$g" ] && [ "$g" != "$out" ] || continue
    rest="${g#"$dir/$stage-"}"
    [[ "$rest" =~ ^[0-9a-f]{16}\.md$ ]] && rm -f "$g"
  done
  SR_KIND=stage; SR_FILE="$out"; SR_REASON=""; SR_HASH="$hash"
  return 0
}

sr_exclude_settings() {
  local root dir ck x
  root=$(_sr_root)
  [ -n "$root" ] && [ "$#" -gt 0 ] || return 1
  dir="$root/state/stage-rules"
  ck=$(printf '%s\n' "$@" | cksum | cut -d' ' -f1)
  x="$dir/exclude-$ck.json"
  mkdir -p "$dir" 2>/dev/null || return 1
  # -T: a directory at the path is a failure, never a move into it.
  if jq -n '{claudeMdExcludes: $ARGS.positional}' --args "$@" > "$x.tmp.$$" 2>/dev/null \
     && mv -fT "$x.tmp.$$" "$x" 2>/dev/null; then
    printf '%s' "$x"; return 0
  fi
  rm -f "$x.tmp.$$" 2>/dev/null
  return 1
}
