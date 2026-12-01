#!/bin/bash
# tests/harness-ctl-off-reason.bh-10594-test.sh — BH-10594 (BH-10211.3).
#
# What is proved here, against the real bin/harness-ctl.sh with a recorder in
# place of bin/jobs-client.sh (no network, every write lands in $OPS):
#   1. `off <lane>` with no reason is refused and writes nothing;
#   2. `off <lane> ""` is refused and writes nothing;
#   3. `off <lane> "   "` and `off <lane> $'\t'` are refused and write nothing:
#      a reason of only white space is no reason (scope 4: the reason is
#      required, and `[ -n "$reason" ]` passed "   ");
#   4. `off <lane> "fixture reason"` and `"  cost spike  "` are accepted and
#      write one flag_set line each;
#   5. `status` prints one `ignored:` line per sighting the worker left out
#      because its box is not a fleet box, and no "FLEET STOP as a FILE" line
#      when no kept sighting is an all-off (scope 5, the display defect).
# Run from anywhere: tests/harness-ctl-off-reason.bh-10594-test.sh (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$(dirname "$0")/lib/rendered.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

mkdir -p "$T/h/bin" "$T/h/catalog" "$T/h/flags" "$T/h/env" "$T/h/logs" "$T/h/state"
# The recorder goes in FIRST: scratch_install_closure skips a path that exists.
cat > "$T/h/bin/jobs-client.sh" <<'SH'
JOBS_BOX=bw-fixture-ctl
flag_set()    { echo "flag_set $1 $2 $3" >> "$OPS"; }
setting_set() { echo "setting_set $1 $2" >> "$OPS"; }
_jobs_req()   { echo "req $1 $2 ${3:-}" >> "$OPS"
  case "$1 $2" in "GET /api/lanes/status"*) printf '%s' "${STATUS_JSON:-{\}}"; return 0 ;; esac
  printf '{"flag":{"updated_at":"2026-11-28T00:00:00Z","reason":"r"}}'; }
SH
scratch_install_closure bin/harness-ctl.sh "$T/h" >/dev/null || { echo "FAIL: cannot install harness-ctl closure"; exit 1; }
cp "$(rendered_registry)" "$T/h/catalog/lanes.json"

# A hub-scope lane: `off` takes exactly one argument after the id.
LANE=$(jq -r '[.lanes[] | select(.scope == "hub")][0].id' "$T/h/catalog/lanes.json")
[ -n "$LANE" ] && [ "$LANE" != null ] || { echo "FAIL: no hub lane in the registry"; exit 1; }

ctl() { env HARNESS="$T/h" OPS="$T/ops" LANE_REGISTRY="$T/h/catalog/lanes.json" STATUS_JSON="${STATUS_JSON:-}" \
  bash "$T/h/bin/harness-ctl.sh" "$@" 2>&1; }

# refused <label> <args...> — rc 2 and the recorder stays empty.
refused() {
  local label="$1" out rc; shift
  : > "$T/ops"
  out=$(ctl off "$LANE" "$@"); rc=$?
  if [ "$rc" -eq 2 ]; then ok; else bad "$label: rc=$rc, want 2 ($out)"; fi
  if [ -s "$T/ops" ]; then bad "$label: wrote something: $(cat "$T/ops")"; else ok; fi
  case "$out" in *reason*|*usage*) ok ;; *) bad "$label: message names neither the reason nor the usage: $out" ;; esac
}

# 1-3
refused "no reason"
refused "empty reason" ""
refused "spaces reason" "   "
refused "tab reason" $'\t'
refused "newline reason" $'\n '

# 4
: > "$T/ops"
out=$(ctl off "$LANE" "fixture reason"); rc=$?
[ "$rc" -eq 0 ] && ok || bad "a real reason refused: rc=$rc ($out)"
[ "$(grep -c "^flag_set lane-off-$LANE on fixture reason\$" "$T/ops")" -eq 1 ] && ok \
  || bad "want one flag_set line, got: $(cat "$T/ops")"
: > "$T/ops"
out=$(ctl off "$LANE" "  cost spike  "); rc=$?
[ "$rc" -eq 0 ] && ok || bad "a reason with spaces around text refused: rc=$rc ($out)"
[ "$(grep -c "^flag_set lane-off-$LANE on " "$T/ops")" -eq 1 ] && ok || bad "spaced reason: no flag_set line"

# 5 — the shape GET /api/lanes/status answers (worker test A1).
STATUS_JSON='{"all_off":false,"all_off_flag_boxes":[],"ignored_flag_sightings":[{"name":"all-off","box":"bw-fixture-old"}],"lanes":[]}'
out=$(STATUS_JSON="$STATUS_JSON" ctl status); rc=$?
[ "$rc" -eq 0 ] && ok || bad "status rc=$rc ($out)"
if grep -qF 'ignored: flags/all-off on bw-fixture-old (not a fleet box in the registry)' <<<"$out"; then ok
else bad "status has no ignored line: $out"; fi
if grep -qF 'FLEET STOP as a FILE' <<<"$out"; then bad "status prints a FLEET STOP line for an ignored file: $out"; else ok; fi

# A kept all-off still prints its FLEET STOP line and no ignored line.
STATUS_JSON='{"all_off":false,"all_off_flag_boxes":["hub-fixture"],"ignored_flag_sightings":[],"lanes":[]}'
out=$(STATUS_JSON="$STATUS_JSON" ctl status)
if grep -qF 'FLEET STOP as a FILE on hub-fixture' <<<"$out"; then ok; else bad "a kept all-off is not shown: $out"; fi
if grep -qF 'ignored:' <<<"$out"; then bad "ignored line with nothing ignored: $out"; else ok; fi

# An older worker that sends no ignored_flag_sightings field: status still runs.
STATUS_JSON='{"all_off":false,"all_off_flag_boxes":[],"lanes":[]}'
out=$(STATUS_JSON="$STATUS_JSON" ctl status); rc=$?
[ "$rc" -eq 0 ] && ok || bad "status without the field: rc=$rc ($out)"
if grep -qF 'lane ' <<<"$out"; then ok; else bad "status without the field printed no table: $out"; fi

echo "harness-ctl-off-reason: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
