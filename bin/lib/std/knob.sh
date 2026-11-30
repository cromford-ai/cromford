#!/bin/bash
# bin/lib/std/knob.sh — the standard integer knob reader (#10664 wave 1).
# Sourced, never executed. Safe to source 2 times: it defines one function and
# sources int.sh only when std_is_int is not defined yet.
#
#   std_knob <lane> <NAME> <default> [project]
#     The value of knob <NAME> on lane <lane>: lane_knob (the settings row,
#     then the env, then the registry default) when lane_knob is defined, else
#     ${NAME} from the env. An empty value or one that is not a non-negative
#     integer prints <default>. Prints the value with no newline.
#
# Root: ${HARNESS:-${H:-}} (D43). With no root and no std_is_int, the source
# prints one line on stderr and returns 1; it never builds a path from an
# empty root.

if ! declare -F std_is_int >/dev/null 2>&1; then
  if [ -z "${HARNESS:-${H:-}}" ]; then
    echo "std/knob.sh: no HARNESS or H root, and std_is_int is not defined" >&2
    return 1
  fi
  # shellcheck source=bin/lib/std/int.sh
  . "${HARNESS:-${H:-}}/bin/lib/std/int.sh" || return 1
fi

std_knob() {
  local lane="${1:-}" name="${2:-}" def="${3:-}" p="${4:-}" v=""
  if [ -n "$lane" ] && [ -n "$name" ] && declare -F lane_knob >/dev/null 2>&1; then
    v=$(lane_knob "$lane" "$name" "$p" 2>/dev/null)
  elif [ -n "$name" ]; then
    v="${!name:-}"
  fi
  std_is_int "$v" || v="$def"
  printf '%s' "$v"
}
