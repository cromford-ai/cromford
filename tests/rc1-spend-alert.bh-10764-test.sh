#!/bin/bash
# tests/rc1-spend-alert.bh-10764-test.sh — BH-10764 T5: bin/rc1-spend-alert.sh
# sends one alert per UTC day per rc 1 spend group above $50 in 7 days.
#
#   A1   3 groups above $50: 3 alert-line calls on the first run, 0 on a
#        second run the same UTC day.
#   A2   $50.01 alerts, $50.00 does not (strict >).
#   A3   an rc 124 group of $900 sends nothing; the read asks for rc=1 only.
#   A4   now before RC1_SPEND_ALERT_FROM: no read, no alert.
#   A5   the next UTC day: the same groups alert again (new ids).
#   A6   the window starts at RC1_SPEND_ALERT_FROM when now - 7 d is earlier,
#        else at now - 7 d.
#   A7   a failed read and a body with no groups: 0 alerts, 1 log line, rc 0.
#   A8   flags/lane-off-rc1-spend-alert: no read.
#   A9   every knob unset: from 2026-11-30T00:00:00Z, threshold $50.
#   A10  the text names project, stage, reason, rows, USD and the window; a
#        group with no reason says "no end reason recorded".
#   A11  alert-line fails: no stamp, the next run sends it.
#   A12  a stamp 9 days old is deleted; a stamp of today is kept.
#
# 0 network calls: the jobs worker is a stubbed _jobs_req, alert-line a stub.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
mkdir -p "$T/bin" "$T/flags" "$T/logs" "$T/state"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { [ "$2" = "$3" ] && ok || bad "$1: got [$2] want [$3]"; }

cat > "$T/bin/jobs-client.sh" <<'EOF'
_jobs_req() {
  echo "$1 $2" >> "$JOBS_READS"
  [ "${READ_FAIL:-0}" = 1 ] && { JOBS_HTTP=503; return 1; }
  cat "$JOBS_FIXTURE"
}
EOF
cat > "$T/bin/alert-line.sh" <<'EOF'
#!/bin/bash
[ "${ALERT_FAIL:-0}" = 1 ] && exit 1
printf '%s\n' "$*" >> "$ALERT_SINK"
EOF
chmod +x "$T/bin/alert-line.sh"

# group <project> <stage> <rc> <reason|null> <calls> <usd> — the route's group shape.
group() { jq -cn --arg p "$1" --arg s "$2" --argjson rc "$3" --argjson r "$4" --argjson c "$5" --argjson u "$6" \
  '{project:$p,stage:$s,rc:$rc,reason:$r,calls:$c,usd:$u}'; }
fixture() { printf '%s\n' "$@" | jq -s '{since:"x",until:"y",rc:1,groups:.,truncated:false}' > "$T/fixture.json"; }

run() { # run [ENV=...] — prints the rc; reads in $T/reads, alerts in $T/alerts
  : > "$T/reads"
  ( export HARNESS_TEST_SANDBOX=1 HARNESS="$T" JOBS_READS="$T/reads" JOBS_FIXTURE="$T/fixture.json" ALERT_SINK="$T/alerts"
    env -u RC1_SPEND_ALERT_USD -u RC1_SPEND_ALERT_FROM "$@" bash "$DIR/bin/rc1-spend-alert.sh" >/dev/null 2>&1 )
  echo $?
}
alerts() { local n; n=$(grep -c . "$T/alerts" 2>/dev/null); echo "${n:-0}"; }
reset()  { : > "$T/alerts"; : > "$T/logs/rc1-spend-alert.log"; rm -rf "$T/state/rc1-spend-alert"; rm -f "$T/flags/"*; }

fixture \
  "$(group project-3 execute 1 '"success/0/-"' 33 345.28)" \
  "$(group project-3 execute 1 "\"none/-/You've hit your org's monthly spend limit\"" 24 194.09)" \
  "$(group project-2 execute 1 null 14 50.01)" \
  "$(group project-4 execute 1 '"success/0/-"' 3 50.00)" \
  "$(group project-3 execute 124 null 40 900)"

