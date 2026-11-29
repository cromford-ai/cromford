#!/bin/bash
# tests/jobs-read-failed-note.bh-10669-test.sh — a lane that cannot read the
# jobs API and goes on with its local state raises ONE alert per lane, check,
# box and hour, and never changes its decision (BH-10669).
#
# Driven, not grepped: the real _jobs_req runs against a fake curl, the real
# bin/lib/jobs/read-note.sh writes its markers, and the call sites run as the
# lanes run them: the run-build claim block (extracted as claim-rules-test.sh
# extracts it), the real bin/triage-gate.sh, the alert-triage claim and brake
# lines, and the lead-review cap block (by its markers). bin/alert-line.sh is a
# fake that logs its argv and exits FAKE_ALERT_RC. 0 network calls.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/jobs-read-failed-note.bh-10669-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
mkdir -p "$T/fakebin" "$T/tmp"
export TMPDIR="$T/tmp"
LIB="$DIR/bin/lib/jobs/read-note.sh"
[ -f "$LIB" ] || bad "bin/lib/jobs/read-note.sh is missing"

# Fake curl. CURL_ROUTE (a glob over the URL) picks the requests CURL_MODE
# answers; every other request gets {} on 200. Output shape = curl -w '\n%{http_code}'.
cat > "$T/fakebin/curl" <<'EOF'
#!/bin/bash
URL="${!#}"
case "$URL" in ${CURL_ROUTE:-*}) ;; *) printf '{}\n200'; exit 0 ;; esac
case "${CURL_MODE:-json}" in
  timeout)  exit 28 ;;
  connrefused) exit 7 ;;
  html)     printf '<html><body>edge error</body></html>\n200' ;;
  doctype)  printf '  <!doctype html>\n200' ;;
  okword)   printf 'ok\n200' ;;
  json)     printf '{"job":{"id":"j1"}}\n201' ;;
  okjson)   printf '{"ok":true}\n200' ;;
  ws)       printf ' \n {"a":1}\n200' ;;
  arr)      printf '[1]\n200' ;;
  num)      printf -- '-1\n200' ;;
  null)     printf 'null\n200' ;;
  empty)    printf '\n204' ;;
  csv)      printf 'id,lane\r\n1,x\r\n\n200' ;;
  miss)     printf '{"error":"not found"}\n404' ;;
  refused)  printf '{"error":"refused by a concurrency rule","refused":true,"scope":"ticket","reason":"ticket max 1 already running: build-p-K-1 on box-b","job":{"id":"build-p-K-1","box":"box-b"}}\n409' ;;
  down500)  printf 'boom\n500' ;;
  cap)      printf '{"ledger":{"status":"cap-reached"}}\n200' ;;
  alerts)   printf '{"alerts":[]}\n200' ;;
  *)        exit 99 ;;
esac
EOF
chmod +x "$T/fakebin/curl"

# mkh <name> — a fresh scratch harness root: the jobs client closure, the
# read-note lib, and a fake bin/alert-line.sh that logs each call.
mkh() {
  local h="$T/h-$1"
  mkdir -p "$h/bin" "$h/logs" "$h/flags" "$h/state"
  # mkh runs inside $( ): a failure goes to stderr and to a marker the end reads.
  scratch_install_closure bin/jobs-client.sh "$h" >/dev/null || echo "mkh $1: closure of bin/jobs-client.sh" >> "$T/mkh-failed"
  scratch_install_closure bin/lib/jobs/read-note.sh "$h" >/dev/null || echo "mkh $1: closure of read-note.sh" >> "$T/mkh-failed"
  cat > "$h/bin/alert-line.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$HARNESS/alert-calls.txt"
exit "${FAKE_ALERT_RC:-0}"
SH
  chmod +x "$h/bin/alert-line.sh"
  printf '%s' "$h"
}
calls() { [ -f "$1/alert-calls.txt" ] && grep -c . "$1/alert-calls.txt" || echo 0; }
lines() { [ -f "$1" ] && grep -c . "$1" || echo 0; }

