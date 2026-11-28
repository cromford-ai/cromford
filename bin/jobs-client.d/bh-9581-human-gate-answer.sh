# shellcheck shell=bash
# bin/jobs-client.d/bh-9581-human-gate-answer.sh — BH-9581 (BH-9559 part B): answer a gate by id or by repo+key (POST /api/human-gates/answer).
# Route: worker/jobs/src/routes/human-gates-answer.js. One _jobs_req; the answer body is
# printed. rc = _jobs_req's (0 2xx, 2 404, 9 409, 1 anything else); 1 on a
# missing or bad argument.
#: human-gate-answer <json>
jc_verb_human_gate_answer() { [ -n "${1:-}" ] || return 1; _jobs_req POST /api/human-gates/answer "$1"; }
