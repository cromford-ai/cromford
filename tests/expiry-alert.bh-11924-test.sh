#!/bin/bash
# tests/expiry-alert.bh-11924-test.sh — BH-11924: one alert 7 days and one alert
# 1 day before a stored expiry date.
#
# Drives the real bin/expiry-alert.sh in a scratch harness, the call line of
# bin/claude-auth-check.sh, and bin/lib/pool-testhost-route.sh for the stand
# down of the older daily alert. The once-ledger is a file fake of
# bin/jobs-client.sh, bin/lane-alert.sh is a recorder: 0 network calls. The
# clock is EXPIRY_NOW. Every token holds the word `fixture`.
#   E1  6 days left: 1 alert; a second run gives none
#   E2  the same credential at 20 hours left: the 1-day alert
#   E3  12 hours left with no history: 1 alert, the 1-day one
#   E4  no token text in any output, log, alert or ledger call
#   E5  ledger down: no alert, 1 log line; the next good run alerts
#   E6  EXPIRY_ALERT=0 is silent and the old test-host alert works
#   E7  bin/claude-auth-check.sh calls it, and a new date resolves the old ids
#   T5  the table: which alert is due
# hub-load: bin/lane-alert.sh and bin/jobs-client.sh are stubs written here (a recorder and a file ledger); no real hub script runs
# Run: HARNESS_TEST_SANDBOX=1 bash tests/expiry-alert.bh-11924-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: want '$3', got '$2'"; }
command -v jq >/dev/null || { echo "FAIL: jq is required"; exit 1; }
[ -f "$SRC/bin/expiry-alert.sh" ] || bad "bin/expiry-alert.sh does not exist"
unset HARNESS H HARNESS_ENV_DIR EXPIRY_ALERT EXPIRY_ALERT_DAYS JOBS_URL HARNESS_SECRET

