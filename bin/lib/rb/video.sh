# shellcheck shell=bash
# bin/lib/rb/video.sh — the build hook that writes $BUILD/video-context.json
# before the plan stage (BH-10112 T5). Sourced by bin/lib/rb/plan.sh.
# docs/VIDEO-CONTEXT.md has the format.
#
# rbv_prepare: runs bin/ticket-video-context.sh for this build's ticket.
#   - an in-app board: the script reads the ticket from the board itself.
#   - a Jira or Linear ticket: the read TICKET_FP kept ($BUILD/tracker-ticket.json).
#   - a GitHub issue: the issue and its comments, read here through the
#     tracker seam (bin/lib/tracker/github-issues.sh trk_gh_issue_raw and
#     trk_gh_comments_page), go in as --json-in ($BUILD/video-issue.json).
# The file is written only when at least one video exists. Every run writes
# one pipeline.log line: `video: <board|fallback> N videos`, `video: none` or
# `video: problem <note>`. A resume with the file present does not run it
# again. It never stops the build: a failure is a problem status and an alert
# (bin/lib/video-context.sh vc_alert), and the plan goes on.
# Needs: HARNESS PROJECT TICKET KEY BUILD; optional STAMP.

# rbv_issue_json <out> — the GitHub issue and its comments as one JSON object
# {title, body, comments: [{body, user: {login, type}}]}. rc 1 when this is not
# a GitHub-issue project or a read fails.
rbv_issue_json() {
  local out="$1" repo issue t c rc=0
  repo=$("$HARNESS/bin/fleet-conf.sh" "$PROJECT" repo 2>/dev/null)
  command -v trk_gh_issue_number >/dev/null 2>&1 || . "$HARNESS/bin/lib/tracker.sh" 2>/dev/null || return 1
  issue=$(trk_gh_issue_number "$PROJECT" "$KEY" 2>/dev/null) || return 1
  [ -n "$repo" ] && [ -n "$issue" ] || return 1
  command -v gh_rest >/dev/null 2>&1 || . "$HARNESS/bin/lib/gh-rest.sh" 2>/dev/null || return 1
  declare -F trk_gh_issue_raw >/dev/null 2>&1 || tracker_load github-issues 2>/dev/null || return 1
  local TRK_SLUG="$repo"
  t=$(mktemp "${TMPDIR:-/tmp}/rbv-issue.XXXXXX") || return 1
  c=$(mktemp "${TMPDIR:-/tmp}/rbv-comments.XXXXXX") || { rm -f "$t"; return 1; }
  trk_gh_issue_raw "$issue" > "$t" 2>/dev/null || rc=1
  [ "$rc" = 0 ] && { trk_gh_comments_page "$issue" 1 > "$c" 2>/dev/null || : > "$c"; }
  [ "$rc" = 0 ] && jq -c --slurpfile cm <(jq -c 'if type == "array" then . else [] end' "$c" 2>/dev/null || echo '[]') \
    '{title: (.title // ""), body: (.body // ""),
      comments: [($cm[0] // [])[] | {body: (.body // ""), user: {login: (.user.login // ""), type: (.user.type // "")}}]}' \
    "$t" > "$out.tmp" 2>/dev/null && [ -s "$out.tmp" ] && mv -f "$out.tmp" "$out" || rc=1
  rm -f "$t" "$c" "$out.tmp"
  return "$rc"
}

rbv_prepare() {
  local base prefix out src n note line
  local -a args=()
  local log="$BUILD/pipeline.log" stamp
  stamp=$(command -v STAMP >/dev/null 2>&1 && STAMP || date -u '+%Y-%m-%d %H:%M:%SZ')
  if [ -s "$BUILD/video-context.json" ]; then
    echo "$stamp [$PROJECT/$KEY] video: reused $(jq -r '.source' "$BUILD/video-context.json" 2>/dev/null) $(jq '.videos | length' "$BUILD/video-context.json" 2>/dev/null) videos" >> "$log"
    return 0
  fi
  [ -x "$HARNESS/bin/ticket-video-context.sh" ] || { echo "$stamp [$PROJECT/$KEY] video: none (no bin/ticket-video-context.sh on this box)" >> "$log"; return 0; }
  base=$("$HARNESS/bin/fleet-conf.sh" "$PROJECT" prod 2>/dev/null)
  command -v tracker_board_prefix >/dev/null 2>&1 || . "$HARNESS/bin/lib/tracker.sh" 2>/dev/null || true
  prefix=$(tracker_board_prefix "$PROJECT" 2>/dev/null) || prefix=""
  if [ -s "$BUILD/tracker-ticket.json" ]; then
    args=(--json-in "$BUILD/tracker-ticket.json")
  elif [ -z "$base" ] || [ "$base" = "-" ] || [ -z "$prefix" ] || [ "$prefix" = "-" ]; then
    if [ -s "$BUILD/video-issue.json" ] || rbv_issue_json "$BUILD/video-issue.json"; then
      args=(--json-in "$BUILD/video-issue.json")
    else
      echo "$stamp [$PROJECT/$KEY] video: none (no board and no GitHub issue read)" >> "$log"
      return 0
    fi
  fi
  out=$("$HARNESS/bin/ticket-video-context.sh" "$PROJECT" "$TICKET" --build "$BUILD" "${args[@]}" 2>>"$BUILD/video-context.err") || out=""
  src=$(jq -r '.source // "none"' <<<"$out" 2>/dev/null); src="${src:-none}"
  n=$(jq '.videos | length' <<<"$out" 2>/dev/null); n="${n:-0}"
  note=$(jq -r '.note // ""' <<<"$out" 2>/dev/null)
  if [ "$src" = none ] || [ "$n" = 0 ] && [ "$(jq -r '.videoCheck // "none"' <<<"$out" 2>/dev/null)" != problem ]; then
    line="video: none"
    [ "$src" = board ] && line="video: board 0 videos (videoCheck $(jq -r '.videoCheck' <<<"$out" 2>/dev/null))"
  elif [ "$(jq -r '.videoCheck // ""' <<<"$out" 2>/dev/null)" = problem ]; then
    line="video: problem $src $n videos: $note"
  else
    line="video: $src $n videos"
  fi
  echo "$stamp [$PROJECT/$KEY] $line" >> "$log"
  return 0
}
