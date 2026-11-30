#!/bin/bash
# tests/lane-starts.bh-10421-test.sh — BH-10421: every lane start is recorded
# as event-started or timer-started, and a daily report counts them.
#
# WRITER (A-G). A fake lane runs the REAL lane_gate_or_exit
# (bin/lib/lane-gate.sh), which calls ls_record (bin/lib/lane-starts.sh) on
# its `ran` branch. A lane with a catalog/lane-wakes.d file also runs the REAL
# lwg_take (bin/lib/lane-wake-gate.sh), so the missed value comes from the
# verdict the gate really computed. bin/jobs-client.sh is a stub: _jobs_req
# appends every request to $FXT/req.log and every POST /api/lane-starts body
# to $FXT/starts.log, and answers the lane-wake take from $FXT/take.json.
#   A  a cron-claimed run-triage project-3 start posts one timer body
#   B  WAKE_LAUNCH=1 with LANE_GATE_RUN=wake-loop/- posts source event;
#      WAKE_LAUNCH=1 with no outer run (pool-wake-poll) posts event too
#   C  a helper call (outer merge-conductor/-, WAKE_LAUNCH=1 inherited) and a
#      hand run (no claim, no WAKE_LAUNCH) and WAKE_LAUNCH=true post nothing
#   D  a lane not in LANE_STARTS_LANES and with no lane-wakes.d file posts nothing
#   E  missed: verdict `run webhook=<id>` -> 1, `run wake=<id>` -> 0,
#      a lane with no lane-wakes.d -> null
#   F  LANE_STARTS_LANES=none posts nothing, even for a lane-wakes.d lane
#   G  a paused lane posts nothing
# REPORT (H-I). The REAL bin/lane-starts-report.sh over the same stub.
#   H  a fixed report gives event_share=75% missed=1 and event_share=0% missed=n/a
#   I  an unreachable worker gives one `report unreachable` line and rc 0
# M1-M3 at the end are the D1 self-check on mutated copies of the writer.
#
# Zero network calls. The clock is pinned (LANE_GATE_NOW, LANE_STARTS_REPORT_NOW).
# Run: HARNESS_TEST_SANDBOX=1 bash tests/lane-starts.bh-10421-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
. "$(dirname "$0")/lib/rendered.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
command -v jq >/dev/null 2>&1 || { echo "lane-starts: SKIPPED — jq missing"; exit 0; }

WRITER="$DIR/bin/lib/lane-starts.sh"
GATE="$DIR/bin/lib/lane-gate.sh"
REPORT="$DIR/bin/lane-starts-report.sh"
for f in "$WRITER" "$GATE" "$REPORT" "$DIR/catalog/lanes.d/lane-starts-report.json" \
         "$DIR/catalog/lanes.d/_lib.lane-starts.json" \
         "$DIR/catalog/lanes.d/_lib.lane-starts.knobs.d/LANE_STARTS_LANES.json"; do
  [ -f "$f" ] && ok || bad "missing $f"
done

# 2026-11-09T11:05:00Z — minute 5, so the gate adds no quarter-hour start offset.
NOW=1794222300
H="$T/h"; FXT="$T/fxt"
export FXT
REG=$(rendered_registry) || { echo "FAIL: cannot render the lane registry"; exit 1; }

fresh() {
  scratch_rm "$H"; scratch_rm "$FXT"
  mkdir -p "$H/bin/lib" "$H/catalog/lane-wakes.d" "$H/flags" "$H/state" "$H/logs" "$FXT"
  for s in bin/lib/lane-gate.sh bin/lib/lane-wake-gate.sh bin/lib/lane-starts.sh bin/lane-starts-report.sh; do
    [ -f "$DIR/$s" ] || continue
    scratch_install_closure "$s" "$H" >/dev/null || { echo "FAIL: scratch_install_closure $s"; exit 1; }
  done
  [ -n "${WRITER_SRC:-}" ] && cp "$WRITER_SRC" "$H/bin/lib/lane-starts.sh"  # scratch-closure-allow: lays the M* mutant of the writer over the copy scratch_install_closure made
  cp "$REG" "$H/catalog/lanes.json"
  cp "$DIR/catalog/lane-wakes.d/run-triage.json" "$H/catalog/lane-wakes.d/"
  cat > "$H/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$1/$2" in
  project-3/repo) echo example-org/project-3-fixture ;;
  *) exit 1 ;;
