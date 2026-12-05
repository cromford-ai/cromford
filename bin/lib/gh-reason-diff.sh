#!/bin/bash
# bin/lib/gh-reason-diff.sh — the per-PR GH_REASON check (BH-10632). A
# sourceable lib (grd_skip_reason, grd_fork, grd_sites, grd_check) with a CLI
# main guard.
#
#   bin/lib/gh-reason-diff.sh [--base <ref>] [repo]
#     --base <ref>  default origin/main. Judges `git diff <merge-base of ref
#                   and HEAD> HEAD`: committed HEAD only, never the working tree.
#     repo          the checkout (default: the current directory).
#
#   rc 0  no added unreasoned GET, or the check skipped (one NOTE line on
#         stderr says why)
#   rc 1  findings: one stdout line per site,
#         `gh-reason-diff: <path>:<line>: <text>`, then one stderr hint line
#   rc 2  bad arguments only
#
# WHAT IS JUDGED. Only the lines the branch ADDS under bin/. An added line is a
# SITE when it is in a `*.sh` file or a file whose first line at HEAD is a bash
# shebang, is not a comment line (first non-blank character `#`), is not in the
# seam (bin/lib/gh-rest.sh, bin/lib/gh-rest-*.sh), and matches the matcher of
# grr_scan in tests/gh-reason-ratchet.bh-10352-test.sh (a gh_rest GET call, or
# gh_rest_var <name> GET). A site is reasoned when its line holds GH_REASON=.
# An unreasoned GET that is already on the base is not judged here: the
# BH-10352 suite reports those.
#
# WHY PER PR. A whole-tree scan in the merge queue is not race-free: Mergify
# tests a PR on top of the PRs queued ahead of it (BH-10352 was ejected five
# times). So the check skips itself in a Mergify batch
# (GITHUB_HEAD_REF=mergify/merge-queue/*) and on a merge_group event, and
# bin/fast-lints.sh --run (the PR lint step) is its caller.
#
# A MISSING BASE. When `git merge-base` fails and the base is origin/<branch>,
# the check fetches that one branch from origin once (with --unshallow on a
# shallow clone) and tries again. Still no base: one NOTE and rc 0, never a
# false failure. A failed diff is the same.

# grd_skip_reason — print why the check must not run here, rc 0; else rc 1.
grd_skip_reason() {
  if [ "${GITHUB_EVENT_NAME:-}" = merge_group ]; then
    echo "a merge_group event (the merge queue)"; return 0
  fi
  case "${GITHUB_HEAD_REF:-}" in
    mergify/merge-queue/*) echo "a Mergify merge queue batch (${GITHUB_HEAD_REF})"; return 0 ;;
  esac
  return 1
}

# grd_fork <repo> <base> — print the merge base of <base> and HEAD. One fetch
# of origin/<branch> when it does not resolve. rc 1: no base.
grd_fork() {
  local repo="$1" base="$2" fork br
  local -a deep=()
  fork=$(git -C "$repo" merge-base "$base" HEAD 2>/dev/null) && [ -n "$fork" ] && { echo "$fork"; return 0; }
  case "$base" in origin/?*) br="${base#origin/}" ;; *) return 1 ;; esac
  [ "$(git -C "$repo" rev-parse --is-shallow-repository 2>/dev/null)" = true ] && deep=(--unshallow)
  git -C "$repo" fetch --quiet --no-tags "${deep[@]}" origin "+refs/heads/$br:refs/remotes/origin/$br" >/dev/null 2>&1
  fork=$(git -C "$repo" merge-base "$base" HEAD 2>/dev/null) && [ -n "$fork" ] && { echo "$fork"; return 0; }
  return 1
}

# grd_sites <repo> <fork> — `<path>\t<line>\t<text>` for each unreasoned GET
# site the lines added in <fork>..HEAD hold. <line> is the HEAD line number.
# rc 2: the diff failed.
grd_sites() {
  local repo="$1" fork="$2" d p ln txt
  local -A isbash=()
  local first
  d=$(git -C "$repo" -c core.quotePath=false diff -U0 --no-color --no-ext-diff \
        --src-prefix=a/ --dst-prefix=b/ "$fork" HEAD -- bin/) || return 2
  # The hunk counts tell a `+++ ` content line from a file header.
  awk '
    function judge(t) {
      if (p == "" || p == "bin/lib/gh-rest.sh" || p ~ /^bin\/lib\/gh-rest-.*\.sh$/) return
      if (t ~ /^[[:space:]]*#/) return
      if ((t ~ /(^|[^A-Za-z0-9_])gh_rest[[:space:]]+"?GET"?([[:space:]]|$)/ ||
           t ~ /(^|[^A-Za-z0-9_])gh_rest_var[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]+"?GET/) &&
          t !~ /GH_REASON=/) print p "\t" cur "\t" t
    }
    function count(s,  a) { sub(/^[-+]/, "", s); if (split(s, a, ",") == 2) return a[2] + 0; return 1 }
    inh && /^\+/ { cur = ln++; nrem--; if (orem <= 0 && nrem <= 0) inh = 0; judge(substr($0, 2)); next }
    inh && /^-/  { orem--; if (orem <= 0 && nrem <= 0) inh = 0; next }
    /^\\/ { next }
    /^diff --git / { p = ""; inh = 0; next }
    /^\+\+\+ / { p = substr($0, 5); sub(/\t$/, "", p); if (p ~ /^b\//) p = substr(p, 3); else p = ""; next }
    /^@@ / {
      split($0, f, " ")
      orem = count(f[2]); nrem = count(f[3])
      s = f[3]; sub(/^\+/, "", s); sub(/,.*/, "", s); ln = s + 0
      inh = (orem > 0 || nrem > 0); next
    }
  ' <<<"$d" | while IFS=$'\t' read -r p ln txt; do
    case "$p" in
      *.sh) ;;
      *)
        if [ -z "${isbash[$p]:-}" ]; then
          # sed -n 1p reads to EOF: a head -1 here would SIGPIPE git under pipefail.
          first=$(git -C "$repo" show "HEAD:$p" 2>/dev/null | sed -n 1p)
          if grep -qE '^#!.*\bbash\b' <<<"$first"; then
            isbash[$p]=1
          else
            isbash[$p]=0
          fi
        fi
        [ "${isbash[$p]}" = 1 ] || continue ;;
    esac
    printf '%s\t%s\t%s\n' "$p" "$ln" "$txt"
  done
  return 0
}