# in_h <harness> <snippet> — the jobs client + the lib in that harness, fake curl first.
in_h() {
  ( export PATH="$T/fakebin:$PATH" HARNESS="$1" HARNESS_SECRET=fixture-secret \
           JOBS_URL=https://jobs.invalid JOBS_BOX=test-box JOBS_RETRIES=0 JOBS_ALERT=0
    unset H JOB_ID JOB_BEAT
    # shellcheck source=/dev/null
    . "$1/bin/jobs-client.sh"
    # shellcheck source=/dev/null
    . "$1/bin/lib/jobs/read-note.sh"
    eval "$2" )
}

T0=1800000100   # 1800000000 is a multiple of 3600 and of 7200

# ══ N1 — the class table: real _jobs_req, real status word ═══════════════════
N1=$(mkh n1)
# mode | reader | expected rc | expected class (none = not a failed read)
while IFS='|' read -r mode reader wrc wclass; do
  [ -n "$mode" ] || continue
  OUT=$(in_h "$N1" 'export CURL_MODE='"$mode"'
    SF="$HARNESS/st"; rm -f "$SF"
    case "'"$reader"'" in
      req)    JOBS_STATUS_FILE="$SF" _jobs_req GET /api/x >/dev/null ;;
      open)   JOBS_STATUS_FILE="$SF" job_open p K build plan >/dev/null ;;
      nourl)  JOBS_URL="" JOBS_STATUS_FILE="$SF" _jobs_req GET /api/x >/dev/null ;;
      nosec)  HARNESS_SECRET="" JOBS_STATUS_FILE="$SF" _jobs_req GET /api/x >/dev/null ;;
      nofile) job_open "" "" "" >/dev/null ;;
    esac
    rc=$?; c=$(jobs_read_class "$rc" "$SF") || c=none; echo "$rc $c"' )
  [ "$OUT" = "$wrc $wclass" ] && ok || bad "N1: $mode via $reader gave '$OUT', want '$wrc $wclass'"
done <<'TBL'
timeout|req|1|timeout
connrefused|req|1|transport-rc7
down500|req|1|http-500
html|req|1|not-json
okword|req|1|not-json
miss|req|2|none
refused|req|9|none
json|req|0|none
okjson|open|1|none
miss|open|1|none
refused|open|9|none
json|open|0|none
json|nourl|1|none
json|nosec|1|no-secret
json|nofile|1|none
TBL

# ══ N2 — one note: one call, with lane, check, class and the words ═══════════
N2=$(mkh n2)
in_h "$N2" "JOBS_READ_NOTE_NOW=$T0 jobs_read_failed_note run-build job_open timeout"; RC=$?
[ "$RC" = 0 ] && ok || bad "N2: the note returned $RC"
[ "$(calls "$N2")" = 1 ] && ok || bad "N2: $(calls "$N2") alert calls, want 1"
L=$(cat "$N2/alert-calls.txt" 2>/dev/null)
for w in run-build job_open timeout 'continued on local state' 'test-box' '--id jobs-read-failed:run-build:job_open'; do
  grep -qF -- "$w" <<<"$L" && ok || bad "N2: the alert does not carry '$w': $L"
done

# ══ N3/N4 (AT2) — 3 failures in one hour = 1 call; the next hour = 1 more ════
N3=$(mkh n3)
for dt in 0 60 1200; do in_h "$N3" "JOBS_READ_NOTE_NOW=$((T0 + dt)) jobs_read_failed_note run-build job_open timeout"; done
[ "$(calls "$N3")" = 1 ] && ok || bad "N3: 3 failures in one hour made $(calls "$N3") calls, want 1"
in_h "$N3" "JOBS_READ_NOTE_NOW=$((T0 + 3600)) jobs_read_failed_note run-build job_open timeout"
[ "$(calls "$N3")" = 2 ] && ok || bad "N4: the next hour made $(calls "$N3") calls in total, want 2"
# Retention: a new bucket removes the older bucket files of that check; the .down marker stays.
BK=$(cd "$N3/state/jobs-read-failed" && ls)
[ "$BK" = "$(printf 'run-build.job_open.%s\nrun-build.job_open.down' "$(((T0 + 3600) / 3600))")" ] && ok \
  || bad "N4: after the second hour the marker dir holds: $(tr '\n' ' ' <<<"$BK")"

