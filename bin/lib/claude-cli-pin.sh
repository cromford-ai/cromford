#!/bin/bash
# shellcheck shell=bash
# bin/lib/claude-cli-pin.sh — the fleet's pinned Claude Code CLI version and the
# canary box that tries each new release first. Sourced, never run.
#
# Readers: bin/cli-update.sh (every box, 05:17), bin/fly-image-build.sh (the
# pool image bake), bin/bootstrap-machine.sh, bin/claude-cli-smoke.sh (the
# canary smoke) and bin/claude-cli-pin.sh (hub: watch, promote, drift).
# The caller loads the jobs client first (setting_get, setting_set, _jobs_req,
# _jobs_req_file). Without it every knob read is "unknown" (rc 1 inside).
#
#   ccp_enabled              rc 0 pin on, rc 1 pin off, rc 2 pin state unknown
#   ccp_pinned_version       the pinned version (row, else the fallback + WARN);
#                            rc 1 and nothing when the read failed (outage)
#   ccp_canary_box           the canary box name (row, else the fallback)
#   ccp_canary_version       the canary version, or empty (no row / unparseable)
#   ccp_knob_int <key> <fb>  a positive integer knob, else the fallback
#   ccp_box_id <name>        the name with one leading $HARNESS_BOX_PREFIX removed
#   ccp_is_canary <box> [canary-box]   rc 0 when <box> is the canary box
#   ccp_target_version <box> the version <box> must run under the pin (rc 1, nothing: outage)
#   ccp_target_for <box> <pinned> <canary-version> <canary-box> [canary-red]  (no reads)
#   ccp_canary_red <box> <version>  "1"/"0" from the smoke rows; rc 1 on a failed read
#   ccp_smoke_post <file>    POST /api/claude-cli/smoke with {rows:[...]}
#   ccp_smoke_list <box> <version> <limit>  GET /api/claude-cli/smoke rows
#   ccp_effective_rows <rows> the rows from the newest complete forced run on
#   ccp_red_step <rows>      "<step> in run <id>" of the first red model step
#   ccp_autoupdater_state    "on" (pin on, or unknown with a cached on) or "off"
#   ccp_autoupdater_apply <on|off> <dir>  the DISABLE_AUTOUPDATER drop-in file
#
# KNOB OUTAGE (A9). "Unknown" is not "off": a worker outage on the day the pin
# is on must not send a box to `latest` (the 2.1.317 path). But a box that has
# never seen the pin on must keep today's behaviour through an outage too. So
# every successful read of claude_cli.pin.enabled is written to the box-local
# cache state/claude-cli-pin/pin-enabled, and an outage answers from it:
# cached 1 -> rc 2 (unknown, the caller holds); cached 0 or no cache -> rc 1.

_CCP_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/lib/cli-version.sh
. "$_CCP_LIB_DIR/cli-version.sh"
# shellcheck source=bin/lib/hub-box.sh
[ -r "$_CCP_LIB_DIR/hub-box.sh" ] && . "$_CCP_LIB_DIR/hub-box.sh"
# HARNESS_BOX_PREFIX comes from bin/lib/deployment.sh (BH-4080), never a literal.
# shellcheck source=bin/lib/deployment.sh
. "${HARNESS_DEPLOYMENT_FILE-$_CCP_LIB_DIR/deployment.sh}" 2>/dev/null || : "${HARNESS_BOX_PREFIX:=box-}"

# Code fallbacks. Each is used only when its settings row is absent or not
# usable, and each equals the seed in
# worker/jobs/schema.d/202611241159-bh-9911-claude-cli-smoke.sql.
CCP_PINNED_FALLBACK=2.1.330              # fallback of settings row claude_cli.pinned_version
CCP_CANARY_BOX_FALLBACK="${HARNESS_BOX_PREFIX}small"  # fallback of settings row claude_cli.canary_box
CCP_SOAK_H_FALLBACK=24                   # fallback of settings row claude_cli.canary_soak_h
CCP_SMOKE_INTERVAL_H_FALLBACK=6          # fallback of settings row claude_cli.smoke_interval_h
CCP_LATE_STDIN_S_FALLBACK=5              # fallback of settings row claude_cli.smoke_late_stdin_s
CCP_STEP_TIMEOUT_S_FALLBACK=120          # fallback of settings row claude_cli.smoke_step_timeout_s
CCP_FAIL_CLASS_WINDOW_H_FALLBACK=168     # fallback of settings row claude_cli.fail_class_window_h
CCP_WATCH_TIMEOUT_S_FALLBACK=60          # fallback of settings row claude_cli.watch_timeout_s
CCP_DRIFT_MAX_AGE_H_FALLBACK=48          # fallback of settings row claude_cli.drift_max_age_h
CCP_SMOKE_LIST_LIMIT_FALLBACK=200        # fallback of settings row claude_cli.smoke_list_limit
# These five equal the seed in schema.d/202611241200-bh-9911-claude-cli-smoke-caps.sql.
CCP_STEP_GRACE_S_FALLBACK=30             # fallback of settings row claude_cli.smoke_step_grace_s
CCP_STEP_KILL_AFTER_S_FALLBACK=10        # fallback of settings row claude_cli.smoke_step_kill_after_s
CCP_WATCH_KILL_AFTER_S_FALLBACK=10       # fallback of settings row claude_cli.watch_kill_after_s
CCP_SMOKE_DETAIL_MAX_FALLBACK=500        # fallback of settings row claude_cli.smoke_detail_max (the worker's DETAIL_MAX reads the same row)
CCP_SMOKE_EXCERPT_MAX_FALLBACK=200       # fallback of settings row claude_cli.smoke_excerpt_max

