#!/bin/bash
# tests/watchdog-live-read-alert.bh-11674-test.sh — BH-11674: the jobs watchdog
# alerts when the read of a project's running build jobs keeps failing.
#
# WHY. Since BH-11583 a stale build_queue claim is held, not released, when the
# watchdog cannot read the project's running build jobs (a late release only
# delays; an early one counts an attempt against a live build). Nothing reported
# a read that kept failing, so a held claim could stay held with no signal.
#
# THE FEATURE UNDER TEST (bin/jobs-watchdog.sh, jw_live_read_note): each tick
# writes one `live-read <project> ok|fail held=<n>` line to logs/jobs-watchdog.log
# per project whose running build jobs it read for a stale claim. When the newest
# N lines of a project are `fail` and the line before them is not (or there is
# none), one alert goes out with --id jobs-watchdog-live-read-<project>. The first
# `ok` after such a run sends --severity resolved with the same id.
# N = JOBS_LIVE_READ_ALERT_TICKS (fallback 3, 0 = off).
#
#   W0  no live-read lines, 1 failed tick: 0 alerts
#   W1  3 failed ticks: 1 alert, at the third; it names N and the held count
#   W2  [ok fail fail fail]: 1 alert        W3  [fail fail]: 0 alerts
#   W4  a 4th failed tick: no second alert  W5  [fail ok fail fail]: 0 alerts
#   W6  [fail x3, ok]: 1 resolved           W7  [fail ok] and [ok ok]: nothing
#   W8  project-3-2's failures never count for project-3 (field match, not prefix)
#   W9  JOBS_LIVE_READ_ALERT_TICKS=0: never; =2: an alert at the second tick
#   W10 a failed read: no PATCH to the queue row (the hold is unchanged)
#   W11 env unset: N = 3 (W1 runs with it unset)
#
# DRIVEN: the real bin/jobs-watchdog.sh in a scratch harness, a fake curl (as in
# tests/queue-claim-live-build.bh-11583-test.sh) and a fake bin/alert-line.sh
# that records its arguments. 0 network calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/watchdog-live-read-alert.bh-11674-test.sh  (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }

mkdir -p "$T/h/bin" "$T/h/logs" "$T/h/locks" "$T/h/flags" "$T/h/state" "$T/fakebin"
( cd "$DIR" && scratch_install_closure bin/jobs-client.sh "$T/h" ) >/dev/null || { echo "FAIL: closure of bin/jobs-client.sh"; exit 1; }
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/flock"; chmod +x "$T/fakebin/flock"
# The fake alert writer: one line per call, the arguments joined by '|'.
cat > "$T/h/bin/alert-line.sh" <<'EOF'
#!/bin/bash
( IFS='|'; printf '%s\n' "$*" ) >> "$ALERT_SINK"
exit 0
EOF
chmod +x "$T/h/bin/alert-line.sh"

# FAKE_QROWS: the stale claims, as `project:key` words. READFAIL: the projects whose
# running-jobs read answers 503.
cat > "$T/fakebin/curl" <<'STUB'
#!/bin/bash
URL="${!#}"; BODY=""; M=GET
while [ $# -gt 0 ]; do
  case "$1" in --data-binary) BODY="$2"; shift 2 ;; -X) M="$2"; shift 2 ;; *) shift ;; esac
done
[ -n "${REQ_SINK:-}" ] && printf '%s %s %s\n' "$M" "$URL" "$BODY" >> "$REQ_SINK"
case "$URL" in
  */api/queue\?*stale_min=*)
    rows=""
    for w in ${FAKE_QROWS:-project-3:TK-9}; do
      rows="$rows${rows:+,}{\"project\":\"${w%%:*}\",\"ticket_key\":\"${w#*:}\",\"status\":\"claimed\",\"claimed_by\":\"fly-machine-7\",\"claimed_at\":\"2026-09-10T01:00:00Z\",\"target\":\"fly\",\"attempt\":0}"
    done
    printf '{"queue":[%s]}\n200\n' "$rows" ;;
  */api/queue\?*) printf '{"queue":[]}\n200\n' ;;
  */api/jobs\?*status=running*)
    p=$(printf '%s' "$URL" | sed -n 's/.*[?&]project=\([^&]*\).*/\1/p')
    case " ${READFAIL:-} " in
      *" $p "*) printf '{"error":"overloaded"}\n503\n' ;;
      *) printf '{"jobs":[{"id":"build-%s-TK-9-1","ticket_id":"TK-9","kind":"build","box":"pool-1","meta":{}}]}\n200\n' "$p" ;;
    esac ;;
  *) printf '{"jobs":[],"lanes":[]}\n200\n' ;;
esac
STUB
chmod +x "$T/fakebin/curl"

fresh() { : > "$T/alerts.txt"; : > "$T/req.txt"; rm -f "$T/h/logs/jobs-watchdog.log"; : > "$T/h/logs/ALERTS.log"; }
# tick <readfail-projects> [VAR=value ...] — one watchdog run; the log is kept.
tick() {
  local rf="$1"; shift
  ( export PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=test-secret-fixture \
           JOBS_URL=https://jobs.invalid JOBS_BOX=hub JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 \
           READFAIL="$rf" REQ_SINK="$T/req.txt" ALERT_SINK="$T/alerts.txt"
    unset JOBS_LIVE_READ_ALERT_TICKS
    for kv in "$@"; do export "${kv?}"; done
    bash "$DIR/bin/jobs-watchdog.sh" >/dev/null 2>&1 )
}
# alerts <project> — the opening alerts for the project; resolved <project> — the retractions.
alerts()   { grep -v -- '--severity|resolved' "$T/alerts.txt" | grep -c -- "--id|jobs-watchdog-live-read-$1|"; }
resolved() { grep -- '--severity|resolved' "$T/alerts.txt" | grep -c -- "--id|jobs-watchdog-live-read-$1|"; }
lines()    { grep -c " live-read $1 " "$T/h/logs/jobs-watchdog.log" 2>/dev/null; }

