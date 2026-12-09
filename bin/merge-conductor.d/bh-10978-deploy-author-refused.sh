# shellcheck shell=bash
# bin/merge-conductor.d/bh-10978-deploy-author-refused.sh - A HEAD WHOSE
# DEPLOY HOST REFUSED THE COMMIT AUTHOR IS BLOCKED_HUMAN, NOT A RED TO RERUN
# (BH-10978, #9211 item 4). Sourced by bin/merge-conductor.sh (the BH-7453
# fragment block); no side effect at source time beyond sourcing its lib.
#
# Vercel refuses to deploy a commit whose author it cannot match to a verified
# account ("GitHub couldn't verify an account for commit <sha>"). Before this,
# the head went into the red ladder: a rerun, then RED_TWICE, then resolver
# fix rounds and rebuilds. None of those can change the commit identity.
#
# mc_deploy_author_hold — pr_worker calls it right after the BH-8417 hung-CI
# check and before the strike and red ladder, with P KEY HEAD SLUG NUM URL CI
# ACTIONS KILL (and REVIEWED VERDICT MSTATE REC) in scope. rc 0 = HELD
# (pr_worker returns), rc 1 = go on.
#   1. The row is already BLOCKED_HUMAN deploy-author-refused on this head:
#      retry an unposted comment, rc 0, no read.
#   2. Read only a red head, or a head the BH-9071 E2E hold marked red
#      (`e2eredhold <key> <head>`). A green head costs 0 reads. A head marked
#      `darclear` was read and not refused: no read.
#   3. Refused: mc_transition BLOCKED_HUMAN `deploy-author-refused: deploy host
#      refused the commit author (<bot text>) head=<sha8>`, one log line, one
#      PR comment per (PR, head). No rerun, no strike. A refused row write
#      logs that, holds this tick and posts nothing.
#   4. Not refused: the `darclear` mark, rc 1 (the ladder runs as before).
#   5. Unread: one UNREAD line per (PR, head), rc 0 (held this tick, the row is
#      not written, no rerun). The next tick reads again.
# Every mark carries the head, so a new commit clears the park.
#
# The blocked-resolver (bin/blocked-resolver.d/bh-10978-deploy-author-skip.sh)
# and the review autopilot follow this row through dar_row_parked; they make
# no GitHub read for it.
# Knob (lane merge-conductor, per project): MC_DEPLOY_AUTHOR_HOLD (1 on, 0 off).
# The regex is MC_DEPLOY_AUTHOR_RE (bin/lib/deploy-author-refused.sh).
# Tests: tests/deploy-author-refused.bh-10978-test.sh.

# shellcheck source=bin/lib/deploy-author-refused.sh
[ -r "${BASH_SOURCE[0]%/*}/../lib/deploy-author-refused.sh" ] && . "${BASH_SOURCE[0]%/*}/../lib/deploy-author-refused.sh"

# _mc_dar_on — rc 0 when the hold is on for project $P.
_mc_dar_on() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor MC_DEPLOY_AUTHOR_HOLD "${P:-}" 2>/dev/null); fi
  [ -n "$v" ] || v="${MC_DEPLOY_AUTHOR_HOLD:-}"
  # fallback 1: settings row lane.merge-conductor[.<project>].mc_deploy_author_hold (catalog/lanes.d/merge-conductor.knobs.d/MC_DEPLOY_AUTHOR_HOLD.json)
  case "$v" in ''|*[!0-9]*) v=1 ;; esac
  [ "$v" != 0 ]
}

