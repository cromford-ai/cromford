#!/bin/bash
# tests/queue-claim-live-build.bh-11583-test.sh — the watchdog's stale-claim
# release holds a claim whose build job is still running (BH-11583).
#
# WHY. A pool round has no limit on total time while it adds milestones, so a
# build_queue claim can be older than JOBS_QUEUE_CLAIM_MIN (360 min) with its
# machine alive. A release then counts an attempt against a live build, and
# past queue.release_attempt_max it ends the row `failed`.
#
#   L1  stale claim, a running build job of the key: no PATCH, one held line
#   L2  stale claim, the running build is another key: released as before
#   L3  stale claim, the read of the running jobs fails: no PATCH, one held line
#   L4  stale claim, a running job of the key that is not a build: released
# Run from anywhere: tests/queue-claim-live-build.bh-11583-test.sh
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

cat > "$T/fakebin/curl" <<'STUB'
#!/bin/bash
URL="${!#}"; BODY=""; M=GET
while [ $# -gt 0 ]; do
  case "$1" in --data-binary) BODY="$2"; shift 2 ;; -X) M="$2"; shift 2 ;; *) shift ;; esac
done
[ -n "${REQ_SINK:-}" ] && printf '%s %s %s\n' "$M" "$URL" "$BODY" >> "$REQ_SINK"
case "$URL" in
  */api/queue\?*stale_min=*) printf '{"queue":[{"project":"project-3","ticket_key":"TK-9","status":"claimed","claimed_by":"fly-machine-7","claimed_at":"2026-09-10T01:00:00Z","target":"fly","attempt":0}]}\n200\n' ;;
  */api/queue\?*)            printf '{"queue":[]}\n200\n' ;;
  */api/jobs\?*status=running*)
    case "${CURL_MODE:-}" in
      live)     printf '{"jobs":[{"id":"build-project-3-TK-9-1","ticket_id":"TK-9","kind":"build","box":"pool-project-3-1","meta":{}}]}\n200\n' ;;
      other)    printf '{"jobs":[{"id":"build-project-3-TK-8-1","ticket_id":"TK-8","kind":"build","box":"pool-project-3-2","meta":{}}]}\n200\n' ;;
      notbuild) printf '{"jobs":[{"id":"triage-project-3-TK-9-1","ticket_id":"TK-9","kind":"triage","box":"hub","meta":{}}]}\n200\n' ;;
      readfail) printf '{"error":"overloaded"}\n503\n' ;;
    esac ;;
  *) printf '{"jobs":[],"lanes":[]}\n200\n' ;;
esac
STUB
chmod +x "$T/fakebin/curl"

watchdog() { # watchdog <curl-mode>
  : > "$T/req.txt"; : > "$T/h/logs/ALERTS.log"; rm -f "$T/h/logs/jobs-watchdog.log"
  ( export PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=test-secret \
           JOBS_URL=https://jobs.invalid JOBS_BOX=hub JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 \
           CURL_MODE="$1" REQ_SINK="$T/req.txt"
    bash "$DIR/bin/jobs-watchdog.sh" >/dev/null 2>&1 )
}
patched() { grep -c '^PATCH https://jobs.invalid/api/queue ' "$T/req.txt"; }
held()    { cat "$T"/h/logs/*.log 2>/dev/null | grep -c "queue-claim-held project-3/TK-9 .*$1"; }
paged()   { grep -c 'QUEUE CLAIM RELEASED' "$T/h/logs/ALERTS.log"; }

# L1 a running build job of the key
watchdog live
[ "$(patched)" = 0 ] && ok || bad "L1 THE POINT: a claim with a running build job was released: $(grep '^PATCH' "$T/req.txt")"
[ "$(held 'live beat')" = 1 ] && ok || bad "L1 want one held line, got $(held 'live beat')"
[ "$(paged)" = 0 ] && ok || bad "L1 a held claim paged as released"

# L2 the running build is another key
watchdog other
[ "$(patched)" = 1 ] && ok || bad "L2 a claim with no running build of its key must be released, PATCHes: $(patched)"
[ "$(paged)" = 1 ] && ok || bad "L2 want one RELEASED page, got $(paged)"
[ "$(held '')" = 0 ] && ok || bad "L2 a held line for a released claim"

# L3 the running jobs cannot be read
watchdog readfail
[ "$(patched)" = 0 ] && ok || bad "L3 released a claim with the running jobs unread"
[ "$(held 'could not be read')" = 1 ] && ok || bad "L3 want one could-not-be-read line, got $(held 'could not be read')"

# L4 a running job of the key that is not a build
watchdog notbuild
[ "$(patched)" = 1 ] && ok || bad "L4 a triage job of the key must not hold the build claim, PATCHes: $(patched)"

echo "queue-claim-live-build.bh-11583-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
