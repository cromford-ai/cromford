#!/bin/bash
# bin/staff/mr-red-collect.d/40-main-red.sh — BH-9542 (BH-9532.3): Mr Red's
# main-red source (classes main-red and freeze-relabel). Run by
# bin/staff/mr-red-collect.sh, only with MRR_TICK=1. It makes 0 GitHub calls,
# so it reads no gh budget (plan A14).
# owner: BH-9532.3
#
# Repos: the repos of fleet.conf (`<project> <repo>` lines, the first project
# of a repo wins; FLEET_CONF overrides the path) that are also in the row
# staff.mr-red.unblock_repos (mru_repos, bin/lib/mr-red-unblock.sh). No repo =
# print nothing, exit 0. An empty fleet list exits before any read.
#   1  GET /api/main-red: the live freezes (the console banner's read). A row
#      whose slug is in the list and whose sha is 40 hex = one item, class
#      main-red, target main, head = the red sha, checks = [job, else
#      workflow, else the freeze name], plus name, since and run_url.
#   2  GET /api/mr-red/actions?lever=freeze&state=done&limit=50: each `lift:`
#      row of a listed repo whose evidence.cleared_at is at least
#      relabel_after_min minutes old and less than lookback_h hours old = one
#      item, class freeze-relabel, head = evidence.sha (the lifted red sha,
#      written by bin/staff/mr-red.d/40-freeze.sh), checks = [evidence.name].
#   A failed or unparsable read = exit 75 (the runner drops every item of
#   this source and names it in incomplete=). After MRR_MAX_ITEMS items the
#   rest are counted on the last line, `deferred=<n>`.
#
# Env (set by bin/staff/mr-red.sh tick): MRR_TICK=1, MRR_LOOKBACK_H (fallback
# 24, row staff.mr-red.lookback_h), MRR_MAX_ITEMS (fallback 50, row
# staff.mr-red.max_items_tick), MRR_NOW (epoch seconds, honored only with
# HARNESS_TEST_SANDBOX=1). EXIT 0 every read; 75 a read failed.
set -uo pipefail
[ "${MRR_TICK:-}" = 1 ] || exit 0
H="${HARNESS:-/root/harness}"
LIBD="$(cd "$(dirname "$0")/../.." && pwd)"
REPOS=$(awk '$1 !~ /^#/ && NF >= 2 && $2 ~ /^[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+$/ && !seen[$2]++ { print $1, $2 }' \
  "${FLEET_CONF:-$H/fleet.conf}" 2>/dev/null)
[ -n "$REPOS" ] || exit 0
# shellcheck source=bin/jobs-client.sh
. "$H/bin/jobs-client.sh" 2>/dev/null || . "$LIBD/jobs-client.sh" 2>/dev/null
# shellcheck source=bin/lib/staff-contract.sh
. "$H/bin/lib/staff-contract.sh" 2>/dev/null || . "$LIBD/lib/staff-contract.sh" 2>/dev/null
# shellcheck source=bin/lib/mr-red.sh
. "$H/bin/lib/mr-red.sh" 2>/dev/null || . "$LIBD/lib/mr-red.sh" 2>/dev/null
# shellcheck source=bin/lib/mr-red-unblock.sh
. "$H/bin/lib/mr-red-unblock.sh" 2>/dev/null || . "$LIBD/lib/mr-red-unblock.sh" 2>/dev/null
for fn in _jobs_req staff_knob mrr_actions_get mrr_fingerprint mru_repos; do command -v "$fn" >/dev/null 2>&1 || exit 75; done

LOOK="${MRR_LOOKBACK_H:-}"; [[ $LOOK =~ ^[0-9]+$ ]] && [ "$((10#$LOOK))" -gt 0 ] || LOOK=24   # fallback; row staff.mr-red.lookback_h
MAX="${MRR_MAX_ITEMS:-}"; [[ $MAX =~ ^[0-9]+$ ]] && [ "$((10#$MAX))" -gt 0 ] || MAX=50       # fallback; row staff.mr-red.max_items_tick
NOW=$(date -u +%s)
[ "${HARNESS_TEST_SANDBOX:-}" = 1 ] && [[ ${MRR_NOW:-} =~ ^[0-9]+$ ]] && NOW=$MRR_NOW

