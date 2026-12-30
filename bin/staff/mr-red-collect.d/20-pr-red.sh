#!/bin/bash
# bin/staff/mr-red-collect.d/20-pr-red.sh — BH-9541 (BH-9532.2): Mr Red's red
# approved PR source (class pr-red). Run by bin/staff/mr-red-collect.sh, only
# with MRR_TICK=1.
# owner: BH-9532.2
#
# For each repo of fleet.conf (`<project> <repo>` lines, the first project of
# a repo wins), read-only, over REST (bin/lib/gh-rest.sh, its ETag cache):
#   1  gh_budget_low staff-mr-red. Low = exit 75 before any read.
#   2  GET search/issues?q=repo:<r>+is:pr+is:open+review:approved&per_page=100
#      &page=<p> (the tracker seam, trk_gh_search_page), until a page is
#      short. rc 44 = no items for that repo; any other failure, or a page with
#      incomplete_results true (no such field = complete), = that repo is
#      unread (8).
#   3  per PR, up to MRR_MAX_ITEMS: GET repos/<r>/pulls/<n> (a closed or draft
#      PR is not an item), GET repos/<r>/commits/<sha>/check-runs?filter=latest
#      (paged), GET repos/<r>/commits/<sha>/status.
#   4  once per (repo, base): GET repos/<r>/branches/<base>/protection/
#      required_status_checks. 403 or 404 = every failed run counts, and the
#      item carries required "unknown".
#   5  checks = the sorted, deduped union of: each failed required run
#      (conclusion failure, timed_out or cancelled); stuck:<name> for a run
#      in_progress (required, by the same rule) longer than staff.mr-red.stuck_job_min (fallback 90)
#      minutes; label:dequeued; prequeue-verdict when that status context is
#      failure or error; mergeable:dirty when mergeable_state is dirty
#      (behind is not red). Empty checks = not an item.
#   6  resolver_claim: one GET /api/fix-rounds?project=<p>&status=claimed per
#      project; true when a claimed row's cap_key is the PR's ticket key (from
#      head.ref through bin/lib/ticket-branch.sh: ticket/<prefix>-<n> or
#      ticket/<prefix>-<n>-r<k>; any other head, a split child included, has
#      no ticket). A failed read = the repo is unread (8): lever 2's rerun class
#      acts on the hub, with no later read of the claim.
#   7  one JSON line per item; past MRR_MAX_ITEMS the PR reads stop, and the
#      count goes out as `deferred=<n>`.
#   8  a repo with one failed read gives no item (a partial read never counts)
#      and goes on the last line, `incomplete=<repo>[,<repo>]`. The other repos
#      still give theirs.
# Env (set by bin/staff/mr-red.sh tick): MRR_TICK=1, MRR_MAX_ITEMS (fallback
# 50, row staff.mr-red.max_items_tick), MRR_NOW (epoch seconds, honored only
# with HARNESS_TEST_SANDBOX=1). EXIT 0 each repo was read or is named; 75
# nothing could be read (the budget is low, a lib is missing).
set -uo pipefail
[ "${MRR_TICK:-}" = 1 ] || exit 0
H="${HARNESS:-/root/harness}"
LIBD="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" 2>/dev/null || . "$LIBD/jobs-client.sh" 2>/dev/null
# shellcheck source=bin/lib/gh-rest.sh
. "$H/bin/lib/gh-rest.sh" 2>/dev/null || . "$LIBD/lib/gh-rest.sh" 2>/dev/null
# The approved-PR search goes through the tracker seam (BH-7919):
# trk_gh_search_page.
# shellcheck source=bin/lib/tracker.sh
. "$H/bin/lib/tracker.sh" 2>/dev/null || . "$LIBD/lib/tracker.sh" 2>/dev/null
# shellcheck source=bin/lib/tracker/github-issues.sh
. "$H/bin/lib/tracker/github-issues.sh" 2>/dev/null || . "$LIBD/lib/tracker/github-issues.sh" 2>/dev/null
# shellcheck source=bin/lib/gh-budget.sh
. "$H/bin/lib/gh-budget.sh" 2>/dev/null || . "$LIBD/lib/gh-budget.sh" 2>/dev/null
# shellcheck source=bin/lib/mr-red.sh
. "$H/bin/lib/mr-red.sh" 2>/dev/null || . "$LIBD/lib/mr-red.sh" 2>/dev/null
# The ticket of a head ref (BH-3835): ticket_branch_key.
# shellcheck source=bin/lib/ticket-branch.sh
. "$H/bin/lib/ticket-branch.sh" 2>/dev/null || . "$LIBD/lib/ticket-branch.sh" 2>/dev/null
# No repo = nothing to read: exit 0 before any lib is needed.
REPOS=$(awk '$1 !~ /^#/ && NF >= 2 && $2 ~ /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/ && !seen[$2]++ { print $1, $2 }' \
  "${FLEET_CONF:-$H/fleet.conf}" 2>/dev/null)
