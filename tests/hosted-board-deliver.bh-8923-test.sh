#!/bin/bash
# hub-load: V1-V4 run the real bin/jobs-client.sh hosted-board-webhook verb, and D1-D3 run the whole bin/hosted-board-deliver.sh, which sources it, against the real jobs worker; the path under test is the whole CLI call, not one library function
# tests/hosted-board-deliver.bh-8923-test.sh — BH-8923 T4: the delivery lane
# bin/hosted-board-deliver.sh and the operator verb
# `bin/jobs-client.sh hosted-board-webhook`, over real curl against the REAL
# jobs worker on node:sqlite (tests/lib/hosted-board-deliver-worker.bh-8923.mjs).
# The worker's outbound send goes to a fake receiver inside that process
# (globalThis.fetch replaced): 0 network. bin/alert-line.sh is a stub that
# records its arguments.
#
#   V1-V4 the verb: add prints `added <id>` and the 64-hex secret once; list
#         shows the hook and no secret; an http:// url is refused with the
#         worker's reason (rc 1); a bad project is refused before any request;
#         test, deliveries and revoke answer.
#   D1    a delivery on its 6th failed attempt: the drain marks it dead, the
#         lane writes ONE alert-line call with id hosted-board-webhook-dead-<id>
#         and the five counts in its log line; the next run: 0 alerts.
#   D1b   a delivered row and a retried row: counts right, 0 alerts.
#   D4    a receiver that never answers, with the send timeout above the
#         client's own JOBS_TIMEOUT: the lane waits for the answer, the row is
#         dead, ONE alert, one send.
#   D5    the drain's answer is lost (the client gives up first): that run
#         writes no alert, the row goes dead in the worker, the NEXT run writes
#         the one alert, the run after it none.
#   V5    `test` against a receiver that never answers: `failed`, one ping.
#   D2    the worker answers 503, or does not answer: exit 0, one `drain failed`
#         log line, 0 alerts, the row stays pending.
#   D3    flags/lane-off-hosted-board-deliver: no request, no log line.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/hosted-board-deliver.bh-8923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
SRV="$REPO/tests/lib/hosted-board-deliver-worker.bh-8923.mjs"
VERB="$REPO/bin/jobs-client.d/bh-8923-hosted-board-webhook.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$3', got '$2'"; fi; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  || { echo "SKIP: node, jq or curl missing"; exit 0; }
# The worker imports these git-ignored renders; a fresh checkout has none.
HARNESS_TEST_SANDBOX=1 "$REPO/bin/lanes-build.sh" --root "$REPO" --write >/dev/null || { echo "FAIL: cannot write catalog/lanes.json"; exit 1; }
"$REPO/bin/llm-sites-build.sh" --compose --repo "$REPO" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }

H="$T/h"
mkdir -p "$H/bin/jobs-client.d" "$H/logs" "$H/flags" "$H/env" || exit 1
for L in bin/hosted-board-deliver.sh bin/jobs-client.sh; do
  ( cd "$REPO" && scratch_install_closure "$L" "$H" ) >/dev/null || bad "setup: could not install $L"
done
cp "$VERB" "$H/bin/jobs-client.d/" || bad "setup: could not install the verb"
cat > "$H/bin/alert-line.sh" <<STUB
#!/bin/bash
printf '%s\n' "\$*" >> "$T/alerts.txt"
STUB
chmod +x "$H/bin/"*.sh 2>/dev/null
: > "$T/alerts.txt"

NOW=$(date -u +%s)  # determinism: ok the single anchor; the worker clock is pinned to it
SECRET=fixture-harness-secret
: > "$T/w.log"
node "$SRV" "$T/w.log" "$NOW" > "$T/w.port" 2> "$T/w.err" &
WPID=$!
trap 'kill $WPID 2>/dev/null; __scratch_exit_trap' EXIT
for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$WPID" 2>/dev/null || break; sleep 0.05; done
PORT=$(head -1 "$T/w.port" 2>/dev/null)
if [ -z "$PORT" ]; then
  wait "$WPID"; rc=$?
  [ "$rc" = 3 ] && { echo "SKIP: node:sqlite unavailable"; exit 0; }
  echo "setup: worker did not start: $(cat "$T/w.err")"; exit 1