esac
SH
  # The jobs client stub: the real client's function names and contracts.
  cat > "$H/bin/jobs-client.sh" <<'SH'
flag_sync()   { return 2; }
flag_active() { [ -f "$HARNESS/flags/$1" ]; }
_jobs_req() {
  local m="$1" p="$2" b="${3:-}"
  printf '%s %s %s\n' "$m" "$p" "$b" >> "$FXT/req.log"
  case "$m $p" in
    "GET /api/settings") if [ -f "$FXT/settings.json" ]; then cat "$FXT/settings.json"; else echo '{"settings":[]}'; fi ;;
    "POST /api/lane-wakes/take") cat "$FXT/take.json" ;;
    "POST /api/lane-starts") printf '%s\n' "$b" >> "$FXT/starts.log"; echo '{"ok":true}' ;;
    "GET /api/lane-starts/report"*) [ -f "$FXT/report.json" ] || return 7; cat "$FXT/report.json" ;;
    *) echo '{}' ;;
  esac
}
SH
  cat > "$H/bin/fake-lane.sh" <<'SH'
#!/bin/bash
set -uo pipefail
. "$HARNESS/bin/jobs-client.sh"
. "$HARNESS/bin/lib/lane-gate.sh"
lane_gate_or_exit "$LANE_ID" "${LANE_PROJECT:-}"
echo WORKED
echo "LS_LAST=${LS_LAST:-}"
SH
  chmod +x "$H/bin/"*.sh
  echo '{"taken":[],"webhook_max_id":null}' > "$FXT/take.json"
}

# lane <env...> — one start of the fake lane. Prints its stdout.
lane() {
  env -u LANE_GATE_RUN -u WAKE_LAUNCH -u LANE_SINGLE_RUN -u LWG_VERDICT -u LANE_STARTS_LANES \
    HARNESS="$H" LANE_GATE_NOW="$NOW" JOBS_BOX=box-fixture LANE_ID=run-triage LANE_PROJECT=project-3 "$@" \
    "$H/bin/fake-lane.sh" 2>/dev/null
}
# posted — wait up to 5 s for the detached post, then print starts.log.
posted() {
  local i
  for i in $(seq 1 50); do [ -s "$FXT/starts.log" ] && break; sleep 0.1; done
  cat "$FXT/starts.log" 2>/dev/null
}
# nothing_posted <case> <lane stdout> — the writer chose not to post (LS_LAST
# is set before the detach, so it is exact), and no body arrived.
nothing_posted() {
  grep -qx 'WORKED' <<<"$2" || { bad "$1: the lane body did not run: $2"; return; }
  grep -qx 'LS_LAST=' <<<"$2" || { bad "$1: the writer built a body: $2"; return; }
  sleep 0.3
  [ ! -s "$FXT/starts.log" ] && ok || bad "$1: a body was posted: $(cat "$FXT/starts.log")"
}
field() { jq -c ".$2" <<<"$1" 2>/dev/null; }

# ── A: a cron-claimed run-triage project-3 start ────────────────────────────────
fresh; echo '{"taken":[7],"webhook_max_id":30}' > "$FXT/take.json"; echo 30 > "$T/wm"
mkdir -p "$H/state/lane-wake-gate"; echo 30 > "$H/state/lane-wake-gate/run-triage.project-3.after"
out=$(lane LANE_SINGLE_RUN=1)
grep -qx WORKED <<<"$out" && ok || bad "A: the lane did not run: $out"
b=$(posted)
eq "A: one body" "$(grep -c . <<<"$b")" 1
eq "A: lane" "$(field "$b" lane)" '"run-triage"'
eq "A: project" "$(field "$b" project)" '"project-3"'
eq "A: source" "$(field "$b" source)" '"timer"'
eq "A: box" "$(field "$b" box)" '"box-fixture"'
grep -q '^POST /api/lane-starts ' "$FXT/req.log" && ok || bad "A: no POST /api/lane-starts request: $(cat "$FXT/req.log")"

