#!/bin/bash
# shellcheck shell=bash
# module: reviewer-time
# bin/lib/lead-review/reviewer-time.sh — the time and the end of one reviewer
# call (BH-12040). Sourced by bin/lead-review.sh through
# bin/lib/lead-review/load.sh, never run. Defines functions only.
# The reviewer has its own time, not what the rules pack and the suite left of
# LEAD_REVIEW_DEADLINE_S. The host moves DEADLINE by the seconds the reviewer
# took, so the lenses after it (break-it, disprove) keep the time they had.

# lr_reviewer_s — the seconds of one reviewer call (BH-12040), counted from the
# start of that call: what the rules pack and the host suite took does not make
# it shorter. It bounds one attempt: after a stop at this limit with no finished
# verdict, ladder_recover of bin/agent-call.sh can run the call again. A reviewer with no activity is stopped long
# before it by the session idle stop (AGENT_CALL_IDLE_NO_TREE of
# bin/agent-call.sh, row lib.execute-no-progress.session_idle_stop_s). The
# fallback 14400 names its row: lane.lead-review.lead_review_reviewer_max_s
# (600..28800).
lr_reviewer_s() { knob LEAD_REVIEW_REVIEWER_MAX_S "${LEAD_REVIEW_REVIEWER_MAX_S:-14400}" 14400; }
# lr_done_re — the last line of a finished review, for AGENT_CALL_DONE_RE of
# bin/agent-call.sh: a call that was stopped after it wrote this line is not
# bought again. lr_pick_review and lr_verdict still judge the answer.
lr_done_re() { printf '%s' '^[#>* ]*VERDICT[*]*: *[*]* *(MERGE-WITH-NOTES|MERGE|BLOCK)[*]* *$'; }
