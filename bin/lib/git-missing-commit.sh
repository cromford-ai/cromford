# shellcheck shell=bash
# bin/lib/git-missing-commit.sh — A GIT COPY THAT LOST A COMMIT ITS
# COMMIT-GRAPH STILL NAMES (BH-11723). Sourced, never run; no side effect at
# source time.
#
# WHY. The hub copy /root/repos/<project> is a blob:none partial clone. It lost
# two ancestor commits of main, and every history walk failed with
#   error: commit <sha> exists in commit-graph but not in the object database
# `git merge-base` does not fetch the commit on demand for that error, so the
# conductor's restamp step (bin/lib/mc-prequeue.d/restamp.sh) refused 35 times
# in 9 days. One on-demand fetch of the commit, with the commit-graph off for
# that command, restores it (the hand repair of 2026-12-12).
#
#   gmc_sha <text>
#     the first 40-hex sha of a missing-commit line in <text>, rc 0. The lines:
#       commit <sha> exists in commit-graph but not in the object database
#       Could not read <sha>   /   could not read <sha>
#       commit <sha> is missing from the object database   (sr_plan's own
#         refusal, bin/lib/schema-restamp.sh, so a caller can read it back)
#     rc 1 and no output otherwise (`Could not read from remote repository.`,
#     `could not read Password for ...`, a short sha, `unable to read <sha>`).
#   gmc_fetch <git-dir> <sha> <secs>
#     one on-demand fetch of <sha> into a partial clone, bounded to <secs>, with
#     no ambient credential helper (the caller's GIT_ASKPASS answers). rc 0 only
#     when the commit is local after it (checked with lazy fetch off); then the
#     commit-graph is written again so it names no absent commit. Prints one
#     reason line in every case. rc 1: not a partial clone, a bad argument, a
#     fetch that failed or timed out. Token-shaped text in the line is redacted.
#   gmc_redact <text>
#     <text> with a URL password and GitHub token shapes replaced by ***.
#   gmc_partial <git-dir>
#     rc 0 when the copy is a partial clone.

gmc_sha() {
  local line
  [ -n "${1:-}" ] || return 1
  while IFS= read -r line; do
    if [[ "$line" =~ commit\ ([0-9a-f]{40})\ exists\ in\ commit-graph\ but\ not\ in\ the\ object\ database ]] \
       || [[ "$line" =~ commit\ ([0-9a-f]{40})\ is\ missing\ from\ the\ object\ database ]] \
       || [[ "$line" =~ [Cc]ould\ not\ read\ ([0-9a-f]{40})([^0-9a-f]|$) ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"; return 0
    fi
  done <<<"$1"
  return 1
}

gmc_redact() {
  printf '%s' "${1:-}" | sed -E \
    -e 's#(://[^/:@[:space:]]+):[^@/[:space:]]+@#\1:***@#g' \
    -e 's#(gh[pousr]_|github_pat_)[A-Za-z0-9_]{8,}#***#g'
}

# gmc_partial <git-dir> — rc 0 when the copy is a partial clone: a promisor
#   remote (`remote.<name>.promisor true`, what git 2.43 writes) or the older
#   `extensions.partialclone`.
gmc_partial() {
  [ -n "$(git -C "$1" config --get extensions.partialclone 2>/dev/null)" ] && return 0
  git -C "$1" config --type=bool --get-regexp '^remote\..*\.promisor$' 2>/dev/null | awk '$2 == "true" {f = 1} END {exit !f}'
}

# _gmc_has <git-dir> <sha> — the commit is in the object database, no fetch.
_gmc_has() { GIT_NO_LAZY_FETCH=1 git -C "$1" -c core.commitGraph=false cat-file -e "$2^{commit}" >/dev/null 2>&1; }

gmc_fetch() {
  local g="${1:-}" sha="${2:-}" secs="${3:-}" err rc=0 last
  [ -n "$g" ] && [ -d "$g" ] && [[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "bad argument"; return 1; }
  case "$secs" in ''|*[!0-9]*|0) secs=60 ;; esac
  if ! gmc_partial "$g"; then
    echo "not a partial clone: no on-demand fetch"; return 1
  fi
  err=$(mktemp "${TMPDIR:-/tmp}/gmc-fetch.XXXXXX") || { echo "cannot make a temp file"; return 1; }
  # The fetch: `cat-file -t` on an absent object in a partial clone asks the
  # promisor remote for it. core.commitGraph=false, or git trusts the graph.
  GIT_TERMINAL_PROMPT=0 timeout "$secs" git -C "$g" -c core.commitGraph=false -c credential.helper= cat-file -t "$sha" >/dev/null 2>"$err" || rc=$?
  last=$(grep -E '^(fatal|error):' "$err" 2>/dev/null | tail -n 1)
  rm -f "$err"
  if ! _gmc_has "$g" "$sha"; then
    if [ "$rc" = 124 ] || [ "$rc" = 137 ]; then last="timed out after ${secs}s"; fi
    gmc_redact "the on-demand fetch did not restore the commit (rc $rc): ${last:-no error line}"; echo
    return 1
  fi
  if git -C "$g" commit-graph write --reachable >/dev/null 2>&1; then
    echo "the commit is local again; the commit-graph was written again"
  else
    echo "the commit is local again; the commit-graph write failed"
  fi
  return 0
}