[ -n "$REPOS" ] || exit 0
for fn in _jobs_req gh_rest trk_gh_search_page gh_budget_low mrr_fingerprint mrr_setting ticket_branch_key; do command -v "$fn" >/dev/null 2>&1 || exit 75; done

MAX="${MRR_MAX_ITEMS:-}"; [[ $MAX =~ ^[0-9]+$ ]] && [ "$((10#$MAX))" -gt 0 ] || MAX=50   # fallback; row staff.mr-red.max_items_tick
NOW=$(date -u +%s)
[ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ ${MRR_NOW:-} =~ ^[0-9]+$ ]] && NOW=$MRR_NOW
gh_budget_low staff-mr-red; [ $? = 0 ] && exit 75
STUCK=$(mrr_setting stuck_job_min 90)   # fallback 90; row staff.mr-red.stuck_job_min
[[ $STUCK =~ ^[0-9]+$ ]] && [ "$((10#$STUCK))" -gt 0 ] || STUCK=90
W=$(mktemp -d "${TMPDIR:-/tmp}/mr-red-prred.XXXXXX") || exit 75
trap 'rm -rf "$W"' EXIT

ITEMS=0; DEFERRED=0; UNREAD=""
# read_repo <project> <slug> — one repo: its item lines to stdout, ITEMS and
# DEFERRED counted. rc 75 = a read of it failed; the caller drops its lines.
read_repo() {
  local project="$1" slug="$2" p rc n sha base rp checks fp ref ticket claim FRL
  # 2: the approved open PRs.
  : > "$W/nums"; p=1
  while :; do
    rc=0
    GH_REASON=backstop trk_gh_search_page "repo:$slug+is:pr+is:open+review:approved" "$p" > "$W/s" < /dev/null || rc=$?
    [ "$rc" = 44 ] && break
    [ "$rc" = 0 ] && jq -e '(.items | type == "array") and .incomplete_results != true' "$W/s" >/dev/null 2>&1 || return 75
    jq -r '.items[] | select(.pull_request != null) | .number' "$W/s" >> "$W/nums"
    [ "$(jq '.items | length' "$W/s")" -lt 100 ] && break
    p=$((p + 1))
  done
  [ -s "$W/nums" ] || return 0
  # 6: the resolver's claimed fix rounds of this project, once (fallback 500; row staff.mr-red.fix_rounds_read_limit).
  # The route answers 400 over 500, so a larger row reads 500.
  FRL=$(mrr_setting fix_rounds_read_limit 500); [ "$FRL" -ge 1 ] 2>/dev/null && [ "$FRL" -le 500 ] || FRL=500
  _jobs_req GET "/api/fix-rounds?project=$project&status=claimed&limit=$FRL" > "$W/fr" 2>/dev/null \
    && jq -r 'if (.fix_round_jobs | type) == "array" then .fix_round_jobs[] else error("no fix_round_jobs") end | .cap_key // empty | ascii_upcase' "$W/fr" > "$W/claims" 2>/dev/null \
    || return 75
  local -A REQ=()
  while read -r n; do
    [[ $n =~ ^[0-9]+$ ]] || continue
    if [ "$ITEMS" -ge "$MAX" ]; then DEFERRED=$((DEFERRED + 1)); continue; fi
    # 3: the PR.
    rc=0; GH_REASON=backstop gh_rest GET "repos/$slug/pulls/$n" > "$W/pr" < /dev/null || rc=$?
    [ "$rc" = 44 ] && continue
    [ "$rc" = 0 ] && jq -e '.number' "$W/pr" >/dev/null 2>&1 || return 75
    jq -e '.state == "open" and (.draft // false) == false and ((.head.sha // "") | test("^[0-9a-f]{40}$"))' "$W/pr" >/dev/null 2>&1 || continue
    sha=$(jq -r .head.sha "$W/pr"); base=$(jq -r '.base.ref // "main"' "$W/pr")
    # 4: the base branch's required checks, once per (repo, base).
    if [ -z "${REQ[$base]+x}" ]; then
      rc=0; GH_REASON=backstop gh_rest GET "repos/$slug/branches/$base/protection/required_status_checks" > "$W/req" < /dev/null || rc=$?
      if [ "$rc" = 0 ]; then REQ[$base]=$(jq -c '[(.contexts // [])[], ((.checks // [])[] | .context)] | unique' "$W/req" 2>/dev/null) || return 75
      elif [ "$rc" = 44 ] || { [ "${GH_REST_STATUS:-}" = 403 ] && [ "${GH_REST_REASON:-}" != rate-limit ]; }; then
        # No protection to read: the repo's list in the row staff.mr-red.required_checks.
        # A repo with no list = unknown: every failed check counts. Fallback: no list,
        # because a repo name may not be in code (bin/deployment-lint.sh).
        REQ[$base]=$(mrr_setting required_checks '{}' | jq -c --arg r "$slug" '.[$r] | select(type == "array" and length > 0 and all(.[]; type == "string"))' 2>/dev/null)
        [ -n "${REQ[$base]}" ] || REQ[$base]=unknown
      else return 75; fi
    fi
    # The check runs at the head, every page.
    : > "$W/runs.l"; rp=1
    while :; do
      rc=0; GH_REASON=backstop gh_rest GET "repos/$slug/commits/$sha/check-runs?filter=latest&per_page=100&page=$rp" > "$W/r" < /dev/null || rc=$?
      [ "$rc" = 44 ] && break
      [ "$rc" = 0 ] && jq -e '.check_runs | type == "array"' "$W/r" >/dev/null 2>&1 || return 75
      jq -c '.check_runs[]' "$W/r" >> "$W/runs.l"
      [ "$(jq '.check_runs | length' "$W/r")" -lt 100 ] && break
      rp=$((rp + 1))
    done
    rc=0; GH_REASON=backstop gh_rest GET "repos/$slug/commits/$sha/status" > "$W/st" < /dev/null || rc=$?
    if [ "$rc" = 44 ]; then echo '{"statuses":[]}' > "$W/st"; elif [ "$rc" != 0 ]; then return 75; fi
    # 5: the red checks.
    jq -sc --arg req "${REQ[$base]}" --argjson now "$NOW" --argjson stuck "$((10#$STUCK))" \
       --slurpfile pr "$W/pr" --slurpfile st "$W/st" '
      ($req == "unknown") as $unk | (if $unk then [] else ($req | fromjson) end) as $rq
      | (map(select(.status == "completed" and (.conclusion | IN("failure", "timed_out", "cancelled"))
                    and ($unk or (.name as $n | $rq | index($n) != null))))) as $failed
      | (map(select(.status == "in_progress" and (.started_at // "") != ""
                    and ($unk or (.name as $n | $rq | index($n) != null))
                    and ($now - ((.started_at | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601))) > $stuck * 60))) as $stuckruns
      | ($pr[0]) as $p
      | {failed: $failed, stuck: $stuckruns,
         checks: ([$failed[].name] + [$stuckruns[] | "stuck:" + .name]
                  + (if any(($p.labels // [])[]; .name == "dequeued") then ["label:dequeued"] else [] end)
                  + (if any(($st[0].statuses // [])[]; .context == "prequeue-verdict" and (.state | IN("failure", "error"))) then ["prequeue-verdict"] else [] end)
                  + (if $p.mergeable_state == "dirty" then ["mergeable:dirty"] else [] end)
                 | unique)}' "$W/runs.l" > "$W/red" 2>/dev/null || return 75
    [ "$(jq '.checks | length' "$W/red")" -gt 0 ] || continue
    checks=$(jq -r '.checks[]' "$W/red")
    fp=$(mrr_fingerprint pr-red "$slug" "#$n" "$checks" "$sha") || continue
    ref=$(jq -r '.head.ref // ""' "$W/pr")
    ticket=$(ticket_branch_key "$ref") || ticket=""
    claim=false; [ -n "$ticket" ] && grep -qxF "$ticket" "$W/claims" && claim=true
    jq -nc --slurpfile pr "$W/pr" --slurpfile red "$W/red" --arg r "$slug" --arg p "$project" --arg h "$sha" \
      --arg fp "$fp" --arg tk "$ticket" --argjson claim "$claim" --arg req "${REQ[$base]}" \
      --arg obs "$(date -u -d "@$NOW" +%FT%TZ)" '
      ($pr[0]) as $q | ($red[0]) as $d | ("#" + ($q.number | tostring)) as $t
      | ($q.html_url // "https://github.com/\($r)/pull/\($q.number)") as $url
      | ([$d.failed[] | {name, id, conclusion, html_url: (.html_url // .details_url // null),
            run_id: (try ((.details_url // .html_url // "") | capture("/runs/(?<x>[0-9]+)") | .x | tonumber) catch null)}]
         + [$d.stuck[] | {name: ("stuck:" + .name), id, conclusion: "stuck", html_url: (.html_url // .details_url // null),
            run_id: (try ((.details_url // .html_url // "") | capture("/runs/(?<x>[0-9]+)") | .x | tonumber) catch null)}]) as $fr
      | {item: {class: "pr-red", repo: $r, target: $t, head: $h, checks: $d.checks},
         title: "Red approved PR \($t) (\($r)): \($d.checks | join(", "))",
         source: {kind: "mr-red-pr-red", url: $url, labels: [($q.labels // [])[] | .name]},
         observedAt: $obs, class: "pr-red", project: $p, repo: $r, target: $t, target_kind: "pr",
         head: $h, checks: $d.checks, fingerprint: $fp, failed_runs: $fr,
         head_ref: ($q.head.ref // null), head_repo: ($q.head.repo.full_name // null), base: ($q.base.ref // null),
         ticket: (if $tk == "" then null else $tk end),
         required: (if $req == "unknown" then "unknown" else "branch-protection" end),
         resolver_claim: $claim, mergeable_state: ($q.mergeable_state // null)}' || return 75
    ITEMS=$((ITEMS + 1))
  done < "$W/nums"
  return 0
}
while read -r project slug; do
  I0=$ITEMS; D0=$DEFERRED
  if read_repo "$project" "$slug" > "$W/items" < /dev/null; then cat "$W/items"
  else ITEMS=$I0; DEFERRED=$D0; UNREAD="${UNREAD:+$UNREAD,}$slug"; fi
done <<<"$REPOS"
[ "$DEFERRED" -gt 0 ] && echo "deferred=$DEFERRED"
[ -n "$UNREAD" ] && echo "incomplete=$UNREAD"
exit 0
