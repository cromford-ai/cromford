#!/bin/bash
# tests/hot-files-fleet.bh-9925-test.sh — BH-9925 slice C0: every project's hot
# files and hot SQL functions measured daily, on the box that owns it, stored
# as rows.
#
# The REAL bin/hot-files-fleet.sh runs the REAL bin/hot-files.sh against
# fixture checkouts under a scratch REPOS_ROOT, and PUTs through the REAL
# bin/jobs-client.sh to the REAL worker (worker/jobs/src/index.js) over one
# file-backed node:sqlite DB: a fake `curl` on PATH hands each request to
# worker.fetch (the tests/conflict-hotspots-fleet.bh-5267-test.sh pattern).
# Each fixture repo has a bare `origin`, so the lane's fetch is a real one.
#   F1 one run stores rows for alpha and beta, each equal to the measurer's own
#      output; GET /api/hot-files returns them; the excluded lock file is not stored.
#   F2 a run on the next day (worker clock +1 day) replaces the rows with no
#      duplicates, and days_on_list is 2.
#   F3 gamma, owned by another box, gets no runs row.
#   F4 a shallow checkout: runs row `shallow`, rows kept, exactly one warn alert.
#   F5 a missing checkout is `no-checkout`; a worker outage logs FAILED, never stored.
#   F6 a measurer with no header is `error`, rows kept; a held lock exits 0
#      with `already running`; the lane-off-hot-files-fleet flag exits 0 with no PUT.
#   F7 a settings row HOT_FILES_SHARE_PCT=30 for alpha changes alpha's rows;
#      HOT_FILES_DAYS=0 makes the run `error` naming the knob; HOT_FILES_TOP=1
#      stores 1 row; --dry-run prints the body and sends no PUT; --project
#      off this box is rc 2; the lane registry row carries the knobs.
# Also runs the route suite (worker/jobs/test/hot-files-route.bh-9925.test.js).
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/hot-files-fleet.bh-9925-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/jobs-schema.sh" && jobs_schema_render || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
"$DIR/bin/llm-sites-build.sh" --compose --repo "$DIR" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
done_() { echo "hot-files-fleet.bh-9925: $PASS passed, $FAIL failed"; [ "$FAIL" -eq 0 ]; exit; }
command -v jq >/dev/null 2>&1 || { echo "FAIL: jq is required"; exit 1; }
TAB=$'\t'

LANE="$DIR/bin/hot-files-fleet.sh"
ROUTE="$DIR/worker/jobs/src/routes/hot-files.js"
REG="$DIR/catalog/lanes.d/hot-files-fleet.json"
for f in "$LANE" "$ROUTE" "$REG"; do [ -f "$f" ] && ok || bad "missing $f"; done

# F7 (registry half, needs no node): the lane row and its knobs.
check "F7 registry: id, script, daily cadence, flag switch, log" \
  'jq -e ".id == \"hot-files-fleet\" and .script == \"bin/hot-files-fleet.sh\" and .cadence == \"41 4 * * *\" and .switch.name == \"lane-off-hot-files-fleet\" and .stats.log == \"logs/hot-files.log\"" "$REG" >/dev/null 2>&1'
check "F7 registry: HOT_FILES_TOP 200 (1..500), HOT_FILES_TIMEOUT_S 900 (60..86400)" \
  'jq -e "[.knobs[] | select(.env == \"HOT_FILES_TOP\" and .default == 200 and .min == 1 and .max == 500)] | length == 1" "$REG" >/dev/null 2>&1 && jq -e "[.knobs[] | select(.env == \"HOT_FILES_TIMEOUT_S\" and .default == 900 and .min == 60 and .max == 86400)] | length == 1" "$REG" >/dev/null 2>&1'
check "F7 registry: HOT_FILES_FETCH_TIMEOUT_S 300 (10..3600); the route caps PUT_ROWS_MAX 500, LIST_DEFAULT 50, LIST_MAX 500 (1..500)" \
  'jq -e "[.knobs[] | select((.env == \"HOT_FILES_FETCH_TIMEOUT_S\" and .default == 300 and .min == 10 and .max == 3600) or (.env == \"HOT_FILES_PUT_ROWS_MAX\" and .default == 500 and .min == 1 and .max == 500) or (.env == \"HOT_FILES_LIST_DEFAULT\" and .default == 50 and .min == 1 and .max == 500) or (.env == \"HOT_FILES_LIST_MAX\" and .default == 500 and .min == 1 and .max == 500))] | length == 4" "$REG" >/dev/null 2>&1'
