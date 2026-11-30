# shellcheck shell=bash
# bin/lib/wait-blocker.sh — BH-9598 (C1 of #9283): one open-PR check for a wait
# blocker, and the RESULT line of the stack-foreign stop.
# Sourced, never run. Defining functions (and two empty caches) is its only
# effect at source time. It needs gh_rest (bin/lib/gh-rest.sh) at CALL time and
# sources nothing itself.
#
# WHY. project-6 TK-3660 waited on TK-3659 (PR #3661). The pool parked the
# row FAILED at the 6th stand-down, the blocked-resolver rebuilt it while
# #3661 was still open, and the child opened #3662 as a normal PR that carried
# the parent's commits: the foreign-commits refusal was only a body section.
#
#   wb_open_pr <slug> <KEY>  rc 0 and prints "<pr number>\t<head ref>" when an
#       open PR belongs to KEY; rc 1 when none; rc 2 when the list is not
#       readable (no slug, a bad key, a non-2xx page, a body that is not an
#       array, or WAIT_BLOCKER_LIST_PAGES full pages and no short one). The
#       match rule is pr_open_for_key_any_rest's (bin/fly-pool.sh): head ref
#       ticket/<key> or ticket/<key>-r<N> (case-folded), or a title that
#       starts "<KEY>:". The list is read once per process per slug.
#   wb_foreign_keys <refusal text>  the foreign key roots of the
#       `foreign-commits:` lines (bin/lib/pr-self-check.sh writes
#       "... is a commit of <KEY> ..."), one per line, first-seen order. A
#       child key BH-1.2 reduces to BH-1. rc 1 when none.
#   wb_stop_line <parent ref> <parent pr> <draft pr or -> <base>  the RESULT
#       line of the stop. The parent PR comes FIRST, so _dfs_blocker
#       (bin/lib/defer-after-stop.sh, first `PR #N`) names the parent.
#   wb_stop_record <RESULT line 1>  rc 0 when the line is a stop line.
#
# Knob: WAIT_BLOCKER_LIST_PAGES (10; pages of 100), a _lib.stale-parent knob
# (catalog/lanes.d/_lib.stale-parent.knobs.d/WAIT_BLOCKER_LIST_PAGES.json).

[ -n "${_WB_INIT:-}" ] || { declare -gA _WB_LIST=() _WB_LIST_ST=() _WB_HIT=(); _WB_INIT=1; }

# _wb_pages -> the page cap; a non-numeric value or 0 reads as 10.
_wb_pages() {
  local v="${WAIT_BLOCKER_LIST_PAGES:-10}"   # knob WAIT_BLOCKER_LIST_PAGES (catalog/lanes.d/_lib.stale-parent.knobs.d)
  case "$v" in ''|*[!0-9]*|0) v=10 ;; esac
  printf '%s' "$v"
}

# _wb_load <slug> — read the open-PR list of <slug> into _WB_LIST once.
_wb_load() {
  local slug="$1" p max tmp n page acc="[]" rc
  [ -n "${_WB_LIST_ST[$slug]:-}" ] && return 0
  _WB_LIST_ST[$slug]=u
  command -v gh_rest >/dev/null 2>&1 || return 0
  tmp=$(mktemp "${TMPDIR:-/tmp}/wb-list.XXXXXX" 2>/dev/null) || return 0
  max=$(_wb_pages)
  for ((p = 1; p <= max; p++)); do
    # A plain command into a file: GH_REST_STATUS lives in this shell.
    gh_rest GET "repos/$slug/pulls?state=open&per_page=100&page=$p" > "$tmp" 2>/dev/null; rc=$?
    [ "$rc" = 0 ] || break
    page=$(cat "$tmp")
    n=$(jq -r 'if type == "array" then length else empty end' 2>/dev/null <<<"$page")
    case "$n" in ''|*[!0-9]*) break ;; esac
    acc=$(jq -c --argjson acc "$acc" \
      '$acc + [.[] | {n: (.number // 0), ref: (.head.ref // ""), title: (.title // ""), draft: (.draft // false)}]' \
      2>/dev/null <<<"$page") || break
    if [ "$n" -lt 100 ]; then _WB_LIST[$slug]="$acc"; _WB_LIST_ST[$slug]=ok; break; fi
  done
  rm -f "$tmp"
  return 0
}

wb_open_pr() {
  local slug="${1:-}" key="${2:-}" k K hit
  [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 2
  [[ "$key" =~ ^[A-Za-z][A-Za-z0-9]*-[0-9]+$ ]] || return 2
  case "${_WB_HIT[$slug|$key]:-}" in
    '') ;;
    n) return 1 ;;
    u) return 2 ;;
    *) printf '%s\n' "${_WB_HIT[$slug|$key]}"; return 0 ;;
  esac
  _wb_load "$slug"
  [ "${_WB_LIST_ST[$slug]:-u}" = ok ] || { _WB_HIT[$slug|$key]=u; return 2; }
  k=$(printf '%s' "$key" | tr '[:upper:]' '[:lower:]')
  K=$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')
  hit=$(jq -r --arg k "$k" --arg K "$K" \
    '[.[] | select((.ref | ascii_downcase | test("^ticket/" + $k + "(-r[0-9]+)?$"))
                   or (.title | ascii_upcase | startswith($K + ":")))][0]
     | if . == null then "none" else "\(.n)\t\(.ref)" end' 2>/dev/null <<<"${_WB_LIST[$slug]}")
  case "$hit" in
    none) _WB_HIT[$slug|$key]=n; return 1 ;;
    [0-9]*$'\t'*) _WB_HIT[$slug|$key]="$hit"; printf '%s\n' "$hit"; return 0 ;;
  esac
  _WB_HIT[$slug|$key]=u
  return 2
}

wb_foreign_keys() {
  local out
  out=$(printf '%s\n' "${1:-}" | grep '^foreign-commits:' \
    | grep -oE 'is a commit of [A-Z][A-Z0-9]*-[0-9]+' | sed 's/^is a commit of //' | awk '!s[$0]++')
  [ -n "$out" ] || return 1
  printf '%s\n' "$out"
}

wb_stop_line() {
  local pref="${1:-}" ppr="${2:-?}" draft="${3:--}" base="${4:-main}" d
  if [ -n "$draft" ] && [ "$draft" != - ]; then d="draft PR #$draft"; else d="no PR opened"; fi
  printf 'BUILD_DEFERRED stack-wait: parent branch %s (PR #%s open) is not merged and this branch carries its commits (foreign-commits) — %s; Blocked-by #%s; the child is rebuilt on %s after the parent merges\n' \
    "$pref" "$ppr" "$d" "$ppr" "$base"
}

wb_stop_record() {
  case "${1:-}" in "BUILD_DEFERRED stack-wait:"*"(foreign-commits)"*) return 0 ;; esac
  return 1
}