# ══ N5 — keys are per check ══════════════════════════════════════════════════
N5=$(mkh n5)
in_h "$N5" "JOBS_READ_NOTE_NOW=$T0 jobs_read_failed_note run-build job_open timeout
            JOBS_READ_NOTE_NOW=$T0 jobs_read_failed_note lead-review review_cap timeout"
[ "$(calls "$N5")" = 2 ] && ok || bad "N5: two checks in one hour made $(calls "$N5") calls, want 2"

# ══ N6 — the window is the settings row jobs.read_note_window_s ══════════════
N6=$(mkh n6)
jq -nc --argjson t "$T0" '{fetched_at:$t, values:{"jobs.read_note_window_s":"7200"}}' > "$N6/state/settings-cache.json"
for dt in 0 5400; do
  in_h "$N6" "LANE_GATE_NOW=$T0 JOBS_READ_NOTE_NOW=$((T0 + dt)) jobs_read_failed_note triage triage_gate_ledger timeout"
done
[ "$(calls "$N6")" = 1 ] && ok || bad "N6: a 7200 s window made $(calls "$N6") calls for notes 1.5 h apart, want 1"
N6B=$(mkh n6b)   # the same notes with no row: the 3600 fallback = 2 windows
for dt in 0 5400; do
  in_h "$N6B" "JOBS_READ_NOTE_NOW=$((T0 + dt)) jobs_read_failed_note triage triage_gate_ledger timeout"
done
[ "$(calls "$N6B")" = 2 ] && ok || bad "N6: with no row, notes 1.5 h apart made $(calls "$N6B") calls, want 2"

# ══ N7 — recovery: one log line, no alert, once ══════════════════════════════
N7=$(mkh n7)
in_h "$N7" "JOBS_READ_NOTE_NOW=$T0 jobs_read_failed_note run-build job_open timeout"
in_h "$N7" 'echo http=201 > "$HARNESS/st"; jobs_read_check run-build job_open 0 "$HARNESS/st"'
in_h "$N7" 'echo http=201 > "$HARNESS/st"; jobs_read_check run-build job_open 0 "$HARNESS/st"'
[ "$(grep -c 'jobs read recovered: run-build job_open' "$N7/logs/jobs-client.log" 2>/dev/null)" = 1 ] && ok \
  || bad "N7: want exactly 1 recovered line: $(cat "$N7/logs/jobs-client.log" 2>/dev/null)"
[ "$(calls "$N7")" = 1 ] && ok || bad "N7: the recovery raised an alert ($(calls "$N7") calls)"
[ ! -e "$N7/st" ] && ok || bad "N7: jobs_read_check left the status file"
N7B=$(mkh n7b)   # no noted failure = no recovered line
in_h "$N7B" 'jobs_read_check run-build job_open 0 ""'
[ "$(grep -c 'recovered' <<<"$(cat "$N7B/logs/jobs-client.log" 2>/dev/null)")" = 0 ] && ok || bad "N7: a recovered line with no failure before it"

# ══ N8 (AT6) — the alert fails: rc 0 and one failovers.log line ══════════════
N8=$(mkh n8)
in_h "$N8" "FAKE_ALERT_RC=1 JOBS_READ_NOTE_NOW=$T0 jobs_read_failed_note run-build job_open timeout"; RC=$?
[ "$RC" = 0 ] && ok || bad "N8: a failed alert made the note return $RC"
[ "$(lines "$N8/logs/failovers.log")" = 1 ] && grep -q 'run-build/job_open' "$N8/logs/failovers.log" && ok \
  || bad "N8: want 1 failovers.log line naming run-build/job_open: $(cat "$N8/logs/failovers.log" 2>/dev/null)"
in_h "$N8" "FAKE_ALERT_RC=1 JOBS_READ_NOTE_NOW=$((T0 + 30)) jobs_read_failed_note run-build job_open timeout"
[ "$(lines "$N8/logs/failovers.log")" = 1 ] && ok || bad "N8: a failed alert alerted again in the same hour"
# No root: nothing written, rc 0.
( unset HARNESS H; . "$LIB"; jobs_read_failed_note run-build job_open timeout ); RC=$?
[ "$RC" = 0 ] && ok || bad "N8: no root made the note return $RC"