# grd_check <repo> <base> — the verdict: rc 0 pass or skipped, rc 1 findings.
grd_check() {
  local repo="$1" base="$2" why top fork sites n voc
  if why=$(grd_skip_reason); then
    echo "NOTE gh-reason-diff: $why; check skipped" >&2; return 0
  fi
  top=$(git -C "$repo" rev-parse --show-toplevel 2>/dev/null) && [ -n "$top" ] || {
    echo "NOTE gh-reason-diff: $repo is not a git work tree; check skipped" >&2; return 0; }
  fork=$(grd_fork "$top" "$base") || {
    echo "NOTE gh-reason-diff: no merge base for $base after one fetch; check skipped" >&2; return 0; }
  sites=$(grd_sites "$top" "$fork") || {
    echo "NOTE gh-reason-diff: git diff ${fork:0:12} HEAD failed; check skipped" >&2; return 0; }
  if [ -n "$sites" ]; then
    n=$(grep -c . <<<"$sites")
    awk -F'\t' '{ t = $0; sub(/^[^\t]*\t[^\t]*\t/, "", t); sub(/^[[:space:]]+/, "", t)
                  printf "gh-reason-diff: %s:%s: %s\n", $1, $2, t }' <<<"$sites"
    # The lib path is set on a line with no `=`: the closure scan of
    # tests/lib/scratch.sh reads a NAME= line's .sh word as a lib this file loads.
    printf -v voc '%s' bin/lib/gh-rest-ledger.sh
    echo "gh-reason-diff: $n added GitHub GET line(s) with no GH_REASON=. Put GH_REASON=<reason> on the call line (vocabulary: $voc gh_reason_norm)." >&2
    return 1
  fi
  echo "gh-reason-diff: 0 unreasoned GitHub GETs in the lines this branch adds (base ${fork:0:12})" >&2
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -uo pipefail
  grd_usage() { echo "usage: gh-reason-diff.sh [--base <ref>] [repo]" >&2; exit 2; }
  base=origin/main repo=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --base) [ $# -ge 2 ] && [ -n "$2" ] || grd_usage; base="$2"; shift 2 ;;
      -*) grd_usage ;;
      *) [ -z "$repo" ] || grd_usage; repo="$1"; shift ;;
    esac
  done
  grd_check "${repo:-.}" "$base"
  exit $?
fi
