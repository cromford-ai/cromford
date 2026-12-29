#!/bin/bash
# tests/deploy-revert-migration.bh-11925-test.sh — a revert takes back code,
# never the database (BH-11925).
#
# WHAT IS UNDER TEST. dr_migration and the deploy stop of
# bin/lib/deploy-revert.sh, and bin/deploy-stop.sh, driven through the real
# bin/deploy-train.sh in the scratch world of bin/lib/deploy-drill-fixture.sh.
#   M*   the migration table
#   B*   the base of the check when production does not say what it serves
#   T4   a DROP COLUMN in the batch: no PR, one stop, one pause, one critical alert
#   T4b  an additive migration: the revert keeps the migration file
#   S*   the stop: outages, the clear command, another actor's pause
# Run from anywhere: bash tests/deploy-revert-migration.bh-11925-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
. "$SRC/bin/lib/deploy-drill-fixture.sh" || { echo "FAIL: no fixture"; exit 1; }
PASS=0; FAIL=0
is() { if [ "$2" = "$3" ]; then PASS=$((PASS+1)); else FAIL=$((FAIL+1)); echo "FAIL: $1 (got '$2', want '$3')"; fi; }
has() { case "$2" in *"$3"*) PASS=$((PASS+1)) ;; *) FAIL=$((FAIL+1)); echo "FAIL: $1 ('$3' not in: ${2:0:400})" ;; esac; }
is "the stop command is executable" "$([ -x "$SRC/bin/deploy-stop.sh" ] && echo yes)" yes
W="$T/w"; T0=$DDF_T0; T1=$((T0+3600)); export DDF_AT=$((T0+3000))
ddf_make "$W" "$SRC/bin" p0 || { echo "FAIL: the scratch world did not build"; exit 1; }
prs() { ddf_count "$W/calls/gh" '^pr create'; }
stopst() { cut -f1 <<<"$(ddf_row "$W" deploy_stop "$1")"; }
sha() { git -C "$W/origins/$1.git" rev-parse main; }
departs() { grep -c "\[$1\] train departing" "$W/logs/deploy-train.log" 2>/dev/null; }
stopcmd() { ddf_run "$W" "$T1" deploy-stop.sh "$@" 2>&1; }
pause_end() { jq -r --arg s "$1" 'select(.scope == $s) | .ended_at' "$W/fake/pauses.jsonl"; }
F=scripts/migrations/2026-12-22-x.sql
# proj <name>: a project whose act row is ready.
proj() { ddf_project "$W" "$1" || { echo "FAIL: project $1"; exit 1; }; ddf_ready "$W" "$1" green "$T0"; }
# bad <project> <sql>: a migration merge and a code merge, queued. Sets BAD.
bad() { local m; m=$(ddf_commit "$W" "$1" "$F" "$2" 11); BAD=$(ddf_commit "$W" "$1" src/bad.ts x 12); ddf_queue "$W" "$1" "$m" "$BAD"; }