# ══ J (AT5) — _jobs_req: a 2xx body that is not JSON is rc 1 ═════════════════
J=$(mkh j)
jr() { # jr <mode> <path> -> "<rc> <status word> <calls>"
  in_h "$J" 'export CURL_MODE='"$1"'; SF="$HARNESS/st"
    JOBS_STATUS_FILE="$SF" _jobs_req GET "'"$2"'" >/dev/null; rc=$?
    w=$(cat "$SF" 2>/dev/null); jobs_read_check any _jobs_req "$rc" "$SF"
    echo "$rc $w"'
}
OUT=$(jr html /api/x);     [ "$OUT" = "1 not-json" ] && ok || bad "J1: <html> on 200 gave '$OUT', want '1 not-json'"
OUT=$(jr doctype /api/x);  [ "$OUT" = "1 not-json" ] && ok || bad "J1: a doctype page on 200 gave '$OUT'"
grep -q 'body is not JSON' "$J/logs/jobs-client.log" 2>/dev/null && ok || bad "J1: no jobs-client.log line for the not-JSON answer"
C0=$(calls "$J")
OUT=$(jr miss /api/x);     [ "$OUT" = "2 http=404" ] && ok || bad "J2: 404 gave '$OUT', want '2 http=404'"
OUT=$(jr okjson /api/x);   [ "$OUT" = "0 http=200" ] && ok || bad "J3: valid JSON gave '$OUT', want '0 http=200'"
[ "$(calls "$J")" = "$C0" ] && ok || bad "J2/J3: a 404 or a JSON answer raised an alert"
OUT=$(jr empty /api/x);    [ "$OUT" = "0 http=204" ] && ok || bad "J4: an empty 204 gave '$OUT'"
for m in ws arr num null; do
  OUT=$(jr "$m" /api/x);   [ "$OUT" = "0 http=200" ] && ok || bad "J4: JSON shape '$m' gave '$OUT'"
done
OUT=$(jr csv '/api/jobs?format=csv'); [ "$OUT" = "0 http=200" ] && ok || bad "J5: a CSV export gave '$OUT'"
OUT=$(jr csv '/api/jobs');            [ "$OUT" = "1 not-json" ] && ok || bad "J5: CSV on a JSON path gave '$OUT'"
OUT=$(in_h "$J" 'export CURL_MODE=html; printf "{}" > "$HARNESS/body.json"; _jobs_req_file POST /api/x "$HARNESS/body.json" >/dev/null; echo $?')
[ "$OUT" = 1 ] && ok || bad "J1: _jobs_req_file with <html> on 200 gave rc $OUT, want 1"
OUT=$(in_h "$J" 'export CURL_MODE=okjson; printf "{}" > "$HARNESS/body.json"; _jobs_req_file POST /api/x "$HARNESS/body.json"; echo " $?"')
[ "$OUT" = '{"ok":true} 0' ] && ok || bad "J3: _jobs_req_file with JSON gave '$OUT'"

# ══ R — the run-build claim block, as the pipeline runs it ═══════════════════
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh")
awk '/^if command -v job_open/,/^fi$/' "$RB_ALL" > "$T/build-claim.sh"
grep -q 'BUILD_DEFERRED' "$T/build-claim.sh" && grep -q 'jobs_read_check run-build job_open' "$T/build-claim.sh" \
  && ok || bad "R: could not extract the claim block with its jobs_read_check line"
