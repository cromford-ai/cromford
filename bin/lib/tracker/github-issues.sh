#!/bin/bash
# bin/lib/tracker/github-issues.sh — the GitHub Issues adapter of the tracker
# contract (bin/lib/tracker.sh, BH-4075). Functions trk_gh_*, context TRK_SLUG.
# Every call goes through bin/lib/gh-rest.sh, so its three rcs (0, 44 absent,
# 75 unverifiable) reach the caller and a rate limit is never read as absent.
#
# Sourced, never executed: no `set -e`, no `exit`, nothing at source time but
# the guarded source of the REST helpers it needs.
#
# What GitHub does not have, the adapter says so rather than inventing it:
# waitingOn and triageVerdict are null, a comment is never internal, the key is
# GitHub's own `#<n>` reference, and link_pr is a `PR: <url>` comment (the REST
# issue API has no PR-link field; the PR body's `#n` is GitHub's own link).
_trk_gh_here="$(dirname "${BASH_SOURCE[0]}")"
if ! command -v gh_rest >/dev/null 2>&1 && [ -r "$_trk_gh_here/../gh-rest.sh" ]; then
  # shellcheck source=bin/lib/gh-rest.sh
  . "$_trk_gh_here/../gh-rest.sh"
fi
if ! command -v gh_rest_issue_list >/dev/null 2>&1 && [ -r "$_trk_gh_here/../gh-rest-list.sh" ]; then
  # shellcheck source=bin/lib/gh-rest-list.sh
  . "$_trk_gh_here/../gh-rest-list.sh"
fi
unset _trk_gh_here

# The write log and the dry-run test, as bin/lib/tracker.sh defines them. A
# script that sources this adapter alone (bin/lead-enqueue.sh) had neither, so
# TRK_DRY=1 still wrote (BH-11869). A caller's own definition is kept.
declare -F _trk_logw >/dev/null || _trk_logw() {
  [ -n "${TRK_LOG:-}" ] && printf '%s\n' "$1" >> "$TRK_LOG"
  [ "${TRK_DRY:-0}" = 1 ] && printf 'DRYRUN %s\n' "$1"
  return 0
}
declare -F _trk_dry >/dev/null || _trk_dry() { [ "${TRK_DRY:-0}" = 1 ]; }

# The labels expression bin/lib/fc-issues.sh and bin/kind-gate.sh read with:
# gh's [{"name":"x"}] and a bare ["x"] both.
_TRK_GH_LABELS='[(.labels // [])[]? | if type=="object" then (.name // "") else tostring end]'

_trk_gh_ok() { # _trk_gh_ok <num> — slug and number well-formed
  command -v gh_rest >/dev/null 2>&1 || return 1
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "${1:-}" =~ ^[0-9]+$ ]]
}

# _trk_gh_fail <gh_rest rc> — a failed call onto the contract. 44 is 1 (the
# ticket is not there). A 4xx GitHub answered on purpose (422, a 403 that is not
# a rate limit) is 1. Everything else gh_rest calls 75 stays 75: a rate limit, a
# 5xx, no answer at all.
_trk_gh_fail() {
  case "${1:-1}" in
    44) return 1 ;;
    75)
      case "${GH_REST_STATUS:-000}:${GH_REST_REASON:-}" in
        429:*|403:rate-limit) return 75 ;;
        4??:*) return 1 ;;
      esac
      return 75 ;;
  esac
  return 1
}

