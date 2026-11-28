# shellcheck shell=bash
# bin/jobs-client.d/bh-9581-human-gate-close.sh — BH-9581 (BH-9559 part B): close the open gates of one lane whose cause went away (POST /api/human-gates/close).
# Route: worker/jobs/src/routes/human-gates-answer.js. One _jobs_req; the answer body is
# printed. rc = _jobs_req's (0 2xx, 2 404, 9 409, 1 anything else); 1 on a
# missing or bad argument.
#: human-gate-close <json>
jc_verb_human_gate_close() { [ -n "${1:-}" ] || return 1; _jobs_req POST /api/human-gates/close "$1"; }
