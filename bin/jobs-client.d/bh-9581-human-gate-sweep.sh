# shellcheck shell=bash
# bin/jobs-client.d/bh-9581-human-gate-sweep.sh — BH-9581 (BH-9559 part B): the default sweep (POST /api/human-gates/sweep).
# Route: worker/jobs/src/routes/human-gates-sweep.js. One _jobs_req; the answer body is
# printed. rc = _jobs_req's (0 2xx, 2 404, 9 409, 1 anything else); 1 on a
# missing or bad argument.
#: human-gate-sweep [json]
jc_verb_human_gate_sweep() { local b="${1:-}"; [ -n "$b" ] || b="{}"; _jobs_req POST /api/human-gates/sweep "$b"; }