run_claim() { # run_claim <harness> <mode> [alert rc]
  local h="$1"; mkdir -p "$h/builds/p-K-1"
  ( export PATH="$T/fakebin:$PATH" HARNESS="$h" HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.invalid \
           JOBS_BOX=test-box JOBS_RETRIES=0 JOBS_ALERT=0 CURL_MODE="$2" CURL_ROUTE='*/api/jobs' FAKE_ALERT_RC="${3:-0}" \
           JOBS_READ_NOTE_NOW="$T0"
    unset H JOB_ID JOB_BEAT
    bash -c 'set -uo pipefail
      PROJECT=p; KEY=K-1; TICKET=K-1; BUILD="$HARNESS/builds/p-K-1"; ALERTS="$HARNESS/logs/ALERTS.log"
      STAMP() { echo "run"; }
      RESULT() { echo "$*" > "$BUILD/RESULT"; }
      . "$HARNESS/bin/jobs-client.sh"
      job_heartbeat() { :; }; job_beat_start() { :; }; _job_finish() { :; }
      . "'"$T"'/build-claim.sh"
      echo "REACHED-THE-BUILD JOB_ID=${JOB_ID:-}" >> "$HARNESS/build-ran.txt"' )
}
R1=$(mkh r1); run_claim "$R1" timeout; RC=$?
[ "$RC" = 0 ] && ok || bad "R1: a claim timeout made the block exit $RC"
grep -q '^REACHED-THE-BUILD JOB_ID=$' "$R1/build-ran.txt" 2>/dev/null && ok || bad "R1 (AT1): the build did not continue with JOB_ID empty: $(cat "$R1/build-ran.txt" 2>/dev/null)"
[ "$(calls "$R1")" = 1 ] && ok || bad "R1 (AT1): $(calls "$R1") alerts, want 1"
L=$(cat "$R1/alert-calls.txt" 2>/dev/null)
for w in run-build job_open timeout 'continued on local state'; do
  grep -qF "$w" <<<"$L" && ok || bad "R1 (AT1): the alert does not carry '$w': $L"
done
[ ! -e "$R1/builds/p-K-1/.jobs-claim.status" ] && ok || bad "R1: the claim status file was left in the build dir"
R2=$(mkh r2); run_claim "$R2" json; RC=$?
[ "$RC" = 0 ] && grep -q '^REACHED-THE-BUILD JOB_ID=j1$' "$R2/build-ran.txt" 2>/dev/null && ok \
  || bad "R2: a good claim gave rc $RC, $(cat "$R2/build-ran.txt" 2>/dev/null)"
[ "$(calls "$R2")" = 0 ] && ok || bad "R2: a good claim raised an alert"
R3=$(mkh r3); run_claim "$R3" refused; RC=$?
[ "$RC" = 3 ] && ok || bad "R3 (AT3): a refused claim exited $RC, want 3"
[ ! -e "$R3/build-ran.txt" ] && ok || bad "R3 (AT3): a refused claim ran the build"
grep -q '^BUILD_DEFERRED REFUSED ticket' "$R3/builds/p-K-1/RESULT" 2>/dev/null && ok || bad "R3 (AT3): RESULT '$(cat "$R3/builds/p-K-1/RESULT" 2>/dev/null)'"
[ "$(calls "$R3")" = 0 ] && ok || bad "R3 (AT3): a refused claim raised $(calls "$R3") alerts, want 0"
R4=$(mkh r4); run_claim "$R4" timeout 1; RC=$?
[ "$RC" = 0 ] && grep -q '^REACHED-THE-BUILD' "$R4/build-ran.txt" 2>/dev/null && ok || bad "R4 (AT6): a failed alert stopped the build (rc $RC)"
[ "$(lines "$R4/logs/failovers.log")" = 1 ] && ok || bad "R4 (AT6): want 1 failovers.log line, got $(lines "$R4/logs/failovers.log")"
R5=$(mkh r5); run_claim "$R5" html; RC=$?   # item 3: a 2xx HTML claim answer is a failed read
[ "$RC" = 0 ] && grep -q '^REACHED-THE-BUILD JOB_ID=$' "$R5/build-ran.txt" 2>/dev/null && ok || bad "R5: an HTML claim answer did not continue as an outage"
grep -q 'not-json' "$R5/alert-calls.txt" 2>/dev/null && ok || bad "R5: the alert does not name not-json"

# ══ T (AT4) — the real bin/triage-gate.sh ════════════════════════════════════
P=boardA
cat > "$T/fakebin/gh" <<'SH'
#!/bin/sh
exit 1
SH
chmod +x "$T/fakebin/gh"
tbox() { # tbox <name> — a triage box: the gate closure, the real transport behind a stub client
  local h; h=$(mkh "$1")
  scratch_install_closure bin/triage-gate.sh "$h" >/dev/null || echo "tbox $1: closure of bin/triage-gate.sh" >> "$T/mkh-failed"
  mkdir -p "$h/env"
  # The client: the REAL req.sh and jobs.sh (status file, job_ledger_get), a file flag.
  cat > "$h/bin/jobs-client.sh" <<'SH'
JOBS_HARNESS="$HARNESS"
. "$HARNESS/bin/lib/jobs/req.sh"
. "$HARNESS/bin/lib/jobs/jobs.sh"
flag_active() { [ -f "$HARNESS/flags/$1" ]; }
SH
  cat > "$h/bin/fleet-conf.sh" <<'SH'
case "${2:-}" in board_prefix) echo "-" ;; repo) echo "o/r" ;; *) exit 1 ;; esac
SH
  printf '#!/bin/sh\nexit 0\n' > "$h/bin/lane-alert.sh"
  printf '#!/bin/sh\nexit 0\n' > "$h/bin/decision-log.sh"
  chmod +x "$h/bin/"*.sh
  : > "$h/flags/no-twin-ledgers"
  date +%s > "$h/state/$P.gate-meta"
  printf '%s' "$h"
}
tgate() { # tgate <harness> <curl mode>
  ( export PATH="$T/fakebin:$PATH" HARNESS="$1" HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.invalid \
           JOBS_BOX=test-box JOBS_RETRIES=0 JOBS_ALERT=0 CURL_MODE="$2" CURL_ROUTE='*/api/ledger*'
    unset H FULL_SWEEP_SECS TRIAGE_FAIL_CONSUME_AFTER
    "$1/bin/triage-gate.sh" "$P" 2>>"$T/triage-err.txt" )
}
T1=$(tbox t1); printf '{"issues":[]}' > "$T1/state/$P.gate.json"
OUT=$(tgate "$T1" json)
[ "$OUT" = "RUN gate-fetch-failed" ] && ok || bad "T1 (AT4): a failed board fetch printed '$OUT' (err: $(tail -3 "$T/triage-err.txt"))"
[ "$(calls "$T1")" = 1 ] && grep -q 'triage .*board_fingerprint.*fetch-failed' "$T1/alert-calls.txt" 2>/dev/null && ok \
  || bad "T1 (AT4): want 1 alert for triage board_fingerprint: $(cat "$T1/alert-calls.txt" 2>/dev/null)"
