# shellcheck shell=bash
# bin/merge-conductor.d/bh-11117-issue-record.sh - THE PR COMMENT LIST THROUGH
# THE ISSUE RECORD (BH-11117, slice 2c of BH-10199). Sourced by
# bin/merge-conductor.sh (the BH-7453 fragment block), before the first tick.
# It defines one function and sets no variable (tests/merge-conductor-frags.bh-7453-test.sh F1).
#
# The conductor's comment-list readers call mc_issue_comments_read
# (bin/lib/mc/queue.sh), which calls mc_issue_comments when this fragment is
# loaded, else gh_rest_issue_comments as before.
#
#   mc_issue_comments <owner/repo> <n> [max]
#       The stdout and rc of gh_rest_issue_comments, through irr_list_comments
#       (bin/lib/issue-record-list.sh) for lane merge-conductor. The step is the
#       knob GH_SOURCE_ISSUES (row lane.merge-conductor.gh_source_issues; empty
#       = record, the code fallback), read at each call: off = GitHub only;
#       shadow = GitHub decides, a record that differs logs one PRR_SHADOW line
#       and GitHub's answer is written back; record = the record, 0 GitHub
#       calls on a hit, and a miss reads GitHub and writes the answer back.
#       An answer at the read's cap (1000) is never written back. No lib on the
#       box, or the lane's GH_SOURCE step off, is off. prr_step costs no
#       settings read: bh-9938-prr-open-list.sh pins GH_SOURCE (prr_pin).
# shellcheck source=bin/lib/prr-shadow.sh
[ -r "$H/bin/lib/prr-shadow.sh" ] && . "$H/bin/lib/prr-shadow.sh" 2>/dev/null
# shellcheck source=bin/lib/issue-record-list.sh
[ -r "$H/bin/lib/issue-record-list.sh" ] && . "$H/bin/lib/issue-record-list.sh" 2>/dev/null
mc_issue_comments() {
  local st="${GH_SOURCE_ISSUES:-record}"
  if ! declare -F irr_list_comments >/dev/null 2>&1 || ! declare -F prr_step >/dev/null 2>&1; then
    st=off
  elif [ "$st" != off ] && [ "$(prr_step merge-conductor)" = off ]; then
    st=off
  fi
  if [ "$st" = off ]; then gh_rest_issue_comments "$@"; return $?; fi
  IRR_LANE=merge-conductor IRR_STEP="$st" irr_list_comments "$@"
}