# W0
fresh; tick project-3
[ "$(alerts project-3)" = 0 ] && ok || bad "W0: one failed tick on a log with no live-read lines must send 0 alerts (got $(alerts project-3))"
grep -qE '^[0-9-]+ [0-9:]+Z live-read project-3 fail held=1$' "$T/h/logs/jobs-watchdog.log" && ok || bad "W0: want one 'live-read project-3 fail held=1' line (log: $(grep live-read "$T/h/logs/jobs-watchdog.log"))"
# W10: the failed read holds the claim
grep -q '^PATCH https://jobs.invalid/api/queue ' "$T/req.txt" && bad "W10: a failed read must not release the claim: $(grep '^PATCH' "$T/req.txt")" || ok

# W1 + W11 + W4 + W6
fresh; tick project-3; tick project-3
[ "$(alerts project-3)" = 0 ] && ok || bad "W3: [fail fail] must send 0 alerts (got $(alerts project-3))"
tick project-3
[ "$(alerts project-3)" = 1 ] && ok || bad "W1/W11: the third failed tick (N unset = 3) must send 1 alert (got $(alerts project-3))"
A=$(grep -- "--id|jobs-watchdog-live-read-project-3|" "$T/alerts.txt" | head -1)
case "$A" in *"--project|project-3|"*"project-3"*"3 ticks"*"1 stale claim"*) ok ;; *) bad "W1: the alert must carry --project project-3, name 3 ticks and 1 held claim (got: $A)" ;; esac
tick project-3
[ "$(alerts project-3)" = 1 ] && ok || bad "W4: a 4th failed tick must send no second alert (got $(alerts project-3))"
tick ""
[ "$(resolved project-3)" = 1 ] && ok || bad "W6: the first ok after the alerted run must send 1 resolved (got $(resolved project-3))"
grep -qE ' live-read project-3 ok held=0$' "$T/h/logs/jobs-watchdog.log" && ok || bad "W6: want a 'live-read project-3 ok held=0' line"
tick ""
[ "$(resolved project-3)" = 1 ] && [ "$(alerts project-3)" = 1 ] && ok || bad "W7: [.. ok ok] must send nothing more (alerts $(alerts project-3), resolved $(resolved project-3))"
[ "$(lines project-3)" = 6 ] && ok || bad "W1: 6 ticks must write 6 live-read lines (got $(lines project-3))"

# W2
fresh; tick ""; tick project-3; tick project-3; tick project-3
[ "$(alerts project-3)" = 1 ] && [ "$(resolved project-3)" = 0 ] && ok || bad "W2: [ok fail fail fail] must send 1 alert and 0 resolved (got $(alerts project-3)/$(resolved project-3))"
# W5
fresh; tick project-3; tick ""; tick project-3; tick project-3
[ "$(alerts project-3)" = 0 ] && ok || bad "W5: [fail ok fail fail] must send 0 alerts (got $(alerts project-3))"
[ "$(resolved project-3)" = 0 ] && ok || bad "W7: [fail ok] (no alerted run) must send no resolved (got $(resolved project-3))"

# W8: project-3-2 is not project-3
fresh
FAKE_QROWS="project-3:TK-9 project-3-2:TK-1"; export FAKE_QROWS
tick "project-3 project-3-2"; tick "project-3 project-3-2"; tick "project-3-2"
[ "$(alerts project-3-2)" = 1 ] && ok || bad "W8: project-3-2 failed 3 ticks: want 1 alert (got $(alerts project-3-2))"
[ "$(alerts project-3)" = 0 ] && ok || bad "W8: project-3 failed 2 ticks then read ok: the lines of project-3-2 must not count (got $(alerts project-3))"
unset FAKE_QROWS

# W9
fresh; tick project-3 JOBS_LIVE_READ_ALERT_TICKS=0; tick project-3 JOBS_LIVE_READ_ALERT_TICKS=0; tick project-3 JOBS_LIVE_READ_ALERT_TICKS=0; tick project-3 JOBS_LIVE_READ_ALERT_TICKS=0
[ "$(alerts project-3)" = 0 ] && ok || bad "W9: JOBS_LIVE_READ_ALERT_TICKS=0 must never alert (got $(alerts project-3))"
fresh; tick project-3 JOBS_LIVE_READ_ALERT_TICKS=2
[ "$(alerts project-3)" = 0 ] && ok || bad "W9: N=2, 1 failed tick: 0 alerts"
tick project-3 JOBS_LIVE_READ_ALERT_TICKS=2
[ "$(alerts project-3)" = 1 ] && ok || bad "W9: N=2 must alert at the second failed tick (got $(alerts project-3))"

# The knob is registered for the lane that reads it.
K="$DIR/catalog/lanes.d/jobs-watchdog.knobs.d/JOBS_LIVE_READ_ALERT_TICKS.json"
[ "$(jq -r '.env + " " + (.default|tostring) + " " + .read_in' "$K" 2>/dev/null)" = "JOBS_LIVE_READ_ALERT_TICKS 3 bin/jobs-watchdog.sh" ] && ok || bad "K1: $K must register JOBS_LIVE_READ_ALERT_TICKS, default 3, read_in bin/jobs-watchdog.sh"

echo "watchdog-live-read-alert.bh-11674: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