T2=$(tbox t2)
OUT=$(tgate "$T2" timeout)
[ "$OUT" = "RUN no-gate-state" ] && ok || bad "T2: a ledger timeout printed '$OUT'"
[ "$(calls "$T2")" = 1 ] && grep -q 'triage_gate_ledger.*timeout' "$T2/alert-calls.txt" 2>/dev/null && ok \
  || bad "T2: want 1 alert for triage_gate_ledger timeout: $(cat "$T2/alert-calls.txt" 2>/dev/null)"
ls "$T/tmp"/jobs-read.*.tgl >/dev/null 2>&1 && bad "T2: the gate left its status file in TMPDIR" || ok
T3=$(tbox t3)
OUT=$(tgate "$T3" miss)
[ "$OUT" = "RUN no-gate-state" ] && ok || bad "T3: a ledger miss printed '$OUT'"
[ "$(calls "$T3")" = 0 ] && ok || bad "T3: a 404 ledger miss raised an alert: $(cat "$T3/alert-calls.txt" 2>/dev/null)"

# ══ A — the alert-triage claim and brake lines ═══════════════════════════════
AT="$DIR/bin/alert-triage.sh"
ALINE=$(grep -F 'jobs_read_check alert-triage alert_claim' "$AT")
FLINE=$(grep -F 'jobs_read_check alert-triage alert_families' "$AT")
BLINE=$(grep -F 'jobs_read_check alert-triage family_brake' "$AT")
[ -n "$ALINE" ] && [ -n "$FLINE" ] && [ -n "$BLINE" ] && ok || bad "A: could not extract the alert-triage call lines"
aline() { # aline <harness> <mode> <line> -> the line's rc var
  in_h "$1" 'export CURL_MODE='"$2"'; JRN_ST="$HARNESS/st"; TRIAGE_NOW='"$T0"'
    . "$HARNESS/bin/lib/brake-ledger.sh" 2>/dev/null
    '"$3"'
    echo "${CRC:-}${BRC:-}"'
}
A1=$(mkh a1); scratch_install_closure bin/lib/brake-ledger.sh "$A1" >/dev/null
OUT=$(aline "$A1" timeout "$ALINE")
[ "$OUT" = 1 ] && ok || bad "A1: a claim timeout gave CRC='$OUT', want 1 (the local-file path)"
[ "$(calls "$A1")" = 1 ] && grep -q 'alert-triage .*alert_claim.*timeout' "$A1/alert-calls.txt" && ok \
  || bad "A1: want 1 alert-triage/alert_claim alert: $(cat "$A1/alert-calls.txt" 2>/dev/null)"
