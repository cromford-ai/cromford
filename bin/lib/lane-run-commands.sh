# shellcheck shell=bash
# bin/lib/lane-run-commands.sh — BH-11964: the commands a lane run may start.
#
# A lane_runs row carries its own argv, and any holder of the jobs bearer can
# insert a row. bin/lane-run-worker.sh runs a row only when this lib accepts it.
#
# THE REGISTRY: $H/catalog/lane-run-commands.d/<lane>.json, one file per lane:
#   {"lane": "<lane>", "command": "bin/<script>", "args": ["<ERE>", ...],
#    "optional": <n>}
# args has one ERE per argument after the command. The project name that
# bin/project-lane-run.sh appends is not in the row and not in args. optional
# (default 0) is how many trailing arguments a row may leave out.
#
#   lrcmd_check <lane> <args[0]> [args...]
#     rc 0: LRCMD_CMD is the registry's command. rc 1: LRCMD_CMD is empty and
#     LRCMD_WHY is one word, which never holds text of the row:
#       no-entry   no file for the lane, or not a path-safe lane name
#       bad-entry  the file is not a valid entry, or its command is
#                  project-lane-run.sh (it runs any command it is given)
#       command    args[0] is missing or is not the entry's command
#       arg-count  too few or too many arguments
#       arg-<n>    argument n is not a whole-value match of its ERE
#
# The root is ${HARNESS:-${H:-}}; an empty root is no-entry. There is no switch
# that turns the check off. Defines functions only. Nothing runs on source.
# Contract: docs/notes/2026-12-30-BH-11964-lane-run-command-registry.md.

# _lrcmd_whole <value> <ere> — rc 0 when the ERE matches the whole value. The
# match is compared with the value, not anchored with ^ and $: an ERE such as
# `a)|(b` could close a group that an anchor needs. An ERE that does not
# compile is rc 2, so it refuses.
_lrcmd_whole() {
  local LC_ALL=C
  [[ $1 =~ $2 ]] && [ "${BASH_REMATCH[0]}" = "$1" ]
}

lrcmd_check() {
  local lane="${1:-}" root="${HARNESS:-${H:-}}" f cmd opt nargs i
  local -a e=()
  LRCMD_CMD=""; LRCMD_WHY=no-entry
  # The rule of pl_name_ok (bin/lib/project-lanes.sh).
  case "$lane" in ''|.*|*[!A-Za-z0-9._-]*) return 1 ;; esac
  [ -n "$root" ] || return 1
  f="$root/catalog/lane-run-commands.d/$lane.json"
  [ -f "$f" ] || return 1
  shift

  LRCMD_WHY=bad-entry
  # command, optional, then one ERE per argument. A file that is not one valid
  # entry prints nothing.
  mapfile -d '' -t e < <(jq -sj --arg l "$lane" '
    select(length == 1) | .[0]
    | select(type == "object" and (keys - ["args", "command", "lane", "optional"]) == [])
    | select(.lane == $l and (.command | type) == "string" and (.args | type) == "array")
    | select([.command, .args[]] | all(type == "string" and (explode | index(0)) == null))
    | (if has("optional") then .optional else 0 end) as $o
    | select(($o | type) == "number" and $o == ($o | floor) and $o >= 0 and $o <= (.args | length))
    | .command, ($o | floor | tostring), .args[] | ., "\u0000"' "$f" 2>/dev/null)
  [ "${#e[@]}" -ge 2 ] || return 1
  cmd="${e[0]}"; opt="${e[1]}"; nargs=$(( ${#e[@]} - 2 ))
  _lrcmd_whole "$cmd" 'bin(/[A-Za-z0-9_-][A-Za-z0-9._-]*)+' || return 1
  [ "${cmd##*/}" != project-lane-run.sh ] || return 1

  LRCMD_WHY="command"
  [ "$#" -ge 1 ] && [ "$1" = "$cmd" ] || return 1
  shift
  LRCMD_WHY=arg-count
  [ "$#" -le "$nargs" ] && [ "$#" -ge $((nargs - opt)) ] || return 1
  for ((i = 1; i <= $#; i++)); do
    LRCMD_WHY="arg-$i"
    _lrcmd_whole "${!i}" "${e[i + 1]}" || return 1
  done
  LRCMD_CMD="$cmd"; LRCMD_WHY=""
  return 0
}
