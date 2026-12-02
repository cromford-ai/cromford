#!/bin/bash
# tests/table-report.bh-11259-test.sh — BH-11259 (BH-9925 slice C2): the weekly
# table report in the hot-files lane, from each project's own read-only query.
#
# The REAL bin/hot-files-fleet.sh runs the REAL bin/table-report.sh, which runs
# the REAL bin/lib/table-report.mjs in a fixture checkout and PUTs through the
# REAL bin/jobs-client.sh to the REAL worker over one file-backed node:sqlite DB
# (a fake `curl` on PATH hands each request to worker.fetch, the
# tests/hot-files-fleet.bh-9925-test.sh pattern). The project database is a
# fixture `pg` module in the fixture checkout's node_modules: no database and
# no network. bin/lane-alert.sh is a stub that records its arguments.
#   F1 TABLE_REPORT_WEEKDAY = today: one lane run stores status rows for alpha and beta
#   F2 alpha's fixture DB: 3 old empty tables, 1 new empty, 1 of unknown age,
#      1 table of 41 columns, 3 idle crons, 1 dry-run job -> exactly those rows;
#      the read is BEGIN READ ONLY .. ROLLBACK; summary lists alpha; no gh call;
#      the DSN reaches no log
#   F3 bad registry rows -> `error` naming the field; beta with no row ->
#      not-configured; a row whose DSN env is unset -> no-dsn
#   F4 3 idle crons -> exactly 1 lane-alert call, id table-report-idle-crons:alpha;
#      a second run -> again one call with the same id (lane-alert.sh keeps the
#      id open and counts the repeat), never one per job
#   F5 idle list empty -> one --resolve; an idle read that fails -> no alert, no resolve
#   F6 worker down -> `alpha=table-report` in the one BADLIST warn alert, nothing stored
#   F7 the read past TABLE_REPORT_TIMEOUT_S -> every DB section `timeout`, old rows kept
#   F8 another weekday, 0, a settings row -> no table-report PUT; a bad knob ->
#      `error` naming it; the knob fragments carry the defaults; --dry-run sends nothing
#   G1-G3 the digest block: one line per measured project and a "not configured"
#      line; nothing outside the window; a failed read -> no block, one note line
# Also runs node --test on tests/table-report-judge.bh-11259.test.mjs and
# worker/jobs/test/table-report-route.bh-11259.test.js.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/table-report.bh-11259-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/jobs-schema.sh" && jobs_schema_render || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
"$DIR/bin/llm-sites-build.sh" --compose --repo "$DIR" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
done_() { echo "table-report.bh-11259: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
TAB=$'\t'

LANE="$DIR/bin/hot-files-fleet.sh"
WRITER="$DIR/bin/table-report.sh"
READER="$DIR/bin/lib/table-report.mjs"
ROUTE="$DIR/worker/jobs/src/routes/table-report.js"
DIGEST="$DIR/bin/lib/daily-digest-table-report.sh"
KD="$DIR/catalog/lanes.d/hot-files-fleet.knobs.d"
for f in "$WRITER" "$READER" "$ROUTE" "$DIGEST"; do [ -f "$f" ] && ok || bad "missing $f"; done
check "the lane runs bin/table-report.sh on TABLE_REPORT_WEEKDAY" 'grep -q "TABLE_REPORT_WEEKDAY" "$LANE" && grep -q "bin/table-report.sh" "$LANE"'
check "the digest sources the table-report block" 'grep -q "daily-digest-table-report.sh" "$DIR/bin/daily-digest.sh" && grep -q "dg_table_report_section" "$DIR/bin/daily-digest.sh"'

# F8 (registry half): each knob fragment carries its default and range.
kn() { jq -r "[.default, .min, .max] | map(tostring) | join(\" \")" "$KD/$1.json" 2>/dev/null; }
for k in "TABLE_REPORT_WEEKDAY 1 0 7" "TABLE_REPORT_EMPTY_AGE_DAYS 30 1 3650" "TABLE_REPORT_WIDE_COLUMNS 40 1 1600" \
         "TABLE_REPORT_IDLE_DAYS 7 1 365" "TABLE_REPORT_DRYRUN_DAYS 7 1 365" "TABLE_REPORT_TIMEOUT_S 600 30 7200" \
         "TABLE_REPORT_STATEMENT_TIMEOUT_MS 30000 1000 600000" "TABLE_REPORT_BATCH 100 1 1000" \
         "TABLE_REPORT_PUT_ROWS_MAX 500 1 500" "TABLE_REPORT_LIST_MAX 500 1 500"; do
  read -r KN KDEF KMIN KMAX <<<"$k"
  check "F8 knob $KN default $KDEF range $KMIN..$KMAX (got: $(kn "$KN"))" '[ "$(kn "$KN")" = "$KDEF $KMIN $KMAX" ]'
done
check "F8 TABLE_REPORT_WEEKDAY 0 means off" '[ "$(jq -r .zero_means "$KD/TABLE_REPORT_WEEKDAY.json")" = off ]'

if ! command -v node >/dev/null 2>&1 || ! node -e 'require("node:sqlite")' >/dev/null 2>&1; then
  echo "table-report: SKIPPED, this node has no node:sqlite (CI's worker/jobs job runs the route suite)"
  done_
fi

HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --root "$DIR" --write >"$T/lb.out" 2>&1 \
  || bad "catalog/lanes.json could not be composed: $(cat "$T/lb.out")"

if node --test "$DIR/tests/table-report-judge.bh-11259.test.mjs" >"$T/judge.out" 2>&1; then ok
else
  bad "judge suite: $(grep -E 'not ok' "$T/judge.out" | head -5)"
  grep -E 'Error|expected|actual' "$T/judge.out" | head -30 | sed 's/^/  judge: /'
fi
if (cd "$DIR/worker/jobs" && node --test test/table-report-route.bh-11259.test.js >"$T/route.out" 2>&1); then ok
else
  bad "worker route suite: $(grep -E 'not ok' "$T/route.out" | head -5)"
  grep -E 'Error|expected|actual' "$T/route.out" | head -30 | sed 's/^/  route: /'
fi

export CH_T="$T" CH_DB="$T/d1.sqlite" NODE_OPTIONS=--no-warnings CH_SHIFT_MS=0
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
const shift = Number(process.env.CH_SHIFT_MS || 0);
if (shift) {
  const D = Date;
  globalThis.Date = class extends D {
    constructor(...a) { if (a.length) super(...a); else super(D.now() + shift); }
    static now() { return D.now() + shift; }
  };
}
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
  const r = db.prepare(process.argv[1]).all();
  for (const row of r) console.log(Object.values(row).map((v) => v === null ? "NULL" : v).join("\t"));' "$1"; }

mkdir -p "$T/fakebin"
cat >"$T/fakebin/curl" <<'STUB'
#!/bin/bash
URL=""; BODY=""; M=GET
while [ $# -gt 0 ]; do
  case "$1" in --data-binary|-d|--data) BODY="$2"; shift 2 ;; -X) M="$2"; shift 2 ;; http*://*) URL="$1"; shift ;; *) shift ;; esac