check "F7 registry: HOT_FILES_EXCLUDE is a lib knob read by bin/hot-files.sh with the code fallback's list" \
  '[ "$(jq -r .default "$DIR/catalog/lanes.d/_lib.hot-files.knobs.d/HOT_FILES_EXCLUDE.json")" = "$(sed -n "s/^HOT_FILES_EXCLUDE_DEFAULT='"'"'\(.*\)'"'"'$/\1/p" "$DIR/bin/hot-files.sh")" ]'
# A plain grep, not check's eval: under eval the `>> /root/...` text in the
# pattern runs as a traced command and reads as a redirect outside the temp
# root (the CI trace HIT on this line, batch draft #11237).
grep -q '^41 4 \* \* \* /root/harness/bin/hot-files-fleet.sh >> /root/harness/logs/hot-files.log 2>&1 ' "$DIR/cron/lanes/727-hot-files-fleet.cron" \
  && ok || bad "F7 cron line runs the lane daily at 04:41"

if ! command -v node >/dev/null 2>&1 || ! node -e 'require("node:sqlite")' >/dev/null 2>&1; then
  echo "hot-files-fleet: SKIPPED, this node has no node:sqlite (CI's worker/jobs job runs the route suite)"
  done_
fi
[ -f "$LANE" ] && [ -f "$ROUTE" ] || done_

HARNESS_TEST_SANDBOX=1 "$DIR/bin/lanes-build.sh" --root "$DIR" --write >"$T/lb.out" 2>&1 \
  || bad "catalog/lanes.json could not be composed: $(cat "$T/lb.out")"

if (cd "$DIR/worker/jobs" && node --test test/hot-files-route.bh-9925.test.js >"$T/route.out" 2>&1); then ok
else
  bad "worker route suite: $(grep -E 'not ok' "$T/route.out" | head -5)"
  grep -E 'Error|AssertionError|expected|actual|\+ |- ' "$T/route.out" | head -40 | sed 's/^/  route: /'
fi

export CH_T="$T" CH_DB="$T/d1.sqlite" NODE_OPTIONS=--no-warnings CH_SHIFT_MS=0
cat >"$T/init.mjs" <<EOF
import { readFileSync } from 'node:fs';
import { DatabaseSync } from 'node:sqlite';
const db = new DatabaseSync(process.env.CH_DB);
db.exec(readFileSync('$DIR/worker/jobs/schema.sql', 'utf8'));
EOF
# CH_SHIFT_MS moves the worker's clock, so a "next day" run is a real next day
# for the streak.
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
[ -e "$CH_T/outage" ] && exit 7
exec flock "$CH_DB.lock" node "$CH_T/drv.mjs" "$M" "$URL" "$BODY"
STUB
chmod +x "$T/fakebin/curl"

# ── the scratch harness on box "box-a" ───────────────────────────────────────
H="$T/h"
mkdir -p "$H/bin" "$H/logs" "$H/flags" "$H/locks" "$H/state" "$H/env"
: > "$H/env/global.env"
cat > "$H/bin/lane-alert.sh" <<'LA'
#!/bin/bash
printf '%s\n' "$*" >> "$CH_T/alerts.log"
LA
chmod +x "$H/bin/lane-alert.sh"
scratch_install_closure bin/hot-files-fleet.sh "$H" >/dev/null || bad "closure: hot-files-fleet.sh"
scratch_install_closure bin/jobs-client.sh "$H" >/dev/null || bad "closure: jobs-client.sh"
cp "$DIR/bin/hot-files.sh" "$DIR/bin/fleet-conf.sh" "$DIR/bin/box-for.sh" "$H/bin/"
# BH-11259: the lane also runs the weekly table report on TABLE_REPORT_WEEKDAY;
# on that weekday a missing writer would read as a failed report. lane() pins
# TABLE_REPORT_WEEKDAY=0 so this suite does not depend on today's weekday; the
# weekly loop is covered by tests/table-report.bh-11259-test.sh.
scratch_install_closure bin/table-report.sh "$H" >/dev/null || bad "closure: table-report.sh"
cp "$DIR/bin/table-report.sh" "$H/bin/"; cp "$DIR/bin/lib/table-report.mjs" "$H/bin/lib/"
# The composed lane registry, as on a box: lane_knob and the measurer's
# lib_env_apply read the knob list (and settable) from it.
mkdir -p "$H/catalog"; cp "$DIR/catalog/lanes.json" "$H/catalog/lanes.json" || bad "no composed catalog/lanes.json"
for f in bin/hot-files.sh bin/fleet-conf.sh bin/box-for.sh bin/jobs-client.sh bin/lib/lane-gate.sh; do
  [ -f "$H/$f" ] || bad "closure did not install $f"
