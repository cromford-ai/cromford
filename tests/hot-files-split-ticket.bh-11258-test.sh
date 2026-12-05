#!/bin/bash
# tests/hot-files-split-ticket.bh-11258-test.sh — BH-11258 (BH-9925 slice C1):
# a file on the stored hot-files list for 3 days in a row gets ONE split
# ticket on its project's tracker, and never a second one while it is open.
#
# The REAL bin/hot-files-split-ticket.sh reads through the REAL
# bin/jobs-client.sh from the REAL worker (worker/jobs/src/index.js) over one
# file-backed node:sqlite DB: a fake `curl` on PATH hands each request to
# worker.fetch (the tests/hot-files-fleet.bh-9925-test.sh pattern). The
# tracker is a fake lib through the sandbox-only seam
# HOT_FILES_SPLIT_TRACKER_LIB: it records each call in $T/trk.calls and answers
# from $T/trk.world.json. A fake `gh` fails the suite if anything calls it.
# 0 network calls. Each case seeds its own project with a unique name.
#   S1-S20  the decision table in the plan (filed, not filed, linked, reused,
#           closed, deferred, failed), plus the round trip through GET
#           /api/hot-files and GET /api/hot-files/digest after S1.
#   L1-L4   held lock, lane-off flag, --dry-run, --project off this box.
#   S21     no readable template: the project is `error`, 0 creates.
#   T1-T4   the real template catalog/ticket-templates/hot-file-split-ticket.md:
#           its placeholders, the rule text, both check blocks, the marker.
# The suite copies the real template into the scratch harness, so S1 renders
# the body a real tracker would get.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/hot-files-split-ticket.bh-11258-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/jobs-schema.sh" && jobs_schema_render || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
"$DIR/bin/llm-sites-build.sh" --compose --repo "$DIR" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
done_() { echo "hot-files-split-ticket.bh-11258: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }

LANE="$DIR/bin/hot-files-split-ticket.sh"
REG="$DIR/catalog/lanes.d/hot-files-split-ticket.json"
CRON="$DIR/cron/lanes/728-hot-files-split-ticket.cron"
for f in "$LANE" "$REG" "$CRON"; do [ -f "$f" ] && ok || bad "missing $f"; done
[ -x "$LANE" ] && ok || bad "the lane is not executable"

# ── R1-R3 (need no node) ─────────────────────────────────────────────────────
check "R1 registry: id, script, box scope, daily 05:11, flag switch, wired, log" \
  'jq -e ".id == \"hot-files-split-ticket\" and .script == \"bin/hot-files-split-ticket.sh\" and .scope == \"box\" and .cadence == \"11 5 * * *\" and .switch.kind == \"flag\" and .switch.name == \"lane-off-hot-files-split-ticket\" and .wired == true and .stats.log == \"logs/hot-files-split-ticket.log\"" "$REG" >/dev/null 2>&1'
check "R1 registry: the same boxes as hot-files-fleet" \
  '[ "$(jq -c .boxes "$REG")" = "$(jq -c .boxes "$DIR/catalog/lanes.d/hot-files-fleet.json")" ]'
check "R1 registry: STREAK_DAYS 3 (1..30), MAX_PER_RUN 1 (0..20, 0 = off)" \
  'jq -e "[.knobs[] | select((.env == \"HOT_FILES_SPLIT_STREAK_DAYS\" and .default == 3 and .min == 1 and .max == 30) or (.env == \"HOT_FILES_SPLIT_MAX_PER_RUN\" and .default == 1 and .min == 0 and .max == 20 and .zero_means == \"off\"))] | length == 2" "$REG" >/dev/null 2>&1'
grep -q '^11 5 \* \* \* /root/harness/bin/hot-files-split-ticket.sh >> /root/harness/logs/hot-files-split-ticket.log 2>&1 ' "$CRON" \
  && ok || bad "R2 cron line runs the lane daily at 05:11"
check "R3 the lane never runs the measurer bin/hot-files.sh" '[ "$(grep -c "/hot-files\.sh" "$LANE")" = 0 ]'
check "R3 the lane calls no gh and no curl of its own" '! grep -qE "(^|[^_a-z])(gh|gh_rest|curl) " <(grep -v "^ *#" "$LANE")'
check "R3 the lane reads its template from catalog/ticket-templates/, never prompts/" \
  'grep -q "^TPL=\"\$H/catalog/ticket-templates/hot-file-split-ticket.md\"\$" "$LANE" && ! grep -q "prompts/" <(grep -v "^ *#" "$LANE")'

# ── T1-T4: the real ticket template (plan task T6) ───────────────────────────
TPL_SRC="$DIR/catalog/ticket-templates/hot-file-split-ticket.md"
check "T1 the template exists at catalog/ticket-templates/ and not under prompts/" \
  '[ -f "$TPL_SRC" ] && [ ! -e "$DIR/prompts/hot-file-split-ticket.md" ]'
check "T1 the template has every placeholder the lane fills" \
  '( for k in PROJECT PATH CHANGED PR_MERGES SHARE DAYS STREAK SINCE UNTIL MARKER CHECKS; do grep -qF "{{$k}}" "$TPL_SRC" || exit 1; done )'
check "T2 the template quotes the HOT FILES rule lines of topic 19 verbatim" \
  '( for n in 7 8 9 10 11 12; do l=$(sed -n "${n}p" "$DIR/rules/topics/19-schema-and-hot-files.md"); [ -n "$l" ] && grep -qF -- "> ${l}" "$TPL_SRC" || exit 1; done )'
check "T3 the template says when to merge the split" 'grep -qF "Merge the split when few PRs are open, not during a wave." "$TPL_SRC"'
check "T3 the template says why it matters (parallel builds wait on one file)" 'grep -qi "parallel" "$TPL_SRC"'
check "T4 the marker comment and no client-questions block" \
  'grep -qF "<!-- harness-hot-file-split: {{MARKER}} -->" "$TPL_SRC" && ! grep -qi "recommended" "$TPL_SRC"'

if ! command -v node >/dev/null 2>&1 || ! node -e 'require("node:sqlite")' >/dev/null 2>&1; then
  echo "hot-files-split-ticket: SKIPPED, this node has no node:sqlite (CI's worker/jobs job runs the route suites)"
  done_
fi

HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --root "$DIR" --write >"$T/lb.out" 2>&1 \
  || bad "catalog/lanes.json could not be composed: $(cat "$T/lb.out")"

export CH_T="$T" CH_DB="$T/d1.sqlite" NODE_OPTIONS=--no-warnings
cat >"$T/init.mjs" <<EOF
import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
const db = new DatabaseSync(process.env.CH_DB);
db.exec(readFileSync('$DIR/worker/jobs/schema.sql', 'utf8'));
EOF
cat >"$T/drv.mjs" <<EOF
import { DatabaseSync } from 'node:sqlite';
import worker from '$DIR/worker/jobs/src/index.js';
import { d1 } from '$DIR/worker/jobs/test/lib/d1-sqlite.bh-1030.js';
const db = new DatabaseSync(process.env.CH_DB);
const [method, url, body] = process.argv.slice(2);
const res = await worker.fetch(new Request(url, {
  method, headers: { authorization: 'Bearer s', 'content-type': 'application/json' },
  body: body ? body : undefined,
}), { DB: d1(db), HARNESS_SECRET: 's' });
process.stdout.write((await res.text()) + '\n' + res.status);
EOF
node "$T/init.mjs" || { echo "FAIL: schema.sql did not apply"; exit 1; }
sql() { node -e '
  const { DatabaseSync } = require("node:sqlite");
  const db = new DatabaseSync(process.env.CH_DB);
  const r = db.prepare(process.argv[1]).all(...process.argv.slice(2));
  for (const row of r) console.log(Object.values(row).map((v) => v === null ? "NULL" : v).join("\t"));' "$@"; }

mkdir -p "$T/fakebin"
# The fake curl fails (exit 7) a request whose "<METHOD> <URL> <BODY>" holds a
# line of $T/fail.txt: a ledger read or write that fails for one key only.
cat >"$T/fakebin/curl" <<'STUB'
#!/bin/bash
URL=""; BODY=""; M=GET
while [ $# -gt 0 ]; do
  case "$1" in --data-binary|-d|--data) BODY="$2"; shift 2 ;; -X) M="$2"; shift 2 ;; http*://*) URL="$1"; shift ;; *) shift ;; esac
done
case "$URL" in https://jobs.test*) ;; *) exit 22 ;; esac
case "$BODY" in @-) BODY=$(cat) ;; @*) BODY=$(cat "${BODY#@}") ;; esac
printf '%s %s %s\n' "$M" "${URL#https://jobs.test}" "$BODY" >> "$CH_T/req.log"
if [ -s "$CH_T/fail.txt" ]; then
  while IFS= read -r f; do
    [ -n "$f" ] && case "$M $URL $BODY" in *"$f"*) exit 7 ;; esac
  done < "$CH_T/fail.txt"
