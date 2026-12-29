#!/bin/bash
# tests/staff-mr-red-judge.bh-9532-test.sh — BH-9543 (BH-9532.4, C5 of #9532):
# Mr Red's outcome judge, bin/staff/mr-red-judge.sh mrr_judge_tick, driven
# through the production entry point `bin/staff/mr-red.sh tick` over real curl
# against one local server (tests/fixtures/mr-red/judge-world.bh-9532.mjs) that
# hosts the REAL jobs worker on the composed schema. A fixture collector source
# (bin/staff/mr-red-collect.d/45-fixture.sh) prints each case's items. The beat
# and lesson-propose commands are recorders (MRR_BEAT_CMD, MRR_LESSON_CMD). A
# curl wrapper records every URL; a fake gh records every call.
#
#   metric        3 ticks 5 minutes apart, 1 red PR on repo A, a live
#                 main-red on repo B, the hour due on tick 3: one sample,
#                 value 30 (A 15, B 15), the detail names both
#   daily         a previous-day file with 4 slots: one final sample (20)
#                 before today's; a second run posts no second final
#   24h           cleared_at: green 25 h (stamp), 23 h (no), returned (no),
#                 a live freeze on its check (no), a freeze on another check (stamp)
#   return-double a cleared row's fingerprint comes back: returned,
#                 charged 2 x 30; already returned, done, other head: unchanged;
#                 a match on page 2 (judge_page_max 2, 150 cleared rows)
#   spend         50.01 today: 1 beat, 1 judge-spend row done; a second hour:
#                 still 1 beat; 50.00 on the next day: 0 beats; the tick still
#                 records its item; no flag, no alert; a row on lane mr-red adds 0
#   AT6a          a codefix row loosened tests/x.sh, then a main-red item
#                 failing tests/x.sh: charged, lesson launched, 1 launch; a
#                 second tick: still 1 launch
#   loosened-near-miss  loosened:false, x.sh.bak / xy.sh, a row after the
#                 red, a row past the window, a row with a lesson: 0 charges;
#                 the .checks[] form (A5) is the one positive
#   incomplete    a failed source: no sample, red_minutes=unreadable, an unread line
#   exits         main-red 500, actions GET 500, spend 500: each named in the
#                 judge line, the tick summary still prints
#   no-tick       mrr_judge_tick outside a tick: rc 0, no output
#   net-budget    0 non-local URLs, 0 gh calls over the suite
#
# Run from anywhere: tests/staff-mr-red-judge.bh-9532-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
# The jobs worker imports the git-ignored catalogs (BH-6452, BH-6540).
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
SRV="$DIR/tests/fixtures/mr-red/judge-world.bh-9532.mjs"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2' want '$3'"; }
has() { grep -qF -- "$2" <<<"$3" && ok "$1" || bad "$1: no '$2' in: $3"; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  && command -v sha256sum >/dev/null 2>&1 && command -v flock >/dev/null 2>&1 && command -v setsid >/dev/null 2>&1 \
  || { echo "SKIP: node, jq, curl, sha256sum, flock or setsid missing"; exit 0; }
sha() { printf '%s' "$1" | sha256sum | cut -d' ' -f1; }
RA=example-org/a-repo; RB=example-org/b-repo; RC=example-org/c-repo

# --- no-tick: the seam outside a tick does nothing --------------------------------
out=$( (unset H; . "$DIR/bin/staff/mr-red-judge.sh" && mrr_judge_tick); echo "rc=$?")
eq "no-tick: rc 0, no output" "$out" "rc=0"
grep -q '^# owner: BH-9532\.4$' "$DIR/bin/staff/mr-red-judge.sh" && ok "no-tick: owner line kept" || bad "no-tick: owner line"

# --- sources: the worker and console files this slice adds ------------------------
# Each is driven by its node suite (worker/jobs/test/mr-red-judge.bh-9532-4.test.js,
# console-ui/tests/staff-mr-red.bh-9532.test.js); here they must parse.
for f in "$DIR/worker/jobs/src/routes/mr-red-charges.js" "$DIR/worker/jobs/src/routes/retention.d/bh-9532-mr-red.js" \
         "$DIR/console-ui/src/screens/staff/agent-mr-red.js"; do
  node --check "$f" 2>/dev/null && ok "sources: ${f#"$DIR"/} parses" || bad "sources: ${f#"$DIR"/} does not parse"
done
grep -q '^GET /api/mr-red/charges$' "$DIR/worker/jobs/test/route-table.d/bh-9532-4-mr-red-charges.txt" \
  && ok "sources: the route-table fragment lists /charges" || bad "sources: route-table fragment"
grep -q "ix_mr_red_actions_lever_ca" "$DIR/worker/jobs/schema.d/202611111411-bh-9532-4-mr-red-judge.sql" \
  && ok "sources: the index fragment" || bad "sources: index fragment"

# --- the scratch harness ------------------------------------------------------------
H="$T/h"
mkdir -p "$H/logs" "$H/locks" "$H/state" "$H/env" "$H/flags" "$T/bin" "$T/tmp"
for f in "$DIR/bin/jobs-client.sh" "$DIR"/bin/staff/mr-red*.sh "$DIR"/bin/staff/mr-red-collect.d/*.sh "$DIR"/bin/staff/mr-red.d/*.sh; do
  rel=${f#"$DIR"/}
  ( cd "$DIR" && scratch_install_closure "$rel" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $rel"
done
# The drafts source reads GitHub; this suite feeds its items from 45-fixture.sh.
rm -f "$H/bin/staff/mr-red-collect.d/10-drafts.sh"
# TEST-CHANGE (BH-9541): 20-pr-red.sh was a placeholder that read nothing.
# BH-9541 fills it, and it reads GitHub too (its own suite is
# tests/staff-mr-red-fix.bh-9541-test.sh), so it leaves this tree like 10-drafts.
rm -f "$H/bin/staff/mr-red-collect.d/20-pr-red.sh"
cat > "$H/bin/staff/mr-red-collect.d/45-fixture.sh" <<'EOF'
#!/bin/bash
[ -f "${FX_ITEMS:-}" ] && cat "$FX_ITEMS"
exit 0
EOF
chmod +x "$H"/bin/staff/*.sh "$H"/bin/staff/mr-red-collect.d/*.sh 2>/dev/null
[ -x "$H/bin/staff/mr-red.sh" ] || { echo "setup: bin/staff/mr-red.sh not installed"; echo "staff-mr-red-judge.bh-9532: $PASS passed, $((FAIL+1)) failed"; exit 1; }
printf 'cromford example-org/cromford https://board.example /api/board 2 hub\n' > "$H/fleet.conf"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\nexit 0\n' "$T" > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
# The real beat.sh is never run here: MRR_BEAT_CMD is the recorder.
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/real-beat.txt"\nexit 0\n' "$T" > "$H/bin/beat.sh"; chmod +x "$H/bin/beat.sh"
printf '#!/bin/bash\nprintf "%%s\\n" "$1" >> "%s/beats.txt"\nexit 0\n' "$T" > "$T/bin/beat-rec"
printf '#!/bin/bash\necho call >> "%s/lessons.txt"\nexit 0\n' "$T" > "$T/bin/lesson-rec"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$GH_CALLS"\nexit 1\n' > "$T/bin/gh"
REAL_CURL=$(command -v curl)
cat > "$T/bin/curl" <<STUB
#!/bin/bash
for a in "\$@"; do case "\$a" in
  http://127.0.0.1:*) printf '%s\n' "\$a" >> "\$CURL_LOG" ;;
  http://*|https://*) printf '%s\n' "\$a" >> "\$CURL_LOG"; printf '%s\n' "\$a" >> "\$NET_LOG" ;;
esac; done
exec "$REAL_CURL" "\$@"
STUB
chmod +x "$T/bin/gh" "$T/bin/curl" "$T/bin/beat-rec" "$T/bin/lesson-rec"
: > "$T/net.log"; : > "$T/gh-calls.txt"

export HARNESS="$H" FLEET_CONF="$H/fleet.conf" HARNESS_TEST_SANDBOX=1 HARNESS_SECRET=fixture-harness-secret
export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_ALERT=0 BOX_NAME=hub JOBS_BOX=hub
export LANE_GATE_DISABLE=1 GH_ETAG=0 TMPDIR="$T/tmp" PATH="$T/bin:$PATH"
export GH_CALLS="$T/gh-calls.txt" CURL_LOG="$T/curl.log" NET_LOG="$T/net.log" FX_ITEMS="$T/items.jsonl"
export MRR_BEAT_CMD="$T/bin/beat-rec" MRR_LESSON_CMD="$T/bin/lesson-rec"
unset STAFF_ENABLED MRR_TICK MRR_NOW GH_TOKEN HARNESS_REPO

PIDS=()
stop_all() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; }
trap 'stop_all; __scratch_exit_trap' EXIT
: > "$T/w.log"; : > "$T/w.port"
node "$SRV" "$T/w.log" > "$T/w.port" 2> "$T/w.err" &
SPID=$!; PIDS+=("$SPID")
for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$SPID" 2>/dev/null || break; sleep 0.05; done
PORT=$(head -1 "$T/w.port")
if [ -z "$PORT" ]; then
  wait "$SPID"; [ "$?" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
  echo "setup: server did not start: $(cat "$T/w.err")"; exit 1
fi
export JOBS_URL="http://127.0.0.1:$PORT"

jsql() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__sql" --data-binary "$1" >/dev/null; }
jget() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__get" --data-binary "$1"; }
jfail() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__fail" --data-binary "$1" >/dev/null; }
setk() { jsql "INSERT OR REPLACE INTO settings (key,value,note,actor,updated_at) VALUES ('$1','$2','t','test','2026-11-11T00:00:00Z')"; }
NOW0=$(date -u -d 2026-11-11T12:00:00Z +%s)
iso() { date -u -d "@$1" +%FT%TZ; }
SD="$H/state/mr-red"

# item <class> <repo> <target> <fp> <observed-epoch> [jq edit] — one collector line.
item() {
  jq -nc --arg c "$1" --arg r "$2" --arg t "$3" --arg fp "$4" --arg at "$(iso "$5")" --arg h "$(sha "$3$4" | cut -c1-40)" '
    {item: {class: $c, repo: $r, target: $t, head: $h, checks: ["harness-ci"]},
     title: "Fixture red \($t)", source: {kind: "mr-red-fixture", url: "https://github.com/\($r)/pull/1", labels: []},
     observedAt: $at, class: $c, project: "cromford", repo: $r, target: $t, target_kind: "pr",
     head: $h, checks: ["harness-ci"], fingerprint: $fp}' | jq -c "${6:-.}"
}
# addrow <tag> <fp> <lever> <state> <created-epoch> <evidence-json> [<col>=<sql value>...]
addrow() {
  local tag=$1 fp=$2 lv=$3 st=$4 ca; ca=$(iso "$5"); local ev=$6; shift 6
  local cols="" vals="" kv
  for kv in "$@"; do cols="$cols, ${kv%%=*}"; vals="$vals, ${kv#*=}"; done
  jsql "INSERT INTO mr_red_actions (action_key, fingerprint, repo, target, lever, state, evidence_json, created_at, updated_at$cols)
        VALUES ('$(sha "key-$tag")', '$fp', '${REPO_OF:-$RA}', '#$tag', '$lv', '$st', '$ev', '$ca', '$ca'$vals)"
}
rowof() { jget "SELECT state, charged_minutes, returned_at, cleared_at, evidence_json FROM mr_red_actions WHERE action_key='$(sha "key-$1")'"; }
# freeze <repo> <job> <since-epoch> — a live main-red freeze on <repo>.
freeze() {
  local n="main-red-${1//\//-}"
  jsql "INSERT OR REPLACE INTO pause_flags (name, active, actor, reason, updated_at) VALUES ('$n', 1, 'detector', 'red', '2026-11-11T00:00:00Z');
        INSERT OR REPLACE INTO main_red (name, slug, active, workflow, job, since, updated_at) VALUES ('$n', '$1', 1, 'harness-ci', '$2', '$(iso "$3")', '2026-11-11T00:00:00Z')"
}
RESET() {
  jfail ""
  jsql "DELETE FROM mr_red_actions; DELETE FROM staff_findings WHERE agent='mr-red'; DELETE FROM staff_finding_seen WHERE agent='mr-red';
        DELETE FROM staff_metric_samples WHERE agent='mr-red'; DELETE FROM main_red; DELETE FROM pause_flags WHERE name LIKE 'main-red-%';
        DELETE FROM cost_rows; UPDATE staff_agents SET status='active' WHERE name='mr-red'"
  setk staff.mr-red.level observe; setk staff.mr-red.judge_page_max 10
  rm -f "$H"/flags/* "$H/bin/staff/mr-red-collect.d/46-fxfail.sh" 2>/dev/null
  scratch_rm "$SD"
  : > "$H/logs/staff-mr-red.log"; : > "$T/alerts.txt"; : > "$T/beats.txt"; : > "$T/lessons.txt"; : > "$FX_ITEMS"
}
due() { mkdir -p "$SD"; rm -f "$SD/judge-last"; }
notdue() { mkdir -p "$SD"; echo "$((${1:-$NOW0} - 60))" > "$SD/judge-last"; }
tick() { MRR_NOW="${TNOW:-$NOW0}" "$H/bin/staff/mr-red.sh" tick > "$T/run.out" 2>&1; RC=$?; }
jline() { grep ' judge ' "$H/logs/staff-mr-red.log" | tail -1; }
samples() { jget "SELECT value, detail FROM staff_metric_samples WHERE agent='mr-red' ORDER BY id"; }
wait_lessons() { local i; for i in $(seq 1 40); do [ "$(grep -c . "$T/lessons.txt")" -ge "$1" ] && break; sleep 0.05; done; sleep 0.2; }

# --- metric -------------------------------------------------------------------------
RESET
FPA=$(sha fp-metric-a)
item pr-red "$RA" '#11' "$FPA" $((NOW0 - 600)) > "$FX_ITEMS"
freeze "$RB" tests $((NOW0 - 3600))
echo $((NOW0 - 3000)) > "$SD/judge-last" 2>/dev/null || { mkdir -p "$SD"; echo $((NOW0 - 3000)) > "$SD/judge-last"; }
TNOW=$NOW0 tick; TNOW=$((NOW0 + 300)) tick
eq "metric: no sample before the hour" "$(samples | jq length)" 0
TNOW=$((NOW0 + 600)) tick
S=$(samples)
eq "metric: one sample" "$(jq length <<<"$S")" 1
eq "metric: value 30" "$(jq -r '.[0].value' <<<"$S")" 30
has "metric: repo A 15" "$RA=15" "$(jq -r '.[0].detail' <<<"$S")"
has "metric: repo B 15" "$RB=15" "$(jq -r '.[0].detail' <<<"$S")"
has "metric: the day" "day=2026-11-11" "$(jq -r '.[0].detail' <<<"$S")"
has "metric: judge line" "red_minutes=30" "$(jline)"
eq "metric: tick rc 0" "$RC" 0
has "metric: the tick summary still prints" "level=observe items=1" "$(tail -1 "$H/logs/staff-mr-red.log")"
eq "metric: 6 slot lines" "$(grep -c . "$SD/red-minutes/2026-11-11.tsv")" 6
# A near miss: a class outside red_classes is no slot.
RESET; due
item failed-batch "$RA" '#12' "$(sha fp-nm)" $((NOW0 - 600)) > "$FX_ITEMS"
tick
eq "metric: failed-batch is no red slot (value 0)" "$(samples | jq -r '.[0].value')" 0

# --- daily --------------------------------------------------------------------------
RESET; due; mkdir -p "$SD/red-minutes"
for s in 1 2 3 4; do printf '%s\t%s\tpr\t#7\n' "$s" "$RA" >> "$SD/red-minutes/2026-11-10.tsv"; done
printf '4\t%s\tpr\t#7\n' "$RA" >> "$SD/red-minutes/2026-11-10.tsv"
tick
S=$(samples)
eq "daily: two samples" "$(jq length <<<"$S")" 2
has "daily: the final sample first" "day=2026-11-10 final=1" "$(jq -r '.[0].detail' <<<"$S")"
eq "daily: final value 20 (a repeated slot counts once)" "$(jq -r '.[0].value' <<<"$S")" 20
has "daily: then today" "day=2026-11-11" "$(jq -r '.[1].detail' <<<"$S")"
[ -f "$SD/red-minutes/2026-11-10.final" ] && ok "daily: .final marker" || bad "daily: no .final marker"
due; tick
eq "daily: a second run posts no second final" "$(samples | jq '[.[] | select(.detail | test("final=1"))] | length')" 1
mkdir -p "$SD/red-minutes"; : > "$SD/red-minutes/2026-11-01.tsv"
due; tick
[ -f "$SD/red-minutes/2026-11-01.tsv" ] && bad "daily: an old day file kept" || ok "daily: a day file older than 2 days is deleted"

# --- 24h ----------------------------------------------------------------------------
RESET; due
freeze "$RC" ci-tests $((NOW0 - 7200))
G25=$(iso $((NOW0 - 25 * 3600))); G23=$(iso $((NOW0 - 23 * 3600)))
V="verified_red_at='$(iso $((NOW0 - 30 * 3600)))'"
addrow g25 "$(sha g25)" culprit cleared $((NOW0 - 30 * 3600)) '{}' "$V" "verified_green_at='$G25'" "red_check='harness-ci'"
addrow g23 "$(sha g23)" culprit cleared $((NOW0 - 30 * 3600)) '{}' "$V" "verified_green_at='$G25'" "green_since='$G23'" "red_check='harness-ci'"
addrow gret "$(sha gret)" culprit cleared $((NOW0 - 30 * 3600)) '{}' "$V" "verified_green_at='$G25'" "returned_at='$G23'" "red_check='harness-ci'"
REPO_OF=$RC addrow gfrz "$(sha gfrz)" culprit cleared $((NOW0 - 30 * 3600)) '{}' "$V" "verified_green_at='$G25'" "red_check='ci-tests'"
REPO_OF=$RC addrow goth "$(sha goth)" culprit cleared $((NOW0 - 30 * 3600)) '{}' "$V" "verified_green_at='$G25'" "red_check='lint'"
tick
for c in g25:yes g23:no gret:no gfrz:no goth:yes; do
  got=$(rowof "${c%%:*}" | jq -r '.[0].cleared_at // "null"')
  if [ "${c#*:}" = yes ]; then eq "24h: ${c%%:*} stamped" "$got" "$(iso "$NOW0")"; else eq "24h: ${c%%:*} not stamped" "$got" null; fi
done
has "24h: judge line" "cleared_at=2" "$(jline)"

# --- return-double ------------------------------------------------------------------
RESET; notdue; setk staff.mr-red.judge_page_max 2
C0=$((NOW0 - 7200))
VG="verified_green_at='$(iso $((C0 + 1800)))'"; VR="verified_red_at='$(iso "$C0")'"
addrow r1 "$(sha fp-r1)" culprit cleared "$C0" '{"head":"x"}' "$VR" "$VG" "charged_minutes=0"
addrow r2 "$(sha fp-r2)" culprit cleared "$C0" '{}' "$VR" "$VG" "returned_at='$(iso $((C0 + 3000)))'" "charged_minutes=7"
addrow r3 "$(sha fp-r3)" culprit done "$C0" '{}'
addrow r4 "$(sha fp-r4)" culprit cleared "$C0" '{}' "$VR" "$VG"
for i in $(seq 1 150); do
  addrow "fill$i" "$(sha "fill$i")" culprit cleared $((NOW0 - 3600 + i)) '{}' "$VR" "verified_green_at='$(iso $((NOW0 - 3600 + i)))'"
done
addrow r6 "$(sha fp-r6)" culprit cleared $((NOW0 - 36000)) '{}' "$VR" "verified_green_at='$(iso $((NOW0 - 36000 + 600)))'"
{ item failed-batch "$RA" '#21' "$(sha fp-r1)" $((NOW0 - 60))
  item failed-batch "$RA" '#22' "$(sha fp-r2)" $((NOW0 - 60))
  item failed-batch "$RA" '#23' "$(sha fp-r3)" $((NOW0 - 60))
  item failed-batch "$RA" '#24' "$(sha fp-r5-other-head)" $((NOW0 - 60))
  item failed-batch "$RA" '#26' "$(sha fp-r6)" $((NOW0 - 60)); } > "$FX_ITEMS"
tick
R=$(rowof r1)
eq "return-double: r1 returned, charged 2 x 30" "$(jq -r '.[0] | "\(.state) \(.charged_minutes) \(.returned_at)"' <<<"$R")" "returned 60 $(iso "$NOW0")"
eq "return-double: r1 evidence.returned" "$(jq -r '.[0].evidence_json | fromjson | "\(.returned.factor) \(.returned.minutes) \(.head)"' <<<"$R")" "2 30 x"
eq "return-double: already returned unchanged" "$(rowof r2 | jq -r '.[0] | "\(.state) \(.charged_minutes)"')" "cleared 7"
eq "return-double: done row unchanged" "$(rowof r3 | jq -r '.[0] | "\(.state) \(.charged_minutes)"')" "done 0"
eq "return-double: other head unchanged" "$(rowof r4 | jq -r '.[0] | "\(.state) \(.charged_minutes)"')" "cleared 0"
eq "return-double: page 2 match charged (2 x 10)" "$(rowof r6 | jq -r '.[0] | "\(.state) \(.charged_minutes)"')" "returned 20"
has "return-double: judge line" "returns=2" "$(jline)"
tick
eq "return-double: a second tick charges nothing more" "$(rowof r1 | jq -r '.[0].charged_minutes')" 60

# --- spend --------------------------------------------------------------------------
# TEST-CHANGE (BH-9541): the rows were seeded on lane_id 'mr-red', a lane that
# no caller writes. The fix call writes 'staff-mr-red' (the catalogued lane id),
# so the rows move there. h7 is a row on the old name: it must add 0.
RESET; due
jsql "INSERT INTO cost_rows (box, row_hash, line_no, ts, cost_usd, lane_id, inserted_at) VALUES
      ('hub','h1',1,'2026-11-11T03:00:00Z',30.00,'staff-mr-red','2026-11-11T03:00:00Z'),
      ('hub','h2',2,'2026-11-11T04:00:00Z',20.01,'staff-mr-red','2026-11-11T04:00:00Z'),
      ('hub','h3',3,'2026-11-11T04:00:00Z',99,'other-lane','2026-11-11T04:00:00Z'),
      ('hub','h4',4,'2026-11-12T04:00:00Z',25,'staff-mr-red','2026-11-12T04:00:00Z'),
      ('hub','h5',5,'2026-11-12T05:00:00Z',25,'staff-mr-red','2026-11-12T05:00:00Z'),
      ('hub','h7',7,'2026-11-11T05:00:00Z',7,'mr-red','2026-11-11T05:00:00Z')"
eq "spend: the cost rows are seeded" "$(jget "SELECT count(*) AS n FROM cost_rows" | jq -r '.[0].n')" 6
item pr-red "$RA" '#31' "$(sha fp-spend)" $((NOW0 - 60)) > "$FX_ITEMS"
tick
eq "spend: one beat" "$(grep -c . "$T/beats.txt")" 1
has "spend: the beat line" "Mr Red spent \$50.01 today, over the \$50 tripwire" "$(cat "$T/beats.txt")"
eq "spend: the beat is a fleet_alert with the day akey" "$(jq -r '"\(.kind) \(.akey)"' "$T/beats.txt")" "fleet_alert mr-red:spend:2026-11-11"
eq "spend: one judge-spend row, done" "$(jget "SELECT state, target FROM mr_red_actions WHERE lever='judge-spend'" | jq -r 'map("\(.state) \(.target)") | join(",")')" "done spend:2026-11-11"
has "spend: judge line (the mr-red row adds 0)" "spend=50.01 spend_warn=1" "$(jline)"
eq "spend: the tick still records its item" "$(jget "SELECT count(*) AS n FROM mr_red_actions WHERE target='#31'" | jq -r '.[0].n')" 1
eq "spend: no flag written" "$(ls "$H/flags" | wc -l)" 0
eq "spend: no alert" "$(grep -c . "$T/alerts.txt")" 0
eq "spend: the real beat.sh never ran" "$(cat "$T/real-beat.txt" 2>/dev/null | grep -c .)" 0
TNOW=$((NOW0 + 3600)) tick
eq "spend: a second hour, still one beat" "$(grep -c . "$T/beats.txt")" 1
TNOW=$((NOW0 + 86400)) tick
eq "spend: 50.00 next day is not over the cap" "$(grep -c . "$T/beats.txt")" 1
has "spend: next day judge line" "spend=50.00 spend_warn=0" "$(jline)"
# The beat goes out but the PATCH to done fails: spend_warn stays 0 (it means
# beat rc 0 AND the row done), the row stays started, and the next hour sends
# no second beat.
jsql "INSERT INTO cost_rows (box, row_hash, line_no, ts, cost_usd, lane_id, inserted_at) VALUES
      ('hub','h6',6,'2026-11-13T04:00:00Z',60,'staff-mr-red','2026-11-13T04:00:00Z')"
jfail "PATCH /api/mr-red/actions/"
TNOW=$((NOW0 + 2 * 86400)) tick
jfail ""
eq "spend: unpatched row, the beat went out" "$(grep -c . "$T/beats.txt")" 2
has "spend: unpatched row, spend_warn=0" "spend=60.00 spend_warn=0" "$(jline)"
has "spend: unpatched row is logged" "spend_row_unpatched" "$(cat "$H/logs/staff-mr-red.log" 2>/dev/null)"
eq "spend: unpatched row stays started" "$(jget "SELECT state FROM mr_red_actions WHERE target='spend:2026-11-13'" | jq -r '.[0].state')" started
TNOW=$((NOW0 + 2 * 86400 + 3600)) tick
eq "spend: unpatched row, next hour no second beat" "$(grep -c . "$T/beats.txt")" 2

# --- AT6a ---------------------------------------------------------------------------
RESET; notdue
freeze "$RA" tests $((NOW0 - 2400))
addrow cfx "$(sha fp-cfx)" codefix done $((NOW0 - 10800)) '{"test_changes":[{"file":"tests/x.sh","before":"a","after":"b","loosened":true}]}'
item main-red "$RA" main "$(sha fp-main)" $((NOW0 - 60)) '. + {failing_tests: ["tests/x.sh"]}' > "$FX_ITEMS"
tick; wait_lessons 1
R=$(rowof cfx)
eq "AT6a: charged its red minutes (40, since the freeze)" "$(jq -r '.[0].charged_minutes' <<<"$R")" 40
eq "AT6a: lesson launched, on tests/x.sh" "$(jq -r '.[0].evidence_json | fromjson | "\(.lesson.state) \(.lesson.test) \(.lesson.red_target)"' <<<"$R")" "launched tests/x.sh main"
eq "AT6a: test_changes kept" "$(jq -r '.[0].evidence_json | fromjson | .test_changes[0].loosened' <<<"$R")" true
eq "AT6a: one lesson-propose launch" "$(grep -c . "$T/lessons.txt")" 1
has "AT6a: judge line" "loosened=1 lesson=launched" "$(jline)"
TNOW=$((NOW0 + 300)) tick; wait_lessons 2
eq "AT6a: a second tick, still one launch" "$(grep -c . "$T/lessons.txt")" 1
eq "AT6a: a second tick charges nothing more" "$(rowof cfx | jq -r '.[0].charged_minutes')" 40
# A failed launch: the lesson stays failed and is launched on a later tick.
RESET; notdue
addrow cfy "$(sha fp-cfy)" codefix done $((NOW0 - 10800)) '{"test_changes":[{"file":"tests/y.sh","loosened":true}]}'
item main-red "$RA" main "$(sha fp-main2)" $((NOW0 - 60)) '. + {failing_tests: ["tests/y.sh"]}' > "$FX_ITEMS"
MRR_LESSON_CMD="$T/bin/no-such" tick
eq "AT6a: no launcher = lesson failed, still charged" "$(rowof cfy | jq -r '.[0] | "\(.evidence_json | fromjson | .lesson.state) \(.charged_minutes)"')" "failed 5"
TNOW=$((NOW0 + 300)) tick; wait_lessons 1
eq "AT6a: a failed lesson is launched on the next tick" "$(rowof cfy | jq -r '.[0] | "\(.evidence_json | fromjson | .lesson.state) \(.charged_minutes)"') $(grep -c . "$T/lessons.txt")" "launched 5 1"

# --- loosened-near-miss -------------------------------------------------------------
RESET; notdue
# n1: loosened:false on tests/z.sh, a file the fp-nm2 item names as failing, so only the flag keeps it uncharged.
addrow n1 "$(sha n1)" codefix done $((NOW0 - 10800)) '{"test_changes":[{"file":"tests/z.sh","loosened":false}]}'
addrow n2 "$(sha n2)" codefix done $((NOW0 - 10800)) '{"test_changes":[{"file":"tests/x.sh","loosened":true}]}'
addrow n3 "$(sha n3)" codefix done $((NOW0 - 30)) '{"test_changes":[{"file":"tests/z.sh","loosened":true}]}'
addrow n4 "$(sha n4)" codefix done $((NOW0 - 40 * 86400)) '{"test_changes":[{"file":"tests/z.sh","loosened":true}]}'
addrow n5 "$(sha n5)" codefix done $((NOW0 - 10800)) '{"test_changes":[{"file":"tests/z.sh","loosened":true}],"lesson":{"state":"launched"}}'
addrow n6 "$(sha n6)" culprit done $((NOW0 - 10800)) '{"test_changes":[{"file":"tests/z.sh","loosened":true}]}'
addrow p1 "$(sha p1)" codefix done $((NOW0 - 10800)) '{"test_changes":[{"file":"tests/w.sh","loosened":true}]}'
{ item main-red "$RA" main "$(sha fp-nm1)" $((NOW0 - 600)) '. + {failing_tests: ["tests/x.sh.bak", "tests/xy.sh"]}'
  item main-red "$RB" main "$(sha fp-nm2)" $((NOW0 - 600)) '. + {failing_tests: ["tests/z.sh"]}'
  item pr-red "$RB" '#41' "$(sha fp-nm3)" $((NOW0 - 600)) '. + {checks: ["harness-ci", "tests/w.sh"]}'; } > "$FX_ITEMS"
tick; wait_lessons 1
eq "loosened-near-miss: no charge on n1..n6" "$(jget "SELECT group_concat(charged_minutes) AS c FROM mr_red_actions WHERE target IN ('#n1','#n2','#n3','#n4','#n5','#n6')" | jq -r '.[0].c')" "0,0,0,0,0,0"
eq "loosened-near-miss: the .checks[] form is charged" "$(rowof p1 | jq -r '.[0].charged_minutes')" 5
eq "loosened-near-miss: one launch (the positive)" "$(grep -c . "$T/lessons.txt")" 1

# --- incomplete ---------------------------------------------------------------------
RESET; due
printf '#!/bin/bash\nexit 1\n' > "$H/bin/staff/mr-red-collect.d/46-fxfail.sh"; chmod +x "$H/bin/staff/mr-red-collect.d/46-fxfail.sh"
item pr-red "$RA" '#51' "$(sha fp-inc)" $((NOW0 - 60)) > "$FX_ITEMS"
tick
eq "incomplete: no sample" "$(samples | jq length)" 0
has "incomplete: red_minutes=unreadable" "red_minutes=unreadable" "$(jline)"
has "incomplete: an unread line" "unread	46-fxfail" "$(cat "$SD/red-minutes/2026-11-11.tsv")"
has "incomplete: tick summary" "incomplete=46-fxfail" "$(tail -1 "$H/logs/staff-mr-red.log")"

# --- exits --------------------------------------------------------------------------
for spec in "GET /api/main-red|red_minutes=unreadable" "GET /api/mr-red/actions|cleared_read=failed" "GET /api/metrics/llm-spend|spend=unreadable"; do
  RESET; due
  item pr-red "$RA" '#61' "$(sha "fp-ex-$spec")" $((NOW0 - 60)) > "$FX_ITEMS"
  jfail "${spec%%|*}"
  tick
  eq "exits ${spec%%|*}: tick rc 0" "$RC" 0
  has "exits ${spec%%|*}: ${spec#*|}" "${spec#*|}" "$(jline)"
  has "exits ${spec%%|*}: the tick summary still prints" "level=observe items=1" "$(tail -1 "$H/logs/staff-mr-red.log")"
  [ -f "$SD/judge-last" ] && bad "exits ${spec%%|*}: judge-last written after a failed hour" || ok "exits ${spec%%|*}: judge-last left for a retry"
done

# --- net-budget ---------------------------------------------------------------------
eq "net-budget: 0 non-local URLs" "$(grep -c . "$NET_LOG")" 0
eq "net-budget: 0 gh calls" "$(grep -c . "$GH_CALLS")" 0

echo "staff-mr-red-judge.bh-9532: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
