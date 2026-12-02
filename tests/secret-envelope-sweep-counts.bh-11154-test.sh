#!/bin/bash
# tests/secret-envelope-sweep-counts.bh-11154-test.sh — BH-11154: the hourly hub
# lane bin/secret-envelope-sweep.sh logs what is in the two envelope tables, so
# "0 swept" reads as "nothing to sweep" or as "cannot sweep", and an unbound
# archive no longer keeps old events with no end. The REAL lane against the REAL
# jobs worker over HTTP (tests/lib/envelope-worker.bh-7965.mjs), no archive bound,
# the BH-11154 seed row secret_envelope_events_unarchived_delete = 1. Every row
# is seeded relative to the worker's own SQLite clock, so the test reads no
# wall clock.
#   C1 empty tables, dry run: table_*=0, old_events_left=0, oldest_*_days=-
#   C2 one envelope with consumed 102 d, apply_failed 101 d and applied 100 d
#      (its newest), one event 1 d old, one envelope 2 d old, dry run: the line
#      counts them and deletes nothing
#   C3 a real run: events=2 archive=not-bound, the two non-newest old events
#      are gone, the newest 100 d event stays (the account state reads it), the
#      line has the counts after the delete: old_events_left=1,
#      oldest_event_days=100
#   C4 the line keeps its fields in order
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/secret-envelope-sweep-counts.bh-11154-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/envelope-suite.bh-7965.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  || { echo "SKIP: node, jq or curl missing"; exit 0; }
es_init || { echo "setup failed"; exit 1; }
trap 'es_stop' EXIT
es_srv c1; src=$?
if [ "$src" = 3 ]; then echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; fi
[ -n "${PORT:-}" ] || { echo "setup: worker did not start: $(cat "$T/c1.err")"; exit 1; }
run() { "$H/bin/secret-envelope-sweep.sh" > "$T/run.out" 2>&1; RC=$?; }
last() { tail -1 "$H/logs/secret-envelope-sweep.log"; }
lf() { last | tr ' ' '\n' | sed -n "s/^$1=//p" | head -1; }
n_old() { es_get "SELECT COUNT(*) AS n FROM secret_envelope_events WHERE envelope_id LIKE 'old-fixture-%' AND event IN ('consumed','apply_failed')" | jq -r '.[0].n'; }
n_newest() { es_get "SELECT COUNT(*) AS n FROM secret_envelope_events WHERE envelope_id = 'old-fixture-1' AND event = 'applied'" | jq -r '.[0].n'; }

echo "C1: empty tables"
SECRET_ENVELOPE_SWEEP_DRY_RUN=1 run
[ "$RC" = 0 ] && ok "C1 exit 0" || bad "C1 rc=$RC $(cat "$T/run.out")"
[ "$(lf table_envelopes) $(lf table_events) $(lf old_events_left) $(lf oldest_envelope_days) $(lf oldest_event_days)" = "0 0 0 - -" ] \
  && ok "C1 empty: table_*=0 old_events_left=0 oldest_*_days=-" || bad "C1 line: $(last)"

echo "C2: a dry run over old rows"
es_sql "INSERT INTO secret_envelope_events (envelope_id, scope, event, detail, at) VALUES
  ('old-fixture-1','ai-account:a','consumed',NULL,strftime('%Y-%m-%dT%H:%M:%SZ','now','-102 days')),
  ('old-fixture-1','ai-account:a','apply_failed',NULL,strftime('%Y-%m-%dT%H:%M:%SZ','now','-101 days')),
  ('old-fixture-1','ai-account:a','applied',NULL,strftime('%Y-%m-%dT%H:%M:%SZ','now','-100 days','-1 hours')),
  ('new-fixture-1','ai-account:a','stored',NULL,strftime('%Y-%m-%dT%H:%M:%SZ','now','-1 days','-1 hours'));
INSERT INTO secret_envelopes (id, scope, ciphertext, created_at, expires_at) VALUES
  ('live-fixture-1','ai-account:a','Zml4dHVyZQ==',strftime('%Y-%m-%dT%H:%M:%SZ','now','-2 days','-1 hours'),strftime('%Y-%m-%dT%H:%M:%SZ','now','+1 days'));"
SECRET_ENVELOPE_SWEEP_DRY_RUN=1 run
[ "$RC" = 0 ] && ok "C2 exit 0" || bad "C2 rc=$RC"
# 4 seeded + C1's sweep event. The dry path counts every event past retention.
[ "$(lf events) $(lf archive) $(lf table_events) $(lf old_events_left) $(lf oldest_event_days) $(lf table_envelopes) $(lf oldest_envelope_days)" = "3 dry 5 3 102 1 2" ] \
  && ok "C2 events=3 archive=dry table_events=5 old_events_left=3 oldest_event_days=102 table_envelopes=1 oldest_envelope_days=2" || bad "C2 line: $(last)"
[ "$(n_old)" = 2 ] && ok "C2 a dry run deletes nothing" || bad "C2 old events left: $(n_old)"

echo "C3: a real run, no archive bound"
SECRET_ENVELOPE_SWEEP_DRY_RUN=0 run
[ "$RC" = 0 ] && ok "C3 exit 0" || bad "C3 rc=$RC $(cat "$T/run.out")"
[ "$(lf dry_run) $(lf events) $(lf archive)" = "false 2 not-bound" ] && ok "C3 events=2 archive=not-bound" || bad "C3 line: $(last)"
[ "$(n_old)" = 0 ] && ok "C3 the two non-newest old events are gone" || bad "C3 old events left: $(n_old)"
[ "$(n_newest)" = 1 ] && ok "C3 the newest 100 d event of the envelope stays" || bad "C3 newest gone"
# Left: the applied 100 d event, new-fixture-1 and the C1 and C2 sweep events.
[ "$(lf table_events) $(lf old_events_left) $(lf oldest_event_days)" = "4 1 100" ] \
  && ok "C3 table_events=4 old_events_left=1 oldest_event_days=100 after the delete" || bad "C3 line: $(last)"
na=$(grep -c 'archive copy failed' "$H/logs/ALERTS.log" 2>/dev/null)
[ "${na:-0}" = 0 ] && ok "C3 no archive alert" || bad "C3 alert: $(cat "$H/logs/ALERTS.log")"

echo "C4: the field order"
last | grep -qE '^[0-9T:-]+Z sweep dry_run=(true|false) envelopes=[0-9]+ events=[0-9]+ archive=[a-z-]+ more=(true|false) table_envelopes=[0-9]+ table_events=[0-9]+ old_events_left=([0-9]+|-) oldest_envelope_days=([0-9]+|-) oldest_event_days=([0-9]+|-)$' \
  && ok "C4 the line has every field, in order" || bad "C4 line: $(last)"

echo "secret-envelope-sweep-counts.bh-11154: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
