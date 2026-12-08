#!/bin/bash
# gh-identity: raw-by-design — a shared helper that runs on the identity its caller armed (GH_TOKEN in the caller's env), the same contract as bin/lib/tracker/gh-issue-create.sh; arming here would replace a caller's repo-scoped token.
# bin/lib/tracker/gh-thread.sh — the GitHub thread calls of the tracker seam
# whose EXACT request a caller's tests, ETag keys and fakes depend on (BH-11527,
# slice C3 of BH-11451). The GitHub Issues adapter (github-issues.sh) holds
# the gh_rest calls that need no new shape; this file holds three more:
#
#   trk_gh_comment_text <n> <text>      POST a comment whose body is <text>
#                                       (gh_rest ... -f "body=<text>")
#   trk_gh_cli_comments <n>             the whole thread, gh api --paginate
#   trk_gh_cli_comment <n> <bodyfile>   POST a comment, gh api -F body=@<file>
#
# The two gh CLI helpers send exactly what bin/fly-pool.sh sent before, so its
# fakes (a bare body, no HTTP status line) keep working. TRK_GH_CLI names the
# command they run: unset or `gh` is the gh binary; any other value must be a
# declared shell function (fly-pool's hold__gh, the read under its time cut).
#
# Context, as in bin/lib/tracker.sh: TRK_SLUG (owner/repo), TRK_LOG (write
# log, empty = none), TRK_DRY (1 = a write prints `DRYRUN <line>`, sends
# nothing, rc 0). Reads are always sent.
#
# Sourced, never executed: no `set -e`, no `exit`, no call and no output at
# source time, safe under `set -u`. Sourcing it twice is inert.
[ -n "${TRK_GH_THREAD_LIB:-}" ] && return 0
TRK_GH_THREAD_LIB=1

# trk_gh_comment_text <n> <text> — POST repos/$TRK_SLUG/issues/<n>/comments
# with -f "body=<text>" through gh_rest (bin/lib/autoenqueue.sh's
# `@mergifyio queue`). The raw answer on stdout and gh_rest's own rc.
# GH_REST_STATUS is set in the caller's shell: call it as a plain command,
# never inside $( ). rc 1 and no call on a bad slug or number, an empty text
# or no gh_rest.
trk_gh_comment_text() {
  local n="${1:-}" text="${2:-}" line
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "$n" =~ ^[0-9]+$ ]] \
    && [ -n "$text" ] && command -v gh_rest >/dev/null 2>&1 || return 1
  line="gh api -X POST repos/$TRK_SLUG/issues/$n/comments -f body=$text"
  [ -n "${TRK_LOG:-}" ] && printf '%s\n' "$line" >> "$TRK_LOG"
  if [ "${TRK_DRY:-0}" = 1 ]; then printf 'DRYRUN %s\n' "$line"; return 0; fi
  gh_rest POST "repos/$TRK_SLUG/issues/$n/comments" -f "body=$text"
}

# _trk_gh_cli_ok — TRK_GH_CLI is unset, `gh`, or a declared function.
_trk_gh_cli_ok() {
  local cli="${TRK_GH_CLI:-gh}"
  [ "$cli" = gh ] || declare -F "$cli" >/dev/null 2>&1
}

# trk_gh_cli_comments <n> — every comment of issue (or PR) <n>:
#   <cli> api --paginate repos/$TRK_SLUG/issues/<n>/comments?per_page=100
# gh's stdout (one JSON array per page), stderr and rc, untouched. rc 1 and no
# call on a bad slug or number or a TRK_GH_CLI that is not `gh` and not a
# function. A read: no dry-run arm.
trk_gh_cli_comments() {
  local n="${1:-}"
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "$n" =~ ^[0-9]+$ ]] \
    && _trk_gh_cli_ok || return 1
  if [ "${TRK_GH_CLI:-gh}" = gh ]; then
    gh api --paginate "repos/$TRK_SLUG/issues/$n/comments?per_page=100"
  else
    "$TRK_GH_CLI" api --paginate "repos/$TRK_SLUG/issues/$n/comments?per_page=100"
  fi
}

# trk_gh_cli_comment <n> <bodyfile> — POST one comment on issue (or PR) <n>:
#   <cli> api repos/$TRK_SLUG/issues/<n>/comments -F body=@<bodyfile>
# gh's stdout and rc. rc 1 and no call on a bad slug or number, an unreadable
# file or a bad TRK_GH_CLI. A dry run logs the line, prints DRYRUN, rc 0.
trk_gh_cli_comment() {
  local n="${1:-}" f="${2:-}" line
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "$n" =~ ^[0-9]+$ ]] \
    && [ -n "$f" ] && [ -r "$f" ] && _trk_gh_cli_ok || return 1
  line="gh api repos/$TRK_SLUG/issues/$n/comments -F body=@$f"
  [ -n "${TRK_LOG:-}" ] && printf '%s\n' "$line" >> "$TRK_LOG"
  if [ "${TRK_DRY:-0}" = 1 ]; then printf 'DRYRUN %s\n' "$line"; return 0; fi
  if [ "${TRK_GH_CLI:-gh}" = gh ]; then
    gh api "repos/$TRK_SLUG/issues/$n/comments" -F "body=@$f"
  else
    "$TRK_GH_CLI" api "repos/$TRK_SLUG/issues/$n/comments" -F "body=@$f"
  fi
}