fi
exec flock "$CH_DB.lock" node "$CH_T/drv.mjs" "$M" "$URL" "$BODY"
STUB
printf '#!/bin/bash\necho "gh $*" >> "$CH_T/gh.called"\nexit 99\n' > "$T/fakebin/gh"
chmod +x "$T/fakebin/curl" "$T/fakebin/gh"

# The fake tracker: the tracker.sh verbs the lane uses, over $T/trk.world.json
# {tickets:[{id,key,title,state,url}], next, no_context:[p], fail:{read:[id], search:[q], create:bool}}.
cat >"$T/fake-tracker.sh" <<'TRK'
# shellcheck shell=bash
_ftw="$CH_T/trk.world.json"
_ftl() { printf '%s\n' "$*" >> "$CH_T/trk.calls"; }
tracker_context() {
  _ftl "context $1"
  if jq -e --arg p "$1" '(.no_context // []) | index($p)' "$_ftw" >/dev/null 2>&1; then TRK_CTX_MISSING=slug; return 1; fi
  TRK_ADAPTER=fake; return 0
}
tracker_read() {
  _ftl "read $1"
  jq -e --arg i "$1" '(.fail.read // []) | index($i)' "$_ftw" >/dev/null 2>&1 && return 1
  jq -ce --arg i "$1" '.tickets[] | select(.id == $i)' "$_ftw" || return 1
}
tracker_search() {
  _ftl "search $1"
  jq -e --arg q "$1" '(.fail.search // []) | index($q)' "$_ftw" >/dev/null 2>&1 && return 1
  jq -c --arg q "$1" '[.tickets[] | select(.title | ascii_downcase | contains($q | ascii_downcase))]' "$_ftw"
}
tracker_create() {
  _ftl "create $(head -1 "$1") idem=${TRK_CREATE_IDEM:-} origin=${TRK_BOARD_ORIGIN:-}"
  cp "$2" "$CH_T/last-body.md"
  jq -e '.fail.create == true' "$_ftw" >/dev/null 2>&1 && { echo "fake create refused" >&2; return 1; }
  local n t; n=$(jq -r '.next // 12000' "$_ftw"); t=$(head -1 "$1")
  jq --arg n "$n" --arg t "$t" '.tickets += [{id: $n, key: ("BH-" + $n), title: $t, state: "open",
      url: ("https://github.com/o/r/issues/" + $n)}] | .next = (($n | tonumber) + 1)' "$_ftw" > "$_ftw.tmp" && mv "$_ftw.tmp" "$_ftw"
  jq -c --arg n "$n" '.tickets[] | select(.id == $n)' "$_ftw"
}
TRK