# ── B: event starts ───────────────────────────────────────────────────────────
fresh
lane WAKE_LAUNCH=1 LANE_GATE_RUN=wake-loop/- >/dev/null
b=$(posted)
eq "B: wake-loop launch source" "$(field "$b" source)" '"event"'
eq "B: wake-loop launch missed" "$(field "$b" missed)" 'null'
fresh
lane WAKE_LAUNCH=1 >/dev/null
eq "B: pool-wake-poll launch (no outer run) source" "$(field "$(posted)" source)" '"event"'

# ── C: helper calls and hand runs record nothing ──────────────────────────────
fresh; nothing_posted "C: helper call inside a wake-started lane" "$(lane WAKE_LAUNCH=1 LANE_GATE_RUN=merge-conductor/-)"
fresh; nothing_posted "C: hand run (no claim, no WAKE_LAUNCH)" "$(lane LANE_SINGLE_RUN=0)"
fresh; nothing_posted "C: WAKE_LAUNCH=true is not 1" "$(lane WAKE_LAUNCH=true LANE_GATE_RUN=wake-loop/- LANE_SINGLE_RUN=0)"
fresh; nothing_posted "C: WAKE_LAUNCH=0, outer wake-loop" "$(lane WAKE_LAUNCH=0 LANE_GATE_RUN=wake-loop/- LANE_SINGLE_RUN=0)"

# ── D: an unlisted lane ───────────────────────────────────────────────────────
fresh; nothing_posted "D: cache-hit-report is not listed" "$(lane LANE_ID=cache-hit-report LANE_PROJECT= LANE_SINGLE_RUN=1)"
# ...and the knob default does list fly-pool-tick (control for D).
fresh; lane LANE_ID=fly-pool-tick LANE_PROJECT= LANE_SINGLE_RUN=1 >/dev/null
b=$(posted)
eq "D: fly-pool-tick (knob default) lane" "$(field "$b" lane)" '"fly-pool-tick"'
eq "D: a fleet lane's project is -" "$(field "$b" project)" '"-"'

# ── E: missed from the lane-wake gate's verdict ───────────────────────────────
fresh; mkdir -p "$H/state/lane-wake-gate"; echo 30 > "$H/state/lane-wake-gate/run-triage.project-3.after"
echo '{"taken":[],"webhook_max_id":42}' > "$FXT/take.json"
lane LANE_SINGLE_RUN=1 >/dev/null
b=$(posted)
eq "E: run webhook=42 -> missed 1" "$(field "$b" missed)" 1
grep -q 'lwg run-triage project-3 run webhook=42' "$H/logs/"*.log 2>/dev/null && ok \
  || bad "E: the real lwg_take did not log 'run webhook=42': $(cat "$H/logs/"*.log 2>/dev/null)"
fresh; mkdir -p "$H/state/lane-wake-gate"; echo 30 > "$H/state/lane-wake-gate/run-triage.project-3.after"
echo '{"taken":[9],"webhook_max_id":30}' > "$FXT/take.json"
lane LANE_SINGLE_RUN=1 >/dev/null
eq "E: run wake=9 -> missed 0" "$(field "$(posted)" missed)" 0
fresh; lane LANE_ID=fly-pool-tick LANE_PROJECT= LANE_SINGLE_RUN=1 >/dev/null
eq "E: no lane-wakes.d -> missed null" "$(field "$(posted)" missed)" null
# A stale LWG_VERDICT in the environment is not this tick's verdict.
fresh; lane LANE_ID=fly-pool-tick LANE_PROJECT= LANE_SINGLE_RUN=1 'LWG_VERDICT=run webhook=5' >/dev/null
eq "E: an inherited LWG_VERDICT on a lane with no gate -> null" "$(field "$(posted)" missed)" null

