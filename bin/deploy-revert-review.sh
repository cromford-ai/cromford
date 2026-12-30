#!/bin/bash
# bin/deploy-revert-review.sh — on the hub, ask for the review of each revert PR
# that a project box opened (BH-12016).
#
# A revert PR lands only with a head-bound approval, and only the hub has the lead
# token. The box writes `review: "hub"` in its deploy_revert row and rings the
# hub (dr_opened_put, bin/lib/deploy-revert.sh). bin/lead-review-land.sh runs this
# script before it reads its own list. No argument, no model call, no own cron.
#
# For each `opened` row with review=hub:
#   the repo comes from fleet.conf by the row's project, and the row's address must
#   be a PR of that repo; the PR must have a rollback/ head in that same repo.
#   PR open     one request for its LIVE head, then review=sent. A request that is
#               there already counts as sent: a run that died before the write
#               asks again and gets the same request.
#   PR closed   review=closed
#   refused, or a row that names a wrong PR   the row stays and one warn alert is
#               open, id revert-review-<project>-<pr>. Each run tries again; the
#               alert ends when the request is sent.
# Exit 0; 1 when the row list did not answer. Log: logs/deploy-revert-review.log.
# gh-rest: no-graphql
# gh-identity: app-token
set -uo pipefail
H="${HARNESS:-/root/harness}"; export HARNESS="$H"
. "$H/bin/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "$H/env"; }
# shellcheck disable=SC1091
set -a; . "$(harness_env_dir "$H")/global.env" 2>/dev/null; set +a
mkdir -p "$H/logs"; LOG="$H/logs/deploy-revert-review.log"; PROJECT=hub
# shellcheck source=/dev/null
. "$H/bin/jobs-client.sh" 2>/dev/null
set -uo pipefail
for f in deploy-revert gh-app-auth gh-rest; do
  # shellcheck source=/dev/null
  . "$H/bin/lib/$f.sh" 2>/dev/null || { echo "deploy-revert-review: bin/lib/$f.sh did not load" >&2; exit 1; }
done
DR_LANE=deploy-revert-review
T=$(mktemp -d "${TMPDIR:-/tmp}/deploy-revert-review.XXXXXX") || exit 1
trap 'rm -rf "$T"' EXIT

_jobs_req GET "/api/ledger?kind=deploy_revert&status=opened&limit=$(dr_knob review_rows)" > "$T/list" 2>/dev/null \
  && jq -e '.ledgers | type == "array"' "$T/list" >/dev/null 2>&1 || { dr_log "the deploy_revert list did not answer"; exit 1; }
# One JSON object per row that waits: its key and its detail as an object.
jq -c '.ledgers[] | .detail = ((.detail // {}) | if type == "string" then (try fromjson catch {}) else . end)
  | select((.detail | type) == "object" and .detail.review == "hub") | {key, detail}' "$T/list" > "$T/rows" 2>/dev/null

refuse() { dr_log "$1"; dr_alert warn "$AID" "The revert PR #$PR has no review request, so it cannot land: $1. Each run of the land lane tries again."; }
mark() { # mark <review> [head] — rc 1 when the row was not written
  job_ledger_put deploy_revert "$KEY" opened "$(jq -c --arg v "$1" --arg h "${2:-}" --argjson n "$(dr_now)" \
    '.detail + {review:$v} + (if $h == "" then {} else {review_head:$h, review_at:$n} end)' <<<"$ROW")" >/dev/null 2>&1
}
one() {
  local slug state head
  KEY=$(jq -r .key <<<"$ROW"); PROJECT=${KEY%@*}; PR=$(jq -r '.detail.pr // empty' <<<"$ROW")
  [[ "$PROJECT" =~ ^[A-Za-z0-9_.-]+$ && "$PR" =~ ^[1-9][0-9]*$ ]] || { dr_log "a row with no usable project or PR number was skipped"; return; }
  AID="revert-review-$PROJECT-$PR"
  slug=$("$H/bin/fleet-conf.sh" "$PROJECT" repo 2>/dev/null) && [ -n "$slug" ] || { refuse "the project is not in fleet.conf"; return; }
  [ "$(jq -r '.detail.url // empty' <<<"$ROW")" = "https://github.com/$slug/pull/$PR" ] || { refuse "the address in the row is not PR #$PR of $slug"; return; }
  gh_auth_for "$slug" 2>/dev/null || true
  # A read that fails says nothing about the PR: no alert, the next run reads again.
  GH_REASON=backstop gh_rest GET "repos/$slug/pulls/$PR" > "$T/pr" 2>/dev/null || { dr_log "PR #$PR could not be read (HTTP ${GH_REST_STATUS:-000})"; return; }
  state=$(jq -r '.state // empty' "$T/pr")
  if [ "$state" = closed ]; then mark closed || dr_log "PR #$PR is closed, but its row was not written"; return; fi
  head=$(jq -r --arg s "$slug" 'select(.head.repo.full_name == $s and (.head.ref | startswith("rollback/"))) | .head.sha // empty' "$T/pr" 2>/dev/null)
  [ "$state" = open ] && [[ "$head" =~ ^[0-9a-f]{40}$ ]] || { refuse "PR #$PR has no rollback/ head in $slug"; return; }
  if ! "$H/bin/lead-verdict.sh" request "$slug" "$PR" "$head" > "$T/out" 2>&1 </dev/null && ! grep -q 'already exists' "$T/out"; then
    refuse "the request was refused ($(tr '\n' ' ' < "$T/out" | cut -c1-200))"; return
  fi
  mark sent "$head" || { dr_log "PR #$PR: the request is sent, but the row was not written — the next run asks again"; return; }
  dr_log "PR #$PR: review request sent for ${head:0:12}"
  "$H/bin/lane-alert.sh" --resolve --id "$AID" "$DR_LANE" "[$PROJECT] the review of revert PR #$PR is requested" >/dev/null 2>&1 || true
}
while IFS= read -r ROW <&3; do [ -z "$ROW" ] || one; done 3< "$T/rows"
exit 0
