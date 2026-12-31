# shellcheck shell=bash
# tests/lib/lane-run-registry.sh — BH-11964: the lane-run command registry of a
# scratch machine root. bin/lane-run-worker.sh starts only a command that
# <root>/catalog/lane-run-commands.d/<lane>.json names, and
# scratch_install_closure copies bin/ only, so a suite that runs a row through
# the real worker gives its root the entries here. Sourced, never executed.
#
#   lrcf_real <root>                       the committed registry folder
#   lrcf_add <root> <lane> <cmd> [ERE...]  one entry (over an existing one);
#                                          LRCF_OPTIONAL=<n> adds `optional`
#
# Both print one line and return 1 when they cannot write.

lrcf_real() {
  local src
  src="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/catalog/lane-run-commands.d"
  { mkdir -p "$1/catalog" && cp -r "$src" "$1/catalog/"; } \
    || { echo "setup: could not copy the lane-run command registry to $1"; return 1; }
}

lrcf_add() {
  local d="$1/catalog/lane-run-commands.d" lane="$2" cmd="$3"
  shift 3
  { mkdir -p "$d" && jq -n --arg l "$lane" --arg c "$cmd" --argjson o "${LRCF_OPTIONAL:-0}" \
      '{lane: $l, command: $c, args: $ARGS.positional} + (if $o == 0 then {} else {optional: $o} end)' \
      --args -- "$@" > "$d/$lane.json"; } \
    || { echo "setup: could not write the registry entry of $lane"; return 1; }
}