# ── M the migration table ───────────────────────────────────────────────────
N=0
mig() { # mig <name> <file> <text> <want> [edit] [<base>]
  N=$((N+1)); local p="m$N" b; ddf_project "$W" "$p"
  [ "${5:-}" != edit ] || ddf_commit "$W" "$p" "$2" "CREATE TABLE a (id int);" 1 >/dev/null
  b=$(sha "$p"); ddf_commit "$W" "$p" "$2" "$3" 2 >/dev/null; git -C "$W/repos/$p" fetch -q
  is "M $1" "$(env -i PATH="$PATH" HARNESS="$W" bash -c '. "$0/bin/lib/deploy-revert.sh"; PROJECT=$1; REPO_DIR=$2; LOG=/dev/null; dr_migration "$3" "$4"' "$SRC" "$p" "$W/repos/$p" "${6:-$b}" "$(sha "$p")")" "$4"
}
mig "no migration" src/a.ts "x" none
mig "ADD COLUMN" "$F" "ALTER TABLE a ADD COLUMN b text;" additive
mig "DROP only in a comment" "$F" "-- DROP COLUMN c later
ALTER TABLE a ADD COLUMN b text;" additive
mig "DROP COLUMN" "$F" "ALTER TABLE a DROP COLUMN b;" non-additive
mig "DROP COLUMN in another migrations folder" supabase/migrations/1_x.sql "ALTER TABLE a DROP COLUMN b;" non-additive
mig "a DO block" "$F" 'DO $$ BEGIN ALTER TABLE a ADD COLUMN b text; END $$;' non-additive
mig "SET NOT NULL" "$F" "ALTER TABLE a ALTER COLUMN b SET NOT NULL;" non-additive
# The endpoint can apply each of these, but the code from before it can fail.
mig "a column type change" "$F" "ALTER TABLE a ALTER COLUMN status TYPE TEXT USING status::text;" non-additive
mig "DROP NOT NULL" "$F" "ALTER TABLE a ALTER COLUMN b DROP NOT NULL;" non-additive
mig "ADD CONSTRAINT UNIQUE" "$F" "ALTER TABLE a ADD CONSTRAINT a_b UNIQUE (b);" non-additive
mig "CREATE UNIQUE INDEX" "$F" "CREATE UNIQUE INDEX a_b ON a (b);" non-additive
mig "ADD COLUMN NOT NULL with no default" "$F" "ALTER TABLE a ADD COLUMN b text NOT NULL;" non-additive
mig "ADD COLUMN NOT NULL DEFAULT NULL" "$F" "ALTER TABLE a ADD COLUMN b text NOT NULL DEFAULT NULL;" non-additive
mig "ADD COLUMN with a CHECK" "$F" "ALTER TABLE a ADD COLUMN b text CHECK (b IS NOT NULL);" non-additive
mig "ADD COLUMN UNIQUE" "$F" "ALTER TABLE a ADD COLUMN b text DEFAULT 'x' UNIQUE;" non-additive
mig "the word DEFAULT only in a string" "$F" "ALTER TABLE a ADD COLUMN b text NOT NULL COLLATE ' DEFAULT ';" non-additive
mig "REVOKE" "$F" "REVOKE ALL ON a FROM app;" non-additive
mig "one bad statement after good ones" "$F" "CREATE TABLE c (id int);
CREATE INDEX c_id ON c (id);
REVOKE ALL ON c FROM app;" non-additive
mig "a type change in a .ts migration" scripts/migrate-x.ts 'await db.execute("ALTER TABLE a ALTER COLUMN s TYPE TEXT USING s::text");' non-additive
mig "ADD COLUMN in a .ts migration" scripts/migrate-x.ts 'await db.execute("ALTER TABLE a ADD COLUMN b text");' additive
# Old code works after each of these.
mig "CREATE TABLE, an index and RLS" "$F" "CREATE TABLE IF NOT EXISTS c (id int PRIMARY KEY, n text NOT NULL UNIQUE);
CREATE INDEX IF NOT EXISTS c_n ON c (n);
ALTER TABLE c ENABLE ROW LEVEL SECURITY;" additive
mig "ADD COLUMN NOT NULL with a default" "$F" "alter table a add column if not exists b text not null default 'it''s NOT NULL';" additive
mig "ADD COLUMN with NOT NULL only in a string" "$F" "ALTER TABLE a ADD COLUMN b text DEFAULT 'x NOT NULL UNIQUE ';" additive
mig "ADD VALUE" "$F" "ALTER TYPE mood ADD VALUE IF NOT EXISTS 'ok';" additive
mig "a file with comments only" "$F" "-- nothing" additive
mig "a DROP COLUMN in a folder that is not ASCII" "prisma/migrations/1_é/migration.sql" "ALTER TABLE a DROP COLUMN b;" non-additive
mig "an edited old migration" "$F" "ALTER TABLE a ADD COLUMN b text;" unproven edit
mig "a schema file with no SQL" prisma/schema.prisma "model A { id Int @id }" unproven
mig "a base that does not resolve" src/a.ts "x" unproven no 0123456789012345678901234567890123456789
rm -f "$W/bin/check-migration-appliable.sh"; printf '#!/bin/bash\nexit 2\n' > "$W/bin/check-migration-appliable.sh"; chmod +x "$W/bin/check-migration-appliable.sh"
mig "the classifier cannot read" "$F" "ALTER TABLE a ADD COLUMN b text;" unproven
rm -f "$W/bin/check-migration-appliable.sh"; ln -s "$SRC/bin/check-migration-appliable.sh" "$W/bin/check-migration-appliable.sh"