# ── A1 / A2 / A3 / A10 ──────────────────────────────────────────────────────
reset
eq "A1 rc" "$(run RC1_SPEND_ALERT_NOW=2099-12-10T06:20:00Z)" 0
eq "A1 first run alerts" "$(alerts)" 3
grep -q '^GET /api/metrics/rc-spend?rc=1&since=2099-12-03T06:20:00Z&until=2099-12-10T06:20:00Z$' "$T/reads" && ok || bad "A3/A6 read: $(cat "$T/reads")"
grep -q 'project-4' "$T/alerts" && bad "A2 \$50.00 alerted" || ok
grep -q 'project-2/execute' "$T/alerts" && ok || bad "A2 \$50.01 did not alert"
grep -q '\$900' "$T/alerts" && bad "A3 the rc 124 group alerted" || ok
grep -qF -- '--severity warn --id rc1-spend-project-3-execute-' "$T/alerts" && ok || bad "A1 alert-line args: $(head -1 "$T/alerts")"
grep -qF -- '-20991210 --project project-3 ' "$T/alerts" && ok || bad "A1 id day / project: $(head -1 "$T/alerts")"
grep -qF '[rc1-spend] project-3/execute: rc 1 runs cost $345.28 in 33 rows from 2099-12-03T06:20:00Z to 2099-12-10T06:20:00Z, above $50/7d. Reason: success/0/-.' "$T/alerts" && ok || bad "A10 text: $(cat "$T/alerts")"
grep -qF "Reason: none/-/You've hit your org's monthly spend limit." "$T/alerts" && ok || bad "A10 reason text"
grep -qF 'project-2/execute: rc 1 runs cost $50.01 in 14 rows' "$T/alerts" && grep -qF 'Reason: no end reason recorded.' "$T/alerts" && ok || bad "A10 no-reason text: $(cat "$T/alerts")"
# The two project-3 groups differ only by reason: two ids.
eq "A1 distinct ids" "$(grep -o 'id rc1-spend-[^ ]*' "$T/alerts" | sort -u | wc -l | tr -d ' ')" 3
eq "A1 stamps" "$(ls "$T/state/rc1-spend-alert" | wc -l | tr -d ' ')" 3
grep -q 'status=ok .* groups=5 over=3 sent=3 failed=0' "$T/logs/rc1-spend-alert.log" && ok || bad "A1 log: $(cat "$T/logs/rc1-spend-alert.log")"
# A1 second run the same UTC day
run RC1_SPEND_ALERT_NOW=2099-12-10T18:00:00Z >/dev/null
eq "A1 second run same day" "$(alerts)" 3
# ── A5 the next UTC day ─────────────────────────────────────────────────────
run RC1_SPEND_ALERT_NOW=2099-12-11T06:20:00Z >/dev/null
eq "A5 next day" "$(alerts)" 6
# ── A12 prune: the 12-10 stamps stay on 12-11; on 12-19 (9 days on) they go
eq "A12 stamps kept" "$(ls "$T/state/rc1-spend-alert" | grep -c 20991210)" 3
: > "$T/fixture.json.empty"; printf '{"groups":[],"truncated":false}' > "$T/fixture.json"
run RC1_SPEND_ALERT_NOW=2099-12-19T06:20:00Z >/dev/null
eq "A12 9-day-old stamps pruned" "$(ls "$T/state/rc1-spend-alert" | grep -c 20991210)" 0
eq "A12 1-day-old stamps kept" "$(ls "$T/state/rc1-spend-alert" | grep -c 20991211)" 3

# ── A4 / A6 / A9 the window and the defaults ────────────────────────────────
fixture "$(group project-3 execute 1 '"success/0/-"' 9 60)"
reset
run RC1_SPEND_ALERT_NOW=2026-11-28T17:00:00Z >/dev/null
eq "A4 reads before FROM" "$(grep -c . "$T/reads")" 0
eq "A4 alerts before FROM" "$(alerts)" 0
reset
run RC1_SPEND_ALERT_NOW=2026-12-01T06:20:00Z >/dev/null
grep -q 'since=2026-11-30T00:00:00Z&until=2026-12-01T06:20:00Z$' "$T/reads" && ok || bad "A9 default FROM: $(cat "$T/reads")"  # determinism: ok the window the script computed from the pinned RC1_SPEND_ALERT_NOW and the default FROM
eq "A9 default threshold alerts \$60" "$(alerts)" 1
reset
run RC1_SPEND_ALERT_NOW=2026-12-01T06:20:00Z RC1_SPEND_ALERT_FROM=2026-11-01T00:00:00Z >/dev/null
grep -q 'since=2026-11-24T06:20:00Z&' "$T/reads" && ok || bad "A6 now-7d: $(cat "$T/reads")"
reset
run RC1_SPEND_ALERT_NOW=2026-12-01T06:20:00Z RC1_SPEND_ALERT_USD=60 >/dev/null
eq "A9 knob USD 60, group \$60" "$(alerts)" 0

# ── A7 unreadable ───────────────────────────────────────────────────────────
reset
eq "A7 rc" "$(run RC1_SPEND_ALERT_NOW=2026-12-01T06:20:00Z READ_FAIL=1)" 0
eq "A7 alerts" "$(alerts)" 0
eq "A7 log lines" "$(grep -c 'status=unreadable why=read-failed' "$T/logs/rc1-spend-alert.log")" 1
reset
printf '{"error":"x"}' > "$T/fixture.json"
eq "A7b rc" "$(run RC1_SPEND_ALERT_NOW=2026-12-01T06:20:00Z)" 0
eq "A7b alerts" "$(alerts)" 0
eq "A7b log" "$(grep -c 'status=unreadable why=bad-body' "$T/logs/rc1-spend-alert.log")" 1

# ── A8 the switch ───────────────────────────────────────────────────────────
fixture "$(group project-3 execute 1 '"success/0/-"' 9 60)"
reset
touch "$T/flags/lane-off-rc1-spend-alert"
run RC1_SPEND_ALERT_NOW=2026-12-01T06:20:00Z >/dev/null
eq "A8 reads" "$(grep -c . "$T/reads")" 0
eq "A8 alerts" "$(alerts)" 0

# ── A11 alert-line fails: no stamp, the next run sends ──────────────────────
reset
run RC1_SPEND_ALERT_NOW=2026-12-01T06:20:00Z ALERT_FAIL=1 >/dev/null
eq "A11 no stamp" "$(ls "$T/state/rc1-spend-alert" 2>/dev/null | wc -l | tr -d ' ')" 0
grep -q 'alert-line failed for rc1-spend-project-3-execute-' "$T/logs/rc1-spend-alert.log" && ok || bad "A11 log: $(cat "$T/logs/rc1-spend-alert.log")"
run RC1_SPEND_ALERT_NOW=2026-12-01T07:00:00Z >/dev/null
eq "A11 retry sends" "$(alerts)" 1

echo "rc1-spend-alert.bh-10764: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
