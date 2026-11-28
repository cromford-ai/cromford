#!/bin/bash
# shellcheck shell=bash
# bin/lib/unblock/collectors/owed.sh — the OWED family's stall collector for
# the unblock agent (BH-10236). Sourced, never run; nothing runs on source.
#
# WHY. On 2026-11-26, 8 project-3 PRs sat 2 to 27 hours at job stage pr_created
# with a box APPROVE. Each one owed a next step that needs no person: a check
# red because main had moved, a merge conflict, a CHANGES_REQUESTED review
# with no fix round. The ledger read "approved" as done, and no lane read the
# PR again. The other collectors start from an event (a failed batch, a lead
# verdict, a conductor park). This one starts from the OPEN LIST: every open
# fleet PR outside the queue is read from live GitHub state on each tick, and
# the one step it owes is named.
#
# It READS and prints JSONL stall records. 0 writes, 0 model calls. Every
# GitHub call is `gh_rest GET` (the caller arms the identity).
#
#   ub_collect_owed <project> <owner/repo>
#     The collector entry (bin/lib/unblock/collect.sh). One open-list read,
#     then for each open, non-draft FLEET PR (head branch ticket/*, or a bot
#     author, but not a dependabot/* or renovate/* branch: that bot rebases
#     its own branch) that carries no merge-queue, queued or checking label, at most
#     UNBLOCK_OWED_PR_MAX of them: pulls/<n>, the head's check-runs, the
#     reviews, compare <base>...<head> and the PR's commits. One record per PR
#     that owes a step:
#
#     pr-owed: kind, project, repo, subject_kind (pr), pr, subject
#       ("<repo>#<n>"), head, owed,
#       brief (the fix-round brief for this state), checks
#       (green|running|red|none), failing_checks [names, at most 10],
#       mergeable_state, behind_by, updates (merges of the base already in the
#       PR), update_max, cr_by, cr_review_id, labels, fixrounds
#       (pr_attempt_count kind fixround, null unread), fixround_max,
#       truncated, inputs_unreadable.
#
#     A PR that owes nothing prints nothing. A PR whose state could not be
#     read prints one {kind:"queue-unreadable", input:"owed:<what>", pr}
#     record: an unread PR is never "nothing owed".
#
#   ub_owed_state  < facts JSON  > the owed word, or nothing
#     PURE. The first rule that holds answers:
#       1. a hold, human-required or parked label        -> nothing (a person)
#       2. a CHANGES_REQUESTED review on THIS head by a
#          person who can write to the repo              -> changes-requested
#       3. mergeable_state dirty                         -> conflict
#       4. checks red, the branch is behind its base,
#          and it took the base fewer than update_max
#          times                                         -> behind-red
#       5. checks red                                    -> red
#       6. a dequeued or merge-queue-paused label, checks
#          green, mergeable_state clean                  -> stale-queue-label
#       7. anything else                                 -> nothing
#     A field a rule reads that is null (unread) stops the walk: nothing is
#     owed on a guess, and the caller reports the PR unreadable.
#
# The rules (catalog/unblock-rules.d/U15-*.json): changes-requested, conflict
# and red get ONE fix round per head while the PR has had fewer than
# fixround_max; behind-red gets ONE update-branch per head (GitHub merges the
# base in, a normal push, no model call). stale-queue-label has no act rule:
# the conductor's re-entry arm owns the way back into the queue, so the
# record becomes one U12 card. A PR past its fix rounds becomes one U12 card
# too: that is the alert for a PR that keeps coming back to the same state.
#
# Knobs (env; registered in catalog/lanes.d/unblock.knobs.d/, the code
# default is the fallback):
#   UNBLOCK_OWED_PR_MAX (30)      open PRs read per repo per tick
#   UNBLOCK_OWED_UPDATE_MAX (3)   merges of the base a PR takes before a red
#                                 check is its own (a fix round, not a merge)
#   UNBLOCK_FIXROUND_MAX (2), UNBLOCK_BRIEF_MAX_CHARS (1800): as the queue family
# gh-rest: no-graphql

_ubo_root() { printf '%s' "${HARNESS:-${H:-}}"; }
_ubo_int() { case "${1:-}" in ''|*[!0-9]*) printf '%s' "$2" ;; *) printf '%s' "$1" ;; esac; }

