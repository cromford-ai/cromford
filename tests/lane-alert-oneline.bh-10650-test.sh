#!/bin/bash
# tests/lane-alert-oneline.bh-10650-test.sh — BH-10650: bin/lane-alert.sh
# writes ONE ALERTS.log line per alert. A multi-line BODY (the Tackler card
# text from bin/lib/unblock/card.sh) used to land as N lines, and
# poll-commands.sh re-beat each line as its own alert:auto-<hash> row.
#
#   L1 a 3-line body adds exactly 1 ALERTS.log line, parts joined by " | ".
#   L2 a CRLF body gives the same single line.
#   L3 a trailing newline gives no trailing " | ".
#   L4 a 1-line body is byte-identical to the pre-change format.
#   L5 alert_state_key on the logged line (the poll-commands.sh re-beat path)
#      answers the same id as the lane-alert call, with --id and without it.
#   L6 the fleet_alert beat `line` still holds the full 3-line BODY.
#   L7 --log-only and the legacy path (state machine off) write 1 line too.
#
# Real bin/lane-alert.sh, bin/beat.sh and bin/lib/alert-state.sh against a
# scratch $HARNESS; curl is the only fake. 0 network calls.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/lane-alert-oneline.bh-10650-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "FAIL $1"; [ -n "${2:-}" ] && printf '     %s\n' "$2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "want '$3' got '$2'"; fi; }
command -v jq >/dev/null && command -v python3 >/dev/null || { echo "jq/python3 missing — skipping"; exit 0; }

H="$T/h"
mkdir -p "$H/bin/lib" "$H/logs" "$H/state" "$H/flags" "$H/env" "$T/stub"
export HARNESS="$H" HARNESS_ENV_DIR="$H/env" LANE_GATE_DISABLE=1
export PATH="$T/stub:$PATH"
for s in beat.sh lane-alert.sh alert_family.py project-of.sh fleet-conf.sh; do ln -sf "$DIR/bin/$s" "$H/bin/$s"; done
for s in alert-state.sh curl-auth.sh conf-row.sh env-path.sh; do ln -sf "$DIR/bin/lib/$s" "$H/bin/lib/$s"; done
touch "$H/flags/alert-quarantine-disabled" "$H/flags/remediation-disabled"
printf 'CONSOLE_URL=https://console.invalid\nHARNESS_SECRET=testsecret\n' > "$H/env/global.env"
cat > "$T/stub/curl" <<STUB
#!/bin/bash
prev=""
for a in "\$@"; do
  [ "\$prev" = "-d" ] && { printf '%s\n' "\$a" >> "$T/sent.jsonl"; break; }
  prev="\$a"
done
printf '200'
STUB
chmod +x "$T/stub/curl"
export ALERTS_CONF="$H/flags/alerts.conf"; : > "$ALERTS_CONF"

reset() { scratch_rm "$H/state/alerts"; rm -f "$T/sent.jsonl" "$H/state/alert-warn-batch.jsonl"; : > "$H/logs/ALERTS.log"; }
la() { "$DIR/bin/lane-alert.sh" "$@" >/dev/null 2>&1; }
nlines() { wc -l < "$H/logs/ALERTS.log" | tr -d ' '; }
# The logged line without its "YYYY-MM-DD HH:MM:SSZ " stamp.
logged() { sed -E 's/^[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8}Z //' "$H/logs/ALERTS.log"; }

B3=$(printf 'line one\n2. requeue the change-gate lane\n3. ask: a person checks')
WANT='[orchestrator/unblock] line one | 2. requeue the change-gate lane | 3. ask: a person checks'

echo "--- L1: a 3-line body is one ALERTS.log line"
reset; la --severity critical unblock "$B3"
check "L1 one line" "$(nlines)" "1"
check "L1 parts joined by ' | '" "$(logged)" "$WANT"

echo "--- L2: CRLF"
reset; la --severity critical unblock "$(printf 'line one\r\n2. requeue the change-gate lane\r\n3. ask: a person checks')"
check "L2 one line" "$(nlines)" "1"
check "L2 same text as L1" "$(logged)" "$WANT"

echo "--- L3: trailing newline"
reset; la --severity critical unblock "$B3"$'\n'
check "L3 one line" "$(nlines)" "1"
check "L3 no trailing ' | '" "$(logged)" "$WANT"

echo "--- L4: a one-line body is unchanged"
reset; la --severity critical unblock "plain one line"
check "L4 byte-identical format" "$(logged)" "[orchestrator/unblock] plain one line"
check "L4 one line" "$(nlines)" "1"

echo "--- L5: the re-beat key of the logged line is the alert's id"
reset; la --id cardx --severity critical unblock "$B3"
ID=$( . "$H/bin/lib/alert-state.sh" >/dev/null 2>&1; alert_state_key "$(head -1 "$H/logs/ALERTS.log")" )
check "L5 with --id: alert_state_key(logged line) == cardx" "$ID" "cardx"
reset; la --severity critical unblock "$(printf 'other card\n2. step two\n3. step three')"
OPEN=$(jq -r 'select(.kind=="fleet_alert") | .alertid' "$T/sent.jsonl" 2>/dev/null | head -1)
ID=$( . "$H/bin/lib/alert-state.sh" >/dev/null 2>&1; alert_state_key "$(head -1 "$H/logs/ALERTS.log")" )
[ -n "$OPEN" ] && ok "L5 without --id: the open beat carries an id" || bad "L5 without --id: no open beat" "$(cat "$T/sent.jsonl" 2>/dev/null)"
check "L5 without --id: alert_state_key(logged line) == the open's id" "$ID" "$OPEN"
check "L5 one ALERTS.log line" "$(nlines)" "1"

echo "--- L6: the beat keeps the full text"
reset; la --id cardy --severity critical unblock "$B3"
check "L6 fleet_alert line holds the 3-line BODY" \
  "$(jq -r 'select(.kind=="fleet_alert") | .line' "$T/sent.jsonl" 2>/dev/null)" "[orchestrator/unblock] $B3"

echo "--- L7: --log-only and the legacy path"
reset; la --log-only unblock "$B3"
check "L7 --log-only: one line" "$(nlines)" "1"
check "L7 --log-only: folded text" "$(logged)" "$WANT"
touch "$H/flags/alert-state-off"
reset; la unblock "$B3"
check "L7 legacy (state machine off): one line" "$(nlines)" "1"
check "L7 legacy: folded text" "$(logged)" "$WANT"
check "L7 legacy: the beat keeps the full text" \
  "$(jq -r 'select(.kind=="fleet_alert") | .line' "$T/sent.jsonl" 2>/dev/null | head -c 4000)" "[orchestrator/unblock] $B3"
rm -f "$H/flags/alert-state-off"

echo "PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