# ── the scratch harness on box "box-a" ───────────────────────────────────────
H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$H/flags" "$H/locks" "$H/state" "$H/env" "$H/catalog/ticket-templates"
: > "$H/env/global.env"
cat > "$H/bin/lane-alert.sh" <<'LA'
#!/bin/bash
printf '%s\n' "$*" >> "$CH_T/alerts.log"
LA
chmod +x "$H/bin/lane-alert.sh"
scratch_install_closure bin/hot-files-split-ticket.sh "$H" >/dev/null || bad "closure: hot-files-split-ticket.sh"
scratch_install_closure bin/jobs-client.sh "$H" >/dev/null || bad "closure: jobs-client.sh"
cp "$DIR/bin/fleet-conf.sh" "$DIR/bin/box-for.sh" "$H/bin/"
# The real template (plan task T6), as harness-sync installs catalog/.
TPL_H="$H/catalog/ticket-templates/hot-file-split-ticket.md"
cp "$TPL_SRC" "$TPL_H" || bad "cannot copy the real template $TPL_SRC"
cp "$DIR/catalog/lanes.json" "$H/catalog/lanes.json" || bad "no composed catalog/lanes.json"
for f in bin/hot-files-split-ticket.sh bin/jobs-client.sh bin/lib/lane-gate.sh bin/lib/hub-box.sh; do
  [ -f "$H/$f" ] || bad "closure did not install $f"
done
printf 'other  example-org/other  https://other.invalid  -  0  box-b  -\n' > "$H/fleet.conf"
export PATH="$T/fakebin:$PATH"

# The clock: the lane runs at 2026-12-10 05:11Z; the measure ran at 04:41Z.
NOW=$(date -u -d '2026-12-10T05:11:00Z' +%s)
TODAY=2026-12-10
dayago() { date -u -d "$TODAY - $1 day" +%F; }
lane() { env -u HOT_FILES_SPLIT_STREAK_DAYS -u HOT_FILES_SPLIT_MAX_PER_RUN \
  HARNESS="$H" FLEET_CONF="$H/fleet.conf" BOX_NAME=box-a HARNESS_TEST_SANDBOX=1 \
  HOT_FILES_SPLIT_NOW="$NOW" HOT_FILES_SPLIT_TRACKER_LIB="$T/fake-tracker.sh" \
  HARNESS_SECRET=s JOBS_URL=https://jobs.test JOBS_RETRIES=0 JOBS_RETRY_SLEEP=0 JOBS_TIMEOUT=60 JOBS_ALERT=0 \
  JOBS_BOX=box-a LANE_GATE_CACHE_S=0 "$@" bash "$H/bin/hot-files-split-ticket.sh" ${LARGS:-} >"$T/lane.out" 2>"$T/lane.err"; LRC=$?; }

