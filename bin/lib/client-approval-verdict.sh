# shellcheck shell=bash
# bin/lib/client-approval-verdict.sh — BH-9900 (BH-9887 slice C1): does a
# confirmed client approval clear the client-mode hold on THIS head? Sourced
# by bin/lib/lead-authority.sh (la_decide, the client-approval hook), never
# executed: no `set -e`, no `exit`, nothing at source time.
#
# THE ROW. The jobs worker writes a verdicts row with source client-approval,
# verdict MERGE, only after its OWN board read (GET {board}/approvals) matched
# the repo, PR and head (worker/jobs/src/routes/client-approvals.js). A box
# cannot write it: POST /api/verdicts refuses the source. The row is not a
# standing source, so the merge verdict is still the lead or human row.
#
# ca_la_cleared <owner/repo> <pr> <head40> <lead|conductor> <standing-word|->
#   rc 0 only when ALL hold:
#     - _jobs_req is defined (no jobs client: rc 1, the hold stays);
#     - GET /api/client-approvals?repo=&pr=&head= answers 2xx with an
#       .approval object whose verdict is MERGE, source client-approval, and
#       repo, pr and head_sha equal the ones asked;
#     - for source conductor, <standing-word> is MERGE or MERGE-WITH-NOTES
#       (a lead or human BLOCK, or nothing standing, is rc 1).
#   Sets CA_LA_APPROVER (the row's reviewer, may be empty). Any read failure
#   is rc 1: fail closed, the hold stays.
#
# Bash 3.2 safe (the lead's Mac sources lead-authority.sh): no arrays and
# no bash-4 builtins or case-changing parameter expansion.

ca_la_cleared() {
  local slug="${1:-}" pr="${2:-}" head="${3:-}" source="${4:-}" sword="${5:--}" resp out
  CA_LA_APPROVER=""
  command -v _jobs_req >/dev/null 2>&1 || return 1
  [[ "$slug" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || return 1
  [[ "$pr" =~ ^[0-9]{1,9}$ ]] || return 1
  head=$(printf '%s' "$head" | tr 'A-F' 'a-f')
  [[ "$head" =~ ^[0-9a-f]{40}$ ]] || return 1
  case "$source" in
    lead) ;;
    conductor) case "$sword" in MERGE|MERGE-WITH-NOTES) ;; *) return 1 ;; esac ;;
    *) return 1 ;;
  esac
  resp=$(_jobs_req GET "/api/client-approvals?repo=$slug&pr=$pr&head=$head" 2>/dev/null) || return 1
  out=$(printf '%s' "$resp" | jq -r --arg r "$slug" --argjson pr "$pr" --arg h "$head" '
    .approval
    | select(type == "object" and .verdict == "MERGE" and .source == "client-approval"
             and ((.repo // "") | ascii_downcase) == ($r | ascii_downcase)
             and (.pr | tostring) == ($pr | tostring)
             and ((.head_sha // "") | ascii_downcase) == $h)
    | "ok:" + ((.reviewer // "") | tostring)' 2>/dev/null) || return 1
  case "$out" in
    ok:*) CA_LA_APPROVER="${out#ok:}"; return 0 ;;
  esac
  return 1
}
