#!/bin/bash
# bin/lib/repair-tests.sh — a repair runs only the tests its changed files map
# to (BH-10204). Sourced, never executed. Functions only.
#
# WHY. On project-3 (2026-11-25/26) each of 15 repair pushes of 1 to 18 lines ran
# the whole unit suite, the type check and 3 E2E shards, and the queue ran all
# of it again. The fix-round prompt said "'npm run build' must pass", and the
# fix-phase suite run selected nothing for a product-board project.
#
# CONTRACT
#   rt_knob <ENV>        the knob value: lane_knob in libs scope (with
#                        $PROJECT), else the harness lane-gate.sh in a subshell,
#                        else the env, else the registry fragment default.
#   rt_on                rc 0 when REPAIR_SELECT is 1.
#   rt_has_selector <repo> <ref>
#                        rc 0 when <ref> holds scripts/ci/plan.mjs,
#                        tests/impact-map.json, tests/static-guards.txt or a
#                        file under tests/static-guards/. Sets RT_SELECTOR_WHY
#                        (the path that made it true, or why not).
#   rt_failed_from_log <log|-> <tree>
#                        stdout: the failed test paths the log names, sorted
#                        and unique. Shapes: vitest ` FAIL  tests/a.test.ts > …`
#                        (and `|proj| tests/…`), jest `FAIL tests/a.test.js`,
#                        harness `--- tests/a-test.sh rc=1`, playwright
#                        `✘ … › e2e/x.spec.ts:12:5 ›` and
#                        `1) [chromium] › e2e/x.spec.ts:12:5 ›`. A path must be
#                        relative, have no `..` part, not start with `-`, and
#                        be a regular file (not a symlink) in <tree>.
#   rt_tree_commit <repo>
#                        stdout: a commit object of the working tree (tracked
#                        and untracked files, .gitignore honoured), parent
#                        HEAD. A temp GIT_INDEX_FILE: no ref, no index and no
#                        file in the repo changes. A clean tree prints HEAD.
#
# Knobs: REPAIR_SELECT, REPAIR_SUITE_GUARD, REPAIR_GUARD_FULL_SCRIPTS,
# TEST_SELECT_PLAN_TIMEOUT_S, VERIFY_REPAIR_TIMEOUT_S
# (catalog/lanes.d/_lib.repair-tests.json, rows lib.repair-tests[.<project>].<knob>).
# The defaults live only in that fragment.

_RT_LIB="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# _rt_default <ENV> — the fragment default, for a caller with no registry.
_rt_default() {
  local f root="${HARNESS:-}"
  for f in ${root:+"$root/catalog/lanes.d/_lib.repair-tests.json"} "$_RT_LIB/../../catalog/lanes.d/_lib.repair-tests.json"; do
    [ -r "$f" ] || continue
    jq -r --arg e "$1" '[.libs[]?.knobs[]? | select(.env == $e) | .default][0] // empty | tostring' "$f" 2>/dev/null
    return 0
  done
}

rt_knob() {
  local _LG_KIND=libs v="" root="${HARNESS:-}" lg
  if command -v lane_knob >/dev/null 2>&1; then
    v=$(lane_knob repair-tests "$1" "${PROJECT:-}" 2>/dev/null)
  else
    for lg in ${root:+"$root/bin/lib/lane-gate.sh"} "$_RT_LIB/lane-gate.sh"; do
      [ -r "$lg" ] || continue
      v=$( . "$lg" 2>/dev/null && _LG_KIND=libs lane_knob repair-tests "$1" "${PROJECT:-}" 2>/dev/null )
      break
    done
  fi
  [ -n "$v" ] || v="${!1:-}"
  [ -n "$v" ] || v=$(_rt_default "$1")
  printf '%s' "$v"
}

rt_on() { [ "$(rt_knob REPAIR_SELECT)" = 1 ]; }

rt_has_selector() {
  local repo="${1:-.}" ref="${2:-HEAD}" p
  RT_SELECTOR_WHY=""
  git -C "$repo" rev-parse --verify --quiet "$ref^{commit}" >/dev/null 2>&1 \
    || { RT_SELECTOR_WHY="ref does not resolve: $ref"; return 1; }
  for p in scripts/ci/plan.mjs tests/impact-map.json tests/static-guards.txt; do
    if [ "$(git -C "$repo" cat-file -t "$ref:$p" 2>/dev/null)" = blob ]; then
      RT_SELECTOR_WHY="$p"; return 0
    fi
  done
  if [ -n "$(git -C "$repo" ls-tree -r --name-only "$ref" -- tests/static-guards/ 2>/dev/null)" ]; then
    RT_SELECTOR_WHY="tests/static-guards/"; return 0
  fi
  RT_SELECTOR_WHY="no selector or map in this project"
  return 1
}

# _rt_safe <path> — rc 0 for a repo-relative path that is safe as one argv item.
_rt_safe() {
  local p="${1:-}"
  case "$p" in ''|-*|/*|*$'\r'*|*$'\n'*) return 1 ;; esac
  case "/$p/" in */../*|*/./*) return 1 ;; esac
  return 0
}

rt_failed_from_log() {
  local log="${1:--}" tree="${2:-.}" p
  {
    if [ "$log" = - ]; then cat; else cat -- "$log" 2>/dev/null; fi
  } | sed -E $'s/\x1b\\[[0-9;?]*[A-Za-z]//g; s/^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:.]+Z? //' \
    | sed -nE \
      -e 's/^[[:space:]]*(FAIL|×|✗)[[:space:]]+(\|[^|]*\|[[:space:]]+)?([^[:space:]>]+\.(test|spec)\.[cm]?[jt]sx?)([[:space:]].*)?$/\3/p' \
      -e 's/^--- ([^[:space:]]+\.sh) rc=([1-9][0-9]*)([[:space:]].*)?$/\1/p' \
      -e 's/^[[:space:]]*✘.*›[[:space:]]+([^[:space:]:]+\.(spec|test)\.[cm]?[jt]sx?):[0-9]+(:[0-9]+)?[[:space:]].*$/\1/p' \
      -e 's/^[[:space:]]*[0-9]+\)[[:space:]]+\[[^]]*\][[:space:]]+›[[:space:]]+([^[:space:]:]+\.(spec|test)\.[cm]?[jt]sx?):[0-9]+(:[0-9]+)?[[:space:]].*$/\1/p' \
    | while IFS= read -r p; do
        p="${p#./}"
        _rt_safe "$p" || continue
        [ -f "$tree/$p" ] && [ ! -L "$tree/$p" ] || continue
        printf '%s\n' "$p"
      done | LC_ALL=C sort -u
}

rt_tree_commit() {
  local repo="${1:-.}" gd idx tree head rc
  head=$(git -C "$repo" rev-parse --verify --quiet HEAD) || return 1
  if [ -z "$(git -C "$repo" status --porcelain 2>/dev/null)" ]; then
    printf '%s\n' "$head"; return 0
  fi
  gd=$(git -C "$repo" rev-parse --absolute-git-dir) || return 1
  idx=$(mktemp) || return 1
  [ -f "$gd/index" ] && cp "$gd/index" "$idx"
  GIT_INDEX_FILE="$idx" git -C "$repo" add -A >/dev/null 2>&1 \
    && tree=$(GIT_INDEX_FILE="$idx" git -C "$repo" write-tree 2>/dev/null) \
    && git -C "$repo" -c user.name=verify-repair -c user.email=verify-repair@localhost \
         -c commit.gpgsign=false commit-tree "$tree" -p "$head" -m 'verify-repair: working tree' 2>/dev/null
  rc=$?
  rm -f "$idx"
  return "$rc"
}
