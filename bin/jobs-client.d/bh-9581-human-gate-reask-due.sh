# shellcheck shell=bash
# bin/jobs-client.d/bh-9581-human-gate-reask-due.sh — BH-9581 (BH-9559 part B): HOLD and parked gates whose review date is due.
# Route: worker/jobs/src/routes/human-gates-reask.js. One _jobs_req; the answer body is
# printed. rc = _jobs_req's (0 2xx, 2 404, 9 409, 1 anything else); 1 on a
# missing or bad argument.
#: human-gate-reask-due [limit]
jc_verb_human_gate_reask_due() {
  local q=""; [[ "${1:-}" =~ ^[0-9]+$ ]] && q="?limit=$1"
  _jobs_req GET "/api/human-gates/reask-due$q"
}