NOW=$(date -u -d 2026-12-27T00:00:00Z +%s); DAY=86400; HOUR=3600
TPL="$T/tpl"; mkdir -p "$TPL/bin" "$T/fb"
[ -f "$SRC/bin/expiry-alert.sh" ] && { scratch_install_closure bin/expiry-alert.sh "$TPL" >/dev/null || bad "could not install the closure"; }
mkdir -p "$TPL/logs" "$TPL/state" "$TPL/env/accounts.d" "$TPL/env/tokens.d" "$TPL/ledger"
cat > "$TPL/bin/lane-alert.sh" <<'SH'
#!/bin/bash
printf '%s\n' "$*" >> "$HARNESS/logs/lane-alerts"
SH
cat > "$TPL/bin/jobs-client.sh" <<'SH'
# fake once-ledger: one file per kind+key; $HARNESS/ledger/down = the worker is down.
job_ledger_get() {
  printf 'get %s\n' "$*" >> "$HARNESS/logs/ledger"
  [ -e "$HARNESS/ledger/down" ] && return 1
  [ -s "$HARNESS/ledger/$1=$2" ] || return 2
  cat "$HARNESS/ledger/$1=$2"
}
job_ledger_put() {
  printf 'put %s\n' "$*" >> "$HARNESS/logs/ledger"
  [ -e "$HARNESS/ledger/down" ] && return 1
  printf '%s' "$3" > "$HARNESS/ledger/$1=$2"
}
SH
printf '#!/bin/bash\necho "$*" >> "%s/net-calls"\nexit 7\n' "$T" > "$T/fb/curl"
chmod +x "$TPL/bin"/*.sh "$T/fb/curl"; : > "$T/net-calls"

newh() { H="$T/$1"; cp -a "$TPL" "$H"; : > "$H/logs/lane-alerts"; : > "$H/logs/ledger"; : > "$H/out"; }
cred() { # cred <file> <NAME> <expiry text>
  printf 'export FIXTURE_TOKEN=fixture-secret-abc\n%s=%s\nOTHER_SECRET="fixture-secret-def"\n' "$2" "$3" > "$H/env/$1"; }
run() { env PATH="$T/fb:$PATH" HARNESS="$H" EXPIRY_NOW="$NOW" "$@" bash "$H/bin/expiry-alert.sh" >> "$H/out" 2>&1; RC=$?; }
alerts() { grep -v -- '--resolve' "$H/logs/lane-alerts" | grep -c -- "${1:-}" || true; }
resolves() { grep -- '--resolve' "$H/logs/lane-alerts" | grep -c -- "--id $1" || true; }
leaks() { grep -rl 'fixture-secret' "$H/logs" "$H/state" "$H/ledger" "$H/out" 2>/dev/null; }

# ── E1, E2 ──────────────────────────────────────────────────────────────────
newh e1; cred vendor.env VENDOR_KEY_EXPIRES $((NOW + 6*DAY))
run; eq "E1 rc" "$RC" 0
eq "E1 6 days left: one alert" "$(alerts)" 1
eq "E1 the id" "$(alerts '--id expiry-VENDOR_KEY_EXPIRES-7d ')" 1
AL=$(grep -v -- '--resolve' "$H/logs/lane-alerts" | head -1)
case "$AL" in *VENDOR_KEY_EXPIRES*2027-01-02*) ok ;; *) bad "E1 the alert must name the credential and its date: $AL" ;; esac
run; eq "E1 a second run gives none" "$(alerts)" 1
NOW=$((NOW + 5*DAY + 4*HOUR)); run; run
eq "E2 20 hours left: the 1-day alert, once" "$(alerts '--id expiry-VENDOR_KEY_EXPIRES-1d ')" 1
eq "E2 two alerts in total" "$(alerts)" 2
[ -z "$(leaks)" ] && ok || bad "E4 a token reached: $(leaks)"
NOW=$((NOW - 5*DAY - 4*HOUR))

# ── E3 ──────────────────────────────────────────────────────────────────────
newh e3; cred vendor.env VENDOR_KEY_EXPIRES_AT 2026-12-27T12:00:00Z
run; run
eq "E3 12 hours left, no history: one alert" "$(alerts)" 1
eq "E3 it is the 1-day alert" "$(alerts '--id expiry-VENDOR_KEY_EXPIRES_AT-1d ')" 1

# ── E4 also: a value that is not a date ─────────────────────────────────────
newh e4; cred vendor.env VENDOR_KEY_EXPIRES 'fixture-secret-in-the-wrong-line'
printf 'lower_expires=1\nX_EXPIRES_IN=3600\nVENDOR_NOTE=A_EXPIRES=5\n' >> "$H/env/vendor.env"
run; eq "E4 a bad value is no alert" "$(alerts)" 0
eq "E4 one log line names the variable" "$(grep -rh 'VENDOR_KEY_EXPIRES' "$H/logs" "$H/out" 2>/dev/null | sort -u | grep -c .)" 1
[ -z "$(leaks)" ] && ok || bad "E4 the bad value reached: $(leaks)"
eq "E4 no ledger call for it" "$(grep -c . "$H/logs/ledger")" 0

# ── E5 ──────────────────────────────────────────────────────────────────────
newh e5; cred vendor.env VENDOR_KEY_EXPIRES $((NOW + 6*DAY)); touch "$H/ledger/down"
run; eq "E5 ledger down: no alert" "$(alerts)" 0
eq "E5 one log line" "$(grep -rh 'ledger' "$H/logs/expiry-alert.log" 2>/dev/null | grep -c .)" 1
rm -f "$H/ledger/down"; run; eq "E5 the next good run alerts" "$(alerts)" 1

# ── E6 ──────────────────────────────────────────────────────────────────────
newh e6; cred vendor.env VENDOR_KEY_EXPIRES $((NOW + 6*DAY))
run EXPIRY_ALERT=0
eq "E6 the switch off sends nothing" "$(alerts)" 0
eq "E6 the switch off reads no ledger" "$(grep -c . "$H/logs/ledger")" 0
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$HARNESS/logs/alert-lines"\n' > "$H/bin/alert-line.sh"; chmod +x "$H/bin/alert-line.sh"
old() { : > "$H/logs/alert-lines"; [ -d "$H/state/testhost-route" ] && scratch_rm "$H/state/testhost-route"
  env PATH="$T/fb:$PATH" HARNESS="$H" JOBS_URL= "$@" bash -c '. "$1"; _ptr_file_alert "$2" "$3"' _ "$SRC/bin/lib/pool-testhost-route.sh" $((NOW + DAY)) "$NOW" >/dev/null 2>&1
  grep -c 'testhost route token' "$H/logs/alert-lines"; }
eq "E6 the switch off: the old test-host alert works" "$(old EXPIRY_ALERT=0)" 1
eq "E6 the switch on: the old daily alert stands down" "$(old)" 0
mkdir -p "$H/catalog" "$H/bin/lib"; bash "$SRC/bin/lanes-build.sh" --root "$SRC" --to "$H/catalog/lanes.json" >/dev/null 2>&1
jq -nc --argjson n "$(date +%s)" '{fetched_at:$n,values:{"lane.claude-auth-check.expiry_alert":"0"},seeded:{}}' > "$H/state/settings-cache.json"
: > "$H/logs/alert-lines"; scratch_rm "$H/state/testhost-route"
env PATH="$T/fb:$PATH" HARNESS="$H" JOBS_URL= bash -c '. "$1/lane-gate.sh"; . "$1/pool-testhost-route.sh"; _ptr_file_alert "$2" "$3"' _ "$SRC/bin/lib" $((NOW + DAY)) "$NOW" >/dev/null 2>&1
eq "E6 the switch as a row: the old alert works in the pool too" "$(grep -c 'testhost route token' "$H/logs/alert-lines")" 1
rm -f "$H/state/settings-cache.json"
mv "$H/bin/expiry-alert.sh" "$H/bin/expiry-alert.off" 2>/dev/null
eq "E6 no bin/expiry-alert.sh on the box: the old alert works" "$(old)" 1

# ── E7 ──────────────────────────────────────────────────────────────────────
newh e7; cred vendor.env VENDOR_KEY_EXPIRES $((NOW + 6*DAY))
LR=$(grep -nxF '[ -n "${AUTH_CHECK_LIB:-}" ] && return 0' "$SRC/bin/claude-auth-check.sh" | tail -1 | cut -d: -f1)
LC=$(grep -n '^\[ -x "$H/bin/expiry-alert.sh" \]' "$SRC/bin/claude-auth-check.sh" | cut -d: -f1)
[ -n "$LC" ] && [ "$LC" -gt "${LR:-999999}" ] && ok || bad "E7 bin/claude-auth-check.sh has no expiry-alert call below its library return (return line ${LR:-none}, call line ${LC:-none})"
sed -n "${LC:-1}p" "$SRC/bin/claude-auth-check.sh" > "$H/call.sh"; [ -n "$LC" ] || : > "$H/call.sh"
env PATH="$T/fb:$PATH" H="$H" HARNESS="$H" EXPIRY_NOW="$NOW" bash "$H/call.sh" >/dev/null 2>&1
eq "E7 the hourly call sends the alert" "$(alerts '--id expiry-VENDOR_KEY_EXPIRES-7d ')" 1
: > "$H/logs/lane-alerts"; cred vendor.env VENDOR_KEY_EXPIRES $((NOW + 90*DAY)); run
eq "E7 a new date resolves the 7-day id" "$(resolves expiry-VENDOR_KEY_EXPIRES-7d)" 1
eq "E7 a new date sends no alert" "$(alerts)" 0
# A renewal that is itself close to its end: the open id closes, then opens.
cred vendor.env VENDOR_KEY_EXPIRES $((NOW + 5*DAY)); : > "$H/logs/lane-alerts"; run
eq "E7 a near new date closes the old alert first" "$(cut -d' ' -f1 "$H/logs/lane-alerts" | paste -sd, -)" "--resolve,--severity"

# ── T5: which alert is due ──────────────────────────────────────────────────
due() { # due <expiry text> [ledger-days-present] -> 7d|1d|none
  local e
  newh "t$((++TN))"; cred vendor.env K_EXPIRES "$1"
  e=$(date -u -d "$([[ $1 =~ ^[0-9]+$ ]] && echo "@$1" || echo "$1")" +%s)
  [ -n "${2:-}" ] && printf sent > "$H/ledger/expiry-alert=K_EXPIRES:$e:$2"
  run; run
  grep -v -- '--resolve' "$H/logs/lane-alerts" | sed -n 's/.*--id expiry-K_EXPIRES-\([0-9]*d\) .*/\1/p' | tr '\n' ' ' | sed 's/ $//; s/^$/none/'; }