SEQ=0
# newp <tag> — a unique project on box-a, a fresh world, fresh logs.
newp() { SEQ=$((SEQ+1)); P="$1-$$-$SEQ"
  printf '%s  example-org/%s  https://%s.invalid  -  0  box-a  -\n' "$P" "$P" "$P" >> "$H/fleet.conf"
  printf '{"tickets":[],"next":12000}\n' > "$T/trk.world.json"
  : > "$T/trk.calls"; : > "$T/req.log"; : > "$T/alerts.log"; : > "$T/fail.txt"; }
# run_ok <project> [last_ok_days_ago] — a hot_file_runs row (last good run N days ago, default 0).
run_ok() { local d; d=$(dayago "${2:-0}")
  sql "INSERT INTO hot_file_runs (project, repo, box, status, window_days, share_pct, since, until, ref_sha, pr_merges,
       other_commits, files_total, functions_total, excluded_paths, rows_stored, run_at, last_ok_at)
       VALUES (?, 'example-org/x', 'box-a', 'ok', 14, 20, '2026-11-26T04:41:00Z', ?, NULL, 103, 0, 500, 5, 0, 1, ?, ?)" \
    "$1" "${d}T04:41:00Z" "${d}T04:41:00Z" "${d}T04:41:00Z" >/dev/null; }
# row <project> <kind> <name> <changed> <days_on_list> [last_seen_days_ago]
row() { local last first; last=$(dayago "${6:-0}"); first=$(date -u -d "$last - $(( $5 - 1 )) day" +%F)
  sql "INSERT INTO hot_files (project, kind, name, changed_prs, pr_merges, share_pct, window_days, since, until, ref_sha,
       first_seen_day, last_seen_day, run_at) VALUES (?, ?, ?, ?, 103, 20, 14, '2026-11-26T04:41:00Z', ?, NULL, ?, ?, ?)" \
    "$1" "$2" "$3" "$4" "${last}T04:41:00Z" "$first" "$last" "${last}T04:41:00Z" >/dev/null; }
ledger() { sql "INSERT INTO ledgers (kind, key, status, actor, detail, created_at, updated_at) VALUES ('hot_file_ticket', ?, ?, 'test', ?, ?, ?)" \
  "$1" "$2" "$3" "${TODAY}T00:00:00Z" "${TODAY}T00:00:00Z" >/dev/null; }
lstatus() { sql "SELECT status FROM ledgers WHERE kind = 'hot_file_ticket' AND key = ?" "$1"; }
ldetail() { sql "SELECT detail FROM ledgers WHERE kind = 'hot_file_ticket' AND key = ?" "$1"; }
world_add() { jq --argjson t "$1" '.tickets += [$t]' "$T/trk.world.json" > "$T/w.tmp" && mv "$T/w.tmp" "$T/trk.world.json"; }
world_set() { jq "$1" "$T/trk.world.json" > "$T/w.tmp" && mv "$T/w.tmp" "$T/trk.world.json"; }
creates() { grep -c '^create ' "$T/trk.calls" 2>/dev/null || true; }
ledger_puts() { grep -c '^PUT /api/ledger ' "$T/req.log" 2>/dev/null || true; }
pline() { grep "project=$1 status=" "$H/logs/hot-files-split-ticket.log" | tail -1; }
marker() { printf 'hot-%s' "$(printf '%s' "$1" | sha1sum | cut -c1-12)"; }
getapi() { node "$T/drv.mjs" GET "https://jobs.test$1" '' | sed '$d'; }

# ── S1 ───────────────────────────────────────────────────────────────────────
newp s1; S1P=$P
run_ok "$P"; row "$P" file prisma/schema.prisma 32 3
LARGS="--project $P" lane
M1=$(marker "$P prisma/schema.prisma")
check "S1 lane rc 0 (rc=$LRC: $(head -c 300 "$T/lane.err"))" '[ "$LRC" = 0 ]'
check "S1 one create (calls: $(tr '\n' '|' < "$T/trk.calls"))" '[ "$(creates)" = 1 ]'
check "S1 the title is Split or generate <path> [marker], idem is the marker, origin harness_triage" \
  'grep -qxF "create Split or generate prisma/schema.prisma [$M1] idem=$M1 origin=harness_triage" "$T/trk.calls"'