done
cat > "$H/fleet.conf" <<'EOF'
alpha  example-org/alpha  https://alpha.invalid  -  0  box-a  -
beta   example-org/beta   https://beta.invalid   -  0  box-a  -
gamma  example-org/gamma  https://gamma.invalid  -  0  box-b  -
EOF
REPOS="$T/repos"; mkdir -p "$REPOS" "$T/src" "$T/origin"

# ── fixture repos: squash-style PR landings in the last 10 days ──────────────
NOW=$(date +%s)
R=""
g() { git -C "$R" -c user.name=fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false "$@"; }
# pr <repo> <days-ago> <n> <file>... — PR #n appends a line to each file.
pr() { R=$1; local d=$2 n=$3 f; shift 3
  for f in "$@"; do mkdir -p "$R/$(dirname "$f")"; echo "PR $n" >> "$R/$f"; g add -- "$f"; done
  GIT_AUTHOR_DATE="@$((NOW - d*86400)) +0000" GIT_COMMITTER_DATE="@$((NOW - d*86400)) +0000" \
    g commit -q -m "change $n (#$n)" >/dev/null 2>&1; }
sqlpr() { R=$1; local d=$2 n=$3
  mkdir -p "$R/db"; printf 'CREATE OR REPLACE FUNCTION public.f_hot() RETURNS int AS $$ SELECT %s $$ LANGUAGE sql;\n' "$n" > "$R/db/m$n.sql"
  g add db; GIT_AUTHOR_DATE="@$((NOW - d*86400)) +0000" GIT_COMMITTER_DATE="@$((NOW - d*86400)) +0000" \
    g commit -q -m "migration $n (#$n)" >/dev/null 2>&1; }
build() { local p=$1
  R="$T/src/$p"; git init -q -b main "$R"
  echo base > "$R/README.md"; g add -A
  GIT_AUTHOR_DATE="@$((NOW - 30*86400)) +0000" GIT_COMMITTER_DATE="@$((NOW - 30*86400)) +0000" g commit -q -m init
  git clone -q --bare "$R" "$T/origin/$p.git"
  git -C "$R" remote add origin "$T/origin/$p.git"
}
push() { git -C "$T/src/$1" push -q origin main >/dev/null 2>&1; }
# alpha, 10 PRs: hot.txt 4 (40%), warm.txt 3 (30%), cool.txt 2 (20%, not hot),
# f_hot() re-created 3 (30%), package-lock.json 5 (excluded by default).
build alpha
A="$T/src/alpha"
pr "$A" 9 1 hot.txt warm.txt cool.txt package-lock.json
pr "$A" 8 2 hot.txt warm.txt package-lock.json
pr "$A" 7 3 hot.txt warm.txt cool.txt package-lock.json
pr "$A" 6 4 hot.txt package-lock.json
pr "$A" 5 5 a5.txt package-lock.json
pr "$A" 4 6 a6.txt
pr "$A" 3 7 a7.txt
sqlpr "$A" 3 8; sqlpr "$A" 2 9; sqlpr "$A" 2 10
push alpha
# beta, 5 PRs: b.txt 2 (40%).
build beta
B="$T/src/beta"
pr "$B" 6 21 b.txt; pr "$B" 5 22 b.txt; pr "$B" 4 23 c1.txt; pr "$B" 3 24 c2.txt; pr "$B" 2 25 c3.txt
push beta
git clone -q "$T/origin/alpha.git" "$REPOS/alpha"
git clone -q "$T/origin/beta.git" "$REPOS/beta"
git clone -q "$T/origin/beta.git" "$REPOS/gamma"

