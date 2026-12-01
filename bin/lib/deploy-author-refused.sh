# shellcheck shell=bash
# bin/lib/deploy-author-refused.sh - DID THE DEPLOY HOST REFUSE THE COMMIT
# AUTHOR OF THIS HEAD? (BH-10978, #9211 item 4). Sourced; defines functions
# only; no side effect at source time; never exits.
#
# Vercel refuses to deploy a commit whose author email is not a verified
# account in the team: its commit status (or its vercel[bot] PR comment) says
# "GitHub couldn't verify an account for commit <sha>". That is an identity
# block, not a code red. A rerun, a fix round or a rebuild commits with the
# same identity and cannot clear it.
#
# ONE READER OF GITHUB. Only the merge conductor calls dar_check (fragment
# bin/merge-conductor.d/bh-10978-deploy-author-refused.sh); it parks the row
# BLOCKED_HUMAN `deploy-author-refused: ... head=<sha8>`. The blocked-resolver
# and the review autopilot call dar_row_parked, a local read of that row file
# (state/merge-conductor/pr-state.tsv, on the hub with all three lanes).
#
# dar_re — prints the refusal regex (jq test, case-insensitive). Read order:
#   lane_knob merge-conductor MC_DEPLOY_AUTHOR_RE <project> (project =
#   DAR_PROJECT, else P), the env var, then the fallback. A regex that does not
#   compile reads as the fallback. The `.` in `couldn.t` matches the plain and
#   the curly apostrophe.
#
# dar_check <slug> <sha> [<num>] — CALL AS A PLAIN COMMAND, never in `$( )`,
#   so GH_REST_STATUS survives for the caller's log line
#   (tests/gh-rest-no-subshell-lint.sh). Result: DAR_MSG (the matched bot
#   text, one line, at most 300 chars) and DAR_WHY (what was read, or why the
#   read failed).
#   Read 1: the commit statuses of <sha>. A status whose context starts with
#     `vercel` (any case), with state failure or error, and whose description
#     matches dar_re is a refusal.
#   Read 2 (only when read 1 found none and <num> is given): the PR's issue
#     comments. A comment by vercel[bot] whose body matches dar_re AND names
#     the head (its first 7 chars) is a refusal. A comment for an older head
#     or by another author is not.
#   rc 0 refused | 1 not refused | 75 a read failed, did not parse, or ran past
#   MC_REST_PAGES_MAX (default 30) pages. rc 75 is never "not refused".
#
# dar_row_parked <rows-file> <key> [<head>] — no gh read. rc 0 when the rows
#   file has a line whose field 1 is <key> exactly (owner/repo#num), field 2 is
#   BLOCKED_HUMAN and field 7 starts with `deploy-author-refused:`, and, when
#   <head> is given, field 4 is <head> or field 7 holds `head=<head:0:8>`.
#   Sets DAR_ROW_WHY (field 7, one line, at most 300 chars). rc 1 otherwise,
#   also when the file is absent or unreadable (fail-open: the caller does
#   what it did before).
# Tests: tests/deploy-author-refused.bh-10978-test.sh.

# fallback: settings row lane.merge-conductor[.<project>].mc_deploy_author_re
# (catalog/lanes.d/merge-conductor.knobs.d/MC_DEPLOY_AUTHOR_RE.json)
DAR_RE_FALLBACK='couldn.t verify an account|blocks this deployment before it can verify the commit author'

dar_re() {
  local re=""
  if command -v lane_knob >/dev/null 2>&1; then
    re=$(lane_knob merge-conductor MC_DEPLOY_AUTHOR_RE "${DAR_PROJECT:-${P:-}}" 2>/dev/null)
  fi
  [ -n "$re" ] || re="${MC_DEPLOY_AUTHOR_RE:-}"
  if [ -n "$re" ] && ! jq -n --arg re "$re" '"" | test($re; "i")' >/dev/null 2>&1; then re=""; fi
  [ -n "$re" ] || re="$DAR_RE_FALLBACK"
  printf '%s' "$re"
}

# _dar_pages_max — MC_REST_PAGES_MAX, a whole number above 0, else 30.
_dar_pages_max() {
  local m="${MC_REST_PAGES_MAX:-30}"
  case "$m" in ''|*[!0-9]*|0) m=30 ;; esac
  printf '%s' "$m"
}

# _dar_get <path> <out-file> — one gh_rest GET into a file. rc 0 | 75.
_dar_get() {
  local rc=0
  gh_rest GET "$1" > "$2" || rc=$?
  [ "$rc" = 0 ] && return 0
  DAR_WHY="read $1 failed (HTTP ${GH_REST_STATUS:-000})"
  return 75
}