check "S1 project line: filed=1 (got: $(pline "$P"))" 'grep -q "status=ok rows=1 candidates=1 linked=0 reused=0 filed=1 deferred=0 closed_same_streak=0 failed=0 dry_run=0" <<<"$(pline "$P")"'
check "S1 ledger row open (got: $(lstatus "$P prisma/schema.prisma"))" '[ "$(lstatus "$P prisma/schema.prisma")" = open ]'
check "S1 ledger detail carries the created ticket and the streak start" \
  'jq -e --arg s "$(dayago 2)" ".id == \"12000\" and .key == \"BH-12000\" and .url == \"https://github.com/o/r/issues/12000\" and .streak_start == \$s and (.filed_at | startswith(\"2026-12-10\"))" <<<"$(ldetail "$P prisma/schema.prisma")" >/dev/null'
check "S1 body: the numbers 32 of 103 (31%) and the project" 'grep -q "Project $P: 32 of 103 merged PRs changed this file in the last 14 days (31%)" "$T/last-body.md"'
check "S1 body: the schema check prisma migrate diff --exit-code" 'grep -q "prisma migrate diff --exit-code" "$T/last-body.md"'
check "S1 body: the rule line A hot file is a file that more than 1 in 5 merged PRs changed" \
  'grep -qF "A hot file is a file that more than 1 in 5 merged PRs changed" "$T/last-body.md"'
check "S1 body: the merge-wave line" 'grep -qF "Merge the split when few PRs are open, not during a wave." "$T/last-body.md"'
check "S1 body: 3 days in a row, the marker comment, no placeholder left" \
  'grep -q "list for 3 days in a row" "$T/last-body.md" && grep -qF "<!-- harness-hot-file-split: $M1 -->" "$T/last-body.md" && ! grep -q "{{" "$T/last-body.md"'
check "S1 no alert but the resolve" '! grep -q -- "--severity warn" "$T/alerts.log" && grep -q -- "--resolve --id hot-files-split-ticket" "$T/alerts.log"'
G=$(getapi "/api/hot-files?project=$P")
check "S1 round trip: GET /api/hot-files row ticket.key is the created key (got: $(jq -c '.hot_files[0].ticket' <<<"$G" 2>/dev/null))" \
  '[ "$(jq -r ".hot_files[0].ticket.key" <<<"$G")" = BH-12000 ] && [ "$(jq -r ".hot_files[0].ticket.status" <<<"$G")" = open ]'
G=$(getapi "/api/hot-files/digest?top=3")
check "S1 round trip: GET /api/hot-files/digest row ticket.key is the created key" \
  '[ "$(jq -r --arg p "$P" ".projects[] | select(.project == \$p) | .rows[0].ticket.key" <<<"$G")" = BH-12000 ]'

# ── S6: the second run with that ticket open files nothing ──────────────────
P=$S1P; : > "$T/trk.calls"; : > "$T/req.log"
LARGS="--project $P" lane
check "S6 0 creates" '[ "$(creates)" = 0 ]'
check "S6 the tracker was asked for the ticket" 'grep -qx "read 12000" "$T/trk.calls"'
check "S6 linked=1 (got: $(pline "$P"))" 'grep -q "linked=1 reused=0 filed=0" <<<"$(pline "$P")"'
check "S6 0 ledger writes" '[ "$(ledger_puts)" = 0 ]'

# ── S2 / S3 / S4 ─────────────────────────────────────────────────────────────
newp s2; run_ok "$P"; row "$P" file bin/x.sh 30 2
LARGS="--project $P" lane
check "S2 2 days is not 3: 0 creates, candidates=0" '[ "$(creates)" = 0 ] && grep -q "candidates=0 .*filed=0" <<<"$(pline "$P")"'
newp s3; run_ok "$P"; row "$P" file bin/x.sh 30 5
LARGS="--project $P" lane
check "S3 5 days, never ticketed: filed" '[ "$(creates)" = 1 ] && grep -q "filed=1" <<<"$(pline "$P")"'
check "S3 a plain file gets the generate checks, not the schema checks" \
  'grep -q "A script generates this file from one small file per change" "$T/last-body.md" && ! grep -q "prisma migrate diff" "$T/last-body.md"'
newp s4; run_ok "$P"; row "$P" function public.schema_prisma 30 4
LARGS="--project $P" lane
check "S4 a function row is never filed" '[ "$(creates)" = 0 ] && grep -q "candidates=0" <<<"$(pline "$P")"'

# ── S5: runs failed since; the list is 3 days old ───────────────────────────
newp s5; run_ok "$P" 3; row "$P" file bin/x.sh 30 3 3
LARGS="--project $P" lane
check "S5 stale, not filed (got: $(pline "$P"))" '[ "$(creates)" = 0 ] && grep -q "status=stale" <<<"$(pline "$P")"'
check "S5 a stale project is named in one warn alert" 'grep -q -- "--severity warn" "$T/alerts.log" && grep -q "$P=stale" "$T/alerts.log"'