export PATH="$T/fakebin:$PATH"
lane() { env -u HOT_FILES_DAYS -u HOT_FILES_SHARE_PCT -u HOT_FILES_EXCLUDE -u HOT_FILES_TOP -u HOT_FILES_TIMEOUT_S -u HOT_FILES_FETCH_TIMEOUT_S \
  HARNESS="$H" FLEET_CONF="$H/fleet.conf" REPOS_ROOT="$REPOS" BOX_NAME=box-a \
  HARNESS_SECRET=s JOBS_URL=https://jobs.test JOBS_RETRIES=0 JOBS_RETRY_SLEEP=0 JOBS_TIMEOUT=60 JOBS_ALERT=0 \
  JOBS_BOX=box-a LANE_GATE_CACHE_S=0 TABLE_REPORT_WEEKDAY=0 "$@" bash "$H/bin/hot-files-fleet.sh" ${LARGS:-} >"$T/lane.out" 2>"$T/lane.err"; LRC=$?; }
# expected <project>: the measurer's own data rows, kind<TAB>name<TAB>changed<TAB>prs, sorted.
expected() { env -u HOT_FILES_DAYS -u HOT_FILES_SHARE_PCT -u HOT_FILES_EXCLUDE "$DIR/bin/hot-files.sh" -C "$REPOS/$1" --ref origin/main --kinds 2>/dev/null \
  | awk 'NR > 1 && !/^# ref=/' | LC_ALL=C sort; }
stored() { sql "SELECT kind, name, changed_prs, pr_merges FROM hot_files WHERE project = '$1' ORDER BY kind, name" | LC_ALL=C sort; }
runcol() { sql "SELECT $2 FROM hot_file_runs WHERE project = '$1'"; }
puts() { grep -c '^PUT /api/hot-files' "$T/req.log" 2>/dev/null || true; }
getapi() { (cd "$T" && node "$T/drv.mjs" GET "https://jobs.test/api/hot-files?project=$1" '' | sed '$d'); }

# ── F1 ───────────────────────────────────────────────────────────────────────
lane
check "F1 lane rc 0 (rc=$LRC: $(head -c 300 "$T/lane.err"))" '[ "$LRC" = 0 ]'
EA=$(expected alpha); EB=$(expected beta)
check "F1 fixture: alpha's measurer rows (got: $(tr '\n' '|' <<<"$EA"))" \
  '[ "$EA" = "$(printf "file\thot.txt\t4\t10\nfile\twarm.txt\t3\t10\nfunction\tf_hot\t3\t10")" ]'
check "F1 fixture: beta's measurer rows" '[ "$EB" = "$(printf "file\tb.txt\t2\t5")" ]'
check "F1 alpha rows equal the measurer's (got: $(stored alpha | tr '\n' '|'))" '[ "$(stored alpha)" = "$EA" ]'
check "F1 beta rows equal the measurer's" '[ "$(stored beta)" = "$EB" ]'
check "F1 the excluded lock file is not stored" '! grep -q package-lock <<<"$(stored alpha)"'
check "F1 alpha run ok, repo, box, full sha, totals" \
  '[ "$(runcol alpha "status, repo, box, ref_sha, pr_merges, window_days, share_pct, rows_stored, excluded_paths")" = "ok${TAB}example-org/alpha${TAB}box-a${TAB}$(git -C "$REPOS/alpha" rev-parse origin/main)${TAB}10${TAB}14${TAB}20${TAB}3${TAB}1" ]'
G=$(getapi alpha)
check "F1 GET answers alpha's rows (got: $(head -c 300 <<<"$G"))" \
  '[ "$(jq -r ".hot_files[] | [.kind, .name, .changed_prs, .pr_merges] | @tsv" <<<"$G" | LC_ALL=C sort)" = "$EA" ]'
check "F1 GET: day 1 on the list" '[ "$(jq -r "[.hot_files[].days_on_list] | unique | join(\",\")" <<<"$G")" = 1 ]'
check "F1 summary line" 'grep -q "box=box-a projects=2 ok=2 failed=0 skipped=0" "$H/logs/hot-files.log"'
check "F1 per-project line says stored" 'grep -q "project=alpha status=ok stored=3" "$H/logs/hot-files.log"'
check "F1 no alert on a clean run" '[ ! -s "$T/alerts.log" ]'