# _trk_gh_norm <issue file> <comments file> — the normalized ticket. A comment
# with no id is rc 1 (bin/lib/tracker.sh, THE NORMALIZED TICKET).
_trk_gh_norm() {
  if ! jq -e 'all(.[]; .id != null)' "$2" >/dev/null 2>&1; then
    printf 'tracker: #%s has a comment with no id\n' "$(jq -r '.number' "$1" 2>/dev/null)" >&2
    return 1
  fi
  jq -c --slurpfile cs "$2" "{id: (.number | tostring), key: (\"#\" + (.number | tostring)),
      title: (.title // \"\"), body: (.body // \"\"), status: (.state // null),
      state: (if .state == \"closed\" then \"closed\" else \"open\" end),
      labels: $_TRK_GH_LABELS, waitingOn: null, triageVerdict: null, url: (.html_url // null),
      comments: [(\$cs[0] // [])[] | {id: (.id | tostring), author: (.user.login // null), body: (.body // \"\"),
                 createdAt: (.created_at // null), internal: false}]}" "$1" 2>/dev/null
}

# trk_gh_issue_raw <n> — the ONE issue GET, raw body on stdout, gh_rest's rc.
trk_gh_issue_raw() {
  _trk_gh_ok "${1:-}" || return 1
  gh_rest GET "repos/$TRK_SLUG/issues/$1"
}

# trk_gh_issue_field <n> <jq filter> — one value from the single issue GET
# (_gh_rest_field: 0 with the value, 44 absent, 75 unreadable or empty). rc 1
# and no call on a bad slug or number, an empty filter or no _gh_rest_field.
trk_gh_issue_field() {
  _trk_gh_ok "${1:-}" && [ -n "${2:-}" ] || return 1
  command -v _gh_rest_field >/dev/null 2>&1 || return 1
  _gh_rest_field "repos/$TRK_SLUG/issues/$1" "$2"
}

# trk_gh_labels <n> — the issue's label names, one per line, from the single
# GET (no comment read: bin/lib/fc-issues.sh's parent-label read must not cost
# a second call). Prints nothing on a failed read; rc as trk_gh_issue_raw.
trk_gh_labels() {
  local t rc=0
  t=$(mktemp "${TMPDIR:-/tmp}/trk-gh.XXXXXX") || return 1
  trk_gh_issue_raw "${1:-}" > "$t" || rc=$?
  [ "$rc" = 0 ] && jq -r "$_TRK_GH_LABELS | .[]" "$t" 2>/dev/null
  rm -f "$t"
  return "$rc"
}

# trk_gh_list — the issues list. TRK_LIST_STATE / TRK_LIST_LABEL /
# TRK_LIST_SINCE (bin/lib/tracker.sh) become the state, labels and since
# params; with none set it is the request of today (open, ai-build). The same
# list helper gh_rest_issue_list uses. TRK_LIST_MAX is the row cap (fallback
# 200); at the cap, or at the helper's ten-page stop, TRK_LIST_CAPPED is 1.
trk_gh_list() {
  local t rc=0 max="${TRK_LIST_MAX:-}"
  local -a a
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && command -v _gh_rest_list >/dev/null 2>&1 || return 1
  a=(-f "state=${TRK_LIST_STATE:-open}" -f "labels=${TRK_LIST_LABEL:-ai-build}")
  [ -n "${TRK_LIST_SINCE:-}" ] && a+=(-f "since=$TRK_LIST_SINCE")
  # The fallback of the caller's list knob, which arrives as TRK_LIST_MAX.
  [[ "$max" =~ ^[1-9][0-9]{0,3}$ ]] || max=200
  t=$(mktemp "${TMPDIR:-/tmp}/trk-gh.XXXXXX") || return 1
  _gh_rest_list "$TRK_SLUG" issues "$max" 'select(.pull_request == null)' "${a[@]}" > "$t" || rc=$?
  if [ "$rc" != 0 ]; then rm -f "$t"; _trk_gh_fail "$rc"; return $?; fi
  jq -c "${_TRK_ISO_JQ:-} [.[] | {id: (.number | tostring), key: (\"#\" + (.number | tostring)), title: (.title // \"\"),
      status: (.state // null), labels: $_TRK_GH_LABELS, waitingOn: null, triageVerdict: null,
      url: (.html_url // null), updatedAt: (.updated_at | trk_iso),
      state: (if .state == \"closed\" then \"closed\" else \"open\" end),
      commentCount: (.comments | if type == \"number\" then . else null end)}]" "$t" 2>/dev/null || rc=1
  # shellcheck disable=SC2034 # read by tracker_list's caller
  if [ "${GH_REST_LIST_STOPPED:-0}" = 1 ] || [ "$(jq length "$t" 2>/dev/null || echo 0)" -ge "$max" ]; then TRK_LIST_CAPPED=1; fi
  rm -f "$t"
  return "$rc"
}

# trk_gh_list_raw <max> — the issues list with each row as GitHub answers it
# (bodies kept, pull requests dropped), for a lane that reads its own markers
# in issue bodies (bin/staff/inspector-lever.sh, BH-9419). TRK_LIST_STATE
# (open) and TRK_LIST_LABEL (ai-build) as trk_gh_list. At most <max> rows; the
# list helper stops at 10 pages (1000 rows). rc as gh_rest_issue_list (0, 44,
# 75); 1 and no call on a bad slug or <max>. Never in a subshell, so
# GH_REST_STATUS stays set for the caller.
trk_gh_list_raw() {
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "${1:-}" =~ ^[0-9]+$ ]] \
    && command -v gh_rest_issue_list >/dev/null 2>&1 || return 1
  gh_rest_issue_list "$TRK_SLUG" "${TRK_LIST_STATE:-open}" "${TRK_LIST_LABEL:-ai-build}" "$1"
}

# trk_gh_issue_page <page> — one raw page (per_page=100) of the OPEN ai-build
# issues list, exactly as gh_rest answers it (BH-8497's paged board read in
# bin/lib/triage-board-pages.sh). The args keep the order that read used, so
# each page keeps its own ETag cache entry. rc as gh_rest; 1 on a bad slug or
# page number.
trk_gh_issue_page() {
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "${1:-}" =~ ^[1-9][0-9]*$ ]] || return 1
  gh_rest GET "repos/$TRK_SLUG/issues" -f labels=ai-build -f state=open -F per_page=100 -F "page=$1"
}

# trk_gh_open_issue_page <page> — one raw page (per_page=100) of ALL open
# issues, with NO label filter (pull requests are in it, as GitHub lists them),
# exactly as gh_rest answers it. For a caller that finds its own issue by a body
# marker whatever its labels: bin/nightly-ticket.sh's report tracking issue
# (BH-10020), which a split leaves open with ai-build taken off. rc as gh_rest;
# 1 on a bad slug or page number.
trk_gh_open_issue_page() {
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [[ "${1:-}" =~ ^[1-9][0-9]*$ ]] || return 1
  GH_REASON=backstop gh_rest GET "repos/$TRK_SLUG/issues" -f state=open -F per_page=100 -F "page=$1"
}

# trk_gh_issues_since_page <since-iso> <page> — one raw page (per_page=100) of
# ALL issues of $TRK_SLUG, every state and every label, pull requests included
# as GitHub lists them, updated at or after <since>, oldest change first. For a
# caller that keeps a watermark over every issue (bin/issue-state-ledger.sh,
# BH-938, BH-11451). The query stays in the path in the order the ledger always
# sent it, so the request and its ETag cache key do not change. rc as gh_rest
# (75 = rate limited); 1 and no call on a bad slug, a since that is not
# `YYYY-MM-DDTHH:MM:SSZ`, or a page outside 1..9999.
trk_gh_issues_since_page() {
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
    && [[ "${1:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    && [[ "${2:-}" =~ ^[1-9][0-9]{0,3}$ ]] || return 1
  GH_REASON=backstop gh_rest GET "repos/$TRK_SLUG/issues?state=all&since=$1&sort=updated&direction=asc&per_page=100&page=$2"
}

# trk_gh_comments_page <n> <page> — one raw page (per_page=100) of issue <n>'s
# comments, exactly as gh_rest answers it (html_url included), for a caller
# that pages the thread itself (bin/web-task.sh's dedup read, BH-7919). rc as
# gh_rest; 1 on a bad slug, number or page.
trk_gh_comments_page() {
  _trk_gh_ok "${1:-}" && [[ "${2:-}" =~ ^[1-9][0-9]*$ ]] || return 1
  gh_rest GET "repos/$TRK_SLUG/issues/$1/comments?per_page=100&page=$2"
}

# trk_gh_comments_first <n> — the first raw page (per_page=100) of issue <n>'s
# comments with NO page parameter: the exact URL bin/lead-review.sh review_one
# sent before BH-11452, so its gh stubs and ETag keys see no change. Read by
# lr_thread_read (bin/lib/lead-review/ticket-thread.sh). rc as gh_rest; 1 on a
# bad slug or number.
trk_gh_comments_first() {
  _trk_gh_ok "${1:-}" || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues/$1/comments?per_page=100"
}

# trk_gh_comments_since <n> <since-iso> — one raw page (per_page=100) of issue
# <n>'s comments made or edited at or after <since-iso> (GitHub's own `since`
# filter), exactly as gh_rest answers it, for bin/human-gate-sweep.sh's reply
# and done-step reads (BH-9581). rc as gh_rest; 1 on a bad slug, number or
# timestamp.
trk_gh_comments_since() {
  _trk_gh_ok "${1:-}" && [[ "${2:-}" =~ ^[0-9][0-9TZ:.+-]*$ ]] || return 1
  gh_rest GET "repos/$TRK_SLUG/issues/$1/comments?since=$2&per_page=100"
}

# BH-11526: four reads moved from the stuck-work, utilization and dequeue-watch
# libs. Each path is the one the caller sent before, so its ETag cache key does
# not change. The caller's GH_REASON passes through (unset logs as `none`). rc
# as gh_rest; 1 and no call on a bad slug or argument. Never in a subshell, so
# GH_REST_STATUS stays set for the caller.

# trk_gh_issue_page_oldest <page> — one raw page (per_page=100) of the OPEN
# ai-build issues, oldest created first (bin/lib/stuck-work/facts-ticket.sh:
# its item cap keeps the oldest). Page 1..9999.
trk_gh_issue_page_oldest() {
  command -v gh_rest >/dev/null 2>&1 && [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
    && [[ "${1:-}" =~ ^[1-9][0-9]{0,3}$ ]] || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues?labels=ai-build&state=open&sort=created&direction=asc&per_page=100&page=$1"
}

# trk_gh_comments_since_page <n> <since-iso> <page> — one raw page
# (per_page=100) of issue <n>'s comments made or edited at or after <since>
# (`YYYY-MM-DDTHH:MM:SSZ` only), for facts-ticket.sh's incremental thread read.
trk_gh_comments_since_page() {
  _trk_gh_ok "${1:-}" && [[ "${2:-}" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] \
    && [[ "${3:-}" =~ ^[1-9][0-9]{0,3}$ ]] || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues/$1/comments?since=$2&per_page=100&page=$3"
}

# trk_gh_label_open_page <label> — one raw page (per_page=100) of the OPEN
# issues AND pull requests that carry <label>, as GitHub lists them
# (bin/lib/dequeue-watch/gather.sh's merge-queue and dequeued lists). The label
# is 1-100 of [A-Za-z0-9_.:-], so it cannot add a query parameter.
trk_gh_label_open_page() {
  command -v gh_rest >/dev/null 2>&1 && [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
    && [[ "${1:-}" =~ ^[A-Za-z0-9_.:-]{1,100}$ ]] || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues?labels=$1&state=open&per_page=100"
}

# trk_gh_issue_comment_get <comment-id> — the ONE GET of an issue or PR
# comment by id (bin/lib/dequeue-watch/gather.sh's Mergify payload read).
trk_gh_issue_comment_get() {
  _trk_gh_ok "${1:-}" || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues/comments/$1"
}

# Two thread reads for the gate-self-comments and stall-alerts libs. Each
# sends the request its caller sent before, in the same argument form, so the
# ETag cache key and the gh-rest ledger path do not change. The caller's
# GH_REASON passes through (unset logs as `none`). rc as gh_rest; 1 and no
# call on a bad slug or argument. Never in a subshell, so GH_REST_STATUS stays
# set for the caller.

# trk_gh_comments_since_form <n> <since-iso> <page> — one raw page
# (per_page=100) of issue <n>'s comments made or edited at or after <since>,
# sent as form args (bin/lib/gate-self-comments.sh). The since is a timestamp
# (a fraction or an offset is kept); the page is 1..9999.
trk_gh_comments_since_form() {
  _trk_gh_ok "${1:-}" && [[ "${2:-}" =~ ^[0-9][0-9TZ:.+-]*$ ]] \
    && [[ "${3:-}" =~ ^[1-9][0-9]{0,3}$ ]] || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues/$1/comments" -f since="$2" -F per_page=100 -F page="$3"
}

# trk_gh_hold_search_raw — the ONE search of the open ai-build issues of
# $TRK_SLUG with HOLD in a comment, oldest update first, 100 items
# (bin/lib/stall-alerts.sh stall_hold_candidates).
trk_gh_hold_search_raw() {
  command -v gh_rest >/dev/null 2>&1 && [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "search/issues?q=repo:$TRK_SLUG+is:issue+is:open+label:ai-build+HOLD+in:comments&sort=updated&order=asc&per_page=100"
}

# BH-11619: four thread reads for the prebuild-repro, trigger-actor and
# plan-blocked libs. Each sends the request its caller sent before, in the same
# argument form and query order, so the ETag cache key and the gh-rest ledger
# path do not change. The caller's GH_REASON passes through (unset logs as
# `none`). rc as gh_rest; 1 and no call on a bad slug or argument. Never in a
# `$( )` subshell, so GH_REST_STATUS stays set for the caller.

# trk_gh_comments_form <n> [<page>] — one raw page (per_page=100) of issue
# <n>'s comments, sent as form args (bin/lib/prebuild-repro/thread.sh and
# stop.sh). With no page, no page arg is sent (GitHub's page 1). Page 1..9999.
trk_gh_comments_form() {
  _trk_gh_ok "${1:-}" || return 1
  if [ "$#" -lt 2 ]; then
    GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues/$1/comments" -F per_page=100
    return
  fi
  [[ "${2:-}" =~ ^[1-9][0-9]{0,3}$ ]] || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues/$1/comments" -F per_page=100 -F page="$2"
}

# trk_gh_events_page <n> <page> — one raw page (per_page=100) of issue <n>'s
# events (bin/lib/trigger-actor.sh ta_gh_trigger). GitHub only: the jira and
# linear adapters have no event list. Page 1..9999.
trk_gh_events_page() {
  _trk_gh_ok "${1:-}" && [[ "${2:-}" =~ ^[1-9][0-9]{0,3}$ ]] || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues/$1/events?per_page=100&page=$2"
}

# trk_gh_comments_page_since <n> <since> <page> — one raw page (per_page=100)
# of issue <n>'s comments made or edited at or after <since>, in the query
# order of bin/lib/trigger-actor.sh _ta_rearm_at (per_page, since, page;
# trk_gh_comments_since_page sends since first, a different ETag key). The
# since is a timestamp (a fraction or an offset is kept); the page is 1..9999.
trk_gh_comments_page_since() {
  _trk_gh_ok "${1:-}" && [[ "${2:-}" =~ ^[0-9][0-9TZ:.+-]*$ ]] \
    && [[ "${3:-}" =~ ^[1-9][0-9]{0,3}$ ]] || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "repos/$TRK_SLUG/issues/$1/comments?per_page=100&since=$2&page=$3"
}

# trk_gh_comments_since_field <n> <since> <jq filter> — one value from one
# page (per_page=100) of issue <n>'s comments made or edited at or after
# <since> (bin/lib/plan-blocked.sh _pb_answers_since). rc as _gh_rest_field
# (0 with the value, 44 absent, 75 unreadable); 1 and no call on a bad slug,
# number or since, an empty filter, or no _gh_rest_field.
trk_gh_comments_since_field() {
  declare -F _gh_rest_field >/dev/null || return 1
  _trk_gh_ok "${1:-}" && [[ "${2:-}" =~ ^[0-9][0-9TZ:.+-]*$ ]] && [ -n "${3:-}" ] || return 1
  GH_REASON="${GH_REASON:-}" _gh_rest_field "repos/$TRK_SLUG/issues/$1/comments?since=$2&per_page=100" "$3"
}

# trk_gh_search_issues <q> — one raw page (per_page=100) of GET search/issues
# for the query <q>, exactly as gh_rest answers it, and gh_rest's own rc
# (bin/lib/epic-blocker.sh's "Part of #N" / "epic #N" child search, BH-9513).
# The argument order is the one the lib sent before, so its ETag cache entry
# stays the same. rc 1 and no call on an empty <q> or no gh_rest.
trk_gh_search_issues() {
  command -v gh_rest >/dev/null 2>&1 && [ -n "${1:-}" ] || return 1
  gh_rest GET search/issues -f "q=$1" -F per_page=100
}

# trk_gh_search_page <q> <page> — one raw page (per_page=100) of GET
# search/issues for the query <q>, sent as one path with the query in it
# (bin/staff/mr-red-collect.d/20-pr-red.sh's approved-PR search, BH-9541), so
# its ETag cache key stays the one the collector used before. <q> is already
# URL-safe (letters, digits and _.:/+-); the page is 1..99. rc as gh_rest; 1 and
# no call on a bad <q> or page, or no gh_rest.
trk_gh_search_page() {
  command -v gh_rest >/dev/null 2>&1 && [[ "${1:-}" =~ ^[A-Za-z0-9_.:/+-]+$ ]] \
    && [[ "${2:-}" =~ ^[1-9][0-9]?$ ]] || return 1
  GH_REASON="${GH_REASON:-}" gh_rest GET "search/issues?q=$1&per_page=100&page=$2"
}

# trk_gh_sub_issues <n> — one raw page (per_page=100) of issue <n>'s sub-issues
# and gh_rest's own rc: 44 when the repo has no sub-issues for it
# (bin/lib/epic-blocker.sh, BH-9513). rc 1 on a bad slug or number.
trk_gh_sub_issues() {
  _trk_gh_ok "${1:-}" || return 1
  gh_rest GET "repos/$TRK_SLUG/issues/$1/sub_issues" -F per_page=100
}

# trk_gh_comment_raw <n> <bodyfile> — trk_gh_comment, but the POST's raw answer
# (the new comment's id and html_url) on stdout and gh_rest's own rc, for a
# caller that links the comment it posted (bin/web-task.sh, BH-7919). A dry run
# logs the write, prints DRYRUN, sends nothing and is rc 0.
trk_gh_comment_raw() {
  local n="${1:-}" f="${2:-}"
  _trk_gh_ok "$n" && [ -r "$f" ] || return 1
  _trk_logw "gh api -X POST repos/$TRK_SLUG/issues/$n/comments -F body=@$f"
  _trk_dry && return 0
  gh_rest POST "repos/$TRK_SLUG/issues/$n/comments" -F "body=@$f"
}

# trk_gh_comment_edit <comment-id> <bodyfile> — replace the body of one
# existing issue comment (PATCH issues/comments/<id>), the raw answer on stdout
# and gh_rest's own rc: 44 when the comment is gone (bin/ticket-status-comment.sh,
# BH-9503, edits its one status comment in place). rc 1 and no call on a bad
# slug or id or an unreadable file. A dry run logs, prints DRYRUN, sends
# nothing and is rc 0.
trk_gh_comment_edit() {
  local id="${1:-}" f="${2:-}"
  _trk_gh_ok "$id" && [ -r "$f" ] || return 1
  _trk_logw "gh api -X PATCH repos/$TRK_SLUG/issues/comments/$id -F body=@$f"
  _trk_dry && return 0
  gh_rest PATCH "repos/$TRK_SLUG/issues/comments/$id" -F "body=@$f"
}

# trk_gh_close_completed <n> — close issue <n> as completed (state_reason
# completed, which trk_gh_transition does not send). gh_rest's own rc and its
# raw answer on stdout; the caller re-reads the state to prove the close took
# (bin/lib/plan-blocked-stop.sh, BH-7919). A dry run logs, sends nothing, rc 0.
trk_gh_close_completed() {
  _trk_gh_ok "${1:-}" || return 1
  _trk_logw "gh api -X PATCH repos/$TRK_SLUG/issues/$1 -f state=closed -f state_reason=completed"
  _trk_dry && return 0
  gh_rest PATCH "repos/$TRK_SLUG/issues/$1" -f state=closed -f state_reason=completed
}

# trk_gh_read <n> — the issue and its whole thread. A thread at the comment
# cap is a PARTIAL read and answers 1: never decide on a truncated thread.
trk_gh_read() {
  local n="${1:-}" t c rc=0 cnt cap=200
  _trk_gh_ok "$n" && command -v gh_rest_issue_comments >/dev/null 2>&1 || return 1
  t=$(mktemp "${TMPDIR:-/tmp}/trk-gh.XXXXXX") || return 1
  c=$(mktemp "${TMPDIR:-/tmp}/trk-gh.XXXXXX") || { rm -f "$t"; return 1; }
  gh_rest GET "repos/$TRK_SLUG/issues/$n" > "$t" || rc=$?
  [ "$rc" = 0 ] && { gh_rest_issue_comments "$TRK_SLUG" "$n" "$cap" > "$c" || rc=$?; }
  if [ "$rc" != 0 ]; then rm -f "$t" "$c"; _trk_gh_fail "$rc"; return $?; fi
  cnt=$(jq 'length' "$c" 2>/dev/null)
  case "$cnt" in ''|*[!0-9]*) rm -f "$t" "$c"; return 1 ;; esac
  if [ "$cnt" -ge "$cap" ]; then
    printf 'tracker: #%s has %s+ comments, the thread was not read to the end\n' "$n" "$cnt" >&2
    rm -f "$t" "$c"; return 1
  fi
  _trk_gh_norm "$t" "$c" || rc=1
  rm -f "$t" "$c"
  return "$rc"
}

trk_gh_comment() {
  local n="${1:-}" f="${2:-}" rc=0
  _trk_gh_ok "$n" && [ -r "$f" ] || return 1
  _trk_logw "gh api -X POST repos/$TRK_SLUG/issues/$n/comments -F body=@$f"
  _trk_dry && return 0
  gh_rest POST "repos/$TRK_SLUG/issues/$n/comments" -F "body=@$f" >/dev/null || rc=$?
  [ "$rc" = 0 ] || { _trk_gh_fail "$rc"; return $?; }
  return 0
}

# trk_gh_transition <n> <open|closed> — rc 0 only when GitHub's answer says the
# issue is now in that state: a 200 that did not move it is a failure.
trk_gh_transition() {
  local n="${1:-}" s="${2:-}" t rc=0 seen
  case "$s" in open|closed) ;; *) return 3 ;; esac
  _trk_gh_ok "$n" || return 1
  _trk_logw "gh api -X PATCH repos/$TRK_SLUG/issues/$n -f state=$s"
  _trk_dry && return 0
  t=$(mktemp "${TMPDIR:-/tmp}/trk-gh.XXXXXX") || return 1
  gh_rest PATCH "repos/$TRK_SLUG/issues/$n" -f "state=$s" > "$t" || rc=$?
  if [ "$rc" != 0 ]; then rm -f "$t"; _trk_gh_fail "$rc"; return $?; fi
  seen=$(jq -r '.state // empty' "$t" 2>/dev/null); rm -f "$t"
  [ "$seen" = "$s" ] || return 1
  return 0
}

_trk_gh_label_ok() { [ -n "${1:-}" ] && [ "${#1}" -le 100 ]; }

trk_gh_label_add() {
  local n="${1:-}" l="${2:-}" rc=0
  _trk_gh_ok "$n" && _trk_gh_label_ok "$l" || return 1
  _trk_logw "gh api -X POST repos/$TRK_SLUG/issues/$n/labels -f labels[]=$l"
  _trk_dry && return 0
  gh_rest POST "repos/$TRK_SLUG/issues/$n/labels" -f "labels[]=$l" >/dev/null || rc=$?
  [ "$rc" = 0 ] || { _trk_gh_fail "$rc"; return $?; }
  return 0
}

# trk_gh_label_remove <n> <label> — gh_rest's rc UNCHANGED: 44 is "it was not
# there", which two callers read as success and log differently.
trk_gh_label_remove() {
  local n="${1:-}" l="${2:-}" enc rc=0
  _trk_gh_ok "$n" && _trk_gh_label_ok "$l" || return 1
  enc=$(jq -rn --arg l "$l" '$l | @uri') || return 1
  _trk_logw "gh api -X DELETE repos/$TRK_SLUG/issues/$n/labels/$enc"
  _trk_dry && return 0
  gh_rest DELETE "repos/$TRK_SLUG/issues/$n/labels/$enc" >/dev/null || rc=$?
  return "$rc"
}

# trk_gh_create <payload-json> <out> — POST a new issue from a JSON payload
# file ({title, body, labels}); GitHub's answer goes to <out>. Not in a
# subshell, so GH_REST_STATUS stays set for the caller's 201 check (BH-8706).
trk_gh_create() {
  local p="${1:-}" o="${2:-}" rc=0
  command -v gh_rest >/dev/null 2>&1 && [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
    && [ -r "$p" ] && [ -n "$o" ] || return 1
  _trk_logw "gh api -X POST repos/$TRK_SLUG/issues --input $p"
  _trk_dry && return 0
  gh_rest POST "repos/$TRK_SLUG/issues" --input "$p" > "$o" || rc=$?
  [ "$rc" = 0 ] || { _trk_gh_fail "$rc"; return $?; }
  return 0
}

trk_gh_link_pr() {
  local n="${1:-}" url="${2:-}" f rc=0
  [[ "$url" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+$ ]] || return 1
  _trk_gh_ok "$n" || return 1
  f="${TRK_REQ_FILE:-}"
  [ -n "$f" ] || { f=$(mktemp "${TMPDIR:-/tmp}/trk-gh.XXXXXX") || return 1; }
  printf 'PR: %s\n' "$url" > "$f" || return 1
  trk_gh_comment "$n" "$f" || rc=$?
  [ -n "${TRK_REQ_FILE:-}" ] || rm -f "$f"
  return "$rc"
}

# trk_gh_close_out <n> <bodyfile> [<status>] — the what-shipped comment, THEN
# the close. A comment that did not post stops it: a closed issue with no
# comment saying what shipped is the thing the SOP forbids.
trk_gh_close_out() {
  local rc=0
  trk_gh_comment "${1:-}" "${2:-}" || return $?
  trk_gh_transition "${1:-}" "${3:-closed}" || rc=$?
  return "$rc"
}

# trk_gh_create_ticket — the new tracker_create form (bin/lib/tracker.sh,
# BH-7922). One POST of {title, body, labels} built by jq (the body, footers
# included, from TRK_CREATE_BODY). GitHub's relations are the text footers.
# Prints {id, key, url, relationErrors: []}; rc 1 and one stderr line for a
# 2xx that named no issue number; the call's rc otherwise.
# TRK_GH_CREATE_STRICT (optional context, BH-11512): 1 counts only a 201 (the
# status GitHub answers a create with); any other 2xx is rc 1 and one stderr
# line. Unset: every 2xx with a number counts, as before.
# bin/lib/lookback-file.sh sets it; every other caller leaves it unset.
trk_gh_create_ticket() {
  local req resp rc=0 n url
  command -v gh_rest >/dev/null 2>&1 && [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] \
    && [ -n "${TRK_CREATE_TITLE:-}" ] && [ -r "${TRK_CREATE_BODY:-}" ] || return 1
  req="${TRK_REQ_FILE:-}"
  [ -n "$req" ] || { req=$(mktemp "${TMPDIR:-/tmp}/trk-gh.XXXXXX") || return 1; }
  jq -n --arg t "$TRK_CREATE_TITLE" --rawfile b "$TRK_CREATE_BODY" --arg l "${TRK_CREATE_LABELS:-}" \
    '{title: $t, body: $b, labels: ($l | split("\n") | map(select(. != "")))}' > "$req" 2>/dev/null \
    || { [ -n "${TRK_REQ_FILE:-}" ] || rm -f "$req"; return 1; }
  _trk_logw "gh api -X POST repos/$TRK_SLUG/issues --input $req"
  if _trk_dry; then [ -n "${TRK_REQ_FILE:-}" ] || rm -f "$req"; return 0; fi
  # Not in a subshell: _trk_gh_fail reads GH_REST_STATUS / GH_REST_REASON.
  resp=$(mktemp "${TMPDIR:-/tmp}/trk-gh.XXXXXX") || { [ -n "${TRK_REQ_FILE:-}" ] || rm -f "$req"; return 1; }
  gh_rest POST "repos/$TRK_SLUG/issues" --input "$req" > "$resp" || rc=$?
  [ -n "${TRK_REQ_FILE:-}" ] || rm -f "$req"
  if [ "$rc" != 0 ]; then rm -f "$resp"; _trk_gh_fail "$rc"; return $?; fi
  if [ "${TRK_GH_CREATE_STRICT:-}" = 1 ] && [ "${GH_REST_STATUS:-}" != 201 ]; then
    rm -f "$resp"
    printf 'tracker: github-issues create answered HTTP %s, not 201; not counted as a create\n' "${GH_REST_STATUS:-2xx}" >&2
    return 1
  fi
  n=$(jq -r '.number // empty | tostring' "$resp" 2>/dev/null)
  url=$(jq -r '.html_url // empty' "$resp" 2>/dev/null)
  rm -f "$resp"
  if ! [[ "$n" =~ ^[0-9]+$ ]]; then
    printf 'tracker: github-issues create answered HTTP %s with no issue number; the ticket may exist\n' "${GH_REST_STATUS:-2xx}" >&2
    return 1
  fi
  jq -nc --arg n "$n" --arg u "$url" '{id: $n, key: ("#" + $n), url: (if $u == "" then null else $u end), relationErrors: []}'
}

# trk_gh_search — tracker_search on GitHub: one page of search/issues for
# `repo:<slug> is:issue in:title "<query>"` (all states; a `"` in the query is
# dropped), as tracker_list rows. bin/lib/tracker.sh keeps the title matches.
trk_gh_search() {
  local q raw rc=0
  [[ "${TRK_SLUG:-}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] && [ -n "${TRK_SEARCH_Q:-}" ] || return 1
  q="${TRK_SEARCH_Q//\"/}"
  [ -n "${q//[[:space:]]/}" ] || { printf 'tracker: github-issues search query has no word to search\n' >&2; return 1; }
  raw=$(mktemp "${TMPDIR:-/tmp}/trk-gh.XXXXXX") || return 1
  trk_gh_search_issues "repo:$TRK_SLUG is:issue in:title \"$q\"" > "$raw" || rc=$?
  if [ "$rc" != 0 ]; then rm -f "$raw"; _trk_gh_fail "$rc"; return $?; fi
  jq -c "${_TRK_ISO_JQ:-} if (.items | type) != \"array\" then error(\"no items\") else . end
    | [.items[] | select(.pull_request == null) | {id: (.number | tostring), key: (\"#\" + (.number | tostring)), title: (.title // null),
      status: (.state // null), labels: $_TRK_GH_LABELS, waitingOn: null, triageVerdict: null,
      url: (.html_url // null), updatedAt: (.updated_at | trk_iso),
      state: (if .state == \"closed\" then \"closed\" else \"open\" end),
      commentCount: (.comments | if type == \"number\" then . else null end)}]" "$raw" 2>/dev/null || rc=1
  rm -f "$raw"
  return "$rc"
}