# ── S7: open row, the tracker says closed, the same streak ──────────────────
newp s7; run_ok "$P"; row "$P" file bin/x.sh 30 4
world_add '{"id":"7001","key":"BH-7001","title":"Split or generate bin/x.sh [x]","state":"closed","url":"https://github.com/o/r/issues/7001"}'
ledger "$P bin/x.sh" open "{\"id\":\"7001\",\"key\":\"BH-7001\",\"filed_at\":\"$(dayago 1)T05:11:00Z\",\"streak_start\":\"$(dayago 3)\"}"
LARGS="--project $P" lane
check "S7 the ledger row is set closed" '[ "$(lstatus "$P bin/x.sh")" = closed ]'
check "S7 not filed; closed_same_streak=1 (got: $(pline "$P"))" '[ "$(creates)" = 0 ] && grep -q "filed=0 deferred=0 closed_same_streak=1 failed=0" <<<"$(pline "$P")"'
check "S7 the closed row keeps its ticket detail" '[ "$(jq -r .key <<<"$(ldetail "$P bin/x.sh")")" = BH-7001 ]'

# ── S8: closed row, a NEW streak ────────────────────────────────────────────
newp s8; run_ok "$P"; row "$P" file bin/x.sh 30 3
ledger "$P bin/x.sh" closed "{\"id\":\"7002\",\"key\":\"BH-7002\",\"filed_at\":\"$(dayago 10)T05:11:00Z\",\"streak_start\":\"$(dayago 12)\"}"
LARGS="--project $P" lane
check "S8 a new streak after the closed ticket is filed (got: $(pline "$P"))" '[ "$(creates)" = 1 ] && grep -q "filed=1" <<<"$(pline "$P")"'
check "S8 the row is open again with the new ticket" '[ "$(lstatus "$P bin/x.sh")" = open ] && [ "$(jq -r .key <<<"$(ldetail "$P bin/x.sh")")" = BH-12000 ]'
check "S8 a closed row is never read from the tracker" '! grep -q "^read " "$T/trk.calls"'

# ── S9-S13: the search before a create ─────────────────────────────────────
newp s9; run_ok "$P"; row "$P" file bin/x.sh 30 3
world_add "{\"id\":\"9001\",\"key\":\"BH-9001\",\"title\":\"Split or generate bin/x.sh [$(marker "$P bin/x.sh")]\",\"state\":\"open\",\"url\":\"https://github.com/o/r/issues/9001\"}"
LARGS="--project $P" lane
check "S9 marker hit: reused, 0 creates (got: $(pline "$P"))" '[ "$(creates)" = 0 ] && grep -q "reused=1 filed=0" <<<"$(pline "$P")"'
check "S9 the ledger row is written open with the hit" '[ "$(lstatus "$P bin/x.sh")" = open ] && [ "$(jq -r .id <<<"$(ldetail "$P bin/x.sh")")" = 9001 ]'
newp s10; run_ok "$P"; row "$P" file bin/x.sh 30 3
world_add '{"id":"9002","key":"BH-9002","title":"Split bin/x.sh: 12 conflicts in 30 days","state":"open","url":"https://github.com/o/r/issues/9002"}'
LARGS="--project $P" lane
check "S10 the conflict lane's open Split <path>: ticket is reused" '[ "$(creates)" = 0 ] && grep -q "reused=1" <<<"$(pline "$P")" && [ "$(jq -r .id <<<"$(ldetail "$P bin/x.sh")")" = 9002 ]'
newp s11; run_ok "$P"; row "$P" file bin/x.sh 30 3
world_add '{"id":"9003","key":"BH-9003","title":"Split bin/x.sh: 12 conflicts in 30 days","state":"closed","url":"https://github.com/o/r/issues/9003"}'
LARGS="--project $P" lane
check "S11 a CLOSED Split ticket does not stop a create" '[ "$(creates)" = 1 ] && grep -q "reused=0 filed=1" <<<"$(pline "$P")"'
newp s12; run_ok "$P"; row "$P" file bin/x.sh 30 3
world_add '{"id":"9004","key":"BH-9004","title":"Fix a bug in bin/x.sh","state":"open","url":"https://github.com/o/r/issues/9004"}'
LARGS="--project $P" lane
check "S12 an open ticket that only names the path is not a split ticket" '[ "$(creates)" = 1 ] && grep -q "reused=0 filed=1" <<<"$(pline "$P")"'
newp s12b; run_ok "$P"; row "$P" file bin/x.sh 30 3
world_set '.tickets = [{"id":"9006","key":"BH-9006","title":"Why not Split bin/x.sh: later","state":"open","url":"https://github.com/o/r/issues/9006"}]'
LARGS="--project $P" lane
check "S12 a title that holds Split <path> but does not start with it is not a split ticket" '[ "$(creates)" = 1 ] && grep -q "reused=0 filed=1" <<<"$(pline "$P")"'
newp s13; run_ok "$P"; row "$P" file bin/x.sh 30 3
world_add '{"id":"9005","key":"BH-9005","title":"Split bin/x.sh.bak: 3 conflicts in 30 days","state":"open","url":"https://github.com/o/r/issues/9005"}'
LARGS="--project $P" lane
check "S13 a split ticket of a longer path does not match" '[ "$(creates)" = 1 ] && grep -q "reused=0 filed=1" <<<"$(pline "$P")"'

