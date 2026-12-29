#!/bin/bash
# bin/staff/mr-red-collect.d/50-parks.sh — BH-9542 (BH-9532.3): Mr Red's park
# source (classes parked, unqueued and pr-red). Run by
# bin/staff/mr-red-collect.sh, only with MRR_TICK=1.
# owner: BH-9532.3
#
# Repos: as 40-main-red.sh (fleet.conf repos that are in the row
# staff.mr-red.unblock_repos). No repo, or the pr-state-rows flag down
# (pr_rows_on, bin/lib/jobs/jobs.sh) = print nothing, exit 0, before any read.
# Per repo, the CURRENT conductor state of each PR (pr_state_page <100>
# <before-id> <repo>, keyset pages, at most staff.mr-red.gh_page_max pages):
#   BLOCKED_HUMAN, RED_TWICE  past the TTL = class parked. TTL = MC_TTL_<STATE>
#                             seconds when set (a positive number), else
#                             staff.mr-red.park_ttl_min minutes (fallback 120).
#   READY                     past MC_TTL_READY seconds (fallback 1200, the
#                             READY default of mc_ttl in bin/lib/mc/classify.sh)
#                             = class unqueued (approved, green, not queued).
#   WAIT_MIGRATION            any age = class pr-red (plan A11), checks = the
#                             failing (failure, timed_out) check-run names of
#                             the head: GET repos/<repo>/commits/<head>/
#                             check-runs?filter=latest&per_page=100&page=<p>,
#                             at most gh_page_max pages. A 404 or no failing
#                             run = no item.
#   A row with an unreadable since, no 40-hex head or a bad number is never
#   an item. Every item: target #<n>, target_kind pr, checks [<state>] unless
#   named above, plus state, since, reason and url.
# GitHub: one gh_budget_low staff-mr-red, only before the FIRST GitHub read
# (plan A14); low = exit 75. A failed read = exit 75. After MRR_MAX_ITEMS items
# the rest are not read; their count is the last line, `deferred=<n>`.
#
# Env: MRR_TICK=1, MRR_MAX_ITEMS (fallback 50, row staff.mr-red.max_items_tick),
# MRR_NOW (epoch seconds, honored only with HARNESS_TEST_SANDBOX=1),
# MC_TTL_<STATE> (seconds; env/global.env). EXIT 0 every read; 75 a read failed.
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
NOW=$(date -u +%s)
[ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ ${MRR_NOW:-} =~ ^[0-9]+$ ]] && NOW=$MRR_NOW
ALLOW=$(mru_repos)
REPOS=$(while read -r p r; do grep -qxF -- "$r" <<<"$ALLOW" && printf '%s %s\n' "$p" "$r"; done <<<"$REPOS")
[ -n "$REPOS" ] || exit 0
PARK_S=$(( $(staff_knob mr-red park_ttl_min 120) * 60 ))   # fallback 120; row staff.mr-red.park_ttl_min
PAGES=$(staff_knob mr-red gh_page_max 10)                   # fallback 10; row staff.mr-red.gh_page_max
W=$(mktemp -d "${TMPDIR:-/tmp}/mr-red-parks.XXXXXX") || exit 75
trap 'rm -rf "$W"' EXIT

# ttl_of <state> — the TTL in seconds of a park state.
ttl_of() {
  local v="MC_TTL_$1"; v="${!v:-}"
  if [[ $v =~ ^[0-9]+$ ]] && [ "$((10#$v))" -gt 0 ]; then printf '%s' "$((10#$v))"; return 0; fi
  case "$1" in
    READY) printf 1200 ;;   # fallback; knob MC_TTL_READY (mc_ttl READY default, bin/lib/mc/classify.sh)
    *) printf '%s' "$PARK_S" ;;
  esac
}
BUDGET=0
# gh_ok — the lazy budget read (plan A14): once, before the first GitHub read.
gh_ok() {
  [ "$BUDGET" = 1 ] && return 0
  gh_budget_low staff-mr-red; [ $? = 0 ] && exit 75
  BUDGET=1
}
# failing_checks <slug> <head> — the failing check-run names, one a line.
# rc 44 = no runs (404); exit 75 on any other failed read.
failing_checks() {
  local p=1 rc
  : > "$W/runs.l"
  while [ "$p" -le "$PAGES" ]; do
    rc=0
    GH_REASON=backstop gh_rest GET "repos/$1/commits/$2/check-runs?filter=latest&per_page=100&page=$p" > "$W/r" < /dev/null || rc=$?
    [ "$rc" = 44 ] && return 44
    [ "$rc" = 0 ] && jq -e '.check_runs | type == "array"' "$W/r" >/dev/null 2>&1 || exit 75
    jq -c '.check_runs[]' "$W/r" >> "$W/runs.l"
    [ "$(jq '.check_runs | length' "$W/r")" -lt 100 ] && break
    p=$((p + 1))
  done
  jq -r 'select(.conclusion == "failure" or .conclusion == "timed_out") | .name' "$W/runs.l" | LC_ALL=C sort -u
}