# The five smoke steps that call a model. A red one blocks promotion and
# raises the RED alert. fail_classes is the sixth step and spends nothing.
CCP_MODEL_STEPS="stdin late_stdin tool_call haiku lane_tick"

_ccp_root() { printf '%s' "${HARNESS:-${H:-}}"; }

# _ccp_get <key> -> setting_get's contract (rc 0 value, 2 no row, 1 outage);
# rc 1 when no jobs client is loaded.
_ccp_get() {
  declare -F setting_get >/dev/null 2>&1 || return 1
  setting_get "$1" 2>/dev/null
}

_ccp_cache_write() { # _ccp_cache_write <0|1>
  local r d
  r=$(_ccp_root); [ -n "$r" ] || return 0
  d="$r/state/claude-cli-pin"
  mkdir -p "$d" 2>/dev/null || return 0
  printf '%s\n' "$1" > "$d/pin-enabled.tmp" 2>/dev/null && mv -f "$d/pin-enabled.tmp" "$d/pin-enabled" 2>/dev/null
  return 0
}

ccp_enabled() {
  local v rc r c
  v=$(_ccp_get claude_cli.pin.enabled); rc=$?
  case "$rc" in
    0) if [ "$v" = 1 ]; then _ccp_cache_write 1; return 0; fi
       [ "$v" = 0 ] || echo "WARN: claude_cli.pin.enabled row \"$v\" is not 0 or 1; the pin is off" >&2
       _ccp_cache_write 0; return 1 ;;
    2) _ccp_cache_write 0; return 1 ;;
  esac
  r=$(_ccp_root)
  c=$(cat "$r/state/claude-cli-pin/pin-enabled" 2>/dev/null)
  [ -n "$r" ] && [ "$c" = 1 ] && return 2
  return 1
}