# ── F2 ───────────────────────────────────────────────────────────────────────
BETA1=$(stored beta)
pr "$A" 1 11 hot.txt cool.txt; push alpha
CH_SHIFT_MS=86400000 lane
EA2=$(expected alpha)
check "F2 lane rc 0" '[ "$LRC" = 0 ]'
check "F2 the fetch brought the new PR: hot.txt 5 of 11" 'grep -qxF "file${TAB}hot.txt${TAB}5${TAB}11" <<<"$EA2"'
check "F2 alpha rows replaced (got: $(stored alpha | tr '\n' '|'))" '[ "$(stored alpha)" = "$EA2" ]'
check "F2 no duplicate (project, kind, name)" '[ -z "$(sql "SELECT project, kind, name FROM hot_files GROUP BY 1, 2, 3 HAVING COUNT(*) > 1")" ]'
check "F2 beta unchanged" '[ "$(stored beta)" = "$BETA1" ]'
G=$(CH_SHIFT_MS=86400000 getapi alpha)
check "F2 hot.txt is on the list 2 days (got: $(jq -c "[.hot_files[] | [.name, .days_on_list]]" <<<"$G"))" \
  '[ "$(jq -r ".hot_files[] | select(.name == \"hot.txt\") | .days_on_list" <<<"$G")" = 2 ]'

# ── F3 ───────────────────────────────────────────────────────────────────────
check "F3 gamma (box-b) has no runs row" '[ -z "$(runcol gamma status)" ]'
check "F3 gamma has no rows" '[ -z "$(stored gamma)" ]'

# ── F4 ───────────────────────────────────────────────────────────────────────
B_ROWS=$(stored beta); B_OK=$(runcol beta last_ok_at)
git -C "$REPOS/beta" fetch -q --depth 1 origin >/dev/null 2>&1
check "F4 fixture: beta is shallow" '[ "$(git -C "$REPOS/beta" rev-parse --is-shallow-repository)" = true ]'
: > "$T/alerts.log"
lane
check "F4 lane rc 0" '[ "$LRC" = 0 ]'
check "F4 beta run shallow" '[ "$(runcol beta status)" = shallow ]'
check "F4 beta rows kept" '[ "$(stored beta)" = "$B_ROWS" ]'
check "F4 beta last_ok_at kept" '[ "$(runcol beta last_ok_at)" = "$B_OK" ]'
check "F4 alpha still ok" '[ "$(runcol alpha status)" = ok ]'
check "F4 exactly one warn alert naming beta" '[ "$(wc -l < "$T/alerts.log")" = 1 ] && grep -q -- "--severity warn" "$T/alerts.log" && grep -q "beta=shallow" "$T/alerts.log"'
check "F4 summary counts the failure" 'grep -q "projects=2 ok=1 failed=1" <<<"$(tail -1 "$H/logs/hot-files.log")"'
scratch_rm "$REPOS/beta"; git clone -q "$T/origin/beta.git" "$REPOS/beta"

# ── F5 ───────────────────────────────────────────────────────────────────────
printf 'delta  example-org/delta  https://delta.invalid  -  0  box-a  -\n' >> "$H/fleet.conf"
: > "$T/alerts.log"
lane
check "F5 delta no-checkout" '[ "$(runcol delta status)" = no-checkout ]'
check "F5 alert names delta" 'grep -q "delta=no-checkout" "$T/alerts.log"'
A_ROWS=$(stored alpha); A_RUN=$(runcol alpha run_at)
: > "$T/req.log"; : > "$T/outage"; : > "$T/alerts.log"
lane
rm -f "$T/outage"
check "F5 outage: rc 0" '[ "$LRC" = 0 ]'
check "F5 outage: a PUT was attempted" '[ "$(puts)" -ge 1 ]'
check "F5 outage: log says FAILED" 'grep -q "project=alpha .*FAILED" "$H/logs/hot-files.log"'
check "F5 outage: never logged stored" '! grep -q "stored" <<<"$(tail -4 "$H/logs/hot-files.log")"'
check "F5 outage: alert names the failed PUT" 'grep -q "alpha=put-failed" "$T/alerts.log"'
check "F5 outage: rows untouched" '[ "$(stored alpha)" = "$A_ROWS" ] && [ "$(runcol alpha run_at)" = "$A_RUN" ]'
sed -i '/^delta /d' "$H/fleet.conf"

