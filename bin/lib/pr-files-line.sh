#!/bin/bash
# bin/lib/pr-files-line.sh — the PR body's files line (BH-10657). Sourced by
# bin/lib/rb/pr.sh, never executed. No root default: the repo is the cwd.
#
# pfl_line <base-ref>
#   Prints exactly one line, computed from the diff of the merge-base of
#   <base-ref> and HEAD to HEAD, renames split into one add and one delete:
#     Files: +A added, -D deleted (bin shell +a/-d, suites +s/-t)
#   A/D count every added/deleted file (`git diff --diff-filter=A` / `=D`),
#   a/d the ones under bin/**/*.sh, s/t the ones under tests/**/*.sh.
#   No model call. No merge-base, or a diff that fails: prints nothing, rc 1.

# _pfl_count <mb> <filter> [pathspec...] — the file count of one diff filter.
_pfl_count() {
  local mb="$1" flt="$2" out; shift 2
  out=$(git -c core.quotePath=false diff --no-renames --name-only --diff-filter="$flt" "$mb" HEAD -- "$@") || return 1
  if [ -z "$out" ]; then echo 0; else printf '%s\n' "$out" | wc -l | tr -d ' '; fi
}

pfl_line() {
  local base="${1:-}" mb a d ba bd sa sd
  [ -n "$base" ] || return 1
  mb=$(git merge-base "$base" HEAD 2>/dev/null) || return 1
  [ -n "$mb" ] || return 1
  a=$(_pfl_count "$mb" A) || return 1
  d=$(_pfl_count "$mb" D) || return 1
  ba=$(_pfl_count "$mb" A ':(glob)bin/**/*.sh') || return 1
  bd=$(_pfl_count "$mb" D ':(glob)bin/**/*.sh') || return 1
  sa=$(_pfl_count "$mb" A ':(glob)tests/**/*.sh') || return 1
  sd=$(_pfl_count "$mb" D ':(glob)tests/**/*.sh') || return 1
  printf 'Files: +%s added, -%s deleted (bin shell +%s/-%s, suites +%s/-%s)\n' "$a" "$d" "$ba" "$bd" "$sa" "$sd"
}
