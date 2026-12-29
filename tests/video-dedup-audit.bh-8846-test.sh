#!/bin/bash
# tests/video-dedup-audit.bh-8846-test.sh — bin/video-dedup-audit.sh (BH-8846),
# the nightly alert on Deepgram requests per distinct (media key, step).
#   D2  ratio 3 and 1.21 alert once, with the day and the worst unit; 1.2, 1 and
#       a day with no request resolve the id and alert nothing
#   D3  a failed read and a bad body: no alert, no resolve, status=unreadable,
#       rc 0; the off switch: no read
#   D4  no env and no row: the limit is 1.2; a settings row of 2 is used; a value
#       that is not a number uses 1.2 and the log says so
#   D5  a change to a lib that worker/jobs/test/video-dedup.bh-8846.test.js runs
#       (the writer of the cost note) starts the worker job; a near miss does not
# The jobs worker is a stub _jobs_req and bin/lane-alert.sh a stub: 0 network.
# hub-load: stubs bin/jobs-client.sh and bin/lane-alert.sh in the scratch tree; it tests bin/video-dedup-audit.sh, no hub logic
# Run: HARNESS_TEST_SANDBOX=1 bash tests/video-dedup-audit.bh-8846-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
has() { if grep -qF -- "$3" <<<"$2"; then ok; else bad "$1: '$3' not in: $2"; fi; }
H="$T/h"; mkdir -p "$H/bin/lib" "$H/flags" "$H/logs" "$H/state" "$H/catalog"
cat > "$H/bin/jobs-client.sh" <<'STUB'
_jobs_req() {
  case "$1 $2" in
    "GET /api/metrics/video-dedup") echo "$1 $2" >> "$READS"; [ "${READ_FAIL:-0}" = 1 ] && return 1; cat "$BODY" ;;
    "GET /api/settings"*) printf '{"settings":[%s]}' "${ROWS:-}" ;;
    *) return 1 ;;
  esac
}
STUB
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$ALERTS"\n' > "$H/bin/lane-alert.sh"
chmod +x "$H/bin/lane-alert.sh"
scratch_install_closure bin/video-dedup-audit.sh "$H" >/dev/null || bad "install closure"
"$DIR/bin/lanes-build.sh" --root "$DIR" > "$H/catalog/lanes.json" 2>/dev/null || cp "$DIR/catalog/lanes.json" "$H/catalog/lanes.json" 2>/dev/null
LOG="$H/logs/video-dedup-audit.log"
export READS="$T/reads" ALERTS="$T/alerts" BODY="$T/body.json"
body() { # body <requests> <distinct> <ratio> <worst n>
  jq -nc --argjson r "$1" --argjson d "$2" --argjson x "$3" --argjson n "$4" \
    '{day: "2099-03-10", requests: $r, distinct: $d, ratio: $x, repeated: 1, worst: (if $d == 0 then null else {unit: "media=loom:abc step=0", requests: $n} end)}' > "$BODY"
}
run() { : > "$READS"; : > "$ALERTS"; rm -f "$LOG"; scratch_rm "$H/state"; mkdir -p "$H/state"
  env -u VIDEO_DEDUP_RATIO_MAX HARNESS="$H" HARNESS_TEST_SANDBOX=1 "$@" bash "$H/bin/video-dedup-audit.sh" > "$T/out" 2>&1; RC=$?; }
n() { grep -c -- "$1" "$ALERTS"; }

# ── D2, and D4 with nothing set ─────────────────────────────────────────────
body 3 1 3 3; run
eq "D2 ratio 3 rc" "$RC" 0
eq "D2 ratio 3: one alert, no resolve" "$(n --severity) $(n --resolve)" "1 0"
eq "D2 the alert" "$(cat "$ALERTS")" "--severity warn --id video-dedup-ratio video-dedup-audit 2099-03-10: 3 Deepgram requests for 1 distinct (media key, step), ratio 3, limit 1.2; worst media=loom:abc step=0 x3"
has "D2 the log line" "$(cat "$LOG")" "status=ok day=2099-03-10 requests=3 distinct=1 ratio=3 repeated=1 over=1 limit=1.2"
body 121 100 1.21 4; run; eq "D2 1.21 alerts" "$(n --severity)" 1
for c in "6 5 1.2 2" "3 3 1 1" "0 0 null 0"; do
  # shellcheck disable=SC2086
  body $c; run
  eq "D2 [$c]: no alert, one resolve" "$(n --severity) $(n '--resolve --id video-dedup-ratio')" "0 1"
  eq "D2 [$c]: one log line" "$(grep -c 'status=ok day=2099-03-10' "$LOG")" 1
done
has "D2 no request is not ratio 0" "$(cat "$LOG")" "requests=0 distinct=0 ratio=none"

# ── D3 ──────────────────────────────────────────────────────────────────────
body 3 1 3 3; run READ_FAIL=1
eq "D3 failed read" "$RC $(grep -c . "$ALERTS") $(grep -c 'status=unreadable why=read-failed' "$LOG")" "0 0 1"
for b in '{"error":"x"}' 'not json' '{"day":"2099-03-10","requests":3,"distinct":1,"ratio":"3"}'; do
  printf '%s' "$b" > "$BODY"; run
  eq "D3 bad body $b" "$RC $(grep -c . "$ALERTS") $(grep -c 'status=unreadable why=bad-body' "$LOG")" "0 0 1"
done
body 3 1 3 3; touch "$H/flags/lane-off-video-dedup-audit"; run
eq "D3 switched off: no read, no alert" "$RC $(grep -c . "$READS") $(grep -c . "$ALERTS")" "0 0 0"
rm -f "$H/flags/lane-off-video-dedup-audit"

# ── D4 ──────────────────────────────────────────────────────────────────────
body 3 2 1.5 2
run; eq "D4 fallback 1.2" "$(n --severity)" 1
run ROWS='{"key":"lane.video-dedup-audit.video_dedup_ratio_max","value":"2"}'
eq "D4 a settings row of 2" "$(n --severity) $(grep -c 'limit=2$' "$LOG")" "0 1"
run VIDEO_DEDUP_RATIO_MAX=high
eq "D4 not a number" "$(n --severity) $(grep -c 'VIDEO_DEDUP_RATIO_MAX=high is not a number, using 1.2' "$LOG")" "1 1"

# ── D5: the worker job runs when the writer of the note changes ─────────────
# The committed rules, not the box's: neither override may reach the matcher.
unset CI_BATCH_ESCALATE_TSV CI_FULL_TRIGGERS
( . "$DIR/bin/lib/ci-batch-escalate.sh" && cbe_rules "$DIR" ) > "$T/rules.tsv" || bad "D5 cannot compose the rules"
aff() { ( . "$DIR/bin/lib/ci-batch-escalate.sh" || exit 9; CI_BATCH_ESCALATE_TSV="$T/rules.tsv" cbe_affects worker "$1" ); }
for f in video-context video-sources video-frames cost-row video-ledger; do
  [ -f "$DIR/bin/lib/$f.sh" ] || bad "D5 bin/lib/$f.sh does not exist"
  aff "bin/lib/$f.sh"; eq "D5 bin/lib/$f.sh starts the worker job" "$?" 0
done
aff bin/lib/video-sources.sh.bak; eq "D5 a near miss does not" "$?" 1

echo "video-dedup-audit.bh-8846: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
