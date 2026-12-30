#!/bin/bash
# tests/live-check-coverage.bh-12016-test.sh — which projects have a live check
# and a signed-in check after a deploy (BH-12016).
#
# WHAT IS UNDER TEST. The real bin/live-check-coverage.sh over the rows that the
# real bin/deploy-watch.sh writes, in the scratch world of
# bin/lib/deploy-drill-fixture.sh, and the coverage block of the shipped
# bin/pipeline-health.sh, cut out by its markers.
#   T6  a project with no QA env shows sign-in missing and the two names
#   E*  exempt projects, the mode column, an outage
#   PH* one digest line for a fleet run, nothing for a project run
# Run from anywhere: bash tests/live-check-coverage.bh-12016-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
. "$SRC/bin/lib/deploy-drill-fixture.sh" || { echo "FAIL: no fixture"; exit 1; }
PASS=0; FAIL=0
is() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) PASS=$((PASS+1)) ;; *) FAIL=$((FAIL+1)); echo "FAIL: $1 ('$3' not in: ${2:0:400})" ;; esac; }
W="$T/w"; T1=$((DDF_T0+3600))
ddf_make "$W" "$SRC/bin" full || { echo "FAIL: the scratch world did not build"; exit 1; }
for p in noqa norow project-3 nothing; do ddf_project "$W" "$p" || exit 1; done
sed -i '/^QA_/d' "$W/env/noqa.env"
sed -i 's#^nothing org/nothing https://[^ ]*#nothing org/nothing -#' "$W/fleet.conf"
cov() { ddf_run "$W" "$T1" live-check-coverage.sh "$@"; }
of() { jq -r --arg p "$1" ".projects[] | select(.project == \$p) | $2" <<<"$J" 2>/dev/null; }

# ── T6 the rows of the real watch, read by the real table ───────────────────
ddf_tick "$W" full "$T1"; ddf_tick "$W" noqa "$T1"; J=$(cov --json); RC=$?
is "T6 the answer" "$RC $(jq -r .state <<<"$J")" "0 ok"
is "T6 no QA env: sign-in missing, not complete" "$(of noqa '"\(.smoke.state) \(.signin.state) \(.complete)"')" "ok missing no"
is "T6 the two env names" "$(of noqa '.signin.need | join(",")')" "QA_CLERK_SECRET_KEY,QA_TEST_USER_ID"
is "T6 both checks: complete, with a pass time" "$(of full '"\(.smoke.state) \(.signin.state) \(.complete) \(.signin.ok_at)"')" "ok ok yes $T1"
is "T6 no row yet: missing" "$(of norow '"\(.smoke.state) \(.signin.state) \(.complete)"')" "missing missing no"
is "T6 the missing list" "$(jq -r '.missing | join(",")' <<<"$J")" "noqa,norow"
is "T6 a value of an env never shows" "$(grep -c 'fixture' <<<"$J$(cov)")" 0
TAB=$(cov); has "T6 the table names what is missing" "$(grep '^noqa ' <<<"$TAB")" "QA_CLERK_SECRET_KEY"
is "T6 one line per project and a header" "$(grep -c . <<<"$TAB")" 6

# ── E exempt, mode, outage ──────────────────────────────────────────────────
is "E a hand release and no production site are exempt" "$(of project-3 .complete) $(of nothing .complete)" "exempt exempt"
ddf_set "$W" deploy.norow.kind none; J=$(cov --json); is "E a project that deploys nothing is exempt" "$(of norow .complete)" exempt
is "E no mode row" "$(of full .mode)" observe
ddf_set "$W" deploy_watch.mode.full act; J=$(cov --json); has "E act and not ready says so" "$(of full .mode)" "act, not ready: the revert drill never ran"
ddf_drill_row "$W" green "$DDF_T0"; J=$(cov --json); is "E act and ready" "$(of full .mode)" act
echo 500 > "$W/fake/page-full"; ddf_serve "$W" full "$(ddf_commit "$W" full src/x.ts x 5)"; ddf_tick "$W" full $((T1+60)); J=$(cov --json)
is "E a check that fails now has worked: still complete" "$(of full '"\(.smoke.state) \(.complete)"')" "failing yes"
touch "$W/list-rows-down"; J=$(cov --json); RC=$?; TAB=$(cov)
is "E the ledger did not answer: unknown, never missing, rc 3" "$RC $(jq -r '"\(.state) \(.missing | length) \([.projects[] | select(.complete == "unknown")] | length)"' <<<"$J")" "3 unknown 0 2"
has "E the table says it too" "$TAB" "unknown"
rm -f "$W/list-rows-down"; cov --nope >/dev/null 2>&1; is "E bad usage" "$?" 2

