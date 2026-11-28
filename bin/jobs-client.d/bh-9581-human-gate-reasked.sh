# shellcheck shell=bash
# bin/jobs-client.d/bh-9581-human-gate-reasked.sh — BH-9581 (BH-9559 part B): mark a due gate asked again; the next date moves one window.
# Route: worker/jobs/src/routes/human-gates-reask.js. One _jobs_req; the answer body is
# printed. rc = _jobs_req's (0 2xx, 2 404, 9 409, 1 anything else); 1 on a
# missing or bad argument.
#: human-gate-reasked <id>
jc_verb_human_gate_reasked() { [[ "${1:-}" =~ ^[0-9]+$ ]] || return 1; _jobs_req POST /api/human-gates/reasked "{\"id\":$1}"; }