ub_owed_state() {
  jq -r '
    def has_label($n): ((.labels // []) | index($n)) != null;
    if has_label("hold") or has_label("human-required") or has_label("parked") then empty
    elif .cr_on_head == null then empty
    elif .cr_on_head == true then "changes-requested"
    elif .mergeable_state == null then empty
    elif .mergeable_state == "dirty" then "conflict"
    elif .checks == null then empty
    elif .checks == "red" then
      (if .behind_by == null or .updates == null then empty
       elif .behind_by > 0 and .updates < (.update_max // 3) then "behind-red"
       else "red" end)
    elif (has_label("dequeued") or has_label("merge-queue-paused")) and .checks == "green" and .mergeable_state == "clean"
      then "stale-queue-label"
    else empty end' 2>/dev/null
}

# _ubo_brief <owed> <facts json> — the fix-round brief, at most
# UNBLOCK_BRIEF_MAX_CHARS characters.
_ubo_brief() {
  jq -r --arg o "$1" --argjson max "$(_ubo_int "${UNBLOCK_BRIEF_MAX_CHARS:-}" 1800)" '
    (if $o == "changes-requested" then
       "Review \(.cr_review_id) by \(.cr_by) requests changes on this head. Read that review and each of its line comments on the PR, make the requested changes, and push a normal commit. Do not dismiss the review. The review says: \(.cr_body // "")"
     elif $o == "conflict" then
       "The branch conflicts with \(.base). Merge origin/\(.base) into the branch, resolve each conflict so that both changes hold, run the tests of the files you touched, and push a normal commit. Never force-push and never rebase."
     elif $o == "red" then
       "These checks fail on this head: \((.failing_checks // []) | join(", ")). The branch took its base \(.updates) time(s), so the failure is in this PR. Read the failing job logs, fix the cause in this PR, and push a normal commit. Never weaken or skip a test."
     else "" end) | .[0:$max]' <<<"$2" 2>/dev/null
}

_ubo_unreadable() { # <project> <slug> <input> [pr]
  jq -nc --arg p "$1" --arg r "$2" --arg i "owed:$3" --arg n "${4:-}" '
    {kind: "queue-unreadable", project: $p, repo: $r, input: $i}
    + (if $n == "" then {subject_kind: "lane", subject: ("queue:" + $r + ":" + $i)}
       else {pr: ($n | tonumber), subject: "\($r)#\($n)", subject_kind: "pr"} end)'
}

# _ubo_one <project> <slug> <tmpdir> <num> <head> <base> <labels json> <truncated>
_ubo_one() {
  local proj="$1" slug="$2" d="$3" n="$4" head="$5" base="$6" labels="$7" t="$8"
  local mstate=null checks=null fails='[]' cr=null behind=null updates=null fr=null facts owed brief
  local -a unread=()
  if gh_rest GET "repos/$slug/pulls/$n" > "$d/pull.json"; then mstate=$(jq -c '.mergeable_state // null' "$d/pull.json")
  else unread+=(pull); fi
  if gh_rest GET "repos/$slug/commits/$head/check-runs?per_page=100" > "$d/checks.json" \
     && checks=$(jq -c '(.check_runs // []) as $c
          | if (.total_count // 0) > ($c | length) then null
            elif any($c[]; .status == "completed" and ((.conclusion // "") | IN("success", "neutral", "skipped") | not)) then "red"
            elif any($c[]; .status != "completed") then "running"
            elif ($c | length) == 0 then "none" else "green" end' "$d/checks.json"); then
    [ "$checks" = null ] && unread+=(checks)
    fails=$(jq -c '[(.check_runs // [])[] | select(.status == "completed" and ((.conclusion // "") | IN("success", "neutral", "skipped") | not)) | .name] | unique | .[0:10]' "$d/checks.json" 2>/dev/null) || fails='[]'
  else checks=null; unread+=(checks); fi
  # The newest APPROVED / CHANGES_REQUESTED / DISMISSED review of each person
  # who can write to the repo. One that requests changes ON THIS HEAD is owed
  # a fix round; one on an older head waits for its reviewer, not for us.
  if gh_rest GET "repos/$slug/pulls/$n/reviews?per_page=100" > "$d/reviews.json" \
     && cr=$(jq -c --arg h "$head" 'if type != "array" or length >= 100 then null else
          [.[] | select(.state | IN("APPROVED", "CHANGES_REQUESTED", "DISMISSED"))
               | select((.author_association // "") | IN("OWNER", "MEMBER", "COLLABORATOR"))]
          | group_by(.user.login) | map(sort_by(.submitted_at) | last)
          | [.[] | select(.state == "CHANGES_REQUESTED" and (.commit_id // "") == $h)] | sort_by(.submitted_at) | last
          | if . == null then {on_head: false} else {on_head: true, by: (.user.login // "?"), id: .id, body: ((.body // "") | gsub("[\r\n\t]+"; " "))} end
          end' "$d/reviews.json"); then
    [ "$cr" = null ] && unread+=(reviews)
  else cr=null; unread+=(reviews); fi
  if gh_rest GET "repos/$slug/compare/$base...$head?per_page=1" > "$d/compare.json"; then behind=$(jq -c '.behind_by // null' "$d/compare.json")
  else unread+=(compare); fi
  # A commit with 2 parents is a merge of the base into the PR.
  if gh_rest GET "repos/$slug/pulls/$n/commits?per_page=100" > "$d/commits.json" \
     && updates=$(jq -c 'if type != "array" or length >= 100 then null else [.[] | select((.parents | length) >= 2)] | length end' "$d/commits.json"); then
    [ "$updates" = null ] && unread+=(commits)
  else updates=null; unread+=(commits); fi
  if type pr_attempt_count >/dev/null 2>&1; then
    local c rc=0
    c=$(pr_attempt_count "$slug" "$n" fixround 2>/dev/null) || rc=$?
    case "$rc:$c" in 0:[0-9]*|2:[0-9]*) fr=$c ;; esac
  fi
  facts=$(jq -nc --argjson labels "$labels" --argjson mstate "$mstate" --argjson checks "$checks" --argjson fails "$fails" \
    --argjson cr "$cr" --argjson behind "$behind" --argjson updates "$updates" --arg base "$base" \
    --argjson umax "$(_ubo_int "${UNBLOCK_OWED_UPDATE_MAX:-}" 3)" '
    {labels: $labels, mergeable_state: $mstate, checks: $checks, failing_checks: $fails, base: $base,
     cr_on_head: (if $cr == null then null else $cr.on_head end), cr_by: ($cr.by // null), cr_review_id: ($cr.id // null),
     cr_body: ($cr.body // null), behind_by: $behind, updates: $updates, update_max: $umax}') || return 0
  owed=$(ub_owed_state <<<"$facts")
  if [ -z "$owed" ]; then
    # Nothing owed on what was read. A read that failed is said, never dropped.
    [ "${#unread[@]}" -gt 0 ] && _ubo_unreadable "$proj" "$slug" "$(IFS=,; echo "${unread[*]}")" "$n"
    return 0
  fi
  brief=$(_ubo_brief "$owed" "$facts")
  jq -nc --arg proj "$proj" --arg slug "$slug" --argjson n "$n" --arg head "$head" --arg owed "$owed" --arg brief "$brief" \
    --argjson f "$facts" --argjson fr "$fr" --argjson frmax "$(_ubo_int "${UNBLOCK_FIXROUND_MAX:-}" 2)" --argjson t "$t" \
    --argjson unread "$(printf '%s\n' "${unread[@]+"${unread[@]}"}" | jq -Rsc 'split("\n") | map(select(. != ""))')" '
    {kind: "pr-owed", project: $proj, repo: $slug, subject_kind: "pr", pr: $n, subject: "\($slug)#\($n)", head: $head, owed: $owed,
     brief: $brief, checks: $f.checks, failing_checks: $f.failing_checks, mergeable_state: $f.mergeable_state,
     behind_by: $f.behind_by, updates: $f.updates, update_max: $f.update_max, cr_by: $f.cr_by,
     cr_review_id: $f.cr_review_id, labels: $f.labels, fixrounds: $fr, fixround_max: $frmax,
     truncated: $t, inputs_unreadable: $unread}'
}

ub_collect_owed() {
  local proj="${1:-}" slug="${2:-}" root d t n head base labels max
  root=$(_ubo_root)
  [ -n "$root" ] || return 1
  # shellcheck disable=SC1091
  declare -F gh_rest >/dev/null || . "$root/bin/lib/gh-rest.sh" 2>/dev/null || true
  [ -n "$proj" ] && [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  d=$(mktemp -d "${TMPDIR:-/tmp}/ubo.XXXXXX") || return 1
  max=$(_ubo_int "${UNBLOCK_OWED_PR_MAX:-}" 30)
  if ! gh_rest GET "repos/$slug/pulls?state=open&per_page=100" > "$d/open.json" || ! jq -e 'type == "array"' "$d/open.json" >/dev/null 2>&1; then
    _ubo_unreadable "$proj" "$slug" open-pulls; rm -rf "$d"; return 0
  fi
  t=$(jq --argjson max "$max" 'length >= 100 or ([.[] | select((.draft // false) == false)] | length) > $max' "$d/open.json")
  while IFS=$'\t' read -r n head base labels; do
    [ -n "$n" ] || continue
    _ubo_one "$proj" "$slug" "$d" "$n" "$head" "$base" "$labels" "$t"
  done < <(jq -r --argjson max "$max" '[.[] | select((.draft // false) == false)
                 | select(((.head.ref // "") | startswith("ticket/"))
                          or ((.user.type // "") == "Bot" and ((.head.ref // "") | test("^(dependabot|renovate)/") | not)))
                 | [.labels[]?.name] as $l
                 | select(($l | index("merge-queue") or index("queued") or index("checking")) | not)
                 | select((.head.sha // "") != "" and (.base.ref // "") != "")
                 | [.number, .head.sha, .base.ref, ($l | tojson)]] | .[0:$max][] | @tsv' "$d/open.json") \
    | jq -c 'select(([.. | strings | select(contains("<!-- tackler:"))] | length) == 0)'
  rm -rf "$d"
  return 0
}
