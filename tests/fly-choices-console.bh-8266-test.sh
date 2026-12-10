#!/bin/bash
# tests/fly-choices-console.bh-8266-test.sh — the Fly box choices in the
# console (BH-8266): Onboard step 1 Advanced, the two Project Ready sheets,
# the fleet Machines page key sheets and Provision a box.
#
# The screens are proved by node --test in
# console-ui/tests/onboard-fly-choices.bh-8266.test.js (the console-ui job) and
# the worker half by worker/jobs/test/onboarding-box-run.bh-8266.test.js.
# This file is the part the impact lane and the orphan ratchet can SEE:
#   1. it names every new or changed source by path;
#   2. it runs the console scope builders' output (lib/fly-settings.js) through
#      the hub parser envelope_fleet_scope_parse and the worker FLEET_SCOPE_RE,
#      so writer and both readers agree;
#   3. it feeds the W5 fixture (a box-only dedicated run, tailscale off, as the
#      worker GET returns it) to the runner's _obr_box_inputs;
#   4. it runs the node suite when console-ui/node_modules is installed.
# Run from anywhere: bash tests/fly-choices-console.bh-8266-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: got '$2' want '$3'"; fi; }

FLY="$DIR/console-ui/src/lib/fly-settings.js"
SEC="$DIR/worker/jobs/src/routes/secret-envelopes.js"
FIXTURE="$DIR/tests/fixtures/onboarding-box-run.bh-8266.json"
NODE_TEST="$DIR/console-ui/tests/onboard-fly-choices.bh-8266.test.js"

# --- 1: the sources ------------------------------------------------------------
for f in console-ui/src/api-fly.js console-ui/src/lib/fly-settings.js console-ui/src/lib/onboard.js \
         console-ui/src/lib/ready-cards.js console-ui/src/screens/Onboard.js console-ui/src/screens/ProjectReady.js \
         console-ui/src/screens/settings/fleet/Machines.js console-ui/src/ui/BoxSheet.js console-ui/src/ui/FleetKeySheet.js \
         worker/jobs/src/routes/onboarding.js worker/jobs/src/routes/onboarding-runner.js \
         worker/jobs/test/onboarding-box-run.bh-8266.test.js console-ui/tests/onboard-fly-choices.bh-8266.test.js \
         tests/fixtures/onboarding-box-run.bh-8266.json bin/onboard-run.sh bin/lib/envelope-fleet.sh; do
  [ -f "$DIR/$f" ] && ok "S1 source $f" || bad "S1 missing $f"
done

command -v node >/dev/null 2>&1 || { echo "fly-choices-console: SKIPPED the node parts: node is not installed on this box"; exit 1; }
command -v jq >/dev/null 2>&1 || { echo "fly-choices-console: jq is not installed"; exit 1; }

# --- 2: the scope builders against both readers --------------------------------
# One line per case: "<name> <scope or null>".
SCOPES=$(node --input-type=module -e "
import { FLY_SCOPE, TAILSCALE_FLEET_SCOPE, tailscaleScope } from '$FLY';
const rows = [
  ['fly-org', FLY_SCOPE('my-org')],
  ['ts-fleet', TAILSCALE_FLEET_SCOPE],
  ['ts-project', tailscaleScope('acme-os')],
  ['ts-project-trim', tailscaleScope(' acme-os ')],
  ['ts-bad-upper', tailscaleScope('Acme')],
  ['ts-bad-dots', tailscaleScope('a..b')],
  ['ts-bad-empty', tailscaleScope('')],
];
for (const [n, s] of rows) console.log(n + ' ' + (s === null ? 'null' : s));
" 2>&1) || { bad "S2 the scope builders did not run: $SCOPES"; SCOPES=''; }

# shellcheck source=bin/lib/envelope-fleet.sh
. "$DIR/bin/lib/envelope-fleet.sh" || { bad "S2 cannot source bin/lib/envelope-fleet.sh"; }

want_scope() { # the scope each builder case must produce
  case "$1" in
    fly-org) echo 'fleet:fly:my-org' ;;
    ts-fleet) echo 'fleet:tailscale' ;;
    ts-project|ts-project-trim) echo 'fleet:tailscale:acme-os' ;;
    *) echo null ;;
  esac
}
want_parse() {
  case "$1" in
    fly-org) echo 'fly my-org' ;;
    ts-fleet) echo 'tailscale -' ;;
    ts-project|ts-project-trim) echo 'tailscale acme-os' ;;
  esac
}
# The worker regex, read from its source line: importing the route pulls in
# core.js and the git-ignored catalog/lanes.json render.
FLEET_RE=$(sed -n 's/^export const FLEET_SCOPE_RE = \(\/.*\/\);$/\1/p' "$SEC")
[ -n "$FLEET_RE" ] && ok "S2 FLEET_SCOPE_RE read from $SEC" || bad "S2 no FLEET_SCOPE_RE line in $SEC"
NCASES=0
while read -r name scope; do
  [ -n "$name" ] || continue
  NCASES=$((NCASES+1))
  eq "S2 builder $name" "$scope" "$(want_scope "$name")"
  [ "$scope" = null ] && continue
  eq "S2 hub parse $name" "$(envelope_fleet_scope_parse "$scope")" "$(want_parse "$name")"
  w=$(node -e "
const re = eval(process.argv[1]);
console.log(re.test(process.argv[2]) && !process.argv[2].includes('..') ? 'yes' : 'no');
" "$FLEET_RE" "$scope" 2>&1)
  eq "S2 worker FLEET_SCOPE_RE $name" "$w" yes
done <<< "$SCOPES"
eq "S2 scope cases run" "$NCASES" 7

# --- 3: the W5 fixture into the runner's box inputs ----------------------------
jq '{run: {inputs: .inputs}, steps: [.steps[] | {station: ., state: "queued"}]}' "$FIXTURE" > "$T/run.json" \
  || bad "S3 the fixture is not JSON"
mkdir -p "$T/h/logs"
GOT=$( ( export HARNESS="$T/h"
         ONBOARD_RUN_LIB_ONLY=1 . "$DIR/bin/onboard-run.sh" || exit 98
         _obr_box_inputs "$T/run.json"
         printf '%s|%s|%s' "$OBS_BOX_PATH" "$OBS_HAVE_BOX" "$OBS_TAILSCALE" ) 2>&1 )
eq "S3 _obr_box_inputs on the W5 fixture" "$GOT" "dedicated||off"
eq "S3 the fixture's queued steps" "$(jq -c '[.steps[] | select(.state == "queued") | .station]' "$T/run.json")" '["box"]'
eq "S3 the fixture is a box-only run" "$(jq -r '.inputs.stations' "$FIXTURE")" box

# --- 4: the node suite ---------------------------------------------------------
if [ ! -d "$DIR/console-ui/node_modules/preact-render-to-string" ]; then
  echo "fly-choices-console: node suite SKIPPED: console-ui dependencies are not installed (the console-ui CI job runs it)"
else
  if NOUT=$(cd "$DIR/console-ui" && node --test "$NODE_TEST" 2>&1); then ok "S4 console-ui/tests/onboard-fly-choices.bh-8266.test.js"
  else bad "S4 console-ui/tests/onboard-fly-choices.bh-8266.test.js failed:"; printf '%s\n' "$NOUT" | grep -E '^not ok|Error' | head -20
  fi
fi

echo "fly-choices-console: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
