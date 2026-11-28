# shellcheck shell=bash
# bin/jobs-client.d/bh-9581-human-gate-open.sh — BH-9581 (BH-9559 part B): the open gates in digest order (GET /api/human-gates/open).
# Route: worker/jobs/src/routes/human-gates-answer.js. One _jobs_req; the answer body is
# printed. rc = _jobs_req's (0 2xx, 2 404, 9 409, 1 anything else); 1 on a
# missing or bad argument.
#: human-gate-open [limit]
jc_verb_human_gate_open() {
  local q="order=digest"; [[ "${1:-}" =~ ^[0-9]+$ ]] && q="$q&limit=$1"
  _jobs_req GET "/api/human-gates/open?$q"
}