# ── S14 / S15: a failed read never files ────────────────────────────────────
newp s14; run_ok "$P"; row "$P" file bin/x.sh 30 3
printf 'GET https://jobs.test/api/ledger?kind=hot_file_ticket&key=%s\n' "$P" > "$T/fail.txt"
LARGS="--project $P" lane
check "S14 ledger read failed: failed=1, 0 creates (got: $(pline "$P"))" '[ "$(creates)" = 0 ] && grep -q "status=ok .*failed=1" <<<"$(pline "$P")"'
check "S14 the alert names the failure" 'grep -q -- "--severity warn" "$T/alerts.log" && grep -q "$P=failed:1" "$T/alerts.log"'
newp s15; run_ok "$P"; row "$P" file bin/x.sh 30 3
world_set ".fail.search = [\"$(marker "$P bin/x.sh")\"]"
LARGS="--project $P" lane
check "S15 marker search failed: failed=1, 0 creates" '[ "$(creates)" = 0 ] && grep -q "failed=1" <<<"$(pline "$P")"'

# ── S16 / S17: the per-run cap ──────────────────────────────────────────────
newp s16; run_ok "$P"; row "$P" file bin/a.sh 40 3; row "$P" file bin/b.sh 30 3
LARGS="--project $P" lane
check "S16 MAX_PER_RUN 1: filed 1, deferred 1 (got: $(pline "$P"))" '[ "$(creates)" = 1 ] && grep -q "filed=1 deferred=1" <<<"$(pline "$P")"'
check "S16 the hotter file goes first" 'grep -q "^create Split or generate bin/a.sh " "$T/trk.calls"'
: > "$T/trk.calls"
LARGS="--project $P" lane
check "S16 the next run files the other" '[ "$(creates)" = 1 ] && grep -q "^create Split or generate bin/b.sh " "$T/trk.calls" && grep -q "linked=1 reused=0 filed=1 deferred=0" <<<"$(pline "$P")"'
newp s17; run_ok "$P"; row "$P" file bin/a.sh 40 3; row "$P" file bin/b.sh 30 3
LARGS="--project $P" lane HOT_FILES_SPLIT_MAX_PER_RUN=0
check "S17 MAX_PER_RUN 0: filed 0, deferred 2" '[ "$(creates)" = 0 ] && grep -q "filed=0 deferred=2" <<<"$(pline "$P")"'
LARGS="--project $P" lane HOT_FILES_SPLIT_MAX_PER_RUN=21
check "S17 MAX_PER_RUN 21 is error naming the knob, never clamped" '[ "$(creates)" = 0 ] && grep -q "status=error .*HOT_FILES_SPLIT_MAX_PER_RUN=21" <<<"$(pline "$P")"'

# ── S18: create ok, the ledger write fails ──────────────────────────────────
newp s18; run_ok "$P"; row "$P" file bin/x.sh 30 3
printf 'PUT https://jobs.test/api/ledger {"kind":"hot_file_ticket","key":"%s\n' "$P" > "$T/fail.txt"
LARGS="--project $P" lane
check "S18 created, the row write failed: filed=1 failed=1 (got: $(pline "$P"))" '[ "$(creates)" = 1 ] && grep -q "filed=1 deferred=0 closed_same_streak=0 failed=1" <<<"$(pline "$P")"'
check "S18 no ledger row" '[ -z "$(lstatus "$P bin/x.sh")" ]'
: > "$T/fail.txt"; : > "$T/trk.calls"
LARGS="--project $P" lane
check "S18 next run: the marker finds the ticket, 0 creates, row written" \
  '[ "$(creates)" = 0 ] && grep -q "reused=1 filed=0" <<<"$(pline "$P")" && [ "$(lstatus "$P bin/x.sh")" = open ] && [ "$(jq -r .key <<<"$(ldetail "$P bin/x.sh")")" = BH-12000 ]'