TN=0
R=$(due $((NOW + 6*DAY)));            eq "T5 6 days, no row" "$R" 7d
TN=1; R=$(due $((NOW + 12*HOUR)));    eq "T5 12 hours, no rows" "$R" 1d
TN=2; R=$(due $((NOW - HOUR)));       eq "T5 already expired" "$R" 1d
grep -qi 'expired' "$T/t3/logs/lane-alerts" && ok || bad "T5 the text of an expired credential must say expired"
TN=3; R=$(due $((NOW + 6*DAY)) 7);    eq "T5 6 days, the 7-day row exists" "${R:-none}" none
TN=4; R=$(due $((NOW + 8*DAY)));      eq "T5 8 days" "${R:-none}" none
TN=5; R=$(due 2027-01-26);            eq "T5 the test-host date on 2026-12-27" "${R:-none}" none
# Two accounts with the same variable name are two credentials.
newh two; for a in ax ay; do printf 'ACCOUNT_TOKEN_EXPIRES=%s\n' $((NOW + 5*DAY)) > "$H/env/accounts.d/$a.env"; done
run; eq "T5 the same name in two account files: two alerts" "$(alerts)" 2
newh days; cred vendor.env K_EXPIRES $((NOW + 2*DAY)); run EXPIRY_ALERT_DAYS=30,3
eq "T5 the days are a knob: the smallest crossed one" "$(alerts '--id expiry-K_EXPIRES-3d ')" 1

[ ! -s "$T/net-calls" ] && ok || bad "a network call was made: $(head -3 "$T/net-calls")"
echo "expiry-alert: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
