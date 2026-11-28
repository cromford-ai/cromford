# shellcheck shell=bash
# bin/jobs-client.d/bh-9581-human-gate-review-date.sh — BH-9581 (BH-9559 part B): set the first review date of an open gate.
# Route: worker/jobs/src/routes/human-gates-reask.js. One _jobs_req; the answer body is
# printed. rc = _jobs_req's (0 2xx, 2 404, 9 409, 1 anything else); 1 on a
# missing or bad argument.
#: human-gate-review-date <json>
jc_verb_human_gate_review_date() { [ -n "${1:-}" ] || return 1; _jobs_req POST /api/human-gates/review-date "$1"; }