fi
BASE="http://127.0.0.1:$PORT"
export HARNESS="$H" JOBS_URL="$BASE" HARNESS_SECRET="$SECRET" BOX_NAME=fixture-hub \
  JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 LANE_GATE_DISABLE=1
sql() { curl -sS -X POST "$BASE/__sql" -d "$(jq -nc --arg s "$1" '{sql:$s, params:$ARGS.positional}' --args "${@:2}")"; }
hook() { curl -sS -X POST "$BASE/$1" -d "{\"status\":$2}" >/dev/null; }
client() { bash "$H/bin/jobs-client.sh" "$@"; }
lane() { bash "$H/bin/hosted-board-deliver.sh"; }
LOG="$H/logs/hosted-board-deliver.log"
P="hbd$$"
sql "INSERT INTO hosted_board_boards (project, id, name, key_prefix, created_at) VALUES (?, 'product-board', 'Product', 'HBD', '2026-12-01T00:00:00Z')" "$P" >/dev/null

# ── V1-V4 the verb ─────────────────────────────────────────────────────────
OUT=$(client hosted-board-webhook add "$P" https://receiver.example.com/hook moved,commented 2>"$T/v.err"); RC=$?
eq "V1 add rc 0 ($(cat "$T/v.err"))" "$RC" 0
HID=$(sed -n "s/^added \(wh_[0-9a-f]*\) for $P (events moved,commented)\$/\1/p" <<<"$OUT")
[ -n "$HID" ] && ok "V1 the added line names the hook id and the events" || bad "V1 added line: [$OUT]"
HSEC=$(grep -E '^[0-9a-f]{64}$' <<<"$OUT")
eq "V1 the secret is printed once" "$(grep -cE '^[0-9a-f]{64}$' <<<"$OUT")" 1
eq "V1 the secret is the stored one" "$(sql "SELECT secret FROM hosted_board_webhooks WHERE id=?" "$HID" | jq -r '.rows[0].secret')" "$HSEC"
OUT=$(client hosted-board-webhook list "$P" 2>"$T/v.err"); RC=$?
eq "V2 list rc" "$RC" 0
eq "V2 list row" "$OUT" "$HID	https://receiver.example.com/hook	moved,commented	live"
grep -qF "$HSEC" <<<"$OUT" && bad "V2 list printed the secret" || ok "V2 list holds no secret"
grep -rqF "$HSEC" "$H/logs" "$T/w.log" 2>/dev/null && bad "V2 the secret reached a log" || ok "V2 the secret is in no log"
OUT=$(client hosted-board-webhook add "$P" http://receiver.example.com/hook 2>"$T/v.err"); RC=$?
eq "V3 an http:// url is refused rc 1" "$RC" 1
grep -q 'refused (rc 1): url' "$T/v.err" && ok "V3 the refusal names the worker's reason" || bad "V3 reason: [$(cat "$T/v.err")]"
[ -z "$OUT" ] && ok "V3 a refused add prints no secret" || bad "V3 refused add printed [$OUT]"
: > "$T/w.log"
client hosted-board-webhook list '../hosted-board-admin' >/dev/null 2>&1; RC=$?
eq "V3 a bad project is rc 2" "$RC" 2
[ ! -s "$T/w.log" ] && ok "V3 a bad project sends no request" || bad "V3 a request was sent: $(cat "$T/w.log")"
OUT=$(client hosted-board-webhook test "$P" "$HID" 2>"$T/v.err"); RC=$?
eq "V4 test rc ($(cat "$T/v.err"))" "$RC" 0
case "$OUT" in "test $HID:ping:"*": delivered (http 200)") ok "V4 test: $OUT" ;; *) bad "V4 test line: [$OUT]" ;; esac
OUT=$(client hosted-board-webhook deliveries "$P" "$HID" 5 2>"$T/v.err"); RC=$?
eq "V4 deliveries rc" "$RC" 0
eq "V4 deliveries lists the ping" "$(cut -f2,3,4 <<<"$OUT")" "ping	delivered	1"
client hosted-board-webhook deliveries "$P" wh_nope >/dev/null 2>&1; RC=$?
eq "V4 another id is rc 2 (404)" "$RC" 2

