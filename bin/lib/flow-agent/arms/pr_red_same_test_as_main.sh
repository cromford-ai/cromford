#!/bin/bash
# bin/lib/flow-agent/arms/pr_red_same_test_as_main.sh — flow_arm_pr_red_same_test_as_main <record-file>:
# rc 0 done, 1 failed, 3 refused; stdout is the detail (BH-9958). Sourced by
# act.sh after its claim.
# owner: BH-9924.8 (#9958)
#   1 re-read GET repos/<repo>/pulls/<n>: not open or a new head sha is
#     refused state-moved. Then mrs_verdict_get <repo>: not `red` is refused
#     state-moved. A failed read is refused reread-unread.
#   2 the marker: key12 = the first 12 hex of sha256(pr_red:<repo>#<n>:<head
#     sha>). gh_rest_issue_comments <repo> <n> <flow_agent.pr_comment_max>. A
#     comment that holds <!-- flow-agent:<key12> --> is done marker-found (no
#     post): the dedup across episodes. A failed read is refused
#     comments-unread (no post).
#   3 ONE comment through gh_rest_comment: the job and its first error line on
#     this PR, the red main sha, since when, the main run URL, and the fix
#     (turn the main run green, then re-run this PR once). The last line is
#     the marker. No label, no merge, no other write. A 2xx is done
#     `posted <key12>`; anything else is failed comment-post-failed.
# gh-rest: no-graphql
FA_PR_COMMENT_MAX_DEFAULT=500  # settings row flow_agent.pr_comment_max: the newest comments the marker search reads

flow_arm_pr_red_same_test_as_main() {
  local rec="${1:-}" repo n sha out st vt key12 max cf bf job err msha since url rc=0
  repo=$(jq -r '.repo // empty' "$rec" 2>/dev/null)
  n=$(jq -r '.pr_facts.number // .open_pr.number // empty' "$rec" 2>/dev/null)
  sha=$(jq -r '.pr_facts.sha // empty' "$rec" 2>/dev/null)
  [ -n "$repo" ] && [[ "$n" =~ ^[0-9]+$ ]] && [ -n "$sha" ] || { echo state-moved; return 3; }
  if ! declare -F mrs_verdict_get >/dev/null 2>&1; then
    # shellcheck source=bin/lib/main-red-state.sh
    . "$(dirname "${BASH_SOURCE[0]}")/../../main-red-state.sh" 2>/dev/null
  fi

  # 1 the re-read: the PR, then the verdict.
  out=""; gh_rest_var out GET "repos/$repo/pulls/$n" 2>/dev/null || { echo reread-unread; return 3; }
  st=$(jq -r '"\(.state)|\(.head.sha)"' <<<"$out" 2>/dev/null) || { echo reread-unread; return 3; }
  [ "$st" = "open|$sha" ] || { echo state-moved; return 3; }
  vt=$(mrs_verdict_get "$repo" 2>/dev/null) || rc=$?
  case "$rc" in 0) ;; 3) echo state-moved; return 3 ;; *) echo reread-unread; return 3 ;; esac
  [ "$(cut -f1 <<<"$vt")" = red ] || { echo state-moved; return 3; }

  # 2 the marker, before any post.
  key12=$(printf 'pr_red:%s#%s:%s' "$repo" "$n" "$sha" | sha256sum | cut -c1-12)
  max=$(fa_knob flow_agent.pr_comment_max "$FA_PR_COMMENT_MAX_DEFAULT" 2>/dev/null); [[ "$max" =~ ^[1-9][0-9]*$ ]] || max=$FA_PR_COMMENT_MAX_DEFAULT
  cf=$(mktemp "${TMPDIR:-/tmp}/fa-prc.XXXXXX") || { echo comments-unread; return 3; }
  if ! gh_rest_issue_comments "$repo" "$n" "$max" > "$cf" 2>/dev/null; then rm -f "$cf"; echo comments-unread; return 3; fi
  if jq -e --arg m "<!-- flow-agent:$key12 -->" 'type == "array" and any(.[]; (.body // "") | contains($m))' "$cf" >/dev/null 2>&1; then
    rm -f "$cf"; FLOW_ARM_AFTER="comment:$key12"; echo marker-found; return 0
  fi
  jq -e 'type == "array"' "$cf" >/dev/null 2>&1 || { rm -f "$cf"; echo comments-unread; return 3; }
  rm -f "$cf"

  # 3 ONE comment.
  job=$(jq -r '.pr_facts.error.job // "-"' "$rec"); err=$(jq -r '(.pr_facts.error.error // "") | split("\n")[0] | .[0:300]' "$rec")
  msha=$(jq -r '.main_red.sha // ""' "$rec"); since=$(jq -r '.main_red.since // "unknown"' "$rec"); url=$(jq -r '.main_red.run_url // "unknown"' "$rec")
  [ -n "$msha" ] || msha=$(cut -f3 <<<"$vt")
  bf=$(mktemp "${TMPDIR:-/tmp}/fa-prb.XXXXXX") || { echo comment-post-failed; return 1; }
  {
    printf 'This PR fails on the job `%s`, and main fails on the same job.\n\n' "$job"
    printf -- '- The first error on this PR: %s\n' "${err:-not recorded}"
    printf -- '- Main is red at %s since %s. The main run: %s\n\n' "${msha:0:12}" "$since" "$url"
    printf 'The fix is on main: the change that turns that main run green. After main is green, re-run this PR once. A change to this PR alone does not clear this job.\n\n'
    printf '<!-- flow-agent:%s -->\n' "$key12"
  } > "$bf"
  if gh_rest_comment "$repo" "$n" "$bf" >/dev/null 2>&1; then
    rm -f "$bf"; FLOW_ARM_AFTER="comment:$key12"; echo "posted $key12"; return 0
  fi
  rm -f "$bf"; echo comment-post-failed; return 1
}