A2=$(mkh a2)
OUT=$(aline "$A2" refused "$ALINE")
[ "$OUT" = 9 ] && ok || bad "A2: a 409 claim gave CRC='$OUT', want 9"
[ "$(calls "$A2")" = 0 ] && ok || bad "A2: a 409 claim raised an alert"
A3=$(mkh a3)
OUT=$(aline "$A3" alerts "$ALINE")
[ "$OUT" = 0 ] && [ "$(calls "$A3")" = 0 ] && ok || bad "A3: a good claim gave CRC='$OUT' and $(calls "$A3") alerts"
A4=$(mkh a4)
OUT=$(aline "$A4" down500 "$FLINE")
[ "$OUT" = 1 ] && grep -q 'alert_families.*http-500' "$A4/alert-calls.txt" 2>/dev/null && ok \
  || bad "A4: a families 500 gave BRC='$OUT', alerts: $(cat "$A4/alert-calls.txt" 2>/dev/null)"
A5=$(mkh a5); scratch_install_closure bin/lib/brake-ledger.sh "$A5" >/dev/null
OUT=$(aline "$A5" timeout "$BLINE")
[ "$OUT" = 1 ] && grep -q 'family_brake.*timeout' "$A5/alert-calls.txt" 2>/dev/null && ok \
  || bad "A5: a brake read timeout gave BRC='$OUT', alerts: $(cat "$A5/alert-calls.txt" 2>/dev/null)"

# ══ L — the lead-review cap block, by its markers, with the libs.d fragment ══
LR="$DIR/bin/lead-review.sh"
LBLOCK=$(awk '/# >>> cap-reached re-review/,/# <<< cap-reached re-review/' "$LR")
grep -q 'jobs_read_check lead-review review_cap' <<<"$LBLOCK" && ok || bad "L: could not extract the cap block with its jobs_read_check line"
FRAG="$DIR/bin/lib/lead-review/libs.d/202611281405-bh-10669-jobs-read-note.sh"
lcap() { # lcap <harness> <mode> -> rlcap
  in_h "$1" 'export CURL_MODE='"$2"' CURL_ROUTE="*/api/ledger*"; unset -f jobs_read_check jobs_read_failed_note
    H="$HARNESS"; . "'"$FRAG"'"
    dsn=""; repo=o/r; pr=7; sha=abc; key=k; WT="$HARNESS/wt"; log() { :; }
    '"$LBLOCK"'
    [ -e "$WT.capread" ] && echo LEFT; echo "rlcap=$rlcap"'
}
L1=$(mkh l1); OUT=$(lcap "$L1" timeout)
[ "$OUT" = "rlcap=" ] && ok || bad "L1: a cap read timeout gave '$OUT', want 'rlcap=' (not capped, as today)"
[ "$(calls "$L1")" = 1 ] && grep -q 'lead-review .*review_cap.*timeout' "$L1/alert-calls.txt" && ok \
  || bad "L1: want 1 lead-review/review_cap alert: $(cat "$L1/alert-calls.txt" 2>/dev/null)"
L2=$(mkh l2); OUT=$(lcap "$L2" miss)
[ "$OUT" = "rlcap=" ] && [ "$(calls "$L2")" = 0 ] && ok || bad "L2: a 404 gave '$OUT' and $(calls "$L2") alerts"
OUT=$(lcap "$L2" cap)
[ "$OUT" = "rlcap=ledger" ] && [ "$(calls "$L2")" = 0 ] && ok || bad "L2: cap-reached gave '$OUT' and $(calls "$L2") alerts"

[ ! -s "$T/mkh-failed" ] && ok || bad "a scratch harness could not be built: $(sort -u "$T/mkh-failed" | head -3)"
echo "jobs-read-failed-note.bh-10669-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
