#!/bin/bash
# tests/lane-input-fail-alert.bh-12034-test.sh — BH-12034: one hub alert per
# lane when its last 20 finished Fly runs all ended rc 66.
# hub-load: the lane under test sources bin/jobs-client.sh and alerts through bin/lane-alert.sh
#
# The real bin/lane-run-wait-alert.sh and bin/lane-alert.sh over real curl
# against the REAL jobs worker (tests/lib/lane-run-metrics-worker.bh-6127.mjs).
# Each run is made by the enqueue, claim and report routes.
#   L1  20 runs at rc 66: one ALERTS line that names the lane, inputfail=1
#   L2  a second tick: no second line
#   L3  one run at rc 0 resolves the alert, once
#   L4  19 runs at rc 66 and one at rc 0: no alert
#   L5  an answer with no input_fail (an older worker), and a null one:
#       inputfail=unknown, exit 0, no alert, and an open alert stays open
#   L6  an unsafe lane name in input_fail is logged and not alerted
#
# Run from anywhere: tests/lane-input-fail-alert.bh-12034-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SRV="$DIR/tests/lib/lane-run-metrics-worker.bh-6127.mjs"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
for c in node jq curl; do command -v "$c" >/dev/null 2>&1 || { echo "SKIP: $c missing"; exit 0; }; done

H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$H/locks" "$H/state" "$H/env" "$H/flags" "$T/shim"
for L in bin/lane-run-wait-alert.sh bin/jobs-client.sh bin/lane-alert.sh; do
  ( cd "$DIR" && scratch_install_closure "$L" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $L"
done
chmod +x "$H/bin/"*.sh 2>/dev/null
export HARNESS="$H" HARNESS_SECRET=fixture-harness-secret BOX_NAME=hub
export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 LANE_RUN_NOW=1791000000
printf '0.42 0.30 0.20 1/100 4242\n' > "$T/loadavg"
export LANE_RUN_LOADAVG_FILE="$T/loadavg"

: > "$T/w.port"
node "$SRV" "$T/w.log" > "$T/w.port" 2> "$T/w.err" &
WPID=$!
trap 'kill "$WPID" 2>/dev/null' EXIT
for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$WPID" 2>/dev/null || break; sleep 0.05; done  # soak-ok: a poll for the port file, 10 s at most, it ends at once when the file is there
PORT=$(head -1 "$T/w.port")
if [ -z "$PORT" ]; then
  wait "$WPID"; RC=$?
  [ "$RC" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
  echo "setup: worker did not start: $(cat "$T/w.err")"; exit 1
fi
export JOBS_URL="http://127.0.0.1:$PORT"

post() { curl -sS -X POST -H "authorization: Bearer $HARNESS_SECRET" -H 'content-type: application/json' -d "$2" "$JOBS_URL$1"; }
# runs <lane> <rc> <n> — n finished runs, through the three routes a run takes.
runs() {
  local i id
  for i in $(seq 1 "$3"); do
    id=$(post /api/lane-runs "{\"lane\":\"$1\",\"project\":\"p1\",\"args\":[\"bin/x.sh\"]}" | jq -r '.id // empty')
    post /api/lane-runs/claim "{\"machine\":\"m1\",\"lanes\":[\"$1\"]}" >/dev/null
    [ "$(post "/api/lane-runs/$id/report" "{\"machine\":\"m1\",\"rc\":$2}" | jq -r '.rc')" = "$2" ] || bad "setup: run $i of $1 was not reported"
  done
}
tick() { "$H/bin/lane-run-wait-alert.sh" > "$T/run.out" 2>&1; RC=$?; LINE=$(tail -1 "$H/logs/lane-run-wait-alert.log"); }
nal() { grep -F "Lane $1: the last" "$H/logs/ALERTS.log" 2>/dev/null | grep -vc RESOLVED; }
nres() { grep -F "RESOLVED: Lane $1:" "$H/logs/ALERTS.log" 2>/dev/null | grep -c .; }
nstate() { grep 'lane-input-fail-demo' "$H/logs/alerts-state.log" 2>/dev/null | grep -c .; }

echo "L4: 19 runs at rc 66 and one at rc 0"
runs newest 66 19; runs newest 0 1
runs oldest 0 1; runs oldest 66 19
tick
[ "$RC" = 0 ] && ok "L4 exit 0" || bad "L4 rc=$RC $(cat "$T/run.out")"
[ "$(nal newest)$(nal oldest)" = 00 ] && ok "L4 no alert, with the good run newest or oldest" || bad "L4 $(cat "$H/logs/ALERTS.log")"
case "$LINE" in *" inputfail=0 load1=0.42") ok "L4 inputfail=0 before load1" ;; *) bad "L4 line: $LINE" ;; esac

echo "L1 L2: 20 runs at rc 66"
runs demo 66 20
tick
[ "$(nal demo)" = 1 ] && ok "L1 one ALERTS line names demo" || bad "L1 alerts: $(cat "$H/logs/ALERTS.log" 2>/dev/null)"
grep -qs 'Lane demo: the last 20 finished Fly runs all ended rc 66' "$H/logs/ALERTS.log" && ok "L1 the line says 20 runs, rc 66" || bad "L1 no such text"
[ "$(jq -r .severity "$H/state/alerts/lane-input-fail-demo.json" 2>/dev/null)" = warn ] && ok "L1 a warn with its own id" || bad "L1 no state row"
case "$LINE" in *" inputfail=1 load1=0.42") ok "L1 inputfail=1" ;; *) bad "L1 line: $LINE" ;; esac
tick
[ "$(nal demo)" = 1 ] && ok "L2 a second tick writes no second line" || bad "L2 lines: $(nal demo)"