# _ccp_strict <text> -> the x.y.z version when the text parses to one.
_ccp_strict() {
  local v
  v=$(cli_version_parse "${1:-}")
  [[ $v =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  printf '%s' "$v"
}

# ccp_pinned_version (BH-9977 item 4): rc 0 and the version, or rc 1 and
# nothing when the row read failed (a worker outage or no jobs client): with
# the pin on, a box must hold its install, not take the fallback. No row (rc 2)
# and a row that is not a version keep the documented fallback + WARN.
ccp_pinned_version() {
  local raw v rc
  raw=$(_ccp_get claude_cli.pinned_version); rc=$?
  if [ "$rc" = 1 ]; then
    echo "WARN: claude_cli.pinned_version not readable (worker outage or no jobs client); no pinned version" >&2
    return 1
  fi
  [ "$rc" = 0 ] || raw=""
  if [ -n "$raw" ] && v=$(_ccp_strict "$raw"); then printf '%s\n' "$v"; return 0; fi
  if [ -n "$raw" ]; then
    echo "WARN: claude_cli.pinned_version row \"$raw\" is not a version; using the fallback $CCP_PINNED_FALLBACK" >&2
  else
    echo "WARN: claude_cli.pinned_version has no row; using the fallback $CCP_PINNED_FALLBACK" >&2
  fi
  printf '%s\n' "$CCP_PINNED_FALLBACK"
}

ccp_canary_box() {
  local v
  v=$(_ccp_get claude_cli.canary_box) || v=""
  v=$(printf '%s' "$v" | tr -dc 'A-Za-z0-9._-')
  printf '%s\n' "${v:-$CCP_CANARY_BOX_FALLBACK}"
}

ccp_canary_version() {
  local raw v
  raw=$(_ccp_get claude_cli.canary_version) || raw=""
  [ -n "$raw" ] || return 0
  v=$(_ccp_strict "$raw") || { echo "WARN: claude_cli.canary_version row \"$raw\" is not a version; no canary" >&2; return 0; }
  printf '%s\n' "$v"
}

ccp_knob_int() { # ccp_knob_int <key> <fallback>
  local v
  v=$(_ccp_get "$1") || v=""
  if [[ $v =~ ^[0-9]+$ ]] && [ "$v" -gt 0 ]; then printf '%s\n' "$v"; return 0; fi
  [ -n "$v" ] && echo "WARN: $1 row \"$v\" is not a positive integer; using $2" >&2
  printf '%s\n' "$2"
}

ccp_box_id() { local n="${1:-}"; printf '%s' "${n#"$HARNESS_BOX_PREFIX"}"; }

# ccp_is_canary <box> [canary-box]. The two names match after one leading
# $HARNESS_BOX_PREFIX (box- by default) is removed from each (box
# ids are short: small, hub; the row may hold the host name
# box-small). The hub is never the
# canary: it runs the orchestrator, where 2.1.317 broke.
ccp_is_canary() {
  local box="${1:-}" cb="${2:-}" b c
  [ -n "$cb" ] || cb=$(ccp_canary_box)
  b=$(ccp_box_id "$box"); c=$(ccp_box_id "$cb")
  [ -n "$b" ] && [ -n "$c" ] || return 1
  [ "$b" = hub ] && return 1
  if declare -F is_hub_box >/dev/null 2>&1; then
    is_hub_box "$box" && return 1
    is_hub_box "$b" && return 1
  fi
  [ "$b" = "$c" ]
}

# ccp_target_for <box> <pinned> <canary-version> <canary-box> [canary-red]
# No reads. canary-red 1 (BH-9977 item 5): the canary version has a red row,
# so the canary box goes back to the pin. A missing 5th argument is 0, so the
# 4-argument call gives the same answer as before.
ccp_target_for() {
  if [ -n "${3:-}" ] && [ "${5:-0}" != 1 ] && ccp_is_canary "$1" "$4"; then printf '%s\n' "$3"; else printf '%s\n' "$2"; fi
}

# ccp_canary_red <box> <version> -> "1" when the smoke rows of <version> on
# <box> have a red model step (ccp_red_step), else "0". rc 1 and nothing when
# the rows are not readable: the caller decides what a failed read means.
ccp_canary_red() {
  local lim rows red
  lim=$(ccp_knob_int claude_cli.smoke_list_limit "$CCP_SMOKE_LIST_LIMIT_FALLBACK")
  rows=$(ccp_smoke_list "$(ccp_box_id "${1:-}")" "${2:-}" "$lim") || return 1
  red=$(ccp_red_step "$rows") || return 1
  if [ -n "$red" ]; then printf '1\n'; else printf '0\n'; fi
}

# ccp_target_version <box>: nothing and rc 1 when the pinned read failed
# (BH-9977 item 4). Only on the canary box with a canary version set, it reads
# the canary's smoke rows: red -> the pin (item 5). A failed row read keeps
# the canary (today's target).
ccp_target_version() {
  local p c cb red=0
  p=$(ccp_pinned_version 2>/dev/null) || return 1
  c=$(ccp_canary_version 2>/dev/null)
  cb=$(ccp_canary_box)
  if [ -n "$c" ] && ccp_is_canary "${1:-}" "$cb"; then
    red=$(ccp_canary_red "${1:-}" "$c" 2>/dev/null) \
      || { red=0; echo "WARN: smoke rows for $c on $(ccp_box_id "${1:-}") not readable; the canary target stays $c" >&2; }
  fi
  ccp_target_for "${1:-}" "$p" "$c" "$cb" "$red"
}

# ccp_effective_rows <rows-json> -> the rows that still count (BH-9977).
# A forced run is a run_id that ends in "-force" (bin/claude-cli-smoke.sh
# --force). It is complete when it holds all five CCP_MODEL_STEPS. The newest
# complete forced run (by its first row's .at) cuts the history: only rows
# with .at at or after its first row are kept. No complete forced run -> all
# rows. An incomplete forced run (a void step ended it) never cuts, so it can
# not clear a red. rc 1 on rows that are not a JSON array.
ccp_effective_rows() {
  jq -ce --arg s "$CCP_MODEL_STEPS" '
    select(type == "array")
    | ($s | split(" ")) as $need
    | ([.[] | select((.run_id // "" | tostring | test("-force$")) and (.at | type == "string"))]
       | group_by(.run_id)
       | map(select([.[].step] | unique | contains($need)) | (map(.at) | min))
       | max) as $cut
    | if $cut == null then . else [.[] | select((.at | type == "string") and .at >= $cut)] end' <<<"${1:-}" 2>/dev/null
}

# ccp_red_step <rows-json> -> "<step> in run <run_id>" for the first model
# step with ok != 1 among ccp_effective_rows, in input order; nothing when no
# step is red. ok counts only as the number 1. rc 1 on unparseable rows: a
# caller never reads "not red" from bad input. Used by promote, watch, the
# canary target, drift and the smoke.
ccp_red_step() {
  local eff
  eff=$(ccp_effective_rows "${1:-}") || return 1
  jq -r --arg s "$CCP_MODEL_STEPS" '[.[] | select((.step as $x | ($s | split(" ") | index($x))) and .ok != 1)] | .[0] | select(. != null) | "\(.step) in run \(.run_id)"' <<<"$eff"
}

# ccp_smoke_post <file> -> rc 0 when the worker took the rows.
ccp_smoke_post() {
  declare -F _jobs_req_file >/dev/null 2>&1 || return 1
  _jobs_req_file POST /api/claude-cli/smoke "$1" >/dev/null
}

# ccp_smoke_list <box> <version> <limit> -> the rows JSON array, newest first.
# rc 1 on any failed read: a caller never reads "no rows" from an outage.
ccp_smoke_list() {
  local resp rows
  declare -F _jobs_req >/dev/null 2>&1 || return 1
  [[ ${1:-} =~ ^[A-Za-z0-9._-]+$ ]] && [[ ${2:-} =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] && [[ ${3:-} =~ ^[0-9]+$ ]] || return 1
  resp=$(_jobs_req GET "/api/claude-cli/smoke?box=$1&version=$2&limit=$3") || return 1
  rows=$(printf '%s' "$resp" | jq -c '.rows | select(type == "array")' 2>/dev/null) || return 1
  [ -n "$rows" ] || return 1
  printf '%s\n' "$rows"
}

# --- the auto-updater while the pin is on (BH-9977 item 2) --------------------
# A Claude Code managed-settings drop-in file turns the background auto-updater
# off (DISABLE_AUTOUPDATER=1 in its env block). It is not ~/.claude/settings.json,
# so that file stays byte-equal to rules/settings.json (bin/rules-drift-check.sh).
# `claude install <v>` checks only DISABLE_UPDATES, so cli-update still moves a
# box to its pin. Writers: bin/update-runners.sh, bin/bootstrap-machine.sh and
# the fly/Dockerfile `claude-autoupdater` block (the same bytes).
CCP_AUTOUPDATER_FILE=50-harness-cli-pin.json
CCP_AUTOUPDATER_BODY='{"env":{"DISABLE_AUTOUPDATER":"1"}}'

# ccp_autoupdater_state -> "on" when the pin is on or unknown with a cached on
# (ccp_enabled rc 0 or 2: keep the box frozen), else "off".
ccp_autoupdater_state() {
  local rc=0
  ccp_enabled 2>/dev/null || rc=$?
  case "$rc" in 0|2) echo on ;; *) echo off ;; esac
}

# ccp_autoupdater_apply <on|off> <dir> -> prints added, removed or unchanged.
# on writes <dir>/50-harness-cli-pin.json (temp file + mv, mode 0644) only when
# its bytes differ; off removes it. rc 1 on a failure, and the old state stays.
ccp_autoupdater_apply() {
  local mode="${1:-}" dir="${2:-}" f tmp
  [ -n "$dir" ] || return 1
  f="$dir/$CCP_AUTOUPDATER_FILE"
  case "$mode" in
    on)
      if printf '%s\n' "$CCP_AUTOUPDATER_BODY" | cmp -s - "$f" 2>/dev/null; then echo unchanged; return 0; fi
      mkdir -p "$dir" 2>/dev/null || return 1
      tmp=$(mktemp "$dir/.$CCP_AUTOUPDATER_FILE.XXXXXX" 2>/dev/null) || return 1
      if printf '%s\n' "$CCP_AUTOUPDATER_BODY" > "$tmp" && chmod 644 "$tmp" && mv -f "$tmp" "$f"; then
        echo added; return 0
      fi
      rm -f "$tmp"; return 1 ;;
    off)
      [ -e "$f" ] || { echo unchanged; return 0; }
      rm -f "$f" 2>/dev/null && [ ! -e "$f" ] || return 1
      echo removed ;;
    *) return 1 ;;
  esac
}
