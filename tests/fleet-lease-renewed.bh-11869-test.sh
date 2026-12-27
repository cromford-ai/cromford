#!/bin/bash
# tests/fleet-lease-renewed.bh-11869-test.sh — BH-11869 fault 5: a lease that is
# renewed while bin/fleet-status-push.sh runs must not read "lease age unknown".
#
# The script took its clock once, at the top. A run takes minutes, and the hub
# renews the lease each minute, so `updated_at` was later than that clock, the
# age came out negative, and the healthy holder raised an alert.
#
#   L1  a lease renewed 390 s after the script started → age 10, no alert.
#       390 s is past the skew window on purpose: only a second clock read
#       passes this case.
#   L2  a stamp 30 s ahead of the clock (two boxes) → age 0, no alert
#   L3  a stamp 1 h ahead → "lease age unknown"
#   L4  a stamp that does not parse → "lease age unknown", age -1
#   L5  a stamp 700 s old → "lease stale"
#   L6  HUB_LEASE_SKEW_S=0 → a 30 s lead is unknown, as before this change
#   L7  a HUB_LEASE_SKEW_S that is not a number is the default
#
# The clock is a fake `date` on PATH: `date +%s` answers from a file, every
# other call goes to the real date. No network: curl is a recorder.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/fleet-lease-renewed.bh-11869-test.sh
# hub-load: runs bin/fleet-status-push.sh whole, which reads fleet-conf; the lease block is not a function.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

BASE=1766577600   # one pinned instant; no wall clock in this suite
REALDATE=$(command -v date)
iso_at() { "$REALDATE" -u -d "@$1" '+%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || "$REALDATE" -u -r "$1" '+%Y-%m-%dT%H:%M:%SZ'; }

mkdir -p "$T/bin" "$T/logs" "$T/state" "$T/flags" "$T/env" "$T/fakebin"
cp "$DIR/bin/fleet-conf.sh" "$DIR/bin/fleet-fly-block.sh" "$T/bin/" || exit 1
printf 'HARNESS_SECRET=test-secret-fixture\nWATCHDOG_URL=http://watchdog.invalid\n' > "$T/env/global.env"
printf '#!/bin/bash\nexit 0\n' > "$T/bin/beat.sh"
printf '#!/bin/bash\ncat > "%s/PUSH.json"\n' "$T" > "$T/fakebin/curl"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/LANEALERT.log"\n' "$T" > "$T/bin/lane-alert.sh"
# The first `date +%s` is the script's own start clock; every later one is the
# clock $T/later holds.
cat > "$T/fakebin/date" <<SH
#!/bin/bash
if [ "\$*" = "+%s" ]; then
  if [ -e "$T/started" ]; then cat "$T/later"; else : > "$T/started"; echo $BASE; fi
  exit 0
fi
exec "$REALDATE" "\$@"
SH
chmod +x "$T/bin/beat.sh" "$T/bin/lane-alert.sh" "$T/fakebin/curl" "$T/fakebin/date"
printf 'alpha-os Org/alpha https://a.example /api/board 2 box-alpha\n' > "$T/fleet.conf"

run() { # run <later clock> [ENV=V...]
  rm -f "$T/PUSH.json" "$T/LANEALERT.log" "$T/started"; echo "$1" > "$T/later"; shift
  env "$@" PATH="$T/fakebin:$PATH" HARNESS="$T" FLEET_CONF="$T/fleet.conf" bash "$DIR/bin/fleet-status-push.sh"
}
q()     { jq -r "$1" "$T/PUSH.json" 2>/dev/null; }
calls() { if [ -f "$T/LANEALERT.log" ]; then grep -c . "$T/LANEALERT.log"; else echo 0; fi; }
lease() { jq -nc --arg u "$1" '{holder:"box-hub", epoch:7, expired:false, updated_at:$u, as_of:$u, held:1}' > "$T/state/hub-lease.json"; }

lease "$(iso_at $((BASE + 390)))"; run $((BASE + 400))
[ -e "$T/started" ] && ok || bad "L1: the script never asked the fake clock; the suite proves nothing"
[ "$(q .hub.lease_alert)" = null ] && ok || bad "L1: a lease renewed during the run is healthy (got: $(q '.hub.lease_alert'))"
[ "$(q .hub.lease_age_s)" = 10 ] && ok || bad "L1: the age is read against the clock at the lease read (got: $(q .hub.lease_age_s))"
[ "$(q .hub.holder)" = box-hub ] && ok || bad "L1: the holder is carried"
[ "$(calls)" = 0 ] && ok || bad "L1: no lease alert, got: $(cat "$T/LANEALERT.log" 2>/dev/null)"

lease "$(iso_at $((BASE + 430)))"; run $((BASE + 400))
[ "$(q .hub.lease_alert)" = null ] && ok || bad "L2: a 30 s lead is clock skew (got: $(q .hub.lease_alert))"
[ "$(q .hub.lease_age_s)" = 0 ] && ok || bad "L2: a skewed stamp has age 0 (got: $(q .hub.lease_age_s))"
[ "$(calls)" = 0 ] && ok || bad "L2: no lease alert"

lease "$(iso_at $((BASE + 4000)))"; run $((BASE + 400))
[ "$(q .hub.lease_alert)" = "lease age unknown (holder box-hub)" ] && ok || bad "L3: a stamp 1 h ahead is unknown (got: $(q .hub.lease_alert))"
[ "$(calls)" = 1 ] && ok || bad "L3: one alert, got $(calls)"
rm -f "$T/flags/"*

lease not-a-date; run $((BASE + 400))
[ "$(q .hub.lease_alert)" = "lease age unknown (holder box-hub)" ] && ok || bad "L4: an unparseable stamp is unknown (got: $(q .hub.lease_alert))"
[ "$(q .hub.lease_age_s)" = -1 ] && ok || bad "L4: the sentinel stays -1 (got: $(q .hub.lease_age_s))"
rm -f "$T/flags/"*

lease "$(iso_at $((BASE - 700)))"; run "$BASE"
[ "$(q .hub.lease_alert)" = "lease stale (age 700s, holder box-hub)" ] && ok || bad "L5: 700 s old is stale (got: $(q .hub.lease_alert))"
rm -f "$T/flags/"*

lease "$(iso_at $((BASE + 430)))"; run $((BASE + 400)) HUB_LEASE_SKEW_S=0
[ "$(q .hub.lease_alert)" = "lease age unknown (holder box-hub)" ] && ok || bad "L6: skew 0 takes no lead (got: $(q .hub.lease_alert))"
rm -f "$T/flags/"*
lease "$(iso_at $((BASE + 430)))"; run $((BASE + 400)) HUB_LEASE_SKEW_S=soon
[ "$(q .hub.lease_alert)" = null ] && ok || bad "L7: a bad knob value is the default (got: $(q .hub.lease_alert))"

echo "fleet-lease-renewed.bh-11869-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
