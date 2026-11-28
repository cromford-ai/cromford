# shellcheck shell=bash
# bin/jobs-client.d/bh-9581-human-gate-comment-posted.sh — BH-9581 (BH-9559 part B): stamp a defaulted gate's comment (1 posted, 2 no channel).
# Route: worker/jobs/src/routes/human-gates-sweep.js. One _jobs_req; the answer body is
# printed. rc = _jobs_req's (0 2xx, 2 404, 9 409, 1 anything else); 1 on a
# missing or bad argument.
#: human-gate-comment-posted <id> <1|2>
jc_verb_human_gate_comment_posted() {
  [[ "${1:-}" =~ ^[0-9]+$ ]] && [[ "${2:-}" =~ ^[12]$ ]] || return 1
  _jobs_req POST /api/human-gates/comment-posted "{\"id\":$1,\"posted\":$2}"
}