done
case "$URL" in https://jobs.test*) ;; *) exit 22 ;; esac
case "$BODY" in @-) BODY=$(cat) ;; @*) BODY=$(cat "${BODY#@}") ;; esac
printf '%s %s\n' "$M" "${URL#https://jobs.test}" >> "$CH_T/req.log"
printf '%s\n' "$BODY" >> "$CH_T/bodies.log"
[ -e "$CH_T/outage" ] && exit 7
exec flock "$CH_DB.lock" node "$CH_T/drv.mjs" "$M" "$URL" "$BODY"
STUB
# Any gh call is recorded: the report files no ticket.
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$CH_T/gh.log"\nexit 1\n' > "$T/fakebin/gh"
# TR_TIMEOUT_OVERRIDE shortens ONLY the reader's wall clock, with the real
# timeout(1), so F7 is a real kill in 1 s instead of the 30 s knob minimum.
REAL_TIMEOUT=$(command -v timeout)
cat >"$T/fakebin/timeout" <<STUB
#!/bin/bash
if [ -n "\${TR_TIMEOUT_OVERRIDE:-}" ] && [[ "\${6:-}" == *table-report.mjs ]]; then shift; exec "$REAL_TIMEOUT" "\$TR_TIMEOUT_OVERRIDE" "\$@"; fi
exec "$REAL_TIMEOUT" "\$@"
STUB
chmod +x "$T/fakebin/curl" "$T/fakebin/gh" "$T/fakebin/timeout"

# ── the scratch harness on box "box-a" ───────────────────────────────────────
H="$T/h"
mkdir -p "$H/bin/lib" "$H/logs" "$H/flags" "$H/locks" "$H/state" "$H/env" "$H/catalog/table-report.d"
: > "$H/env/global.env"
cat > "$H/bin/lane-alert.sh" <<'LA'
#!/bin/bash
printf '%s\n' "$*" >> "$CH_T/alerts.log"
LA
chmod +x "$H/bin/lane-alert.sh"
for s in bin/hot-files-fleet.sh bin/table-report.sh bin/jobs-client.sh; do
  scratch_install_closure "$s" "$H" >/dev/null || bad "closure: $s"