ITEMS=0; DEFERRED=0
while read -r project slug; do
  : > "$W/rows"
  before=""; pg=0
  while [ "$pg" -lt "$PAGES" ]; do
    rc=0
    pr_state_page 100 "$before" "$slug" > "$W/page" || rc=$?
    [ "$rc" = 2 ] && break
    [ "$rc" = 0 ] && jq -e '.rows | type == "array"' "$W/page" >/dev/null 2>&1 || exit 75
    jq -c '.rows[]' "$W/page" >> "$W/rows"
    [ "$(jq '.rows | length' "$W/page")" -lt 100 ] && break
    before=$(jq -r '[.rows[].id] | min' "$W/page")
    [[ $before =~ ^[0-9]+$ ]] || break
    pg=$((pg + 1))
  done
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    st=$(jq -r '.state // ""' <<<"$row"); n=$(jq -r '.number // ""' <<<"$row"); head=$(jq -r '.head // ""' <<<"$row")
    case "$st" in BLOCKED_HUMAN|RED_TWICE) class=parked ;; READY) class=unqueued ;; WAIT_MIGRATION) class=pr-red ;; *) continue ;; esac
    [[ $n =~ ^[0-9]+$ ]] && [[ $head =~ ^[0-9a-f]{40}$ ]] || continue
    since=$(jq -r '.since // ""' <<<"$row")
    [ -n "$since" ] || continue
    at=$(date -u -d "$since" +%s 2>/dev/null) || continue
    [[ $at =~ ^[0-9]+$ ]] || continue
    if [ "$class" != pr-red ]; then
      [ "$((NOW - at))" -ge "$(ttl_of "$st")" ] || continue
    fi
    if [ "$ITEMS" -ge "$MAX" ]; then DEFERRED=$((DEFERRED + 1)); continue; fi
    checks=$st
    if [ "$class" = pr-red ]; then
      gh_ok
      rc=0; checks=$(failing_checks "$slug" "$head") || rc=$?
      [ "$rc" = 44 ] && continue
      [ "$rc" = 0 ] || exit 75
      [ -n "$checks" ] || continue
    fi
    fp=$(mrr_fingerprint "$class" "$slug" "#$n" "$checks" "$head") || continue
    jq -nc --argjson row "$row" --arg c "$class" --arg r "$slug" --arg p "$project" --arg h "$head" --arg fp "$fp" \
      --argjson ck "$(printf '%s\n' "$checks" | jq -Rsc 'split("\n") | map(select(. != ""))')" '
      ("#" + ($row.number | tostring)) as $t
      | {item: {class: $c, repo: $r, target: $t, head: $h, checks: $ck},
         title: "PR \($t) waits in \($row.state) (\($r))",
         source: {kind: "mr-red-\($c)", url: ($row.url // "https://github.com/\($r)/pull/\($row.number)"), labels: []},
         observedAt: $row.since, class: $c, project: $p, repo: $r, target: $t, target_kind: "pr",
         head: $h, checks: $ck, fingerprint: $fp,
         state: $row.state, since: $row.since, reason: ($row.reason // null), url: ($row.url // null)}'
    ITEMS=$((ITEMS + 1))
  done < "$W/rows"
done <<<"$REPOS"
[ "$DEFERRED" -gt 0 ] && echo "deferred=$DEFERRED"
exit 0
