# shellcheck shell=bash
# bin/blocked-resolver.d/bh-9052-person-pr.sh — BH-9052: the resolver never
# closes, supersedes or rebuilds a PERSON'S PR.
#
# WHY. On 2026-11-04 07:43Z the resolver closed project-6#3604 at the review
# fix cap. A person opened that PR by hand as the operator login (operator): no
# ticket key, no build record, a hotfix branch. br_close_pr's only author belt
# is harness_pr_author_match, and that set holds the operator login on purpose
# (PAT builds open PRs as it, bin/lib/gh-pr-list.sh). So the PR read as "ours"
# and was closed. The external seam (BH-4664) fires only for logins OUTSIDE
# the set, so it never saw it.
#
# THE RULE (brpp_is_person). A PR is a person's PR when the author login is in
# the harness author set, is NOT an App spelling (app/<slug>, <slug>[bot], or a
# bare slug of an app/ entry), and neither the head branch nor the title
# carries a ticket key (br_key_from_branch, br_key_from_title). A row that
# carries a ticket key never asks (brpp_stop). A login outside the set is the
# external belt's, unchanged.
#
# CALL SITES in bin/blocked-resolver.sh, one line each, `# BH-9052`:
#   br_close_pr       brpp_close_belt, right after the external belt
#   br_rebuild_fresh  brpp_stop, right after the merged-PR block
#   br_abandon        brpp_stop, right after the close gates
# The person stop leaves the PR OPEN: it records ABANDONED on the cap key
# (state before send), posts ONE comment with the standing findings and the
# next steps, and returns. No close, no supersede, no enqueue, no conductor or
# queue write, no ALERTS line. The fix rounds before the terminal run as today.
#
# BR_OPT_OFF=bh-9052-person-pr turns this off; the box then closes as before.
# Functions only. Never exit.