done
cp "$DIR/bin/hot-files.sh" "$DIR/bin/fleet-conf.sh" "$DIR/bin/box-for.sh" "$DIR/bin/table-report.sh" "$H/bin/"
cp "$DIR/bin/lib/table-report.mjs" "$H/bin/lib/"
cp "$DIR/catalog/lanes.json" "$H/catalog/lanes.json" || bad "no composed catalog/lanes.json"
for f in bin/table-report.sh bin/lib/table-report.mjs bin/lib/signal-source.sh bin/lib/env-path.sh bin/lib/lane-gate.sh; do
  [ -f "$H/$f" ] || bad "closure did not install $f"
done
cat > "$H/fleet.conf" <<'EOF'
alpha  example-org/alpha  https://alpha.invalid  -  0  box-a  -
beta   example-org/beta   https://beta.invalid   -  0  box-a  -
EOF
DSN='postgresql://reader:s3cretPW42@db.invalid:5432/alpha'
printf 'TABLE_REPORT_DATABASE_URL=%s\n' "$DSN" > "$H/env/alpha.env"
REPOS="$T/repos"; mkdir -p "$REPOS" "$T/src" "$T/origin"

# ── fixture repos with migrations: alpha's first file 400 days old, one 2 days old
NOW=$(date +%s)
iso_ago() { date -u -d "@$((NOW - $1*86400))" +%Y-%m-%dT%H:%M:%SZ; }
g() { git -C "$1" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false "${@:2}"; }
commit_at() { local r=$1 d=$2 msg=$3
  g "$r" add -A; GIT_AUTHOR_DATE="@$((NOW - d*86400)) +0000" GIT_COMMITTER_DATE="@$((NOW - d*86400)) +0000" g "$r" commit -q -m "$msg" >/dev/null 2>&1; }
for p in alpha beta; do
  R="$T/src/$p"; git init -q -b main "$R"; echo base > "$R/README.md"; commit_at "$R" 400 init
done
A="$T/src/alpha"
mkdir -p "$A/db/migrations/001" "$A/db/migrations/002"
cat > "$A/db/migrations/001/migration.sql" <<'EOF'
CREATE TABLE "public"."old_a" (id int);
create table old_b (id int);
CREATE TABLE IF NOT EXISTS old_c (id int);
CREATE TABLE "Member" (id int);
EOF
commit_at "$A" 400 "migration 1 (#1)"
echo 'CREATE TABLE new_empty (id int);' > "$A/db/migrations/002/migration.sql"
commit_at "$A" 2 "migration 2 (#2)"
for p in alpha beta; do
  git clone -q --bare "$T/src/$p" "$T/origin/$p.git"
  git clone -q "$T/origin/$p.git" "$REPOS/$p"
done