dar_check() {
  local slug="${1:-}" sha="${2:-}" num="${3:-}" re max t p got tot len hit
  DAR_MSG=""; DAR_WHY=""
  [ -n "$slug" ] && [ -n "$sha" ] || { DAR_WHY="no slug or sha"; return 75; }
  command -v gh_rest >/dev/null 2>&1 || { DAR_WHY="no gh_rest"; return 75; }
  re=$(dar_re); max=$(_dar_pages_max)
  t=$(mktemp "${TMPDIR:-/tmp}/dar.XXXXXX") || { DAR_WHY="no temp file"; return 75; }
  # Read 1: the commit statuses, paged up to total_count.
  p=1; got=0; tot=-1
  while :; do
    if [ "$p" -gt "$max" ]; then DAR_WHY="statuses ran past $max pages ($got of $tot)"; rm -f "$t"; return 75; fi
    _dar_get "repos/$slug/commits/$sha/status?per_page=100&page=$p" "$t" || { rm -f "$t"; return 75; }
    if ! len=$(jq -er 'if (.total_count | type) == "number" and (.statuses | type) == "array"
                       then "\(.total_count) \(.statuses | length)" else error("shape") end' "$t" 2>/dev/null); then
      DAR_WHY="statuses page $p unreadable"; rm -f "$t"; return 75
    fi
    [ "$p" = 1 ] && tot="${len% *}"
    len="${len#* }"
    hit=$(jq -r --arg re "$re" '[.statuses[]
        | select(((.context // "") | ascii_downcase | startswith("vercel"))
                 and ((.state // "") == "failure" or (.state // "") == "error")
                 and ((.description // "") | test($re; "i")))
        | .description] | first // empty' "$t" 2>/dev/null) || hit=""
    if [ -n "$hit" ]; then
      DAR_MSG=$(printf '%s' "$hit" | tr '\t\r\n' '   ' | cut -c1-300)
      DAR_WHY="vercel status on ${sha:0:8}"; rm -f "$t"; return 0
    fi
    got=$((got + len))
    { [ "$got" -ge "$tot" ] || [ "$len" = 0 ]; } && break
    p=$((p + 1))
  done
  if [ -z "$num" ]; then DAR_WHY="no refusal status on ${sha:0:8}"; rm -f "$t"; return 1; fi
  # Read 2: the PR's issue comments, a short page ends the list.
  p=1
  while :; do
    if [ "$p" -gt "$max" ]; then DAR_WHY="comments ran past $max pages"; rm -f "$t"; return 75; fi
    _dar_get "repos/$slug/issues/$num/comments?per_page=100&page=$p" "$t" || { rm -f "$t"; return 75; }
    if ! len=$(jq -er 'if type == "array" then length else error("shape") end' "$t" 2>/dev/null); then
      DAR_WHY="comments page $p unreadable"; rm -f "$t"; return 75
    fi
    hit=$(jq -r --arg re "$re" --arg s7 "${sha:0:7}" '[.[]
        | select(((.user.login // "") == "vercel[bot]")
                 and ((.body // "") | test($re; "i"))
                 and ((.body // "") | contains($s7)))
        | (.body | split("\n") | map(select(test($re; "i"))) | first)] | first // empty' "$t" 2>/dev/null) || hit=""
    if [ -n "$hit" ]; then
      DAR_MSG=$(printf '%s' "$hit" | tr '\t\r\n' '   ' | cut -c1-300)
      DAR_WHY="vercel[bot] comment on #$num for ${sha:0:8}"; rm -f "$t"; return 0
    fi
    [ "$len" -lt 100 ] && break
    p=$((p + 1))
  done
  rm -f "$t"
  DAR_WHY="no refusal status or vercel[bot] comment for ${sha:0:8}"
  return 1
}

dar_row_parked() {
  local f="${1:-}" key="${2:-}" head="${3:-}" why
  DAR_ROW_WHY=""
  [ -n "$f" ] && [ -n "$key" ] && [ -r "$f" ] || return 1
  why=$(awk -F'\t' -v k="$key" -v h="$head" '
    $1 == k && $2 == "BLOCKED_HUMAN" && index($7, "deploy-author-refused:") == 1 \
      && (h == "" || $4 == h || index($7, "head=" substr(h, 1, 8)) > 0) { print $7; exit }' "$f" 2>/dev/null) || return 1
  [ -n "$why" ] || return 1
  DAR_ROW_WHY=$(printf '%s' "$why" | tr '\t\r\n' '   ' | cut -c1-300)
  return 0
}
