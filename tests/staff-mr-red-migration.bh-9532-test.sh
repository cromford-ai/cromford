#!/bin/bash
# hub-load: installs bin/jobs-client.sh into the scratch harness because the Mr Red libs and the tick read and write their rows through it; it stubs bin/lane-alert.sh; the logic under test is bin/staff/mr-red.d/60-migration.sh and bin/lib/mr-red-apply.sh
# tests/staff-mr-red-migration.bh-9532-test.sh — BH-9542 (BH-9532.3): Mr Red
# lever 60 (the migration gate), the apply seam bin/lib/mr-red-apply.sh and the
# SQL rules of bin/lib/mr-red-unblock.sh.
#
# The world is the contract suite's: the REAL jobs worker on the composed
# schema (tests/lib/mr-red-world.bh-9532.mjs), a fake `gh` on PATH that records
# every call, and a curl wrapper that records every URL.
#
#   sql-split-*     mru_sql_statements: comments, quotes, the `;` split
#   sql-destr-*     mru_sql_destructive: decision table (2) of the plan, row by row
#   sql-file-*      the two together over one migration file
#   knobs           the apply_path row of the fragment through the real worker
#   seam-*          bin/lib/mr-red-apply.sh: mra_kind, the test-mode fake
#                   (records, unknown method = rc 2), mra_command, the real
#                   workflow path's refusals (0 gh calls)
#   already-applied, not-configured, dry-off, AT6-snapshot-fail, apply-on,
#   apply-partial, apply-no-path, apply-seq, apply-sent-page, exit-*,
#   other-check-red  lever 60-migration through bin/staff/mr-red.sh tick (plan T5)
#   net-budget      0 non-local URLs; 0 gh calls over the lib and seam cases;
#                   every gh call of the lever cases answered by the fake
#
# Run from anywhere: tests/staff-mr-red-migration.bh-9532-test.sh (exit 0 = pass)
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
# The jobs worker imports the git-ignored catalogs (BH-6452, BH-6540).
. "$DIR/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$DIR" || exit 1
SRV="$DIR/tests/lib/mr-red-world.bh-9532.mjs"
FRAG="$DIR/worker/jobs/schema.d/202612282126-bh-9532-3-mr-red-unblock.sql"
FRAG0="$DIR/worker/jobs/schema.d/202611111407-bh-9532-mr-red.sql"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { [ "$2" = "$3" ] && ok "$1" || bad "$1: got '$2' want '$3'"; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  && command -v sha256sum >/dev/null 2>&1 \
  || { echo "SKIP: node, jq, curl or sha256sum missing"; exit 0; }
SLUG=example-org/cromford
ULIB="$DIR/bin/lib/mr-red-unblock.sh"
libf() { ( . "$ULIB" || exit 99; "$@" ); }

# --- sql-split-* ------------------------------------------------------------------------
# sqls <text> — the statements of <text>, joined with ` | `.
sqls() { printf '%s' "$1" > "$T/m.sql"; libf mru_sql_statements "$T/m.sql" | paste -sd'|' - | sed 's/|/ | /g'; }
eq "sql-split-two: two statements, one a line" "$(sqls $'CREATE TABLE a(x int);\nCREATE INDEX ix ON a(x);\n')" \
  "CREATE TABLE a(x int) | CREATE INDEX ix ON a(x)"
eq "sql-split-line-comment: a -- comment is gone" "$(sqls $'-- DROP TABLE x\nCREATE TABLE y(id int);')" "CREATE TABLE y(id int)"
eq "sql-split-block-comment: a /* */ block is gone" "$(sqls $'/* DROP */ CREATE INDEX ix ON t(a);')" "CREATE INDEX ix ON t(a)"
eq "sql-split-multiline-block: a block over lines is gone" "$(sqls $'/* a\n DROP TABLE z;\n*/\nSELECT 1;')" "SELECT 1"
eq "sql-split-string-semicolon: a ; inside a string does not split" \
  "$(sqls $'INSERT INTO t VALUES (\'DROP TABLE x; TRUNCATE y\');')" "INSERT INTO t VALUES ('DROP TABLE x; TRUNCATE y')"
eq "sql-split-string-dashes: -- inside a string is not a comment" \
  "$(sqls $'INSERT INTO t VALUES (\'a -- b\'); SELECT 2;')" "INSERT INTO t VALUES ('a -- b') | SELECT 2"
eq "sql-split-escaped-quote: '' inside a string stays in the string" \
  "$(sqls $'INSERT INTO t VALUES (\'it\'\'s; ok\');')" "INSERT INTO t VALUES ('it''s; ok')"
eq "sql-split-fold: newlines in a statement fold to one space" "$(sqls $'UPDATE t\n  SET a = 1\n  WHERE id = 5;')" "UPDATE t SET a = 1 WHERE id = 5"
eq "sql-split-no-trailing-semicolon: the last statement still prints" "$(sqls $'SELECT 1;\nSELECT 2')" "SELECT 1 | SELECT 2"
eq "sql-split-empty: only comments = no statement" "$(sqls $'-- nothing\n/* here */\n;\n')" ""
libf mru_sql_statements "$T/none.sql" >/dev/null 2>&1
eq "sql-split-missing: a missing file is rc 1" "$?" 1

# --- sql-destr-* (decision table 2) -------------------------------------------------------
des() { libf mru_sql_destructive "$1" >/dev/null 2>&1 && echo destructive || echo safe; }
for s in 'DROP TABLE x' 'drop index ix_a' 'TRUNCATE t' 'DELETE FROM t' 'UPDATE t SET a=1' 'DELETE FROM t WHERE 1=1' \
         'ALTER TABLE t DROP COLUMN c' 'delete from t where true' 'UPDATE t SET a=1 WHERE 1' \
         'UPDATE t SET a=(SELECT b FROM u WHERE u.id=t.id)' 'DELETE FROM t WHERE 1 = 1' \
         'DO $$ BEGIN DROP TABLE users; END $$;' 'DO $$ BEGIN DROP TABLE x' 'END $$' 'WITH d AS (SELECT 1) DELETE FROM users;' \
         'DELETE FROM users WHERE (1=1);' 'DELETE FROM users WHERE id=5 OR 1=1;' 'DELETE FROM t WHERE id=id' 'DELETE FROM t WHERE true=1' \
         "DELETE FROM t WHERE \"x\"='x'" 'UPDATE t SET a=1 FROM u WHERE id=5' 'SELECT wipe_all()' 'INSERT INTO t VALUES (wipe_all())' \
         'INSERT OR REPLACE INTO t VALUES (1)' 'INSERT INTO t VALUES (1) ON CONFLICT (a) DO UPDATE SET a=2' "SELECT E'a\\'" "SELECT 'a" \
         "SELECT [a'b]; DROP TABLE x; SELECT [c'd]" 'ALTER TABLE t ADD COLUMN a INT, ALTER COLUMN b TYPE INT' 'ALTER TABLE t RENAME TO u' \
         'CREATE TABLE z AS SELECT f()' 'GRANT ALL ON t TO x' 'VACUUM' ''; do
  eq "sql-destr-yes: $s" "$(des "$s")" destructive
done
for s in 'CREATE TABLE y(id int)' 'CREATE INDEX ix ON t(a)' 'DELETE FROM t WHERE id=5' 'UPDATE t SET a=1 WHERE id IN (1,2)' \
         'CREATE TABLE dropped_items(id int)' "INSERT INTO t VALUES ('DROP TABLE x; TRUNCATE y')" \
         'ALTER TABLE t ADD COLUMN drop_reason TEXT' "UPDATE t SET note='where' WHERE id=7" 'SELECT 1' \
         'CREATE TABLE "drop"(id int)' "DELETE FROM t WHERE id='x' AND b IS NULL" 'BEGIN' \
         'CREATE TABLE c (id INT REFERENCES p(id) ON DELETE CASCADE, at TEXT DEFAULT CURRENT_TIMESTAMP)' \
         "INSERT INTO t (a, b) VALUES (1, now()), (2, 'x') ON CONFLICT (a) DO NOTHING" \
         'ALTER TABLE t ADD COLUMN a NUMERIC(10,2), ADD COLUMN b INT'; do
  eq "sql-destr-no: $s" "$(des "$s")" safe
done
eq "sql-destr-string-where: a WHERE only inside a string is no WHERE" "$(des "UPDATE t SET note='x WHERE id=1'")" destructive

# --- sql-file-* ------------------------------------------------------------------------------
cat > "$T/mig.sql" <<'EOF'
-- source: assumed (the ticket body's examples)
-- DROP TABLE old_things;
CREATE TABLE IF NOT EXISTS y (id INTEGER PRIMARY KEY, note TEXT);
/* TRUNCATE y; */
INSERT INTO y (note) VALUES ('DROP TABLE x; TRUNCATE y');
DELETE FROM y WHERE id = 5;
ALTER TABLE y DROP COLUMN note;
EOF
n=0; d=0
while IFS= read -r st; do n=$((n+1)); libf mru_sql_destructive "$st" && d=$((d+1)); done < <(libf mru_sql_statements "$T/mig.sql")
eq "sql-file-mixed: 4 statements, 1 destructive (the ALTER ... DROP)" "$n $d" "4 1"

# --- the scratch harness and the worker (knobs) ---------------------------------------------
H="$T/h"
mkdir -p "$H/logs" "$H/locks" "$H/state" "$H/env" "$H/flags" "$T/bin" "$T/tmp"
for f in "$DIR/bin/jobs-client.sh" "$DIR/bin/lib/staff-contract.sh" "$DIR/bin/lib/mr-red.sh"; do
  rel=${f#"$DIR"/}
  ( cd "$DIR" && scratch_install_closure "$rel" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $rel"
done
printf 'cromford %s https://board.example /api/board 2 hub\n' "$SLUG" > "$H/fleet.conf"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "$GH_CALLS"\nexit 1\n' > "$T/bin/gh"
REAL_CURL=$(command -v curl)
cat > "$T/bin/curl" <<STUB
#!/bin/bash
# a URL that holds the text of \$GH_FX/curl.fail gets no answer (curl rc 7)
if [ -s "\${GH_FX:-/nonexistent}/curl.fail" ]; then
  w=\$(cat "\$GH_FX/curl.fail"); for a in "\$@"; do case "\$a" in http*"\$w"*) exit 7 ;; esac; done
fi
for a in "\$@"; do case "\$a" in
  http://127.0.0.1:*) printf '%s\n' "\$a" >> "\$CURL_LOG" ;;
  http://*|https://*) printf '%s\n' "\$a" >> "\$CURL_LOG"; printf '%s\n' "\$a" >> "\$NET_LOG" ;;
esac; done
exec "$REAL_CURL" "\$@"
STUB
chmod +x "$T/bin/gh" "$T/bin/curl"
: > "$T/net.log"; : > "$T/gh-calls.txt"
export HARNESS="$H" FLEET_CONF="$H/fleet.conf" HARNESS_TEST_SANDBOX=1 HARNESS_SECRET=fixture-harness-secret
export JOBS_SETTINGS_CACHE_S=0 JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_ALERT=0 BOX_NAME=hub JOBS_BOX=hub
export TMPDIR="$T/tmp" PATH="$T/bin:$PATH"
export GH_CALLS="$T/gh-calls.txt" CURL_LOG="$T/curl.log" NET_LOG="$T/net.log"
unset STAFF_ENABLED MRR_TICK MRR_NOW GH_TOKEN

PIDS=()
stop_all() { local p; for p in "${PIDS[@]}"; do kill "$p" 2>/dev/null; done; }
trap 'stop_all; __scratch_exit_trap' EXIT
: > "$T/w.log"; : > "$T/w.port"
node "$SRV" "$T/w.log" > "$T/w.port" 2> "$T/w.err" &
SPID=$!; PIDS+=("$SPID")
for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$SPID" 2>/dev/null || break; sleep 0.05; done  # soak-ok: the step of a bounded wait that ends on the event
PORT=$(head -1 "$T/w.port")
if [ -z "$PORT" ]; then
  wait "$SPID"; [ "$?" = 3 ] && { echo "SKIP: node:sqlite unavailable in this runtime"; exit 0; }
  echo "setup: server did not start: $(cat "$T/w.err")"; exit 1
fi
export JOBS_URL="http://127.0.0.1:$PORT"
jsql() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__sql" --data-binary "$1" >/dev/null; }
seed_knobs() {
  jsql "DELETE FROM settings WHERE key LIKE 'staff.mr-red.%'"
  jsql "$(sed -n '/^INSERT OR IGNORE INTO settings/,/;$/p' "$FRAG0")"
  [ -s "$FRAG" ] && jsql "$(grep -v '^--' "$FRAG")"
}
hlib() { ( . "$H/bin/jobs-client.sh"; . "$H/bin/lib/staff-contract.sh"; . "$H/bin/lib/mr-red.sh"; eval "$1" ); }

# --- knobs -------------------------------------------------------------------------------------
seed_knobs
eq "knobs: the fragment exists" "$([ -s "$FRAG" ] && echo yes || echo no)" yes
eq "knobs: staff.mr-red.apply_path.cromford through the worker = - (not configured)" \
  "$(hlib "mrr_setting apply_path.cromford none")" "-"
eq "knobs: apply_path note names fallback -" "$(grep -c "('staff.mr-red.apply_path.cromford','-','[^']*fallback -" "$FRAG" 2>/dev/null)" 1
eq "knobs: authority.prod_apply reads off" "$(hlib "mrr_setting authority.prod_apply on")" off
eq "knobs: migration_gate_checks (C0 row) reads migration-gate" "$(hlib "mrr_setting migration_gate_checks none")" migration-gate

# --- seam-* (bin/lib/mr-red-apply.sh) ----------------------------------------------------------
ALIB="$DIR/bin/lib/mr-red-apply.sh"
alib() { ( . "$H/bin/jobs-client.sh"; . "$DIR/bin/lib/gh-rest.sh" || exit 98; . "$H/bin/lib/staff-contract.sh"; . "$H/bin/lib/mr-red.sh"; . "$ALIB" || exit 99; eval "$1" ); }
eq "seam-lib: bin/lib/mr-red-apply.sh exists" "$([ -s "$ALIB" ] && echo yes || echo no)" yes
eq "seam-lib: sourcing it runs nothing (0 output, rc 0)" "$(bash -c '. "$1" 2>&1; echo "rc=$?"' _ "$ALIB")" "rc=0"
setkind() { jsql "DELETE FROM settings WHERE key = 'staff.mr-red.apply_path.bh9542-$1'"
  [ "$2" = UNSET ] || jsql "INSERT INTO settings (key, value, updated_at) VALUES ('staff.mr-red.apply_path.bh9542-$1', '$2', '2026-12-15T00:00:00Z')"; }
setkind dash '-';                 eq "seam-kind-dash: '-' = none" "$(alib 'mra_kind bh9542-dash')" none
setkind empty '';                 eq "seam-kind-empty: an empty row = none" "$(alib 'mra_kind bh9542-empty')" none
setkind unset UNSET;              eq "seam-kind-unset: no row = none" "$(alib 'mra_kind bh9542-unset')" none
setkind wf 'workflow:apply.yml';  eq "seam-kind-workflow: workflow:apply.yml = workflow" "$(alib 'mra_kind bh9542-wf')" workflow
setkind wf2 ' workflow:db-apply.yaml '; eq "seam-kind-workflow-yaml: a trimmed .yaml file = workflow" "$(alib 'mra_kind bh9542-wf2')" workflow
setkind dots 'workflow:../x.yml'; eq "seam-kind-bad-dots: workflow:../x.yml = bad" "$(alib 'mra_kind bh9542-dots')" bad
setkind slash 'workflow:a/x.yml'; eq "seam-kind-bad-slash: workflow:a/x.yml = bad" "$(alib 'mra_kind bh9542-slash')" bad
setkind noext 'workflow:apply';   eq "seam-kind-bad-noext: workflow:apply = bad" "$(alib 'mra_kind bh9542-noext')" bad
setkind lane 'lane:apply';        eq "seam-kind-bad-other: lane:apply = bad" "$(alib 'mra_kind bh9542-lane')" bad
eq "seam-kind-bad-project: a project name with / = bad, no read" "$(alib 'mra_kind ../x')" bad
eq "seam-kind-cromford: the fragment seed (-) = none" "$(alib 'mra_kind cromford')" none

F="$T/mra-fake"; mkdir -p "$F"; : > "$F/calls"
printf '{"id":"snap-1"}\n' > "$F/snapshot.out"
printf '{"rows":3}\n' > "$F/apply.out"; printf '3\n' > "$F/apply.rc"
printf '4\n' > "$F/snapshot_verify.rc"
gh0=$(grep -c . "$GH_CALLS")
out=$(alib "MRA_FAKE='$F' mra_call cromford $SLUG snapshot '{\"file\":\"m/1.sql\"}'"); rc=$?
eq "seam-fake-records: snapshot answers snapshot.out, rc 0" "$rc $out" '0 {"id":"snap-1"}'
alib "MRA_FAKE='$F' mra_call cromford $SLUG snapshot_verify '{\"id\":\"snap-1\"}'" >/dev/null; rc=$?
eq "seam-fake-records: snapshot_verify takes its rc file (4)" "$rc" 4
out=$(alib "MRA_FAKE='$F' mra_call cromford $SLUG apply '{\"file\":\"m/1.sql\",\"ref\":\"abc\"}'"); rc=$?
eq "seam-fake-records: apply answers apply.out with rc 3" "$rc $out" '3 {"rows":3}'
out=$(alib "MRA_FAKE='$F' mra_call cromford $SLUG verify '{}'"); rc=$?
eq "seam-fake-records: verify with no files = rc 0, no output" "$rc|$out" "0|"
eq "seam-fake-records: 4 lines, in order, method then args" "$(cat "$F/calls")" \
  "$(printf '%s\n' 'snapshot {"file":"m/1.sql"}' 'snapshot_verify {"id":"snap-1"}' 'apply {"file":"m/1.sql","ref":"abc"}' 'verify {}')"
: > "$F/calls"
err=$(alib "MRA_FAKE='$F' mra_call cromford $SLUG drop_everything '{\"x\":1}'" 2>&1 >/dev/null); rc=$?
eq "seam-unknown-method: rc 2" "$rc" 2
eq "seam-unknown-method: 1 recorded line" "$(grep -c . "$F/calls") $(cat "$F/calls")" '1 drop_everything {"x":1}'
eq "seam-unknown-method: stderr names the method" "$err" "mra fake: unknown method drop_everything"
eq "seam-unknown-method: 0 gh calls over the seam cases" "$(grep -c . "$GH_CALLS")" "$gh0"
: > "$F/calls"
alib "HARNESS_TEST_SANDBOX=0 MRA_FAKE='$F' mra_call cromford $SLUG drop_everything '{}'" >/dev/null 2>&1; rc=$?
eq "seam-real-unknown: outside the sandbox the fake is off, an unknown method is still rc 2, 0 records" \
  "$rc $(grep -c . "$F/calls")" "2 0"
setkind wf 'workflow:apply.yml'
eq "seam-command: apply on a workflow path is the exact dispatch" \
  "$(alib "mra_command bh9542-wf $SLUG apply '{\"file\":\"migrations/0042_x.sql\",\"ref\":\"abc\"}'")" \
  "gh_rest POST repos/$SLUG/actions/workflows/apply.yml/dispatches -f ref=main -f inputs\\[file\\]=migrations/0042_x.sql -f inputs\\[ref\\]=abc"
alib "mra_command bh9542-dash $SLUG apply '{\"file\":\"a.sql\"}'" >/dev/null 2>&1; rc=$?
eq "seam-command: no apply path = rc 1" "$rc" 1
gh1=$(grep -c . "$GH_CALLS")
alib "mra_call bh9542-wf $SLUG snapshot '{\"file\":\"a.sql\"}'" >/dev/null 2>&1; rc=$?
eq "seam-real-snapshot: the workflow path has no snapshot: rc 4, 0 gh calls" "$rc $(grep -c . "$GH_CALLS")" "4 $gh1"
# Only a 4xx answer proves that GitHub did not start the workflow.
mra_http() { alib "gh() { printf 'HTTP/1.1 $1 X\\r\\n\\r\\n{}'; [ $1 -lt 300 ]; }; mra_call bh9542-wf $SLUG apply '{\"file\":\"a.sql\",\"ref\":\"abc\"}'" >/dev/null 2>&1; echo $?; }
eq "seam-real-apply: 204 = rc 3 (sent), 422 = rc 5 (not sent), 502 = rc 1 (unknown)" "$(mra_http 204) $(mra_http 422) $(mra_http 502)" "3 5 1"
alib "mra_call bh9542-dash $SLUG apply '{\"file\":\"a.sql\"}'" >/dev/null 2>&1; rc=$?
eq "seam-real-none: apply with no apply path = rc 1, 0 gh calls" "$rc $(grep -c . "$GH_CALLS")" "1 $gh1"

# --- lever 60-migration through the tick (T5) ---------------------------------------------
# Every case runs `bin/staff/mr-red.sh tick` at level act on the scratch
# harness: the real worker, a fake gh that answers fixtures (the freeze suite's
# shape), the apply seam in test mode ($MRA_FAKE records every call) and the
# ledger answer of bin/lib/migration-hold.sh replaced in the scratch copy only:
# mmh_decide reads $GH_FX/mmh.verdict and $GH_FX/mmh.paths (the ledger is the
# production app, a vendor here). For `missing` it names, as the real mmh_probe
# does, only the files that $GH_FX/mmh.applied does not list, and answers
# `applied` when that leaves none. $GH_FX/mmh.names replaces the names;
# $GH_FX/mmh.cached = a cache hit, which leaves MMH_PATHS empty. Items come from the real collector
# 50-parks.sh over a WAIT_MIGRATION pr_state row (plan A11).
LEVER_GH0=$(grep -c . "$GH_CALLS")
for f in "$DIR"/bin/staff/mr-red*.sh "$DIR"/bin/staff/mr-red.d/*.sh "$DIR"/bin/staff/mr-red-collect.d/*.sh \
         "$DIR/bin/lib/verdicts.sh" "$DIR/bin/lib/gh-rest.sh" "$DIR/bin/lib/mr-red-unblock.sh" \
         "$DIR/bin/lib/mr-red-apply.sh" "$DIR/bin/lib/migration-hold.sh"; do
  rel=${f#"$DIR"/}
  ( cd "$DIR" && scratch_install_closure "$rel" "$H" ) >/dev/null 2>&1 || bad "setup: could not install $rel"
done
chmod +x "$H"/bin/*.sh "$H"/bin/staff/*.sh "$H"/bin/staff/mr-red-collect.d/*.sh 2>/dev/null
printf '#!/bin/bash\nexit 0\n' > "$H/bin/lane-alert.sh"; chmod +x "$H/bin/lane-alert.sh"
cat >> "$H/bin/lib/migration-hold.sh" <<'EOF'
# fixture override for tests/staff-mr-red-migration.bh-9532-test.sh: the ledger answer
mmh_decide() {
  printf '%s\n' "$*" >> "$GH_FX/mmh.calls"
  MMH_VERDICT=$(cat "$GH_FX/mmh.verdict" 2>/dev/null) || MMH_VERDICT=unreadable
  MMH_PATHS=$(cat "$GH_FX/mmh.paths" 2>/dev/null); MMH_PATHS="${MMH_PATHS:+$MMH_PATHS$'\n'}"
  MMH_NAMES=$(cut -f1 <<<"$MMH_PATHS" | grep . | paste -sd' ' -); MMH_DETAIL=fixture; MMH_SRC=probed
  if [ "$MMH_VERDICT" = missing ]; then
    MMH_NAMES=$(cut -f1 <<<"$MMH_PATHS" | grep . | grep -vxFf <(cat "$GH_FX/mmh.applied" 2>/dev/null) | paste -sd' ' -)
    if [ -z "$MMH_NAMES" ]; then MMH_VERDICT=applied; MMH_NAMES=$(cut -f1 <<<"$MMH_PATHS" | grep . | paste -sd' ' -); fi
  fi
  [ -f "$GH_FX/mmh.names" ] && MMH_NAMES=$(cat "$GH_FX/mmh.names")
  [ -f "$GH_FX/mmh.cached" ] && { MMH_PATHS=""; MMH_SRC=cached; }
  return 0
}
mmh_paths() { MMH_PATHS=$(cat "$GH_FX/mmh.paths" 2>/dev/null); MMH_PATHS="${MMH_PATHS:+$MMH_PATHS$'\n'}"; return 0; }
EOF
# The fake gh: GET = $GH_FX/<key>.status (fail) or <key>.json (200), else 404;
# a write is recorded in $GH_WRITES as {m, p, body} and answers 201.
cat > "$T/bin/gh" <<'GHSTUB'
#!/bin/bash
printf '%s\n' "$*" >> "$GH_CALLS"
case "$1" in auth) echo tok-fixture-gh; exit 0 ;; esac
if [ "$1 ${2:-}" = "api rate_limit" ]; then
  echo '{"resources":{"core":{"limit":5000,"remaining":4900,"reset":1893456000},"graphql":{"limit":5000,"remaining":4900,"reset":1893456000}}}'; exit 0
fi
m=GET p="" body=""; prev=""
for a in "$@"; do
  case "$prev" in -X) m=$a ;; -F|-f) case "$a" in body=*) body=${a#body=} ;; esac ;; --input) body=$(cat "$a") ;; esac
  case "$a" in repos/*) p="$a" ;; esac
  prev=$a
done
k=$(printf '%s' "$p" | tr -c 'A-Za-z0-9' '_')
if [ "$m" != GET ]; then
  jq -nc --arg m "$m" --arg p "$p" --arg b "$body" '{m: $m, p: $p, body: $b}' >> "$GH_WRITES"
  printf 'HTTP/1.1 201 Created\r\n\r\n{}'; exit 0
fi
if [ -f "$GH_FX/$k.status" ]; then printf 'HTTP/1.1 %s Fixture\r\n\r\n{"message":"fixture failure"}' "$(cat "$GH_FX/$k.status")"; exit 1
elif [ -f "$GH_FX/$k.json" ]; then printf 'HTTP/1.1 200 OK\r\n\r\n'; cat "$GH_FX/$k.json"
else printf 'HTTP/1.1 404 Not Found\r\n\r\n{"message":"Not Found"}'; exit 1; fi
exit 0
GHSTUB
chmod +x "$T/bin/gh"
export GH_WRITES="$T/gh-writes.jsonl" LANE_GATE_DISABLE=1 GH_ETAG=0
: > "$GH_WRITES"
jget() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__get" --data-binary "$1"; }
setk() { jsql "INSERT OR REPLACE INTO settings (key,value,note,actor,updated_at) VALUES ('$1','$2','t','test','2026-11-11T00:00:00Z')"; }
kf() { printf '%s' "$1" | tr -c 'A-Za-z0-9' '_'; }
fxput() { printf '%s' "$2" > "$GH_FX/$(kf "$1").json"; }
hx() { printf '%s' "$1" | sha1sum | cut -c1-40; }
NOW0=$(date -u -d 2026-12-15T12:00:00Z +%s)
# mworld <case> <n> <verdict> <check>... — a fresh fixture dir and rows; level
# act; one WAIT_MIGRATION row for PR <n>; the head's failing check runs (run id
# 70<n> each); the ledger verdict; one SQL file migrations/<n>_x.sql.
mworld() {
  local c=$1 n=$2 v=$3; shift 3
  export GH_FX="$T/fx/$c" MRA_FAKE="$T/fx/$c/mra"; mkdir -p "$GH_FX" "$MRA_FAKE"
  jsql "DELETE FROM mr_red_actions; DELETE FROM staff_findings WHERE agent='mr-red'; DELETE FROM staff_finding_seen WHERE agent='mr-red';
        DELETE FROM lane_runs; DELETE FROM pr_state_events; DELETE FROM fix_round_jobs; UPDATE staff_agents SET status='active' WHERE name='mr-red'"
  seed_knobs; setk staff.mr-red.level act
  rm -f "$H"/flags/*; : > "$H/flags/pr-state-rows"; : > "$GH_WRITES"; : > "$T/w.log"; : > "$H/logs/staff-mr-red.log"
  MH=$(hx "mig-$c-$n"); MN=$n; MSQL="migrations/${n}_x.sql"
  jsql "INSERT INTO pr_state_events (repo, number, state, since, head, reviewed, reason, url, alerted, at, actor)
    VALUES ('$SLUG', $n, 'WAIT_MIGRATION', '2026-12-15T11:00:00Z', '$MH', '-', 'fixture', 'https://github.com/$SLUG/pull/$n', '-', '2026-12-15T11:00:00Z', 'test')"
  printf '%s\n' "$@" | jq -Rsc --arg s "$SLUG" --arg n "$n" 'split("\n") | map(select(. != "")) | to_entries
    | map({name: .value, status: "completed", conclusion: "failure", app: {slug: "github-actions"},
           details_url: "https://github.com/\($s)/actions/runs/70\($n)\(.key)/job/1"})
    | {total_count: length, check_runs: .}' > "$GH_FX/$(kf "repos/$SLUG/commits/$MH/check-runs?filter=latest&per_page=100&page=1").json"
  printf '%s\n' "$v" > "$GH_FX/mmh.verdict"
  printf '%s_x\t%s\n' "$n" "$MSQL" > "$GH_FX/mmh.paths"
  : > "$MRA_FAKE/calls"
}
mfile() { fxput "repos/$SLUG/contents/$1?ref=$MH" "$(printf '%s' "$2" | base64 -w0 | jq -Rc '{encoding: "base64", content: .}')"; }   # mfile <path> <sql> — the file at the head
msql() { mfile "$MSQL" "$1"; }
# mtwo <case> <n> — mworld with two files, <n>_a then <n>_b, authority on, a workflow path.
mtwo() {
  mworld "$1" "$2" missing migration-gate
  setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
  MA="migrations/${2}_a.sql"; MB="migrations/${2}_b.sql"
  printf '%s_a\t%s\n%s_b\t%s\n' "$2" "$MA" "$2" "$MB" > "$GH_FX/mmh.paths"
  mfile "$MA" $'INSERT INTO w VALUES (1);\n'; mfile "$MB" $'CREATE TABLE b (id INTEGER);\n'
}
# newhead <label> — the PR moves to a new head with the same check runs.
newhead() {
  local o=$MH; MH=$(hx "$1")
  jsql "UPDATE pr_state_events SET head='$MH' WHERE number=$MN"
  cp "$GH_FX/$(kf "repos/$SLUG/commits/$o/check-runs?filter=latest&per_page=100&page=1").json" "$GH_FX/$(kf "repos/$SLUG/commits/$MH/check-runs?filter=latest&per_page=100&page=1").json"
}
applied_files() { sed -n 's/^apply //p' "$MRA_FAKE/calls" | jq -r .file | paste -sd' ' -; }
mtick() { MRR_NOW="$NOW0" "$H/bin/staff/mr-red.sh" tick > "$T/run.out" 2>&1; }
mrow() { jget "SELECT approach, state, dry_run, evidence_json FROM mr_red_actions WHERE lever='migration' ORDER BY id" | jq -c --arg a "$1" '[.[] | select(.approach | test($a))] | first // {} | {approach, state, dry_run, ev: (.evidence_json // "{}" | fromjson)}'; }
mcalls() { grep -c "^$1 " "$MRA_FAKE/calls"; }
mw() { jq -c --arg m "$1" --arg p "$2" 'select(.m == $m and (.p | test($p)))' "$GH_WRITES" | grep -c .; }

# already-applied: the ledger holds the file = 0 applies, 1 gate rerun.
mworld applied 9801 applied migration-gate
mtick
eq "already-applied: 0 apply lines in \$MRA_FAKE/calls" "$(mcalls apply)" 0
eq "already-applied: 1 POST rerun-failed-jobs, on the gate's run 7098010" \
  "$(mw POST 'actions/runs/[0-9]+/rerun-failed-jobs$') $(jq -r 'select(.p | test("rerun-failed-jobs")) | .p' "$GH_WRITES")" \
  "1 repos/$SLUG/actions/runs/7098010/rerun-failed-jobs"
eq "already-applied: the tick row rerun:<head12> is done, evidence ledger applied, names 9801_x" \
  "$(mrow "^rerun:${MH:0:12}$" | jq -r '"\(.state) \(.ev.ledger) \(.ev.names)"')" "done applied 9801_x"
mtick
eq "already-applied: a second tick makes no second rerun" "$(mw POST 'rerun-failed-jobs$')" 1

# not-configured: the seed apply path (-) = an outcome row not-configured, 0 seam calls.
mworld nc 9802 missing migration-gate
msql $'CREATE TABLE y (id INTEGER);\n'
mtick
eq "not-configured: 0 seam calls" "$(grep -c . "$MRA_FAKE/calls")" 0
eq "not-configured: an outcome row apply:<fp12>:nc, state not-configured, reason no-apply-path" \
  "$(mrow ':nc$' | jq -r '"\(.approach | test("^apply:[0-9a-f]{12}:nc$")) \(.state) \(.ev.reason)"')" "true not-configured no-apply-path"
eq "not-configured: the tick row is done; 0 GitHub writes" \
  "$(mrow '^apply:[0-9a-f]{12}$' | jq -r .state) $(grep -c . "$GH_WRITES")" "done 0"

# dry-off: an apply path, authority.prod_apply off (the seed) = a dry_run=1 row with every statement.
mworld dry 9803 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'
msql $'-- DROP TABLE comment_only;\nCREATE TABLE z (id INTEGER);\nDROP TABLE old_z;\n'
mtick
DR=$(mrow ':dry$')
eq "dry-off: 0 seam calls (no snapshot, no apply)" "$(grep -c . "$MRA_FAKE/calls")" 0
eq "dry-off: 1 row dry_run=1, state done, reason authority-prod-apply-off" \
  "$(jq -r '"\(.dry_run) \(.state) \(.ev.reason)"' <<<"$DR")" "1 done authority-prod-apply-off"
eq "dry-off: the row holds every statement, the DROP marked destructive" \
  "$(jq -r '[.ev.statements[] | "\(.sql)=\(.destructive)"] | join("|")' <<<"$DR") $(jq -r .ev.destructive <<<"$DR")" \
  "CREATE TABLE z (id INTEGER)=false|DROP TABLE old_z=true true"
eq "dry-off: the command is the exact dispatch of apply.yml for the file at the head" "$(jq -r .ev.command <<<"$DR")" \
  "gh_rest POST repos/$SLUG/actions/workflows/apply.yml/dispatches -f ref=main -f inputs\\[file\\]=$MSQL -f inputs\\[ref\\]=$MH"
eq "dry-off: 0 GitHub writes" "$(grep -c . "$GH_WRITES")" 0

# AT6-snapshot-fail: authority on, a destructive file, the snapshot verify fails = 0 applies, failed snapshot-verify.
mworld at6 9804 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
msql $'DELETE FROM t;\n'
printf '{"id":"snap-9804"}\n' > "$MRA_FAKE/snapshot.out"; printf '1\n' > "$MRA_FAKE/snapshot_verify.rc"
mtick
eq "AT6-snapshot-fail: snapshot, then snapshot_verify, then nothing (0 apply lines)" \
  "$(cut -d' ' -f1 "$MRA_FAKE/calls" | paste -sd' ' -) $(mcalls apply)" "snapshot snapshot_verify 0"
eq "AT6-snapshot-fail: the tick row is failed, evidence reason snapshot-verify, destructive true" \
  "$(mrow '^apply:[0-9a-f]{12}$' | jq -r '"\(.state) \(.ev.reason) \(.ev.destructive)"')" "failed snapshot-verify true"
mworld at6-nosnap 9814 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
msql $'UPDATE t SET a = 1;\n'
printf '4\n' > "$MRA_FAKE/snapshot.rc"
mtick
eq "AT6-snapshot-fail: an apply path with no snapshot method (rc 4) = failed no-snapshot, 0 apply lines" \
  "$(mrow '^apply:[0-9a-f]{12}$' | jq -r '"\(.state) \(.ev.reason)"') $(mcalls apply)" "failed no-snapshot 0"

# apply-on: authority on, a safe file = 1 apply, 1 verify, the evidence before done.
mworld apply 9805 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
msql $'CREATE TABLE w (id INTEGER);\nINSERT INTO w VALUES (1);\n'
printf '{"rows":2}\n' > "$MRA_FAKE/apply.out"
mtick
eq "apply-on: the seam calls are apply then verify, 0 snapshots" "$(cut -d' ' -f1 "$MRA_FAKE/calls" | paste -sd' ' -)" "apply verify"
eq "apply-on: the apply names the file and the head" "$(grep '^apply ' "$MRA_FAKE/calls")" "apply {\"file\":\"$MSQL\",\"ref\":\"$MH\"}"
AR=$(mrow '^apply:[0-9a-f]{12}$')
eq "apply-on: the tick row is done with statements, row_counts, verify_query and verify_result" \
  "$(jq -r '"\(.state) \(.ev.statements | length) \(.ev.row_counts | map(tostring) | join(",")) \(.ev.verify_query | test("^mmh_decide cromford ")) \(.ev.verify_result)"' <<<"$AR")" \
  "done 2 2 true applied"
mworld apply-d 9806 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
msql $'DROP TABLE gone;\n'
mtick
eq "apply-on: a destructive file with a verified snapshot = snapshot, snapshot_verify, apply, verify" \
  "$(cut -d' ' -f1 "$MRA_FAKE/calls" | paste -sd' ' -) $(mrow '^apply:[0-9a-f]{12}$' | jq -r .state)" "snapshot snapshot_verify apply verify done"
mworld apply-async 9807 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
msql $'CREATE INDEX ix ON w(id);\n'
printf '3\n' > "$MRA_FAKE/apply.rc"
mtick
eq "apply-on: an async apply (rc 3) = dispatched, verify pending, 0 verify calls" \
  "$(mrow '^apply:[0-9a-f]{12}$' | jq -r '"\(.state) \(.ev.verify_result)"') $(mcalls verify)" "dispatched pending 0"

# apply-big: a 20 KB file (over the worker's 16384 evidence limit), the ledger
# still answers missing. One dispatch over all ticks and heads.
bigsql() { local i; for i in $(seq 1 200); do printf "INSERT INTO w VALUES (%s, '%s');\n" "$i" "$(printf 'x%.0s' $(seq 1 70))"; done; echo 'DROP TABLE last_one;'; }
mworld apply-big 9815 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
msql "$(bigsql)"
printf '3\n' > "$MRA_FAKE/apply.rc"
mtick
eq "apply-big: 1 apply, the row dispatched" "$(mcalls apply) $(mrow '^apply:[0-9a-f]{12}$' | jq -r .state)" "1 dispatched"
eq "apply-big: the statements are cut, the DROP first, the full count and hash kept, the file on record as sent" \
  "$(mrow '^apply:[0-9a-f]{12}$' | jq -r '"\(.ev.statements_cut) \(.ev.statements_total) \(.ev.statements[0].sql) \(.ev.statements_sha256 | length) \(.ev.sent | map("\(.file) \(.state)") | join(","))"')" \
  "true 201 DROP TABLE last_one 64 $MSQL sent"
mtick
eq "apply-big: a second tick makes no second apply" "$(mcalls apply)" 1
# The same SQL on a new head (a rebase): a new row, still no second apply.
OLDH=$MH; MH=$(hx mig-big-new)
jsql "UPDATE pr_state_events SET head='$MH' WHERE number=9815"
cp "$GH_FX/$(kf "repos/$SLUG/commits/$OLDH/check-runs?filter=latest&per_page=100&page=1").json" "$GH_FX/$(kf "repos/$SLUG/commits/$MH/check-runs?filter=latest&per_page=100&page=1").json"
msql "$(bigsql)"
mtick
eq "apply-big: a new head with the same SQL = a second row, dispatched, 0 more applies, 0 more snapshots" \
  "$(jget "SELECT count(*) AS n FROM mr_red_actions WHERE lever='migration' AND state='dispatched'" | jq -r '.[0].n') $(mcalls apply) $(mcalls snapshot)" "2 1 1"
mworld dry-big 9816 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'
msql "$(bigsql)"
mtick
eq "dry-big: the dry row of a 20 KB file is written" "$(mrow ':dry$' | jq -r '"\(.state) \(.ev.destructive) \(.ev.statements_total)"')" "done true 201"

# apply-unknown: an apply that failed with no clear answer may have been sent.
mworld apply-unk 9817 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
msql $'CREATE TABLE u (id INTEGER);\n'
printf '1\n' > "$MRA_FAKE/apply.rc"
mtick; mtick; mtick
eq "apply-unknown: 1 apply over 3 ticks; the first row failed, the second waits for the ledger" \
  "$(mcalls apply) $(mrow '^apply:[0-9a-f]{12}$' | jq -r '"\(.state) \(.ev.sent[0].state)"') $(mrow ':t2$' | jq -r '"\(.state) \(.ev.verify_result)"')" \
  "1 failed unknown dispatched pending"
mworld apply-ref 9818 missing migration-gate
setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
msql $'CREATE TABLE v (id INTEGER);\n'
printf '5\n' > "$MRA_FAKE/apply.rc"
mtick; printf '0\n' > "$MRA_FAKE/apply.rc"; mtick
eq "apply-refused: a 4xx dispatch was not sent = the next try applies it" "$(mcalls apply) $(mrow ':t2$' | jq -r .state)" "2 done"

# apply-partial: one file in the ledger, one missing = one apply, of the missing file.
mtwo apply-part 9819
echo 9819_a > "$GH_FX/mmh.applied"
mtick
eq "apply-partial: 9819_a is in the ledger, 9819_b is not = 1 apply, of 9819_b only" "$(applied_files)" "$MB"
eq "apply-partial: the row is done; its files, statements and sent entries name 9819_b only" \
  "$(mrow '^apply:[0-9a-f]{12}$' | jq -r '"\(.state) \(.ev.files | join(",")) \([.ev.statements[].file] | unique | join(",")) \([.ev.sent[].file] | join(","))"')" "done $MB $MB $MB"
mtwo dry-part 9820
setk staff.mr-red.authority.prod_apply off
echo 9820_a > "$GH_FX/mmh.applied"; : > "$GH_FX/mmh.cached"
mtick
eq "apply-partial: authority off and a cached ledger answer = 0 seam calls, the dry command names 9820_b only" \
  "$(grep -c . "$MRA_FAKE/calls") $(mrow ':dry$' | jq -r '"\(.dry_run) \(.ev.files | join(",")) \(.ev.command | split("\n") | length) \(.ev.command | test("9820_b"))"')" "0 1 $MB 1 true"
mtwo apply-nopath 9821
echo "9821_a 9821_gone" > "$GH_FX/mmh.names"
mtick
eq "apply-no-path: a missing name with no path in the PR = 0 seam calls, the row failed" \
  "$(grep -c . "$MRA_FAKE/calls") $(mrow . | jq -r .state)" "0 failed"

# apply-seq: two missing files on the async path = one dispatch, then the ledger, then the next.
mtwo apply-seq 9822
printf '3\n' > "$MRA_FAKE/apply.rc"
mtick
eq "apply-seq: tick 1 sends 9822_a only; the row is dispatched, 9822_b waits" \
  "$(applied_files) $(mrow '^apply:[0-9a-f]{12}$' | jq -r '"\(.state) \(.ev.waiting | join(",")) \(.ev.verify_result)"')" "$MA dispatched $MB pending"
mtick
eq "apply-seq: the ledger still misses 9822_a = 0 more applies" "$(applied_files)" "$MA"
newhead seq-new; mfile "$MA" $'INSERT INTO w VALUES (1);\n'; mfile "$MB" $'CREATE TABLE b (id INTEGER);\n'
mtick
eq "apply-seq: a new head with 9822_a still pending = a second row, 0 more applies" \
  "$(applied_files) $(jget "SELECT count(*) AS n FROM mr_red_actions WHERE lever='migration' AND state='dispatched'" | jq -r '.[0].n')" "$MA 2"
echo 9822_a > "$GH_FX/mmh.applied"
mtick
eq "apply-seq: 9822_a is in the ledger = 9822_b is sent" "$(applied_files)" "$MA $MB"
mtick
eq "apply-seq: one more tick sends nothing" "$(mcalls apply)" 2

# apply-sent-page: the sent entry is on page 2 of the PR's rows (the worker caps a page at 100).
sent_world() { # sent_world <case> <n> — 110 newer rows of the PR over the row that sent the file
  mworld "$1" "$2" missing migration-gate
  setk staff.mr-red.apply_path.cromford 'workflow:apply.yml'; setk staff.mr-red.authority.prod_apply on
  msql $'CREATE TABLE p (id INTEGER);\n'; printf '3\n' > "$MRA_FAKE/apply.rc"
  jsql "WITH RECURSIVE c(i) AS (SELECT 0 UNION ALL SELECT i + 1 FROM c WHERE i < 110)
    INSERT INTO mr_red_actions (action_key, fingerprint, project, repo, target_kind, target, lever, approach, dry_run, evidence_json, state, created_at, updated_at)
    SELECT printf('%064x', $2 * 1000 + i), printf('%064x', i), 'cromford', '$SLUG', 'pr', '#$2', 'migration', 'apply:old' || i, 0,
      CASE i WHEN 0 THEN '{\"sent\":[{\"file\":\"$MSQL\",\"sha256\":\"$(printf 'CREATE TABLE p (id INTEGER);\n' | sha256sum | cut -d' ' -f1)\",\"state\":\"sent\"}]}' ELSE '{}' END,
      'dispatched', printf('2026-12-14T%02d:%02d:00Z', i / 60, i % 60), '2026-12-14T00:00:00Z' FROM c"
}
sent_world sent-page 9823
mtick
eq "apply-sent-page: the file was sent 110 rows ago = 0 applies, the new row waits for the ledger" \
  "$(mcalls apply) $(mrow '^apply:[0-9a-f]{12}$' | jq -r '"\(.state) \(.ev.verify_result)"')" "0 dispatched pending"

# exit-*: a failed read or write stops the act before the apply.
sent_world exit-sent 9824
echo 'cursor=' > "$GH_FX/curl.fail"
mtick
eq "exit-sent-read: page 2 of the PR's rows did not read = 0 applies, the row failed" \
  "$(mcalls apply) $(mrow '^apply:[0-9a-f]{12}$' | jq -r .state)" "0 failed"
mtwo exit-patch 9825
jsql "CREATE TRIGGER bh9542_patch BEFORE UPDATE ON mr_red_actions WHEN NEW.evidence_json LIKE '%\"sending\"%' BEGIN SELECT RAISE(ABORT, 'fixture failure'); END"
mtick
jsql "DROP TRIGGER bh9542_patch"
eq "exit-patch: the evidence PATCH is refused = 0 applies, the row failed" \
  "$(mcalls apply) $(mrow '^apply:[0-9a-f]{12}$' | jq -r .state)" "0 failed"
mtwo exit-gh 9826
echo 500 > "$GH_FX/$(kf "repos/$SLUG/contents/$MB?ref=$MH").status"
mtick
eq "exit-gh: a 500 on one file at the head = 0 seam calls, the row failed" \
  "$(grep -c . "$MRA_FAKE/calls") $(mrow . | jq -r .state)" "0 failed"

# other-check-red: the gate AND another check red = no match (an observe row), 0 seam calls, 0 reruns.
mworld other 9808 applied migration-gate "Harness CI"
mtick
eq "other-check-red: 0 seam calls, 0 GitHub writes, 0 migration rows" \
  "$(grep -c . "$MRA_FAKE/calls") $(grep -c . "$GH_WRITES") $(mrow . | jq -r '.state')" "0 0 null"
eq "other-check-red: the tick row is an observe row" \
  "$(jget "SELECT lever, state FROM mr_red_actions WHERE target='#9808'" | jq -r '.[0] | "\(.lever) \(.state)"')" "observe observed"

eq "net-budget: every gh call of the lever cases was a REST call or the budget's token read, answered by the fake" \
  "$(tail -n +"$((LEVER_GH0 + 1))" "$GH_CALLS" | grep -vEc '^(api |auth token$)')" 0
GH_CALLS_LIB="$LEVER_GH0"

# --- net-budget -------------------------------------------------------------------------------
eq "net-budget: 0 non-local URLs over the suite" "$(grep -c . "$NET_LOG")" 0
eq "net-budget: 0 gh calls over the lib and seam cases" "$GH_CALLS_LIB" 0

echo "staff-mr-red-migration.bh-9532: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