echo "L5: no input_fail in the answer"
# A curl that edits the wait-tick answer: the body is line 1, the code line 2.
REAL=$(command -v curl)
cat > "$T/shim/curl" <<SH
#!/bin/bash
out=\$("$REAL" "\$@"; printf 'rc=%s' "\$?"); rc=\${out##*rc=}; out=\${out%rc=*}
case "\$*" in
  *wait-tick*) jq -c "\$(cat "$T/edit")" <<<"\${out%%\$'\n'*}"; printf '%s' "\${out#*\$'\n'}" ;;
  *) printf '%s' "\$out" ;;
esac
exit "\$rc"
SH
chmod +x "$T/shim/curl"
for e in 'del(.input_fail)' '.input_fail=null'; do
  printf '%s\n' "$e" > "$T/edit"
  PATH="$T/shim:$PATH" tick
  [ "$RC" = 0 ] && ok "L5 $e: exit 0" || bad "L5 $e rc=$RC"
  case "$LINE" in *" over=0 "*" inputfail=unknown load1=0.42") ok "L5 $e: inputfail=unknown" ;; *) bad "L5 $e line: $LINE" ;; esac
  [ "$(nal demo)$(nres demo)" = 10 ] && ok "L5 $e: no new alert, no resolve" || bad "L5 $e alerts=$(nal demo) resolved=$(nres demo)"
done

echo "L6: an unsafe lane name"
printf '%s\n' '.input_fail={fire:[{lane:"x; rm -rf /",runs:20,last_at:"t"}],clear:["../demo"]}' > "$T/edit"
PATH="$T/shim:$PATH" tick
grep -qs 'rm -rf' "$H/logs/ALERTS.log" && bad "L6 an alert was written" || ok "L6 no alert for the unsafe name"
[ "$(grep -c 'skipped unsafe lane name in input_fail' "$H/logs/lane-run-wait-alert.log")" = 2 ] && ok "L6 both skips are logged" || bad "L6 log: $(tail -4 "$H/logs/lane-run-wait-alert.log")"

echo "L3: a run that starts"
runs demo 0 1
tick
[ "$(nres demo)" = 1 ] && ok "L3 one run at rc 0 resolves the alert" || bad "L3 log: $(cat "$H/logs/ALERTS.log" 2>/dev/null)"
NS=$(nstate)
tick
[ "$NS" -ge 1 ] && [ "$(nres demo)" = 1 ] && [ "$(nstate)" = "$NS" ] && ok "L3 a closed alert is not resolved again" || bad "L3 resolves=$(nres demo), state lines $NS then $(nstate)"

echo "lane-input-fail-alert: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