# ── F: the knob turns the writer off ──────────────────────────────────────────
fresh; nothing_posted "F: LANE_STARTS_LANES=none (env)" "$(lane LANE_SINGLE_RUN=1 LANE_STARTS_LANES=none)"
fresh; echo '{"settings":[{"key":"lib.lane-starts.lane_starts_lanes","value":"none","actor":"op"}]}' > "$FXT/settings.json"
nothing_posted "F: settings row lib.lane-starts.lane_starts_lanes=none" "$(lane LANE_SINGLE_RUN=1)"
fresh; echo '{"settings":[{"key":"lib.lane-starts.lane_starts_lanes","value":"cache-hit-report","actor":"op"}]}' > "$FXT/settings.json"
lane LANE_ID=cache-hit-report LANE_PROJECT= LANE_SINGLE_RUN=1 >/dev/null
eq "F: the row lists cache-hit-report -> recorded" "$(field "$(posted)" lane)" '"cache-hit-report"'

# ── G: a paused lane ──────────────────────────────────────────────────────────
fresh; touch "$H/flags/lane-off-run-triage"
out=$(lane LANE_SINGLE_RUN=1)
[ -z "$out" ] && ok || bad "G: a paused lane ran: $out"
sleep 0.3
[ ! -s "$FXT/starts.log" ] && ok || bad "G: a paused lane posted: $(cat "$FXT/starts.log")"

# ── H-I: the report lane ──────────────────────────────────────────────────────
# The route's shape (worker/jobs/src/routes/lane-starts.js GET /api/lane-starts/report).
REPORT_JSON='{"day":"2026-11-08","project":null,"lanes":[
 {"project":"project-3","lane":"run-triage","starts":4,"event":3,"timer":1,"event_share":0.75,"missed":1},
 {"project":"project-3","lane":"fly-pool-tick","starts":2,"event":0,"timer":2,"event_share":0,"missed":null},
 {"project":"-","lane":"merge-conductor","starts":5,"event":1,"timer":4,"event_share":0.2,"missed":0}],
 "totals":{"starts":11,"event":4,"timer":7,"event_share":0.3636,"missed":1},"truncated":false,"as_of":"2026-11-09T05:40:00Z"}'
report() {
  env -u LANE_GATE_RUN -u WAKE_LAUNCH HARNESS="$H" HARNESS_TEST_SANDBOX=1 LANE_GATE_NOW="$NOW" LANE_STARTS_REPORT_NOW="$NOW" \
    LANE_SINGLE_RUN=0 "$H/bin/lane-starts-report.sh" >/dev/null 2>&1
}
RLOG="$H/logs/lane-starts-report.log"
fresh; printf '%s' "$REPORT_JSON" > "$FXT/report.json"
report; rc=$?
eq "H: rc" "$rc" 0
grep -q '^GET /api/lane-starts/report?day=2026-11-08' "$FXT/req.log" && ok \
  || bad "H: the report read is not yesterday's day: $(grep report "$FXT/req.log" 2>/dev/null)"
grep -q '2026-11-08 project-3 run-triage starts=4 event=3 timer=1 event_share=75% missed=1$' "$RLOG" 2>/dev/null && ok \
  || bad "H: run-triage line: $(cat "$RLOG" 2>/dev/null)"
grep -q '2026-11-08 project-3 fly-pool-tick starts=2 event=0 timer=2 event_share=0% missed=n/a$' "$RLOG" 2>/dev/null && ok \
  || bad "H: fly-pool-tick line: $(cat "$RLOG" 2>/dev/null)"
grep -q '2026-11-08 project-3 TOTAL starts=6 event=3 timer=3 event_share=50% missed=1$' "$RLOG" 2>/dev/null && ok \
  || bad "H: project-3 total line: $(cat "$RLOG" 2>/dev/null)"