# ── the fixture pg module in alpha's checkout (git-ignored by nothing: it is untracked)
mkdir -p "$REPOS/alpha/node_modules/pg"
echo '{"name":"pg","version":"0.0.0-fixture","main":"index.js"}' > "$REPOS/alpha/node_modules/pg/package.json"
cat > "$REPOS/alpha/node_modules/pg/index.js" <<'PG'
// Fixture pg: answers from $TR_PG_FIXTURE, records each statement in $TR_PG_LOG.
const fs = require('fs');
const log = (s) => fs.appendFileSync(process.env.TR_PG_LOG, `${s}\n`);
class Client {
  constructor(opts) { this.opts = opts; this.fx = JSON.parse(fs.readFileSync(process.env.TR_PG_FIXTURE, 'utf8')); }
  async connect() {
    if (this.fx.connectError) throw new Error(`${this.fx.connectError} ${this.opts.connectionString}`);
    log(`CONNECT dsn_ok=${this.opts.connectionString === process.env.TR_EXPECT_DSN}`);
  }
  async query(sql, params) {
    const s = sql.replace(/\s+/g, ' ').trim();
    log(s);
    const fx = this.fx;
    if (/pg_class/.test(s)) {
      if (fx.sleepMs) await new Promise((r) => setTimeout(r, fx.sleepMs));
      return { rows: fx.tables.filter((t) => params[0].includes(t.schema)).map((t) => ({ schema: t.schema, name: t.name, columns: t.columns })) };
    }
    if (/EXISTS \(SELECT 1 FROM/.test(s)) {
      const out = [];
      for (const m of s.matchAll(/SELECT (\d+) AS i, EXISTS \(SELECT 1 FROM "((?:[^"]|"")+)"\."((?:[^"]|"")+)"/g)) {
        out.push({ i: Number(m[1]), has: fx.full.includes(m[3].replace(/""/g, '"')) });
      }
      return { rows: out };
    }
    if (/FROM job_runs/.test(s)) { if (fx.cronError) throw new Error(fx.cronError); return { rows: fx.cron }; }
    if (/FROM retention_jobs/.test(s)) return { rows: fx.retention };
    return { rows: [] };
  }
  async end() { log('END'); }
}
module.exports = { Client };
PG
cp -r "$REPOS/alpha/node_modules/pg" "$T/pgmod"
FX="$T/pg-fixture.json"
fixture() { # fixture <cron rows json> [extra jq]
  jq -n --argjson cron "$1" --arg r20 "$(iso_ago 20)" --arg r60 "$(iso_ago 60)" "{
    tables: [
      {schema: \"public\", name: \"old_a\", columns: 2}, {schema: \"public\", name: \"old_b\", columns: 2},
      {schema: \"public\", name: \"old_c\", columns: 2}, {schema: \"public\", name: \"new_empty\", columns: 2},
      {schema: \"public\", name: \"unknown_empty\", columns: 2}, {schema: \"public\", name: \"Member\", columns: 41},
      {schema: \"public\", name: \"small\", columns: 3}, {schema: \"other\", name: \"hidden\", columns: 90}],
    full: [\"Member\", \"small\"],
    cron: \$cron,
    retention: [{job: \"purge-x\", dry_run: true, released_at: \$r20}, {job: \"purge-y\", dry_run: false, released_at: \$r60}]
  } ${2:+| $2}" > "$FX"
}
IDLE3="[{\"job\":\"sync-a\",\"runs\":7,\"rows_written\":0,\"first_run_at\":\"$(iso_ago 30)\"},
        {\"job\":\"sync-b\",\"runs\":7,\"rows_written\":0,\"first_run_at\":\"$(iso_ago 30)\"},
        {\"job\":\"sync-c\",\"runs\":2,\"rows_written\":0,\"first_run_at\":\"$(iso_ago 9)\"},
        {\"job\":\"sync-d\",\"runs\":7,\"rows_written\":12,\"first_run_at\":\"$(iso_ago 30)\"}]"
fixture "$IDLE3"
REGROW='{"project":"alpha","engine":"postgres","dsn_env":"TABLE_REPORT_DATABASE_URL","schemas":["public"],
  "migrations":["db/migrations/*/migration.sql"],
  "cron_runs_sql":"SELECT job, count(*) AS runs, sum(rows_written) AS rows_written, min(started_at) AS first_run_at FROM job_runs WHERE started_at >= $1 GROUP BY job",
  "retention_sql":"SELECT job, dry_run, released_at FROM retention_jobs;"}'
setrow() { printf '%s\n' "$1" > "$H/catalog/table-report.d/alpha.json"; }
setrow "$REGROW"

export PATH="$T/fakebin:$PATH"
TODAY=$(date -u +%u)
OTHER=$(( TODAY % 7 + 1 ))
lane() { env -u TABLE_REPORT_WEEKDAY -u TABLE_REPORT_WIDE_COLUMNS -u TABLE_REPORT_TIMEOUT_S -u TABLE_REPORT_DATABASE_URL \
  HARNESS="$H" FLEET_CONF="$H/fleet.conf" REPOS_ROOT="$REPOS" BOX_NAME=box-a \
  HARNESS_SECRET=s JOBS_URL=https://jobs.test JOBS_RETRIES=0 JOBS_RETRY_SLEEP=0 JOBS_TIMEOUT=60 JOBS_ALERT=0 \
  JOBS_BOX=box-a LANE_GATE_CACHE_S=3600 TR_PG_FIXTURE="$FX" TR_PG_LOG="$T/pg.log" TR_EXPECT_DSN="$DSN" \
  TABLE_REPORT_WEEKDAY="${WD:-$TODAY}" "$@" bash "$H/bin/hot-files-fleet.sh" ${LARGS:-} >"$T/lane.out" 2>"$T/lane.err"; LRC=$?; }
# The settings cache lives an hour (one GET per run, not one per knob read);
# every settings change and every outage drops it, so the next run reads fresh.
nocache() { rm -f "$H/state/settings-cache.json" "$H/state/lane-gate/.settings-miss"; }
setting() { sql "$1" >/dev/null; nocache; }
hits() { sql "SELECT section, name, IFNULL(value, '-'), IFNULL(age_days, '-') FROM table_report_rows WHERE project = '$1' AND section <> 'status' ORDER BY section, name"; }
states() { sql "SELECT name || '=' || state FROM table_report_rows WHERE project = '$1' AND section = 'status' ORDER BY name" | tr '\n' ' ' | sed 's/ $//'; }
stcol() { sql "SELECT $3 FROM table_report_rows WHERE project = '$1' AND section = 'status' AND name = '$2'"; }
trputs() { grep -c '^PUT /api/table-report' "$T/req.log" 2>/dev/null || true; }
getapi() { (cd "$T" && node "$T/drv.mjs" GET "https://jobs.test$1" '' | sed '$d'); }
idle_alerts() { grep -c -- "--id table-report-idle-crons:alpha" "$T/alerts.log" 2>/dev/null || true; }

# ── F1 / F2 ──────────────────────────────────────────────────────────────────
: > "$T/alerts.log"; : > "$T/req.log"; : > "$T/pg.log"
lane
check "F1 lane rc 0 (rc=$LRC: $(head -c 300 "$T/lane.err"))" '[ "$LRC" = 0 ]'
check "F1 one table-report PUT per project (got $(trputs))" '[ "$(trputs)" = 2 ]'
check "F1 the hot-files list is still stored for alpha" '[ "$(sql "SELECT status FROM hot_file_runs WHERE project = '"'alpha'"'")" = ok ]'
check "F1 beta has no registry row: all four sections not-configured (got: $(states beta))" \
  '[ "$(states beta)" = "dry-run-retention=not-configured empty-table=not-configured idle-cron=not-configured wide-table=not-configured" ]'
check "F2 alpha all four sections ok (got: $(states alpha))" \
  '[ "$(states alpha)" = "dry-run-retention=ok empty-table=ok idle-cron=ok wide-table=ok" ]'
EXP=$(printf '%s\n' "dry-run-retention${TAB}purge-x${TAB}20${TAB}-" \
  "empty-table${TAB}old_a${TAB}-${TAB}400" "empty-table${TAB}old_b${TAB}-${TAB}400" "empty-table${TAB}old_c${TAB}-${TAB}400" \
  "idle-cron${TAB}sync-a${TAB}7${TAB}-" "idle-cron${TAB}sync-b${TAB}7${TAB}-" "idle-cron${TAB}sync-c${TAB}2${TAB}-" \
  "wide-table${TAB}Member${TAB}41${TAB}-")
check "F2 alpha's rows are exactly the judged ones (got: $(hits alpha | tr '\n' '|'))" '[ "$(hits alpha)" = "$EXP" ]'
check "F2 the empty table of unknown age is counted, not listed" \
  '[ "$(stcol alpha empty-table detail)" = "1 empty table of unknown age" ] && [ "$(stcol alpha empty-table value)" = 3 ]'
check "F2 the 2-day-old empty table and the table in an unlisted schema are not listed" '! grep -q -e new_empty -e hidden <<<"$(hits alpha)"'
check "F2 the read is one read-only transaction: BEGIN READ ONLY first, SET LOCAL, ROLLBACK last" \
  '[ "$(sed -n 2p "$T/pg.log")" = "BEGIN READ ONLY" ] && [ "$(sed -n 3p "$T/pg.log")" = "SET LOCAL statement_timeout = 30000" ] && [ "$(grep -v -e ^CONNECT -e ^END "$T/pg.log" | tail -1)" = ROLLBACK ]'
check "F2 every other statement is a SELECT (nothing writes, nothing drops)" \
  '[ -z "$(grep -v -e ^CONNECT -e ^END -e "^BEGIN READ ONLY$" -e "^SET LOCAL statement_timeout" -e "^ROLLBACK$" -e "^SELECT " "$T/pg.log")" ]'
check "F2 the reader got the DSN from <env-dir>/alpha.env" 'grep -q "^CONNECT dsn_ok=true" "$T/pg.log"'
check "F2 the DSN reaches no log, no request body and no output" \
  '! grep -rqF "s3cretPW42" "$H/logs" "$T/req.log" "$T/bodies.log" "$T/lane.out" "$T/lane.err" "$T/alerts.log"'
check "F2 no gh call: the report files no ticket" '[ ! -s "$T/gh.log" ]'
check "F2 log line per project" 'grep -q "project=alpha table-report stored=8 sections=ok,ok,ok,ok" "$H/logs/hot-files.log" && grep -q "project=beta table-report stored=0 sections=not-configured" "$H/logs/hot-files.log"'
check "F2 summary line counts the reports" 'grep -q "projects=2 ok=2 failed=0 skipped=0 table_reports=2 table_report_failed=0" <<<"$(tail -1 "$H/logs/hot-files.log")"'
G=$(getapi "/api/table-report?project=alpha")
check "F2 GET answers alpha's rows (got: $(head -c 200 <<<"$G"))" \
  '[ "$(jq -r ".rows[] | [.section, .name, (.value // \"-\" | tostring), (.age_days // \"-\" | tostring)] | @tsv" <<<"$G")" = "$EXP" ] && [ "$(jq -r .total <<<"$G")" = 8 ]'
S=$(getapi "/api/table-report/summary?since=$(iso_ago 1)")
check "F2 the summary lists alpha and beta (got: $(head -c 300 <<<"$S"))" \
  '[ "$(jq -r "[.projects[].project] | join(\",\")" <<<"$S")" = "alpha,beta" ] && [ "$(jq -r ".projects[0].sections[\"idle-cron\"].found" <<<"$S")" = 3 ]'

# ── F4 (the alert half of F2's run, then a second run) ───────────────────────
check "F4 3 idle crons -> exactly 1 lane-alert call for alpha (got $(idle_alerts))" '[ "$(idle_alerts)" = 1 ]'
check "F4 the alert is warn, one line naming the jobs, never one per job" \
  'grep -- "--id table-report-idle-crons:alpha" "$T/alerts.log" | grep -q -- "--severity warn" && grep -q "alpha: 3 crons wrote 0 rows on every run for 7 days: sync-a, sync-b, sync-c" "$T/alerts.log"'
check "F4 no other alert (beta is not configured, nothing failed)" '[ "$(wc -l < "$T/alerts.log")" = 1 ]'
lane
check "F4 a second run: again exactly one call, the same stable id (lane-alert.sh counts the repeat)" '[ "$(idle_alerts)" = 2 ] && [ "$(wc -l < "$T/alerts.log")" = 2 ]'
check "F4 a rerun on the same day keeps the same rows" '[ "$(hits alpha)" = "$EXP" ]'

# ── F5 ───────────────────────────────────────────────────────────────────────
fixture "[{\"job\":\"sync-a\",\"runs\":7,\"rows_written\":3,\"first_run_at\":\"$(iso_ago 30)\"}]"
: > "$T/alerts.log"
lane
check "F5 the idle list is empty: one --resolve for alpha, no new alert" \
  '[ "$(wc -l < "$T/alerts.log")" = 1 ] && grep -q -- "--resolve --id table-report-idle-crons:alpha" "$T/alerts.log"'
check "F5 the idle rows are gone, status ok with 0 found" '! grep -q "^idle-cron" <<<"$(hits alpha)" && [ "$(stcol alpha idle-cron value)" = 0 ]'
fixture "$IDLE3" '.cronError = "relation job_runs does not exist"'
: > "$T/alerts.log"
lane
check "F5 an idle read that fails is error, with no alert and no resolve" \
  '[ "$(stcol alpha idle-cron state)" = error ] && [ ! -s "$T/alerts.log" ]'
check "F5 the failed read is error, not 0 found" '[ "$(stcol alpha idle-cron value)" = NULL ]'
check "F5 the failure is the transaction's: the retention read after it is error too" '[ "$(stcol alpha dry-run-retention state)" = error ]'
fixture "$IDLE3"
lane
check "F5 back to ok: idle crons again" '[ "$(stcol alpha idle-cron state)" = ok ] && [ "$(stcol alpha idle-cron value)" = 3 ]'

# ── F3 ───────────────────────────────────────────────────────────────────────
for bad_ in "project:$(jq -c '.project = "beta"' <<<"$REGROW")" \
            "cron_runs_sql:$(jq -c '.cron_runs_sql = "SELECT 1; DELETE FROM job_runs"' <<<"$REGROW")" \
            "dsn_env:$(jq -c '.dsn_env = "lower_case"' <<<"$REGROW")" \
            "engine:$(jq -c '.engine = "mysql"' <<<"$REGROW")"; do
  field=${bad_%%:*}; setrow "${bad_#*:}"
  : > "$T/pg.log"
  LARGS="--project alpha" lane
  check "F3 a bad $field -> every section error naming it (got: $(states alpha); $(stcol alpha wide-table detail))" \
    '[ "$(states alpha)" = "dry-run-retention=error empty-table=error idle-cron=error wide-table=error" ] && grep -q "bad $field" <<<"$(stcol alpha wide-table detail)"'
  check "F3 a bad $field never reaches the database" '[ ! -s "$T/pg.log" ]'
  check "F3 a bad $field keeps the last good rows" '[ "$(hits alpha)" = "$EXP" ]'
done
setrow "$(jq -c '.dsn_env = "OTHER_DSN"' <<<"$REGROW")"
LARGS="--project alpha" lane
check "F3 a DSN env that is unset -> no-dsn naming it (got: $(states alpha))" \
  '[ "$(states alpha)" = "dry-run-retention=no-dsn empty-table=no-dsn idle-cron=no-dsn wide-table=no-dsn" ] && grep -q OTHER_DSN <<<"$(stcol alpha idle-cron detail)"'
setrow "$(jq -c 'del(.cron_runs_sql, .retention_sql)' <<<"$REGROW")"
: > "$T/alerts.log"
LARGS="--project alpha" lane
check "F3 a row with no registry SQL: those two sections not-configured, the catalog ones ok (got: $(states alpha))" \
  '[ "$(states alpha)" = "dry-run-retention=not-configured empty-table=ok idle-cron=not-configured wide-table=ok" ]'
check "F3 a not-configured idle section neither alerts nor resolves" '[ ! -s "$T/alerts.log" ]'
setrow "$REGROW"
scratch_rm "$REPOS/alpha/node_modules"
LARGS="--project alpha" lane
check "F3 no pg in the checkout -> no-driver (got: $(states alpha))" \
  '[ "$(states alpha)" = "dry-run-retention=no-driver empty-table=no-driver idle-cron=no-driver wide-table=no-driver" ]'
mkdir -p "$REPOS/alpha/node_modules"; cp -r "$T/pgmod" "$REPOS/alpha/node_modules/pg"
LARGS="--project alpha" lane
check "F3 the driver back: ok again" '[ "$(states alpha)" = "dry-run-retention=ok empty-table=ok idle-cron=ok wide-table=ok" ]'

# ── F6 ───────────────────────────────────────────────────────────────────────
BEFORE=$(hits alpha); BEFORE_ST=$(states alpha)
: > "$T/req.log"; : > "$T/outage"; : > "$T/alerts.log"
lane
rm -f "$T/outage"; nocache
check "F6 outage: lane rc 0" '[ "$LRC" = 0 ]'
check "F6 outage: a table-report PUT was attempted" '[ "$(trputs)" -ge 1 ]'
check "F6 outage: ONE warn alert names alpha=table-report and beta=table-report" \
  '[ "$(wc -l < "$T/alerts.log")" = 1 ] && grep -q "alpha=table-report" "$T/alerts.log" && grep -q "beta=table-report" "$T/alerts.log"'
check "F6 outage: the log says FAILED, never stored" 'grep -q "project=alpha table-report FAILED" "$H/logs/hot-files.log" && ! grep -q "stored" <<<"$(tail -5 "$H/logs/hot-files.log")"'
check "F6 outage: nothing stored, no idle alert" '[ "$(hits alpha)" = "$BEFORE" ] && [ "$(states alpha)" = "$BEFORE_ST" ] && [ "$(idle_alerts)" = 0 ]'

# ── F7 ───────────────────────────────────────────────────────────────────────
OK_AT=$(stcol alpha wide-table last_ok_at)
fixture "$IDLE3" '.sleepMs = 5000'
CH_SHIFT_MS=86400000 TR_TIMEOUT_OVERRIDE=1 LARGS="--project alpha" lane
fixture "$IDLE3"
check "F7 past the wall clock: every DB section timeout (got: $(states alpha))" \
  '[ "$(states alpha)" = "dry-run-retention=timeout empty-table=timeout idle-cron=timeout wide-table=timeout" ]'
check "F7 old rows kept, last_ok_at kept" '[ "$(hits alpha)" = "$EXP" ] && [ "$(stcol alpha wide-table last_ok_at)" = "$OK_AT" ]'
check "F7 the detail names the wall clock" 'grep -q "ran past" <<<"$(stcol alpha wide-table detail)"'
check "F7 a timeout neither alerts nor resolves" '[ "$(idle_alerts)" = 0 ] && ! grep -q -- --resolve "$T/alerts.log"'

# ── F8 ───────────────────────────────────────────────────────────────────────
: > "$T/req.log"
WD=$OTHER lane
check "F8 another weekday: no table-report PUT, hot files still stored" '[ "$(trputs)" = 0 ] && [ "$(grep -c "^PUT /api/hot-files" "$T/req.log")" = 2 ]'
WD=0 lane
check "F8 weekday 0 is off" '[ "$(trputs)" = 0 ]'
WD=9 lane
check "F8 weekday 9 is refused with one log line, no report" '[ "$(trputs)" = 0 ] && grep -q "TABLE_REPORT_WEEKDAY=9 is not a whole number in 0..7" "$H/logs/hot-files.log"'
setting "INSERT INTO settings (key, value, note, actor, updated_at) VALUES ('lane.hot-files-fleet.table_report_weekday', '$OTHER', 'test', 'operator', '2026-12-01T00:00:00Z')"
lane
check "F8 a settings row wins over the env: no report today" '[ "$(trputs)" = 0 ]'
setting "DELETE FROM settings WHERE key = 'lane.hot-files-fleet.table_report_weekday'"
LARGS="--project alpha" lane TABLE_REPORT_WIDE_COLUMNS=0
check "F8 TABLE_REPORT_WIDE_COLUMNS=0 -> every section error naming the knob (got: $(stcol alpha wide-table detail))" \
  '[ "$(states alpha)" = "dry-run-retention=error empty-table=error idle-cron=error wide-table=error" ] && grep -q TABLE_REPORT_WIDE_COLUMNS <<<"$(stcol alpha wide-table detail)"'
setting "INSERT INTO settings (key, value, note, actor, updated_at) VALUES ('lane.hot-files-fleet.alpha.table_report_wide_columns', '45', 'test', 'operator', '2026-12-01T00:00:00Z')"
LARGS="--project alpha" lane
check "F8 a project settings row WIDE_COLUMNS=45: Member (41) is no longer wide" \
  '[ "$(stcol alpha wide-table state)" = ok ] && [ "$(stcol alpha wide-table value)" = 0 ]'
setting "DELETE FROM settings WHERE key = 'lane.hot-files-fleet.alpha.table_report_wide_columns'"
LARGS="--project alpha" lane
: > "$T/req.log"; : > "$T/alerts.log"
LARGS="--dry-run --project alpha" lane
check "F8 --dry-run: rc 0, no PUT at all (got: $(sort -u "$T/req.log" | tr '\n' '|')), no alert" '[ "$LRC" = 0 ] && ! grep -q "^PUT " "$T/req.log" && [ ! -s "$T/alerts.log" ]'
check "F8 --dry-run prints alpha's table-report body on stderr; stdout stays the hot-files body" \
  'jq -e "select(.sections) | .project == \"alpha\" and ([.sections[].state] == [\"ok\",\"ok\",\"ok\",\"ok\"])" <(sed -n "/^{/,/^}/p" "$T/lane.err") >/dev/null 2>&1 && ! grep -q "\"sections\"" "$T/lane.out"'

# ── G1-G3: the digest block ──────────────────────────────────────────────────
digest() { (
  export HARNESS="$H" HARNESS_SECRET=s JOBS_URL=https://jobs.test JOBS_RETRIES=0 JOBS_RETRY_SLEEP=0 JOBS_TIMEOUT=60 JOBS_ALERT=0
  note() { printf '%s\n' "$*" >> "$T/notes.log"; }
  . "$H/bin/jobs-client.sh" || exit 1
  . "$DIGEST" || exit 1
  dg_table_report_section "$1"
) }
: > "$T/notes.log"
D1=$(digest $((NOW + 86400)))
check "G1 the day after: the block, one line for alpha (got: $(tr '\n' '|' <<<"$D1"))" \
  '[ "$(sed -n 1p <<<"$D1")" = "Table report (weekly)" ] && grep -qx -- "- alpha: 3 empty tables older than the age limit, 1 wide table, 3 idle crons, 1 retention job in dry run" <<<"$D1"'
check "G2 beta is on the not configured line, not a project line" 'grep -qx "not configured: beta" <<<"$D1" && ! grep -q -- "- beta" <<<"$D1"'
D2=$(digest $((NOW + 9 * 86400)))
check "G3 no project ran in the window: no block" '[ -z "$D2" ]'
: > "$T/outage"
D3=$(digest $((NOW + 86400)))
rm -f "$T/outage"; nocache
check "G3 a failed read: no block, one note line" '[ -z "$D3" ] && [ "$(grep -c "table-report: GET /api/table-report/summary failed" "$T/notes.log")" = 1 ]'

done_
