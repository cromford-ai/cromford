#!/bin/bash
# bin/live-check-coverage.sh [--json] — which projects have a working live check
# after a deploy, and what is missing (BH-12016).
#
# It reads the rows that bin/deploy-watch.sh writes: one ledger list for the fleet.
#   complete  yes      the page check and the sign-in check have both passed once.
#                      A check that fails now has worked, so it is still yes.
#             no       `lacks` says which check, and which env names it needs
#             exempt   no production site, nothing deploys, or a hand release
#             unknown  the ledger did not answer
#   mode      what a real failure does now (deploy_watch.mode): off, observe, act,
#             or `act, not ready: <why>`, which observes
# --json: {state, missing:[project], projects:[{project, smoke, signin, complete,
# lacks, mode}], table:[line]}. An env NAME is printed, never a value.
# bin/pipeline-health.sh prints the table and sends one digest line.
# Exit 0; 3 when the ledger did not answer; 2 for bad usage.
set -uo pipefail
H="${HARNESS:-/root/harness}"; export HARNESS="$H"
case "$#:${1:-}" in 0:|1:--json) ;; *) echo "usage: live-check-coverage.sh [--json]" >&2; exit 2 ;; esac
. "$H/bin/lib/env-path.sh" 2>/dev/null || harness_env_dir() { printf '%s\n' "$H/env"; }
# shellcheck disable=SC1091
set -a; . "$(harness_env_dir "$H")/global.env" 2>/dev/null; set +a
# shellcheck source=/dev/null
. "$H/bin/jobs-client.sh" 2>/dev/null
set -uo pipefail
for f in deploy-revert deploy-kind release-model; do
  # shellcheck source=/dev/null
  . "$H/bin/lib/$f.sh" 2>/dev/null || { echo "live-check-coverage: bin/lib/$f.sh did not load" >&2; exit 1; }
done
LOG=""; STATE=ok
# The worker's maximum; the fleet has about 25 projects.
ROWS=$(_jobs_req GET "/api/ledger?kind=deploy_watch&limit=1000" 2>/dev/null) && jq -e '.ledgers | type == "array"' <<<"$ROWS" >/dev/null 2>&1 \
  || { STATE=unknown; ROWS='{"ledgers":[]}'; }
OUT=$(
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    ex=no; mode=-
    if dr_live_exempt "$p"; then ex=yes
    else
      dr_mode "$p" observe; mode=$DR_MODE
      if [ "$mode" = act ] && ! dr_act_ready "$p"; then mode="act, not ready: $DR_NOT_READY"; fi
    fi
    printf '%s\t%s\t%s\n' "$p" "$ex" "$mode"
  done < <("$H/bin/fleet-conf.sh" --projects 2>/dev/null) \
  | jq -Rnc --arg st "$STATE" --slurpfile rows <(printf '%s' "$ROWS") "$DR_WORKED_JQ"'
    ($rows[0].ledgers | map({key, value: ((.detail // {}) | if type == "string" then (try fromjson catch {}) else . end)}) | from_entries) as $w
    | [inputs | split("\t") | . as [$p, $ex, $mode]
       | ($w[$p].checks.smoke // {state:"missing"}) as $s | ($w[$p].checks.signin // {state:"missing"}) as $g
       | ([if $s | worked then empty else "smoke" end,
           if $g | worked then empty elif ($g.need // []) != [] then "sign-in: \($g.need | join(" "))" else "sign-in" end] | join(", ")) as $l
       | {project:$p, smoke:($s | {state, ok_at}), signin:($g | {state, ok_at, need:(.need // [])}),
          complete:(if $ex == "yes" then "exempt" elif $st != "ok" then "unknown" elif $l == "" then "yes" else "no" end), mode:$mode}
       | .lacks = (if .complete == "no" then $l else "" end)
       | if .complete == "unknown" then .smoke = {state:"unknown"} | .signin = {state:"unknown", need:[]} else . end]
    | def pad($n): . + (" " * ([$n - length, 0] | max));
      {state:$st, missing:map(select(.complete == "no") | .project), projects:.,
       table:([["project","complete","smoke","sign-in","mode","lacks"]] + map([.project, .complete, .smoke.state, .signin.state, .mode, .lacks])
         | map("\(.[0] | pad(22)) \(.[1] | pad(9)) \(.[2] | pad(8)) \(.[3] | pad(8)) \(.[4] | pad(8)) \(.[5])" | sub(" +$"; "")))}'
)
[ -n "$OUT" ] || { echo "live-check-coverage: no table" >&2; exit 1; }
if [ "${1:-}" = --json ]; then printf '%s\n' "$OUT"; else jq -r '.table[]' <<<"$OUT"; fi
[ "$STATE" = ok ] || exit 3