# ── PH the block of the shipped pipeline-health ─────────────────────────────
BLK=$(sed -n '/^# >>> live check coverage (BH-12016)/,/^# <<< live check coverage/p' "$SRC/bin/pipeline-health.sh")
is "PH the block is in the render, once" "$(grep -c '^# >>> live check coverage' <<<"$BLK")" 1
has "PH its key can end by itself" "$(grep -m1 '^RETRACT_NS=' "$SRC/bin/pipeline-health.sh")" "|livecoverage"
PHL="$W/logs/pipeline-health.log"; mkdir -p "$W/logs"
ph() { # ph <fleet|project> [ttl env]
  : > "$PHL"; : > "$T/digest"; : > "$T/fired"
  { echo 'set -uo pipefail; H="$HARNESS"; FIRED="$1"; D="$2"; STAMP() { echo now; }'
    echo 'alert_digest() { echo "$2" >> "$FIRED"; printf "%s\t%s\t%s\n" "$1" "$2" "$3" >> "$D"; }; alert() { echo "PAGE $*" >> "$D"; }'
    echo "ph_fleet() { [ $1 = fleet ]; }"; printf '%s\n' "$BLK"; } > "$W/bin/ph-block.sh"
  ddf_run "$W" "$T1" ph-block.sh "$T/fired" "$T/digest"
}
sed -i '/^deploy.norow.kind/d' "$W/fake/settings.tsv"; ph fleet
is "PH fleet: one digest line for the fleet, once a day" "$(grep -c . "$T/digest") $(cut -f1-2 "$T/digest" | tr '\t' ' ')" "1 86400 livecoverage:fleet"
has "PH the line names each project and what is missing" "$(cat "$T/digest")" "noqa (sign-in: QA_CLERK_SECRET_KEY QA_TEST_USER_ID)"
has "PH the line names the project with no row" "$(cat "$T/digest")" "norow (smoke, sign-in)"
is "PH the table is in the log" "$(grep -c 'live check coverage: ' "$PHL")" 6
ph project; is "PH a project run prints nothing" "$(grep -c . "$T/digest") $(grep -c . "$PHL") $(grep -c . "$T/fired")" "0 0 0"
touch "$W/list-rows-down"; ph fleet; rm -f "$W/list-rows-down"
is "PH an outage: no finding, and the open key is carried" "$(grep -c . "$T/digest") $(cat "$T/fired")" "0 +=livecoverage:fleet"
ddf_set "$W" deploy.norow.kind none; ddf_set "$W" deploy.noqa.kind none; ph fleet; is "PH nothing missing: no finding, and the key can end" "$(grep -c . "$T/digest") $(grep -c . "$T/fired")" "0 0"
is "PH the knob: registry default and code fallback" "$(jq -r .default "$SRC/catalog/lanes.d/pipeline-health.knobs.d/PH_LIVECOV_TTL_S.json") $(grep -c 'PH_LIVECOV_TTL_S:-86400' <<<"$BLK")" "86400 1"
is "0 vendor calls" "$(cat "$W/calls/vendor")" ""

# The scratch world must run the shipped script, not a copy or a stub.
is "the world runs the real live-check-coverage.sh" "$(readlink -f "$W/bin/live-check-coverage.sh")" "$(readlink -f "$SRC/bin/live-check-coverage.sh")"
is "the world runs the real deploy-watch.sh" "$(readlink -f "$W/bin/deploy-watch.sh")" "$(readlink -f "$SRC/bin/deploy-watch.sh")"
echo "live-check-coverage: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