grep -q '2026-11-08 - TOTAL starts=5 event=1 timer=4 event_share=20% missed=0$' "$RLOG" 2>/dev/null && ok \
  || bad "H: fleet-lane total line: $(cat "$RLOG" 2>/dev/null)"
! grep -q truncated "$RLOG" 2>/dev/null && ok || bad "H: a truncated line on an untruncated report"
fresh; printf '%s' "$REPORT_JSON" | jq -c '.truncated = true' > "$FXT/report.json"
report
grep -q 'truncated at 3 rows (lane_starts.report_rows_max)' "$RLOG" 2>/dev/null && ok \
  || bad "H: no truncated line: $(cat "$RLOG" 2>/dev/null)"
fresh; rm -f "$FXT/report.json"
report; rc=$?
eq "I: rc on an unreachable worker" "$rc" 0
eq "I: one unreachable line" "$(grep -c 'report unreachable' "$RLOG" 2>/dev/null)" 1
! grep -q 'starts=' "$RLOG" 2>/dev/null && ok || bad "I: a count line on an unreachable report"
[ ! -e "$H/logs/ALERTS.log" ] && ok || bad "I: the report lane wrote ALERTS.log"

# ── M: the D1 self-check (mutated copies of the writer) ───────────────────────
if [ -f "$WRITER" ]; then
  mut() { # mut <name> <sed expr> <case fn>
    local m="$T/mut-$1.sh"
    sed -e "$2" "$WRITER" > "$m"
    if cmp -s "$m" "$WRITER"; then bad "$1: the sed changed nothing"; return; fi
    local f0=$FAIL
    WRITER_SRC="$m" "$3" >/dev/null 2>&1
    if [ "$FAIL" -gt "$f0" ]; then FAIL=$f0; ok; else bad "$1: the case stayed GREEN on the mutant"; fi
  }
  case_timer() { fresh; lane LANE_SINGLE_RUN=1 >/dev/null; eq x "$(field "$(posted)" source)" '"timer"'; }
  case_helper() { fresh; nothing_posted x "$(lane WAKE_LAUNCH=1 LANE_GATE_RUN=merge-conductor/-)"; }
  case_missed() { fresh; mkdir -p "$H/state/lane-wake-gate"; echo 30 > "$H/state/lane-wake-gate/run-triage.project-3.after"
    echo '{"taken":[],"webhook_max_id":42}' > "$FXT/take.json"; lane LANE_SINGLE_RUN=1 >/dev/null; eq x "$(field "$(posted)" missed)" 1; }
  mut M1-timer-is-event 's/src=timer/src=event/' case_timer
  mut M2-any-outer-is-event "s#''|wake-loop/\\*) src=event#*) src=event#" case_helper
  mut M3-missed-always-0 's/missed=1/missed=0/' case_missed
fi

# ── W: the worker half (routes, retention rule, board receiver) ───────────────
# Named by path so the orphan ratchet and the impact map see them; the node
# suites prove them (they also run in tests/jobs-worker-test.sh).
for f in "$DIR/worker/jobs/src/routes/lane-starts.js" \
         "$DIR/worker/jobs/src/routes/retention.d/bh-10421-lane-starts.js" \
         "$DIR/worker/jobs/src/routes/board-webhooks.js" \
         "$DIR/worker/jobs/schema.d/202611292141-bh-10421-lane-starts.sql"; do
  [ -f "$f" ] && ok || bad "missing $f"
done
if command -v node >/dev/null 2>&1 && node -e 'require("node:sqlite")' >/dev/null 2>&1 \
   && [ "${WORKER_JOBS_CI_JOB:-}" != 1 ]; then
  if bash "$DIR/bin/compose-test-catalogs.sh" >/dev/null 2>&1 \
     && out=$(cd "$DIR/worker/jobs" && node --test test/lane-starts.bh-10421.test.js test/board-webhook.bh-10421.test.js 2>&1); then ok
  else bad "W: the worker node suites failed: $(tail -30 <<<"${out:-compose-test-catalogs failed}")"; fi
fi

echo "lane-starts (BH-10421): $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