ALLOW=$(mru_repos)
# The fleet repos that are also in the unblock list: `<project> <repo>` lines.
REPOS=$(while read -r p r; do grep -qxF -- "$r" <<<"$ALLOW" && printf '%s %s\n' "$p" "$r"; done <<<"$REPOS")
[ -n "$REPOS" ] || exit 0
RELABEL=$(staff_knob mr-red relabel_after_min 10)   # fallback 10; row staff.mr-red.relabel_after_min
PMAP=$(awk '{print $2 "\t" $1}' <<<"$REPOS" | jq -Rsc 'split("\n") | map(select(. != "") | split("\t") | {(.[0]): .[1]}) | add // {}')

ITEMS=0; DEFERRED=0
# emit <class> <slug> <head> <checks-json> <extra-json> — one item line.
emit() {
  local fp
  if [ "$ITEMS" -ge "$MAX" ]; then DEFERRED=$((DEFERRED + 1)); return 0; fi
  fp=$(mrr_fingerprint "$1" "$2" main "$(jq -r '.[]' <<<"$4")" "$3") || return 0
  jq -nc --arg c "$1" --arg r "$2" --arg h "$3" --argjson ck "$4" --argjson x "$5" --arg fp "$fp" \
    --arg p "$(jq -r --arg r "$2" '.[$r] // ""' <<<"$PMAP")" '
    {item: {class: $c, repo: $r, target: "main", head: $h, checks: $ck},
     title: (if $c == "main-red" then "Main is red at \($h[0:12]) (\($r))" else "Relabel the PRs paused by the lifted freeze at \($h[0:12]) (\($r))" end),
     source: {kind: "mr-red-\($c)", url: ($x.run_url // "https://github.com/\($r)/commit/\($h)"), labels: []},
     observedAt: ($x.since // $x.cleared_at // null), class: $c, project: $p, repo: $r, target: "main", target_kind: "branch",
     head: $h, checks: $ck, fingerprint: $fp} + $x'
  ITEMS=$((ITEMS + 1))
}

# 1: the live freezes.
rc=0; FR=$(_jobs_req GET /api/main-red) || rc=$?
[ "$rc" = 0 ] && jq -e '.main_red | type == "array"' <<<"$FR" >/dev/null 2>&1 || exit 75
while IFS= read -r row; do
  [ -n "$row" ] || continue
  slug=$(jq -r '.slug // ""' <<<"$row"); sha=$(jq -r '.sha // ""' <<<"$row")
  jq -e --arg r "$slug" 'has($r)' <<<"$PMAP" >/dev/null 2>&1 || continue
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || continue
  emit main-red "$slug" "$sha" "$(jq -c '[.job // .workflow // .name]' <<<"$row")" \
    "$(jq -c '{name, since, run_url}' <<<"$row")"
done < <(jq -c '.main_red[]' <<<"$FR")

# 2: our lifts in the relabel window.
rc=0; LR=$(mrr_actions_get "lever=freeze&state=done&limit=50") || rc=$?
[ "$rc" = 0 ] && jq -e '.actions | type == "array"' <<<"$LR" >/dev/null 2>&1 || exit 75
while IFS= read -r row; do
  [ -n "$row" ] || continue
  slug=$(jq -r '.repo // ""' <<<"$row"); sha=$(jq -r '.evidence.sha // ""' <<<"$row")
  jq -e --arg r "$slug" 'has($r)' <<<"$PMAP" >/dev/null 2>&1 || continue
  [[ $sha =~ ^[0-9a-f]{40}$ ]] || continue
  ca=$(jq -r '.evidence.cleared_at // ""' <<<"$row")
  [ -n "$ca" ] || continue
  at=$(date -u -d "$ca" +%s 2>/dev/null) || continue
  [[ $at =~ ^[0-9]+$ ]] || continue
  age=$((NOW - at))
  [ "$age" -ge "$((RELABEL * 60))" ] && [ "$age" -lt "$((10#$LOOK * 3600))" ] || continue
  name=$(jq -r '.evidence.name // ""' <<<"$row")
  [ -n "$name" ] || continue
  emit freeze-relabel "$slug" "$sha" "$(jq -nc --arg n "$name" '[$n]')" \
    "$(jq -c '{name: .evidence.name, cleared_at: .evidence.cleared_at, lift_key: .action_key}' <<<"$row")"
done < <(jq -c '.actions[] | select((.approach // "") | startswith("lift:"))' <<<"$LR")
[ "$DEFERRED" -gt 0 ] && echo "deferred=$DEFERRED"
exit 0