# mc_dar_comment <msg> — the one PR comment per (PR, head). Posts only when the
#   tick takes actions and the kill switch is off; otherwise one WOULD line.
#   The darcmt mark is written only after the POST returned 0, so a failed POST
#   is tried again on the next tick (step 1 of the hold).
mc_dar_comment() {
  local msg="$1" body rc
  mc_attempt_has "darcmt $KEY $HEAD" 2>/dev/null && return 0
  if [ "${ACTIONS:-0}" != 1 ] || [ "${KILL:-0}" = 1 ]; then
    mc_attempt_has "darwould $KEY $HEAD" 2>/dev/null \
      || { mc_attempt_put "darwould $KEY $HEAD"; mc_log "DEPLOY_AUTHOR_COMMENT WOULD $KEY ${HEAD:0:8}"; }
    return 0
  fi
  body="The merge conductor parked this PR. The deploy host refused the commit author of \`${HEAD:0:8}\`:

> ${msg:-the deploy host refused the commit author}

A rebuild cannot fix this: every rebuild commits with the same identity. Check that \`HARNESS_GIT_EMAIL\` is an email verified on a GitHub account in the deploy host's team (BH-9211). A new commit clears the park.

<!-- bh-deploy-author-refused:$HEAD -->"
  rc=0
  # BH-11379 W4: one comment per (PR, deploy-author-refused, head), also when
  # the darcmt row is lost. A failed POST clears that mark, so the retry stands.
  if command -v mc_comment_once >/dev/null 2>&1; then
    mc_comment_once "$SLUG" "$NUM" deploy-author-refused "$HEAD" - mc_issue_comment "$SLUG" "$NUM" "$body" || rc=$?
  else
    mc_issue_comment "$SLUG" "$NUM" "$body" || rc=$?
  fi
  if [ "$rc" = 0 ]; then
    mc_attempt_put "darcmt $KEY $HEAD"
    mc_log "$KEY posted deploy-author-refused comment on ${HEAD:0:8}"
  else
    mc_log "$KEY deploy-author-refused comment NOT posted on ${HEAD:0:8} (rc $rc, HTTP ${GH_REST_STATUS:-000}); the next tick tries again"
  fi
  return 0
}

# mc_deploy_author_hold — rc 0 HELD, rc 1 go on. See the header.
mc_deploy_author_hold() {
  [ -n "${KEY:-}" ] && [ -n "${HEAD:-}" ] && [ -n "${SLUG:-}" ] || return 1
  command -v dar_check >/dev/null 2>&1 || return 1
  _mc_dar_on || return 1
  local h8="${HEAD:0:8}" why rc
  why=$(mc_row_field "$KEY" 7 2>/dev/null)
  if [ "$(mc_row_field "$KEY" 2 2>/dev/null)" = BLOCKED_HUMAN ]; then
    case "$why" in
      deploy-author-refused:*"head=$h8"*)
        why="${why#*deploy host refused the commit author (}"; why="${why%) head=*}"
        mc_dar_comment "$why"
        return 0 ;;
    esac
  fi
  if [ "${CI:-}" != red ] && ! mc_attempt_has "e2eredhold $KEY $HEAD" 2>/dev/null; then return 1; fi
  mc_attempt_has "darclear $KEY $HEAD" 2>/dev/null && return 1
  rc=0; DAR_PROJECT="${P:-}" dar_check "$SLUG" "$HEAD" "${NUM:-}" || rc=$?
  case "$rc" in
    0)
      rc=0
      mc_transition "$KEY" BLOCKED_HUMAN "deploy-author-refused: deploy host refused the commit author ($DAR_MSG) head=$h8" \
        "$HEAD" "${REVIEWED:--}" "${URL:--}" "${VERDICT:--}" "${MSTATE:-UNKNOWN}" "${REC:--}" >/dev/null || rc=$?
      if [ "$rc" != 0 ]; then
        # The row write was refused: no park line, no comment. Held this tick;
        # the next tick reads and parks again.
        mc_log "$KEY deploy-author-refused on $h8 but the row write was refused (rc $rc) — held this tick, no rerun"
        return 0
      fi
      mc_attempt_has "darhold $KEY $HEAD" 2>/dev/null \
        || { mc_attempt_put "darhold $KEY $HEAD"
             mc_log "$KEY BLOCKED_HUMAN deploy-author-refused on $h8 ($DAR_WHY): $DAR_MSG — no rerun, no fix round, no rebuild; a new commit clears it: ${URL:-}"; }
      mc_dar_comment "$DAR_MSG"
      return 0 ;;
    1)
      mc_attempt_put "darclear $KEY $HEAD"
      return 1 ;;
  esac
  mc_attempt_has "darunread $KEY $HEAD" 2>/dev/null \
    || { mc_attempt_put "darunread $KEY $HEAD"
         mc_log "$KEY deploy-author check UNREAD on $h8 (HTTP ${GH_REST_STATUS:-000}: $DAR_WHY) — held this tick, no rerun; the next tick reads again"; }
  return 0
}
