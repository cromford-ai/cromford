# shellcheck shell=bash
# bin/blocked-resolver.d/bh-11869-pr-diff.sh — the resolver's one PR diff read:
# the API first, a local git diff when the API refuses it (BH-11869).
#
# GitHub answers 406 for a diff over 300 files, and it answers that on every
# read. #11855 (352 files) was "UNVERIFIABLE (HTTP 406)" on every tick for four
# days. The conductor's scan has read such a PR locally since BH-5914; this is
# the same reader (mc_pr_diff_local, bin/lib/mc/classify.sh), so a ruling and
# the hold it rules on read the same text.
#
# Sourced by the driver's blocked-resolver.d block; functions only, no exit.

# brpd_diff <pr-url> <slug> <num> <head|-> <project> <out-file>
#   rc 0  <out-file> is the PR diff
#   rc 3  as 0, and MC_DIFF_UNSCANNED binary files have no text in it
#   rc 75 no diff could be read. <out-file> is not a diff; GH_REST_STATUS and
#         GH_REST_REASON still say what the API answered
#   A local diff is only ever of <head>: refs/pull/<n>/head that is any other
#   commit is rc 75. With `-` the PR's head is read here, once.
#   One say line names the local source. Never call this in a `$( )`: the
#   globals above would be lost.
brpd_diff() {
  local url="$1" slug="$2" num="$3" head="${4:--}" p="$5" out="$6" base rc=0
  MC_DIFF_UNSCANNED=0
  GH_REASON=record-miss:pr-diff gh_rest GET "repos/$slug/pulls/$num" -H "Accept: application/vnd.github.v3.diff" > "$out" 2>/dev/null && return 0
  command -v mc_pr_diff_local >/dev/null 2>&1 || return 75
  # br_pr_field runs in a subshell, so the diff read's status survives it.
  base=$(br_pr_field "$url" .base.ref 'base branch') || return 75
  [ "$head" != - ] || head=$(br_pr_field "$url" .head.sha 'head sha' | tr 'A-F' 'a-f')
  [ -n "$base" ] && [ -n "$head" ] || return 75
  # shellcheck disable=SC2034  # mc_pr_diff_local prints it in its log line
  local MC_DIFF_API_STATUS="$GH_REST_STATUS"
  mc_pr_diff_local "$slug" "$p" "$num" "$base" "$head" "$out" || rc=$?
  case "$rc" in
    0|3) say "$url: the API refused the PR diff (HTTP $GH_REST_STATUS) — read from a local git diff of ${head:0:8} (BH-11869)"; return "$rc" ;;
  esac
  return 75
}
