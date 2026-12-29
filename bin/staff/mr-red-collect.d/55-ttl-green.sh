#!/bin/bash
# bin/staff/mr-red-collect.d/55-ttl-green.sh — BH-9542 (BH-9532.3): Mr Red's
# TTL-green source (class ttl-green). Run by bin/staff/mr-red-collect.sh, only
# with MRR_TICK=1.
# owner: BH-9532.3
#
# A ttl-green PR is QUEUED and its prequeue-verdict status was published by the
# conductor's TTL backstop (mc_vs_ttl_republish -> pq_status_ensure, text
# "no red pre-queue verdict on this head: QUEUED past its QUEUED TTL"), not by
# a real gate run. Lever 50-unstick.sh gives it one gate rerun.
#
# Repos: as 40-main-red.sh. No repo, or the pr-state-rows flag down = print
# nothing, exit 0, before any read. Per repo, the pr_state rows (keyset pages,
# at most staff.mr-red.gh_page_max) in state QUEUED with a 40-hex head; per
# head one GET repos/<repo>/commits/<head>/statuses?per_page=100. The NEWEST
# status of context prequeue-verdict (by updated_at, then created_at) with
# state success and a description matching `QUEUED past its [A-Z_]+ TTL` =
# one item, class ttl-green, target #<n>, checks [prequeue-verdict]. A 404 =
# no item. GitHub: one gh_budget_low staff-mr-red before the first GitHub read
# (plan A14); low = exit 75. A failed read = exit 75. After MRR_MAX_ITEMS items
# the rest are not read; their count is the last line, `deferred=<n>`.
#
# Env: MRR_TICK=1, MRR_MAX_ITEMS (fallback 50, row staff.mr-red.max_items_tick).
# EXIT 0 every read; 75 a read failed.
set -uo pipefail
[ "${MRR_TICK:-}" = 1 ] || exit 0
H="${HARNESS:-/root/harness}"
LIBD="$(cd "$(dirname "$0")/../.." && pwd)"
REPOS=$(awk '$1 !~ /^#/ && NF >= 2 && $2 ~ /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/ && !seen[$2]++ { print $1, $2 }' \
  "${FLEET_CONF:-$H/fleet.conf}" 2>/dev/null)
[ -n "$REPOS" ] || exit 0
# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" 2>/dev/null || . "$LIBD/jobs-client.sh" 2>/dev/null
# shellcheck source=bin/lib/gh-rest.sh
. "$H/bin/lib/gh-rest.sh" 2>/dev/null || . "$LIBD/lib/gh-rest.sh" 2>/dev/null
# shellcheck source=bin/lib/gh-budget.sh
. "$H/bin/lib/gh-budget.sh" 2>/dev/null || . "$LIBD/lib/gh-budget.sh" 2>/dev/null
# shellcheck source=bin/lib/staff-contract.sh
. "$H/bin/lib/staff-contract.sh" 2>/dev/null || . "$LIBD/lib/staff-contract.sh" 2>/dev/null
# shellcheck source=bin/lib/mr-red.sh
. "$H/bin/lib/mr-red.sh" 2>/dev/null || . "$LIBD/lib/mr-red.sh" 2>/dev/null
# shellcheck source=bin/lib/mr-red-unblock.sh
. "$H/bin/lib/mr-red-unblock.sh" 2>/dev/null || . "$LIBD/lib/mr-red-unblock.sh" 2>/dev/null
for fn in gh_rest gh_budget_low pr_rows_on pr_state_page staff_knob mrr_fingerprint mru_repos; do
  command -v "$fn" >/dev/null 2>&1 || exit 75
done
pr_rows_on || exit 0

MAX="${MRR_MAX_ITEMS:-}"; [[ $MAX =~ ^[0-9]+$ ]] && [ "$((10#$MAX))" -gt 0 ] || MAX=50       # fallback; row staff.mr-red.max_items_tick
ALLOW=$(mru_repos)
REPOS=$(while read -r p r; do grep -qxF -- "$r" <<<"$ALLOW" && printf '%s %s\n' "$p" "$r"; done <<<"$REPOS")
[ -n "$REPOS" ] || exit 0
PAGES=$(staff_knob mr-red gh_page_max 10)                   # fallback 10; row staff.mr-red.gh_page_max
W=$(mktemp -d "${TMPDIR:-/tmp}/mr-red-ttl-green.XXXXXX") || exit 75
trap 'rm -rf "$W"' EXIT

BUDGET=0
ITEMS=0; DEFERRED=0
while read -r project slug; do
  : > "$W/rows"
  before=""; pg=0
  while [ "$pg" -lt "$PAGES" ]; do
    rc=0
    pr_state_page 100 "$before" "$slug" > "$W/page" || rc=$?
    [ "$rc" = 2 ] && break
    [ "$rc" = 0 ] && jq -e '.rows | type == "array"' "$W/page" >/dev/null 2>&1 || exit 75
    jq -c '.rows[] | select(.state == "QUEUED")' "$W/page" >> "$W/rows"
    [ "$(jq '.rows | length' "$W/page")" -lt 100 ] && break
    before=$(jq -r '[.rows[].id] | min' "$W/page")
    [[ $before =~ ^[0-9]+$ ]] || break
    pg=$((pg + 1))
  done
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    n=$(jq -r '.number // ""' <<<"$row"); head=$(jq -r '.head // ""' <<<"$row")
    [[ $n =~ ^[0-9]+$ ]] && [[ $head =~ ^[0-9a-f]{40}$ ]] || continue
    if [ "$ITEMS" -ge "$MAX" ]; then DEFERRED=$((DEFERRED + 1)); continue; fi
    if [ "$BUDGET" = 0 ]; then gh_budget_low staff-mr-red; [ $? = 0 ] && exit 75; BUDGET=1; fi
    rc=0
    GH_REASON=backstop gh_rest GET "repos/$slug/commits/$head/statuses?per_page=100" > "$W/st" < /dev/null || rc=$?
    [ "$rc" = 44 ] && continue
    [ "$rc" = 0 ] && jq -e 'type == "array"' "$W/st" >/dev/null 2>&1 || exit 75
    jq -e '[.[] | select(.context == "prequeue-verdict")]
      | sort_by(.updated_at // .created_at // "") | last
      | . != null and .state == "success" and ((.description // "") | test("QUEUED past its [A-Z_]+ TTL"))' \
      "$W/st" >/dev/null 2>&1 || continue
    fp=$(mrr_fingerprint ttl-green "$slug" "#$n" prequeue-verdict "$head") || continue
    jq -nc --argjson row "$row" --arg r "$slug" --arg p "$project" --arg h "$head" --arg fp "$fp" '
      ("#" + ($row.number | tostring)) as $t
      | {item: {class: "ttl-green", repo: $r, target: $t, head: $h, checks: ["prequeue-verdict"]},
         title: "PR \($t) is QUEUED on a TTL-green verdict (\($r))",
         source: {kind: "mr-red-ttl-green", url: ($row.url // "https://github.com/\($r)/pull/\($row.number)"), labels: []},
         observedAt: $row.since, class: "ttl-green", project: $p, repo: $r, target: $t, target_kind: "pr",
         head: $h, checks: ["prequeue-verdict"], fingerprint: $fp,
         state: $row.state, since: $row.since, url: ($row.url // null)}'
    ITEMS=$((ITEMS + 1))
  done < "$W/rows"
done <<<"$REPOS"
[ "$DEFERRED" -gt 0 ] && echo "deferred=$DEFERRED"
exit 0