# ── B the base: production does not say what it serves ──────────────────────
# drop <project>: a good deploy the train verified, then A = DROP COLUMN, B = code.
drop() {
  proj "$1"; G=$(ddf_commit "$W" "$1" src/g.ts g 10); ddf_queue "$W" "$1" "$G"; ddf_serve "$W" "$1" "$G"; ddf_train "$W" "$1" "$T0"
  A=$(ddf_commit "$W" "$1" "$F" "ALTER TABLE a DROP COLUMN b;" 11); BAD=$(ddf_commit "$W" "$1" src/bad.ts x 12); ddf_serve "$W" "$1" "${2:-}"
}
verdict() { ddf_row "$W" deploy_revert "$1@$BAD" | cut -f1,2 | sed 's/	/ /' | { read -r st d; echo "$st $(jq -r .migration <<<"$d")"; }; }
# order <project> <sha>...: the queue is read by file time, oldest first.
order() { local p="$1" s i=0; shift; ddf_queue "$W" "$p" "$@"; for s in "$@"; do i=$((i+1)); touch -d "@$((DDF_T0+i))" "$W/state/deploy-queue/$p"/*-"${s:0:8}"; done; }
for m in "" observe; do
  ddf_reset "$W"; [ -z "$m" ] || ddf_set "$W" deploy_watch.mode "$m"
  want="stopped non-additive"; [ -z "$m" ] || want="observed non-additive"
  drop "b1$m"; order "b1$m" "$BAD" "$A"; ddf_train "$W" "b1$m" "$T1"
  is "B1 mode '${m:-no row}': the later merge is first in the queue" "$(verdict "b1$m") $(prs)" "$want 0"
  drop "b2$m"; order "b2$m" "$BAD"; ddf_train "$W" "b2$m" "$T1"
  is "B2 mode '${m:-no row}': only the later merge is in the queue" "$(verdict "b2$m") $(prs)" "$want 0"
done
has "B2 observe: the alert says what act mode would do" "$(grep "b2observe-" "$W/calls/alerts")" "Act mode would stop the deploys of this project: the batch has a migration that is non-additive"
ddf_reset "$W"; ddf_set "$W" deploy_watch.mode observe
drop b3 0123456789012345678901234567890123456789; order b3 "$BAD"; ddf_train "$W" b3 "$T1"
is "B3 production serves a commit that git does not have" "$(verdict b3)" "observed non-additive"
drop b4; order b4 "$BAD"; sed -i '/^deploy	org\/b4@/d' "$W/fake/ledger.tsv"; ddf_train "$W" b4 "$T1"
is "B4 no verified deploy is known" "$(verdict b4)" "observed unproven"
drop b5; order b5 "$BAD"; touch "$W/list-rows-down"; ddf_train "$W" b5 "$T1"; rm -f "$W/list-rows-down"
is "B5 the deploy rows do not answer" "$(verdict b5)" "observed unproven"
drop b6; order b6 "$BAD"; printf 'deploy	org/b6@%s	verified	{"target":"staging"}\n' "$A" >> "$W/fake/ledger.tsv"; ddf_train "$W" b6 "$T1"
is "B6 a staging deploy is not a production one" "$(verdict b6)" "observed non-additive"
drop b7 LIVE; ddf_serve "$W" b7 "$A"; order b7 "$A" "$BAD"; ddf_train "$W" b7 "$T1"
is "B7 a merge of the batch is served already: its migration still counts" "$(verdict b7)" "observed non-additive"
proj b8; G=$(ddf_commit "$W" b8 src/g.ts g 10); ddf_queue "$W" b8 "$G"; ddf_serve "$W" b8 "$G"; ddf_train "$W" b8 "$T0"
BAD=$(ddf_commit "$W" b8 src/bad.ts x 12); ddf_serve "$W" b8 ""; order b8 "$BAD"; ddf_train "$W" b8 "$T1"
is "B8 no migration since the last verified deploy" "$(verdict b8)" "observed none"

# ── T4 a DROP COLUMN in the batch; two departures, two projects ─────────────
ddf_reset "$W"; ddf_set "$W" deploy_watch.mode act; proj alpha; proj beta
bad alpha "ALTER TABLE a DROP COLUMN b;"
G=$(ddf_commit "$W" beta src/b.ts b 13); ddf_queue "$W" beta "$G"; ddf_serve "$W" beta "$G"
ddf_train "$W" alpha "$T1"; ddf_train "$W" alpha $((T1+900)); ddf_train "$W" beta "$T1"
is "T4 no PR and no rollback branch" "$(prs) $(git -C "$W/origins/alpha.git" for-each-ref refs/heads/rollback | grep -c .)" "0 0"
is "T4 one stop row, for this project" "$(awk -F'\t' '$1=="deploy_stop" {print $2, $3}' "$W/fake/ledger.tsv" | paste -sd,)" "alpha stopped"
is "T4 one merges pause, for this project" "$(jq -r '"\(.scope) \(.what) \(.actor) \(.ttl_s)"' "$W/calls/pauses" 2>/dev/null)" "alpha merges deploy-stop 604800"
is "T4 one critical alert after two departures" "$(ddf_count "$W/calls/alerts" '^critical	deploy-stop-alpha	deploy-train ') $(ddf_count "$W/calls/alerts")" "1 1"
has "T4 the alert gives the way out" "$(cat "$W/calls/alerts" 2>/dev/null)" 'bin/deploy-stop.sh clear alpha "<reason>"'
is "T4 the deploy_revert row says stopped" "$(ddf_row "$W" deploy_revert "alpha@$BAD" | cut -f1)" stopped
is "T4 the second departure ships nothing, the batch waits" "$(departs alpha) $(ls "$W/state/deploy-queue/alpha" | grep -c .)" "1 2"
has "T4 the train says why, and how to clear it" "$(cat "$W/logs/deploy-train.log")" "[alpha] deploy stop: production still not serving ${BAD:0:8}"
is "T4 the other project departs" "$(grep -c '\[beta\] train VERIFIED live' "$W/logs/deploy-train.log")" 1

# ── S the stop ──────────────────────────────────────────────────────────────
touch "$W/worker-down"; ddf_train "$W" alpha "$T1"
is "S1 a ledger outage: the local marker holds the stop" "$(departs alpha)" 1
stopcmd clear alpha "fix merged" >/dev/null; is "S1 clear in an outage fails and changes nothing" "$? $([ -e "$W/state/deploy-stop/alpha" ] && echo held)" "1 held"
rm -f "$W/worker-down"
for a in "clear alpha" "clear nosuch x" "clear" "stop alpha x" ""; do
  # shellcheck disable=SC2086 # the words are the arguments
  stopcmd $a >/dev/null; is "S2 '$a' is refused" "$? $(stopst alpha)" "2 stopped"
done
has "S3 clear says so" "$(stopcmd clear alpha "fix merged")" "alpha: deploy stop cleared."
is "S3 clear ends the row and the pause" "$(stopst alpha) $(pause_end alpha)" "cleared x"
ddf_train "$W" alpha $((T1+1800))
is "S4 the train departs again, and the same sha is not stopped again" "$(departs alpha) $(stopst alpha) $(ddf_count "$W/calls/alerts") $(prs)" "2 cleared 1 0"
has "S5 clear with no stop" "$(stopcmd clear beta "x")" "beta has no deploy stop"
# Another actor's live pause is not ours to change or to end.
proj gamma; bad gamma "ALTER TABLE a DROP COLUMN b;"; PC=$(ddf_count "$W/calls/pauses")
echo '{"id":99,"scope":"gamma","what":"merges","actor":"console","ended_at":null}' >> "$W/fake/pauses.jsonl"
ddf_train "$W" gamma "$T1"
is "S6 a live pause of another actor is kept" "$(stopst gamma) $(( $(ddf_count "$W/calls/pauses") - PC ))" "stopped 0"
stopcmd clear gamma "x" >/dev/null; is "S6 clear does not end it" "$(stopst gamma) $(pause_end gamma)" "cleared null"
proj delta; bad delta "DROP TABLE a;"; touch "$W/pause-down"; ddf_train "$W" delta "$T1"; rm -f "$W/pause-down"
is "S7 a pause that fails keeps the stop" "$(stopst delta)" stopped
has "S7 the alert says merges are not paused" "$(grep deploy-stop-delta "$W/calls/alerts")" "merges are NOT paused"
# The row could not be written: the marker holds the stop, and clear ends both.
proj eta; bad eta "DROP TABLE a;"; touch "$W/put-down"; ddf_train "$W" eta "$T1"; rm -f "$W/put-down"; ddf_train "$W" eta "$T1"
is "S8 no stop row: the marker holds the stop" "$(stopst eta)|$(departs eta)" "|1"
has "S8 the alert says that only this box holds it" "$(grep deploy-stop-eta "$W/calls/alerts")" "only this box holds the stop"
stopcmd clear eta "x" >/dev/null; is "S8 clear ends the marker and the pause" "$([ -e "$W/state/deploy-stop/eta" ] || echo gone) $(pause_end eta)" "gone x"
# Observe: the same batch writes the decision and stops nothing.
ddf_reset "$W"; ddf_set "$W" deploy_watch.mode observe; proj eps; bad eps "DROP TABLE a;"; ddf_train "$W" eps "$T1"
is "S9 observe: no stop, no pause, one warn" "$(stopst eps)|$(ddf_count "$W/calls/pauses")|$(ddf_count "$W/calls/alerts" '^warn')|$(ddf_count "$W/calls/alerts" '^critical')" "|0|1|0"
is "S9 the row names the migration" "$(ddf_row "$W" deploy_revert "eps@$BAD" | cut -f2- | jq -r .migration)" non-additive

# ── T4b an additive migration: the code goes back, the file stays ───────────
ddf_reset "$W"; ddf_set "$W" deploy_watch.mode act; proj zeta
mkdir -p "$W/dev/zeta/scripts/migrations"; echo "ALTER TABLE a ADD COLUMN b text;" > "$W/dev/zeta/$F"
BAD=$(ddf_commit "$W" zeta src/bad.ts x 51); ddf_queue "$W" zeta "$BAD"; ddf_train "$W" zeta "$T1"
is "T4b one PR, the bad file is gone, the migration stays" "$(prs) $(git -C "$W/origins/zeta.git" ls-tree -r --name-only "$(jq -r .head.ref "$W/fake/prs.jsonl" 2>/dev/null)" 2>/dev/null | paste -sd,)" "1 $F,src/base.ts"
has "T4b the PR says so" "$(cat "$W/calls/body-901" 2>/dev/null)" "migration files stay"
is "0 vendor calls" "$(cat "$W/calls/vendor")" ""

echo "deploy-revert-migration: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
