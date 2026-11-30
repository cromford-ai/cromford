#!/bin/bash
# bin/lib/split-pair.sh — BH-10696: write a split prompt file as a PAIR.
# Sourced, never run. Nothing runs at source time, and it sets no shell option.
#
# WHY. prompts/build-discipline.md and prompts/plan-contract.md are committed
# renders of their .d/ fragment dirs (bin/render-split.sh, catalog/splits.d/
# bh-10696-prompts.tsv). A lane that edits only the render over the contents API
# makes the render drift from its fragments, and every such PR is red on
# `render-split --check`. The lesson lanes (bin/lesson-propose.sh,
# bin/lesson-measure.sh) use these helpers to write the fragment and the render
# together.
#
#   sp2_listing <dir> <ref> <out>   the contents-API listing of <dir> at <ref>
#       through gh_rest (bin/lib/gh-rest.sh, the seam the lesson lanes already
#       use) into <out>. The repo is $SP2_REPO, else the caller's $REPO.
#       rc 0 = 200 and a JSON array (split), rc 3 = 404 (no split: the old
#       one-file path), rc 1 = any other answer, a rate limit (gh_rest rc 75)
#       included, or a 200 that is not a dir listing. SP2_WHY says why.
#   sp2_next_name <listing> <slug>  `<highest NNNN + 10>-<slug>.md` (`%04d`).
#       The slug is lower-cased and every run of other bytes becomes `-`.
#       rc 1 past 9999 or for an empty slug.
#   sp2_frag_by_slug <listing> <ERE>  the one fragment name that matches the
#       ERE. rc 1 for none or for more than one.
#   sp2_check_pair <old-render> <old-body> <new-body> <new-render>  rc 0 only
#       when <new-render> is <old-render> with the one occurrence of <old-body>
#       replaced by <new-body>. rc 1 when <old-body> is empty, absent, found
#       more than once, or the bytes differ. All four are files; bytes compare
#       exactly (trailing newlines kept).
#
# Root: none. The lib reads only the paths it is given (D43).

# sp2_listing <dir> <ref> <out>
sp2_listing() {
  local dir="${1:-}" ref="${2:-}" out="${3:-}" repo="${SP2_REPO:-${REPO:-}}" rc=0
  SP2_WHY=""
  if [ -z "$dir" ] || [ -z "$ref" ] || [ -z "$out" ] || [ -z "$repo" ]; then SP2_WHY="bad-args"; return 1; fi
  command -v gh_rest >/dev/null 2>&1 || { SP2_WHY="no gh_rest"; return 1; }
  gh_rest GET "repos/$repo/contents/$dir?ref=$ref" > "$out" 2>/dev/null || rc=$?
  SP2_WHY="http ${GH_REST_STATUS:-000}${GH_REST_REASON:+ $GH_REST_REASON}"
  case "$rc" in
    0)
      jq -e 'type == "array"' "$out" >/dev/null 2>&1 && return 0
      SP2_WHY="$SP2_WHY, not a dir listing"; return 1 ;;
    44) return 3 ;;
    *) return 1 ;;
  esac
}

# sp2__names <listing>: the fragment names in a listing (NNNN-<slug>.<ext>).
sp2__names() {
  jq -r '.[]? | select((.type // "file") == "file") | .name // empty' "$1" 2>/dev/null \
    | grep -E '^[0-9]{4}-[a-z0-9][a-z0-9-]*\.[a-z]+$'
}

# sp2_next_name <listing> <slug>
sp2_next_name() {
  local list="${1:-}" slug last n
  [ -r "$list" ] || return 1
  slug=$(printf '%s' "${2:-}" | tr 'A-Z' 'a-z' | sed -E 's/[^a-z0-9-]+/-/g; s/-+/-/g; s/^-+//; s/-+$//')
  [ -n "$slug" ] || return 1
  last=$(sp2__names "$list" | cut -c1-4 | sort -n | tail -1)
  n=$(( 10#${last:-0} + 10 ))
  [ "$n" -le 9999 ] || return 1
  printf '%04d-%s.md\n' "$n" "$slug"
}

# sp2_frag_by_slug <listing> <ERE>
sp2_frag_by_slug() {
  local list="${1:-}" re="${2:-}" hits
  [ -r "$list" ] && [ -n "$re" ] || return 1
  hits=$(sp2__names "$list" | grep -E -- "$re")
  [ -n "$hits" ] && [ "$(grep -c . <<<"$hits")" = 1 ] || return 1
  printf '%s\n' "$hits"
}

# sp2__read <file>: the exact bytes into SP2__V (trailing newlines kept).
sp2__read() {
  [ -f "$1" ] || return 1
  SP2__V=$(cat -- "$1" && printf x) || return 1
  SP2__V=${SP2__V%x}
}

# sp2_check_pair <old-render> <old-body> <new-body> <new-render>
sp2_check_pair() {
  local LC_ALL=C r ob nb nr rest n
  sp2__read "${1:-}" || return 1; r=$SP2__V
  sp2__read "${2:-}" || return 1; ob=$SP2__V
  sp2__read "${3:-}" || return 1; nb=$SP2__V
  sp2__read "${4:-}" || return 1; nr=$SP2__V
  [ -n "$ob" ] || return 1
  rest=${r//"$ob"/}
  n=$(( (${#r} - ${#rest}) / ${#ob} ))
  [ "$n" = 1 ] || return 1
  [ "${r/"$ob"/"$nb"}" = "$nr" ]
}