# ── D1 the 6th failed attempt is dead, one alert ────────────────────────────
seed() { # seed <id> <attempts>
  sql "INSERT INTO hosted_board_deliveries (id, project, webhook_id, event_id, kind, payload, status, attempts, next_at, created_at, updated_at) VALUES (?, ?, ?, NULL, 'moved', '{}', 'pending', ?, '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z', '2026-01-01T00:00:00.000Z')" "$1" "$P" "$HID" "$2" >/dev/null
}
DID="$HID:9001"
seed "$DID" 5
hook __receiver 500
: > "$LOG"
lane; RC=$?
eq "D1 lane rc" "$RC" 0
eq "D1 the row is dead" "$(sql "SELECT status, attempts FROM hosted_board_deliveries WHERE id=?" "$DID" | jq -r '.rows[0] | "\(.status) \(.attempts)"')" "dead 6"
eq "D1 one alert-line call" "$(wc -l < "$T/alerts.txt" | tr -d ' ')" 1
eq "D1 the alert" "$(cat "$T/alerts.txt")" "--id hosted-board-webhook-dead-$DID --project $P $P: webhook delivery $DID to receiver.example.com is dead after 6 attempts"
grep -qE ' due=1 claimed=1 delivered=0 retried=0 dead=1$' "$LOG" && ok "D1 the log line carries the five counts" || bad "D1 log: $(cat "$LOG")"
: > "$LOG"
lane
eq "D1 a second run writes no alert" "$(wc -l < "$T/alerts.txt" | tr -d ' ')" 1
grep -qE ' due=0 claimed=0 delivered=0 retried=0 dead=0$' "$LOG" && ok "D1 a second run logs 0 counts" || bad "D1 second log: $(cat "$LOG")"

# ── D1b delivered and retried ──────────────────────────────────────────────
: > "$T/alerts.txt"; : > "$LOG"
seed "$HID:9002" 0
hook __receiver 200
lane
grep -qE ' due=1 claimed=1 delivered=1 retried=0 dead=0$' "$LOG" && ok "D1b delivered counted" || bad "D1b delivered log: $(cat "$LOG")"
seed "$HID:9003" 2
hook __receiver 500
: > "$LOG"; lane
grep -qE ' due=1 claimed=1 delivered=0 retried=1 dead=0$' "$LOG" && ok "D1b retried counted" || bad "D1b retried log: $(cat "$LOG")"
eq "D1b the retried row stays pending with 3 attempts" "$(sql "SELECT status, attempts FROM hosted_board_deliveries WHERE id=?" "$HID:9003" | jq -r '.rows[0] | "\(.status) \(.attempts)"')" "pending 3"
eq "D1b 0 alerts" "$(wc -l < "$T/alerts.txt" | tr -d ' ')" 0

# ── D4, D5, V5 a receiver that hangs ────────────────────────────────────────
# The send timeout is 2 s and the client default is cut to 1 s, so a call that
# keeps the client default gives up before the worker answers.
sends() { grep -cF " $1 " "$T/w.log.receiver"; }
rowstat() { sql "SELECT status, attempts FROM hosted_board_deliveries WHERE id=?" "$1" | jq -r '.rows[0] | "\(.status) \(.attempts)"'; }
sql "UPDATE settings SET value='2000' WHERE key='hosted_board.webhook_timeout_ms'" >/dev/null
hook __receiver 0
seed "$HID:9005" 5
: > "$LOG"; : > "$T/alerts.txt"
JOBS_TIMEOUT=1 JOBS_RETRIES=1 lane; RC=$?
eq "D4 hang: rc 0" "$RC" 0
eq "D4 hang: the row is dead" "$(rowstat "$HID:9005")" "dead 6"
eq "D4 hang: one alert" "$(grep -c -- "--id hosted-board-webhook-dead-$HID:9005 " "$T/alerts.txt")" 1
eq "D4 hang: one send" "$(sends "$HID:9005")" 1
grep -qE ' due=1 claimed=1 delivered=0 retried=0 dead=1$' "$LOG" && ok "D4 hang: counted" || bad "D4 log: $(cat "$LOG")"

