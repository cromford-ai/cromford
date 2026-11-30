#!/bin/bash
# bin/lib/std/tmp.sh — temp files that clean themselves up (#10664 wave 1).
# Sourced, never executed. It builds no path from a root, so it reads none
# (D43). Safe to source 2 times: the lists are made only when they do not
# exist yet, so a second source keeps every earlier registration.
#
#   std_mktemp <var> [mktemp args...]
#     Runs mktemp, sets <var> to the path (printf -v: a $(...) call would
#     lose the registration in its subshell) and registers the path for
#     removal at exit. The first call sets `trap __std_tmp_exit EXIT`. If the
#     script already has another EXIT trap, it prints one stderr line, makes
#     no file and returns 1: it never replaces a caller's trap.
#   std_cleanup_add <function>
#     Registers a cleanup function, run at exit before the paths go.
#
# At exit, __std_tmp_exit keeps the script's exit code FIRST, runs each
# cleanup function and removes each path. A cleanup step that fails never
# replaces that code.

declare -p __STD_TMP_PATHS >/dev/null 2>&1 || __STD_TMP_PATHS=()
declare -p __STD_TMP_FNS >/dev/null 2>&1 || __STD_TMP_FNS=()

__std_tmp_exit() {
  local rc=$? fn p
  for fn in "${__STD_TMP_FNS[@]}"; do "$fn" || :; done
  for p in "${__STD_TMP_PATHS[@]}"; do rm -rf -- "$p" 2>/dev/null || :; done
  exit "$rc"
}

# __std_tmp_trap — rc 0 when the EXIT trap is ours (set now if there is none).
__std_tmp_trap() {
  local cur
  cur=$(trap -p EXIT)
  case "$cur" in
    '') trap __std_tmp_exit EXIT ;;
    "trap -- '__std_tmp_exit' EXIT") ;;
    *) echo "std/tmp.sh: an EXIT trap is already set; std_mktemp does not replace it" >&2; return 1 ;;
  esac
}

std_mktemp() {
  local __v="${1:-}" __p
  [[ $__v =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { echo "std_mktemp: want a variable name, got '$__v'" >&2; return 2; }
  shift
  __std_tmp_trap || return 1
  __p=$(mktemp "$@") || return 1
  __STD_TMP_PATHS+=("$__p")
  printf -v "$__v" '%s' "$__p"
}

std_cleanup_add() {
  local fn="${1:-}"
  declare -F "$fn" >/dev/null 2>&1 || { echo "std_cleanup_add: '$fn' is not a function" >&2; return 2; }
  __std_tmp_trap || return 1
  __STD_TMP_FNS+=("$fn")
}