# ── F6 ───────────────────────────────────────────────────────────────────────
cp "$H/bin/hot-files.sh" "$T/hf.real"
printf '#!/bin/bash\nexit 0\n' > "$H/bin/hot-files.sh"
A_ROWS=$(stored alpha)
lane
cp "$T/hf.real" "$H/bin/hot-files.sh"
check "F6 no header is error" '[ "$(runcol alpha status)" = error ]'
check "F6 detail says why" 'grep -qi "header" <<<"$(runcol alpha detail)"'
check "F6 rows kept" '[ "$(stored alpha)" = "$A_ROWS" ]'
: > "$H/flags/lane-off-hot-files-fleet"; : > "$T/req.log"
lane
rm -f "$H/flags/lane-off-hot-files-fleet"
check "F6 lane-off: rc 0" '[ "$LRC" = 0 ]'
check "F6 lane-off: no PUT" '[ "$(puts)" = 0 ]'
: > "$T/req.log"
exec 9>"$H/locks/hot-files.lock"; flock -n 9
lane
exec 9>&-
check "F6 held lock: rc 0" '[ "$LRC" = 0 ]'
check "F6 held lock: no PUT" '[ "$(puts)" = 0 ]'
check "F6 held lock: logged already running" 'grep -q "already running" <<<"$(tail -1 "$H/logs/hot-files.log")"'
lane
check "F6 after release: alpha back to ok" '[ "$(runcol alpha status)" = ok ]'

# ── F7 ───────────────────────────────────────────────────────────────────────
sql "INSERT INTO settings (key, value, note, actor, updated_at) VALUES ('lib.hot-files.alpha.hot_files_share_pct', '30', 'test', 'operator', '2026-11-30T00:00:00Z')" >/dev/null
lane
check "F7 share 30 for alpha: only hot.txt (5 of 11) is above 30% (got: $(stored alpha | tr '\n' '|'))" \
  '[ "$(stored alpha)" = "$(printf "file\thot.txt\t5\t11")" ]'
check "F7 alpha's run records share_pct 30" '[ "$(runcol alpha share_pct)" = 30 ]'
check "F7 beta keeps the default 20" '[ "$(runcol beta share_pct)" = 20 ] && [ "$(stored beta)" = "$BETA1" ]'
sql "DELETE FROM settings WHERE key = 'lib.hot-files.alpha.hot_files_share_pct'" >/dev/null
A_ROWS=$(stored alpha)
lane HOT_FILES_DAYS=0
check "F7 HOT_FILES_DAYS=0 is error" '[ "$(runcol alpha status)" = error ]'
check "F7 the detail names the knob (got: $(runcol alpha detail))" 'grep -q HOT_FILES_DAYS <<<"$(runcol alpha detail)"'
check "F7 rows kept on the bad knob" '[ "$(stored alpha)" = "$A_ROWS" ]'
lane HOT_FILES_FETCH_TIMEOUT_S=5
check "F7 HOT_FILES_FETCH_TIMEOUT_S=5 is error naming the knob, rows kept" '[ "$(runcol alpha status)" = error ] && grep -q HOT_FILES_FETCH_TIMEOUT_S <<<"$(runcol alpha detail)" && [ "$(stored alpha)" = "$A_ROWS" ]'
lane HOT_FILES_TOP=0
check "F7 HOT_FILES_TOP=0 is error naming the knob" '[ "$(runcol alpha status)" = error ] && grep -q HOT_FILES_TOP <<<"$(runcol alpha detail)"'
lane HOT_FILES_TOP=1
check "F7 HOT_FILES_TOP=1 stores 1 row; the totals still count every name" \
  '[ "$(stored alpha | wc -l | tr -d " ")" = 1 ] && [ "$(runcol alpha "rows_stored, files_total >= 1")" = "1${TAB}1" ]'
: > "$T/req.log"
LARGS="--dry-run --project alpha" lane
check "F7 dry-run rc 0" '[ "$LRC" = 0 ]'
check "F7 dry-run sends no PUT" '[ "$(puts)" = 0 ]'
check "F7 dry-run prints alpha's body" 'jq -e "select(.project == \"alpha\") | .status == \"ok\" and (.rows | length) == 4 and .share_pct == 20" "$T/lane.out" >/dev/null'
check "F7 dry-run left alpha's 1 row (nothing written)" '[ "$(stored alpha | wc -l | tr -d " ")" = 1 ]'
LARGS="--project gamma" lane
check "F7 --project off this box is rc 2" '[ "$LRC" = 2 ]'

done_