# brpp_app_login <login> — rc 0 when <login> is one of the harness Apps.
brpp_app_login() {
  local l="${1:-}" a
  [ -n "$l" ] || return 1
  case "$l" in app/*|*\[bot\]) harness_pr_author_match "$l"; return $? ;; esac
  for a in $(harness_pr_authors); do
    case "$a" in app/*) [ "${a#app/}" = "$l" ] && return 0 ;; esac
  done
  return 1
}

# brpp_is_person <url> [login] — rc 0 a person's PR, rc 1 not, rc 75 the PR
#   read failed (never act on an unread author). ONE PR read for the login,
#   the head ref, the title and the head sha; [login] overrides the read's
#   login. Sets BRPP_LOGIN and BRPP_HEAD for the caller.
brpp_is_person() {
  local url="${1:--}" login="${2-}" v rc rl br ti hd
  BRPP_LOGIN=""; BRPP_HEAD=""
  command -v harness_pr_author_match >/dev/null 2>&1 || return 1
  command -v br_key_from_branch >/dev/null 2>&1 || return 1
  v=$(br_pr_field "$url" '[.user.login, .head.ref, .title, .head.sha] | map((. // "") | tostring | gsub("[\t\n\r\u001f]"; " ")) | join("\u001f")' "pr author") ; rc=$?
  case "$rc" in 0) ;; 44) return 1 ;; *) return 75 ;; esac
  IFS=$'\x1f' read -r rl br ti hd <<<"$v"
  [ -n "${2+x}" ] || login="$rl"
  BRPP_LOGIN="$login"; BRPP_HEAD="$hd"
  [ -n "$login" ] && [ "$login" != null ] || return 1
  harness_pr_author_match "$login" || return 1
  brpp_app_login "$login" && return 1
  br_key_from_branch "$br" >/dev/null && return 1
  br_key_from_title "$ti" >/dev/null && return 1
  return 0
}

# brpp_close_belt <url> <login> — called by br_close_pr after the external
#   belt, so <login> is in the author set (or empty). rc 0 the close goes on,
#   rc 3 REFUSED (a person's PR: nothing commented or closed, BR_PERSON_REFUSED=1),
#   rc 75 the read failed (nothing closed, retried next tick).
brpp_close_belt() {
  local url="${1:--}" login="${2:-}" rc=0
  [ -n "$login" ] && [ "$login" != null ] || return 0
  brpp_app_login "$login" && return 0
  brpp_is_person "$url" "$login" || rc=$?
  case "$rc" in
    0)  BR_PERSON_REFUSED=1
        say "refused: $url is a person's PR ($login, no ticket key) — never closed by this lane"
        return 3 ;;
    75) return 75 ;;
  esac
  return 0
}

# brpp_comment_body <url> <slug> <num> <head> <attempt-lines> — the one comment.
brpp_comment_body() {
  local url="$1" slug="$2" num="$3" head="$4" lines="$5" b64 found=""
  if command -v br_review_newest >/dev/null 2>&1 && [ -n "$head" ] \
     && b64=$(br_review_newest "$slug" "$num" "$head" 2>/dev/null); then
    found=$(base64 -d <<<"${b64%%$'\n'*}" 2>/dev/null | grep -F '[BLOCK' | sed 's/^[[:space:]]*//')
  fi
  [ -n "$found" ] || found="See the findings in the latest review on this head."
  [ -n "$lines" ] || lines="  - nothing recorded"
  cat <<EOF
The blocked-resolver ladder is done on this PR. A person opened it, so this lane does not close it, supersede it or rebuild it. The PR stays open.

Standing findings:
$found

What the resolver tried:
$lines

Next steps:
1. Fix the findings above.
2. Push to this branch.
3. Request the lead review: \`bin/lead-verdict.sh request $slug $num <new-head-sha>\`
EOF
}

# brpp_stop <p> <ck> <reason> <url> <rec> <tkey> <why> — the person terminal.
#   rc 1 not a person's PR: the caller goes on as today. rc 0 handled: the
#   caller returns 3 (read failed, observe, already done, or stopped now).
brpp_stop() {
  local p="$1" ck="$2" reason="$3" url="${4:--}" tkey="${6:--}" why="${7:-}"
  local slug num st rc lines body
  case "$tkey" in ''|-) ;; *) return 1 ;; esac
  slug=$(br_slug_of_url "$url") || return 1
  num=$(mc_num_of_url "$url"); [ -n "$num" ] || return 1
  st=$(br_pr_state "$url"); rc=$?
  case "$rc" in
    0)  [ "$st" = open ] || return 1 ;;
    44) return 1 ;;
    *)  say "$p/$ck [$reason]: the PR state is unverifiable — nothing closed or rebuilt, retried next tick"
        return 0 ;;
  esac
  rc=0; brpp_is_person "$url" || rc=$?
  case "$rc" in
    0)  ;;
    75) say "$p/$ck [$reason]: the PR author is unverifiable — nothing closed or rebuilt, retried next tick"
        return 0 ;;
    *)  return 1 ;;
  esac
  if [ "$(br_load "$p" "$ck" | jq -r '.outcome // ""' 2>/dev/null)" = ABANDONED ]; then
    say "$p/$ck [$reason]: $url is a person's PR and its ladder is already done — left open"
    return 0
  fi
  if [ "${OBSERVE:-0}" = 1 ]; then
    say "$p/$ck [$reason]: WOULD stop the ladder: a person's PR, left open ($BRPP_LOGIN) — observe mode"
    return 0
  fi
  # STATE BEFORE SEND: the ABANDONED outcome is the marker that stops a second comment.
  br_record "$p" "$ck" person-stopped "$reason" "a person's PR ($BRPP_LOGIN, no ticket key): $why; left open" || {
    say "$p/$ck [$reason]: the person-stop record was not written — no comment posted, retried next tick"; return 0; }
  br_set_outcome "$p" "$ck" ABANDONED || {
    say "$p/$ck [$reason]: the ABANDONED outcome was not written — no comment posted, retried next tick"; return 0; }
  br_set_field "$p" "$ck" person_pr true
  command -v bpr_stamp >/dev/null 2>&1 && bpr_stamp "$p" "$ck" "$url"
  br_event resolver_abandoned "$p" "$ck" "$reason" "a person's PR: the ladder is done ($why); the PR is left open for its author"
  lines=$(br_load "$p" "$ck" | jq -r '.attempts[]? | "  - \(.at) \(.action) [\(.reason)]: \(.detail)"' 2>/dev/null)
  body=$(brpp_comment_body "$url" "$slug" "$num" "$BRPP_HEAD" "$lines")
  if br_pr_comment "$url" "$body"; then
    say "$p/$ck [$reason]: $url is a person's PR — the ladder is done, one comment posted, the PR is left open"
  else
    say "$p/$ck [$reason]: the person-PR comment on $url was not posted (HTTP ${GH_REST_STATUS:-000}); ABANDONED stands, not retried"
    "$H/bin/lane-alert.sh" blocked-resolver "$p/$ck: $url is a person's PR; the resolver ladder is done and the PR is left open, but the comment that tells its author was not posted (HTTP ${GH_REST_STATUS:-000}). Tell the author: fix the standing findings, push, then run bin/lead-verdict.sh request $slug $num <new-head-sha>." >/dev/null 2>&1 || true
  fi
  return 0
}