seed "$HID:9006" 5
: > "$LOG"; : > "$T/alerts.txt"
HOSTED_BOARD_WEBHOOK_TIMEOUT_S=1 lane
grep -q 'drain failed rc=1' "$LOG" && ok "D5 lost answer: the run says so" || bad "D5 log: $(cat "$LOG")"
eq "D5 lost answer: no alert yet" "$(wc -l < "$T/alerts.txt" | tr -d ' ')" 0
for _ in $(seq 1 100); do [ "$(rowstat "$HID:9006")" = "dead 6" ] && break; sleep 0.1; done
eq "D5 the worker marked the row dead" "$(rowstat "$HID:9006")" "dead 6"
lane
eq "D5 the next run writes the alert" "$(grep -c -- "--id hosted-board-webhook-dead-$HID:9006 " "$T/alerts.txt")" 1
lane
eq "D5 one alert in all" "$(wc -l < "$T/alerts.txt" | tr -d ' ')" 1

: > "$T/w.log.receiver"
OUT=$(JOBS_TIMEOUT=1 JOBS_RETRIES=1 client hosted-board-webhook test "$P" "$HID" 2>"$T/v.err"); RC=$?
eq "V5 hang: rc ($(cat "$T/v.err"))" "$RC" 0
case "$OUT" in "test $HID:ping:"*": failed (http -)") ok "V5 hang: $OUT" ;; *) bad "V5 hang line: [$OUT]" ;; esac
eq "V5 hang: one ping" "$(wc -l < "$T/w.log.receiver" | tr -d ' ')" 1
hook __receiver 500

# ── D2 the worker does not answer 200 ──────────────────────────────────────
seed "$HID:9004" 5
hook __worker 503
: > "$LOG"; : > "$T/alerts.txt"
lane; RC=$?
eq "D2 503: rc 0" "$RC" 0
eq "D2 503: one log line" "$(wc -l < "$LOG" | tr -d ' ')" 1
grep -q 'drain failed rc=1 http=503' "$LOG" && ok "D2 503: the log names the answer" || bad "D2 503 log: $(cat "$LOG")"
eq "D2 503: 0 alerts" "$(wc -l < "$T/alerts.txt" | tr -d ' ')" 0
[ ! -s "$H/logs/ALERTS.log" ] && ok "D2 503: no ALERTS.log line" || bad "D2 503: ALERTS.log: $(cat "$H/logs/ALERTS.log")"
hook __worker 0
eq "D2 503: the row stays pending" "$(sql "SELECT status FROM hosted_board_deliveries WHERE id=?" "$HID:9004" | jq -r '.rows[0].status')" pending
: > "$LOG"
JOBS_URL="http://127.0.0.1:9" lane; RC=$?
eq "D2 unreachable: rc 0" "$RC" 0
eq "D2 unreachable: one log line" "$(grep -c 'drain failed rc=1' "$LOG")" 1
eq "D2 unreachable: 0 alerts" "$(wc -l < "$T/alerts.txt" | tr -d ' ')" 0

# ── D3 the switch ──────────────────────────────────────────────────────────
touch "$H/flags/lane-off-hosted-board-deliver"
: > "$T/w.log"; : > "$LOG"
lane; RC=$?
eq "D3 off: rc 0" "$RC" 0
grep -q '/api/hosted-board-webhooks/drain' "$T/w.log" && bad "D3 off: the drain was called" || ok "D3 off: no drain call"
[ ! -s "$LOG" ] && ok "D3 off: no log line" || bad "D3 off: log: $(cat "$LOG")"
rm -f "$H/flags/lane-off-hosted-board-deliver"

# The verb's revoke, last (it cancels the two pending rows of D1b and D2).
OUT=$(client hosted-board-webhook revoke "$P" "$HID" 2>"$T/v.err"); RC=$?
eq "V4 revoke rc ($(cat "$T/v.err"))" "$RC" 0
case "$OUT" in "revoked $HID at "*"; cancelled 2 pending") ok "V4 revoke: $OUT" ;; *) bad "V4 revoke line: [$OUT]" ;; esac

echo "hosted-board-deliver: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