# ── S19: the candidate is row 55 of 60 ──────────────────────────────────────
newp s19; run_ok "$P"
for i in $(seq 1 54); do row "$P" file "src/f$i.ts" $((100 - i)) 1; done
row "$P" file src/hot55.ts 40 3
for i in $(seq 56 60); do row "$P" file "src/f$i.ts" 30 1; done
LARGS="--project $P" lane
check "S19 rows=60 and the row past the default page of 50 is filed (got: $(pline "$P"))" \
  'grep -q "rows=60 candidates=1 .*filed=1" <<<"$(pline "$P")" && grep -q "^create Split or generate src/hot55.ts " "$T/trk.calls"'
check "S19 the lane asked for limit=500" 'grep -q "^GET /api/hot-files?project=$P&limit=500 " "$T/req.log"'

# ── S20: one project files next to a no-tracker project ─────────────────────
newp s20a; PA=$P; run_ok "$PA"; row "$PA" file bin/x.sh 30 3
SEQ=$((SEQ+1)); PB="s20b-$$-$SEQ"
printf '%s  example-org/%s  https://%s.invalid  -  0  box-a  -\n' "$PB" "$PB" "$PB" >> "$H/fleet.conf"
run_ok "$PB"; row "$PB" file bin/y.sh 30 3
world_set ".no_context = [\"$PB\"]"
cp "$H/fleet.conf" "$T/fleet.full"
grep -E "^($PA|$PB) " "$T/fleet.full" > "$H/fleet.conf"
lane
cp "$T/fleet.full" "$H/fleet.conf"
check "S20 rc 0" '[ "$LRC" = 0 ]'
check "S20 the ok project files" 'grep -q "status=ok .*filed=1" <<<"$(pline "$PA")"'
check "S20 the other is no-tracker and sends nothing" 'grep -q "status=no-tracker" <<<"$(pline "$PB")" && [ "$(creates)" = 1 ]'
check "S20 exactly one warn alert, naming only the no-tracker project" \
  '[ "$(grep -c -- "--severity warn" "$T/alerts.log")" = 1 ] && grep -q "$PB=no-tracker" "$T/alerts.log" && ! grep -q "$PA=" "$T/alerts.log"'
check "S20 the run summary line" 'grep -q "box=box-a projects=2 ok=1 skipped=0 filed=1 failed=0 dry_run=0" <<<"$(tail -1 "$H/logs/hot-files-split-ticket.log")"'

# ── S21: no readable template ───────────────────────────────────────────────
newp s21; run_ok "$P"; row "$P" file bin/x.sh 30 3
mv "$TPL_H" "$T/tpl.away"
LARGS="--project $P" lane
mv "$T/tpl.away" "$TPL_H"
check "S21 no template: rc 0, status=error naming the template, 0 creates, no ledger row (got: $(pline "$P"))" \
  '[ "$LRC" = 0 ] && grep -q "status=error .*filed=0 .*detail=no readable ticket template catalog/ticket-templates/hot-file-split-ticket.md" <<<"$(pline "$P")" && [ "$(creates)" = 0 ] && [ -z "$(lstatus "$P bin/x.sh")" ]'
check "S21 the alert names the project as error" 'grep -q -- "--severity warn" "$T/alerts.log" && grep -q "$P=error" "$T/alerts.log"'

# ── L1-L4 ────────────────────────────────────────────────────────────────────
newp l1; run_ok "$P"; row "$P" file bin/x.sh 30 3
exec 9>"$H/locks/hot-files-split-ticket.lock"; flock -n 9
LARGS="--project $P" lane
exec 9>&-
check "L1 held lock: rc 0, skip: already running, no request" \
  '[ "$LRC" = 0 ] && grep -q "already running" <<<"$(tail -1 "$H/logs/hot-files-split-ticket.log")" && ! grep -q "^GET /api/hot-files" "$T/req.log"'
: > "$H/flags/lane-off-hot-files-split-ticket"
LARGS="--project $P" lane
rm -f "$H/flags/lane-off-hot-files-split-ticket"
check "L2 lane-off flag: rc 0, no request, no create" '[ "$LRC" = 0 ] && ! grep -q "^GET /api/hot-files" "$T/req.log" && [ "$(creates)" = 0 ]'
: > "$T/req.log"
LARGS="--dry-run --project $P" lane
check "L3 dry-run: would: file, 0 creates, 0 ledger writes, no alert" \
  'grep -q "would: file '"'"'Split or generate bin/x.sh \[" "$H/logs/hot-files-split-ticket.log" && [ "$(creates)" = 0 ] && [ "$(ledger_puts)" = 0 ] && [ ! -s "$T/alerts.log" ]'
LARGS="--project other" lane
check "L4 --project off this box is rc 2" '[ "$LRC" = 2 ]'
LARGS="--bogus" lane
check "L4 a bad flag is rc 2" '[ "$LRC" = 2 ]'

check "no gh call anywhere in the suite" '[ ! -e "$T/gh.called" ]'
done_
