#!/bin/bash
# tests/schema-check.bh-9928-test.sh — bin/schema-check, the deterministic
# schema check every project runs in CI (BH-9928).
#
#   C1  a finding line names the rule, the model, file:line of the index line
#       and the fix.
#   C2/C3 the same schema as one file and as a folder gives the same findings.
#   C4  0 models parsed -> rc 2, SCHEMA_CHECK: could-not-run.
#   C5/C6 SQLite and Postgres SQL dialects give the same tables and findings.
#   C7  no network: no socket/urllib/http/requests import; runs under env -i.
#   C8  an unknown config key -> rc 2 naming the key.
#   F0  --list-rules prints exactly the 12 ids; the fixture dir has exactly
#       those 12 rule dirs.
#   F   every <rule>/fail exits 1 with the exact count of lines for its rule;
#       every <rule>/pass exits 0 with no line for its rule.
#   P1  7 known prefix-duplicate indexes (Prisma + one raw SQL CREATE INDEX).
#   M1  project-6-shape: clone-suffix for exactly report_choice_ext and
#       report_choice_ext2, audit-cascade for the SQL cascade FK.
#   N1  no-retention-entry with no registry configured: off, with a note.
#   R1-R6 the baseline ratchet and the allow list, in a scratch git repo.
# Run from anywhere: tests/schema-check.bh-9928-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
SC="$DIR/bin/schema-check"
FX="$DIR/tests/fixtures/schema-check.bh-9928"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -n "${T:-}" ] && [ -d "$T" ] || { echo "FAIL: no scratch dir"; exit 1; }

# sc <args...> — sets RC and OUT (stdout and stderr)
sc() { OUT=$(python3 "$SC" "$@" 2>&1); RC=$?; }
# findings <out> — the finding lines with file:line cut, sorted
findings() { grep '^schema-check: [a-z-]*: ' <<<"$1" | grep -v '^schema-check: note:' \
  | sed -E 's/^(schema-check: [a-z-]+: [^:]+): [^ ]+:[0-9]+: /\1: /' | LC_ALL=C sort; }
# copyfx <fixture> <dest> — a private copy of a committed fixture
copyfx() { mkdir -p "$2" && cp -R "$FX/$1/." "$2/"; }

[ -x "$SC" ] && ok || bad "bin/schema-check is not executable"

# --- F0 ---------------------------------------------------------------------
sc --list-rules
WANT="audit-cascade clone-suffix flag-only-index misc-file no-reader-or-writer no-retention-entry one-to-one-side-table per-feature-shared-kind prefix-duplicate-index setting-as-column step-as-columns wide-table-field"
GOT=$(LC_ALL=C sort <<<"$OUT" | tr '\n' ' ' | sed 's/ $//')
[ "$RC" -eq 0 ] && [ "$GOT" = "$WANT" ] && ok || bad "F0 --list-rules rc=$RC ids [$GOT] != [$WANT]"
DIRS=$(for d in "$FX"/*/fail; do basename "$(dirname "$d")"; done | LC_ALL=C sort | tr '\n' ' ' | sed 's/ $//')
[ "$DIRS" = "$WANT" ] && ok || bad "F0 fixture rule dirs [$DIRS] != [$WANT]"

# --- F ----------------------------------------------------------------------
# the exact number of findings each fail fixture must give for its rule
declare -A NFAIL=(
  [no-reader-or-writer]=2 [prefix-duplicate-index]=2 [flag-only-index]=2
  [no-retention-entry]=2 [per-feature-shared-kind]=1 [audit-cascade]=1
  [wide-table-field]=1 [setting-as-column]=3 [step-as-columns]=2
  [one-to-one-side-table]=1 [clone-suffix]=2 [misc-file]=2 )
for rule in $WANT; do
  sc --root "$FX/$rule/fail"
  n=$(grep -c "^schema-check: $rule: " <<<"$OUT")
  if [ "$RC" -eq 1 ] && [ "$n" -eq "${NFAIL[$rule]}" ]; then ok
  else bad "F $rule/fail rc=$RC (want 1), $n line(s) for the rule (want ${NFAIL[$rule]}):"$'\n'"$OUT"; fi
  other=$(grep '^schema-check: [a-z-]*: ' <<<"$OUT" | grep -v "^schema-check: $rule: \|^schema-check: note: ")
  [ -z "$other" ] && ok || bad "F $rule/fail has lines from other rules: $other"
  sc --root "$FX/$rule/pass"
  if [ "$RC" -eq 0 ] && ! grep -q "^schema-check: $rule: " <<<"$OUT" && grep -q '^SCHEMA_CHECK: clean (' <<<"$OUT"; then ok
  else bad "F $rule/pass rc=$RC (want 0, no $rule line):"$'\n'"$OUT"; fi
done

# --- C1 ---------------------------------------------------------------------
sc --root "$FX/prefix-duplicate-index/fail"
LN=$(grep -n '@@index(\[a\])' "$FX/prefix-duplicate-index/fail/prisma/schema.prisma" | head -1 | cut -d: -f1)
if grep -qx "schema-check: prefix-duplicate-index: Order: prisma/schema.prisma:$LN: index (a) is a left prefix of the index (a, b) on the same table — fix: drop this index; the longer index or unique on the same table already serves its queries" <<<"$OUT"; then ok
else bad "C1 no exact Order line at prisma/schema.prisma:$LN:"$'\n'"$OUT"; fi
grep -q '^SCHEMA_CHECK: red 2 finding(s) — prefix-duplicate-index(x2) (' <<<"$OUT" && ok || bad "C1 summary line: $(tail -1 <<<"$OUT")"

# --- C2/C3 ------------------------------------------------------------------
copyfx prefix-count "$T/c2"
rm -rf "$T/c2/prisma/migrations"
printf '{"source": "prisma", "prisma": "prisma/schema.prisma", "code": ["src"]}\n' > "$T/c2/.schema-check/config.json"
sc --root "$T/c2"; ONE=$(findings "$OUT"); RC1=$RC
mkdir -p "$T/c2/prisma/schema"
awk -v d="$T/c2/prisma/schema" '
  /^model / { f = d "/" tolower($2) ".prisma" }
  /^(generator|datasource) / { f = d "/base.prisma" }
  f { print > f } /^}/ { f = "" }' "$T/c2/prisma/schema.prisma"
rm "$T/c2/prisma/schema.prisma"
printf '{"source": "prisma", "prisma": "prisma/schema", "code": ["src"]}\n' > "$T/c2/.schema-check/config.json"
sc --root "$T/c2"; FOLDER=$(findings "$OUT")
[ "$(ls "$T/c2/prisma/schema" | wc -l)" -eq 8 ] && ok || bad "C3 the folder split wrote $(ls "$T/c2/prisma/schema" | wc -l) files (want 8)"
if [ "$RC1" -eq 1 ] && [ "$RC" -eq 1 ] && [ -n "$ONE" ] && [ "$ONE" = "$FOLDER" ]; then ok
else bad "C2/C3 file vs folder differ (rc $RC1/$RC):"$'\n'"$ONE"$'\n'"---"$'\n'"$FOLDER"; fi
[ "$(grep -c . <<<"$ONE")" -eq 6 ] && ok || bad "C2 want 6 findings from the schema alone, got: $ONE"

# --- C4 ---------------------------------------------------------------------
mkdir -p "$T/c4/.schema-check" "$T/c4/prisma" "$T/c4/src"
printf 'generator client {\n  provider = "prisma-client-js"\n}\n\nenum Role {\n  ADMIN\n}\n' > "$T/c4/prisma/schema.prisma"
printf '{"source": "prisma", "prisma": "prisma/schema.prisma", "code": ["src"]}\n' > "$T/c4/.schema-check/config.json"
sc --root "$T/c4"
[ "$RC" -eq 2 ] && grep -q '^SCHEMA_CHECK: could-not-run (0 models parsed' <<<"$OUT" && ok || bad "C4 0 models rc=$RC: $OUT"
sc --root "$T/nonexistent-root"
[ "$RC" -eq 2 ] && grep -q '^SCHEMA_CHECK: could-not-run' <<<"$OUT" && ok || bad "C4b missing root rc=$RC: $OUT"
mkdir -p "$T/c4b"
sc --root "$T/c4b"
[ "$RC" -eq 2 ] && grep -q 'could-not-run (no config at ' <<<"$OUT" && ok || bad "C4c no config rc=$RC: $OUT"

# --- C5/C6 ------------------------------------------------------------------
mkdir -p "$T/lite/.schema-check" "$T/lite/sql" "$T/lite/src" "$T/pg/.schema-check" "$T/pg/sql" "$T/pg/src"
cat > "$T/lite/sql/0001.sql" <<'SQL'
-- SQLite / libSQL dialect
CREATE TABLE IF NOT EXISTS `accounts` (
  `id` INTEGER PRIMARY KEY AUTOINCREMENT,
  `email` TEXT NOT NULL,
  `is_active` INTEGER NOT NULL DEFAULT 1
);
CREATE TABLE [entries] (
  id INTEGER PRIMARY KEY,
  account_id INTEGER NOT NULL REFERENCES accounts(id),
  kind TEXT,
  amount INTEGER
);
CREATE INDEX IF NOT EXISTS idx_entries_account ON entries(account_id);
CREATE INDEX IF NOT EXISTS idx_entries_account_kind ON entries(account_id, kind);
CREATE INDEX idx_accounts_active ON `accounts` (`is_active`);
SQL
cat > "$T/pg/sql/0001.sql" <<'SQL'
-- Postgres dialect
CREATE TABLE "public"."accounts" (
  "id" SERIAL NOT NULL,
  "email" TEXT NOT NULL,
  "is_active" BOOLEAN NOT NULL DEFAULT true,
  CONSTRAINT "accounts_pkey" PRIMARY KEY ("id")
);
CREATE TABLE public.entries (
  id serial PRIMARY KEY,
  account_id integer NOT NULL,
  kind text,
  amount integer
);
/* the FK arrives in a later statement, the way prisma migrate writes it */
ALTER TABLE "public"."entries" ADD CONSTRAINT "entries_account_id_fkey" FOREIGN KEY ("account_id") REFERENCES "public"."accounts"("id") ON DELETE RESTRICT ON UPDATE CASCADE;
CREATE INDEX "idx_entries_account" ON "public"."entries" USING btree ("account_id");
CREATE INDEX "idx_entries_account_kind" ON "public"."entries"("account_id", "kind" DESC);
CREATE INDEX "idx_accounts_active" ON "public"."accounts"("is_active");
CREATE OR REPLACE FUNCTION f() RETURNS trigger AS $$ BEGIN RETURN NEW; END; $$ LANGUAGE plpgsql;
SQL
for d in lite pg; do
  printf '{"source": "sql", "migrations": ["sql"], "code": ["src"]}\n' > "$T/$d/.schema-check/config.json"
  printf 'const a = "INSERT INTO accounts (email) VALUES (?)";\nconst b = "SELECT * FROM accounts JOIN entries ON 1=1";\nconst c = "INSERT INTO entries (kind) VALUES (?)";\n' > "$T/$d/src/q.ts"
done
sc --root "$T/lite"; LITE=$(findings "$OUT"); RCL=$RC; LS=$(tail -1 <<<"$OUT")
sc --root "$T/pg";   PG=$(findings "$OUT");   RCP=$RC; PS=$(tail -1 <<<"$OUT")
WANT56=$'schema-check: flag-only-index: accounts: single-column index on the flag column is_active — fix: index the flag together with the column the query filters or sorts by, or use a partial index\nschema-check: prefix-duplicate-index: entries: index (account_id) is a left prefix of the index (account_id, kind) on the same table — fix: drop this index; the longer index or unique on the same table already serves its queries'
[ "$RCL" -eq 1 ] && [ "$LITE" = "$WANT56" ] && ok || bad "C5 SQLite findings rc=$RCL:"$'\n'"$LITE"
# the same index; Postgres declares the column BOOLEAN, SQLite stores it as INTEGER
[ "$RCP" -eq 1 ] && [ "$PG" = "${WANT56/the flag column is_active/the boolean column is_active}" ] && ok || bad "C6 Postgres findings rc=$RCP:"$'\n'"$PG"
grep -q '(2 models, 5 indexes,' <<<"$LS" && grep -q '(2 models, 5 indexes,' <<<"$PS" && ok || bad "C5/C6 table and index counts: [$LS] [$PS]"

# --- C7 ---------------------------------------------------------------------
NET=$(grep -nE '^\s*(import|from)\s+(socket|urllib|http|requests|ftplib|smtplib)\b' "$SC")
[ -z "$NET" ] && ok || bad "C7 a network module is imported: $NET"
OUT=$(env -i PATH=/usr/bin:/bin python3 "$SC" --root "$FX/clone-suffix/fail" 2>&1); RC=$?
[ "$RC" -eq 1 ] && grep -q '^schema-check: clone-suffix: InvoiceV2: ' <<<"$OUT" && ok || bad "C7 env -i run rc=$RC: $OUT"

# --- C8 ---------------------------------------------------------------------
copyfx clone-suffix/fail "$T/c8"
printf '{"source": "prisma", "prisma": "prisma/schema.prisma", "retension_registry": ["x"]}\n' > "$T/c8/.schema-check/config.json"
sc --root "$T/c8"
[ "$RC" -eq 2 ] && grep -q "unknown config key 'retension_registry'" <<<"$OUT" && ok || bad "C8 unknown key rc=$RC: $OUT"
printf '{"source": "prisma", "prisma": "prisma/schema.prisma", "limits": {"wide_fields": 3}}\n' > "$T/c8/.schema-check/config.json"
sc --root "$T/c8"
[ "$RC" -eq 2 ] && grep -q "unknown config key 'limits.wide_fields'" <<<"$OUT" && ok || bad "C8b unknown limits key rc=$RC: $OUT"
printf '{"source": "prisma", "prisma": "prisma/schema.prisma", "code": ["src"]}\n' > "$T/c8/.schema-check/config.json"
sc --root "$T/c8" --only clone-suffix,no-such-rule
[ "$RC" -eq 2 ] && grep -q "unknown rule 'no-such-rule'" <<<"$OUT" && ok || bad "C8c unknown --only rule rc=$RC: $OUT"

# C8d limits.settings_kv_max_fields: a key/value model with 3 scalar fields is a settings table at the default (5), not at 2
copyfx setting-as-column/fail "$T/c8d"
printf '\nmodel Pair {\n  id    Int    @id @default(autoincrement())\n  key   String @unique\n  value String\n}\n' >> "$T/c8d/prisma/schema.prisma"
sc --root "$T/c8d" --only setting-as-column
grep -q '^schema-check: setting-as-column: Pair: ' <<<"$OUT" && ok || bad "C8d the key/value model is reported at the default limit: $OUT"
python3 - "$T/c8d/.schema-check/config.json" <<'PY'
import json, sys
c = json.load(open(sys.argv[1])); c["limits"] = {"settings_kv_max_fields": 2}
json.dump(c, open(sys.argv[1], "w"))
PY
sc --root "$T/c8d" --only setting-as-column
[ "$RC" -ne 2 ] && ! grep -q '^schema-check: setting-as-column: Pair: ' <<<"$OUT" && grep -q '^schema-check: setting-as-column: FeatureSettings: ' <<<"$OUT" && ok || bad "C8d limit 2 stops the key/value finding and keeps the named one rc=$RC: $OUT"

# --- P1 ---------------------------------------------------------------------
sc --root "$FX/prefix-count"
n=$(grep -c '^schema-check: prefix-duplicate-index: ' <<<"$OUT")
[ "$RC" -eq 1 ] && [ "$n" -eq 7 ] && ok || bad "P1 want exactly 7 prefix-duplicate-index findings, rc=$RC n=$n:"$'\n'"$OUT"
grep -q '^schema-check: prefix-duplicate-index: F: prisma/migrations/20261102000000_raw/migration.sql:2: index (s) ' <<<"$OUT" && ok || bad "P1 the raw SQL CREATE INDEX is not reported"
grep -q '^schema-check: prefix-duplicate-index: G: ' <<<"$OUT" && bad "P1 a unique prefix (G) was reported" || ok

# --- M1 ---------------------------------------------------------------------
sc --root "$FX/project-6-shape"
CL=$(grep '^schema-check: clone-suffix: ' <<<"$OUT" | cut -d: -f3 | tr -d ' ' | LC_ALL=C sort | tr '\n' ' ')
[ "$RC" -eq 1 ] && [ "$CL" = "report_choice_ext report_choice_ext2 " ] && ok || bad "M1 clone-suffix models [$CL] rc=$RC"
grep -q '^schema-check: audit-cascade: audit_log: migrations/0001_init.sql:[0-9]*: log row audit_log.user_id ' <<<"$OUT" && ok || bad "M1 no audit-cascade for audit_log.user_id:"$'\n'"$OUT"
grep -q '^schema-check: note: misc-file off: sql mode' <<<"$OUT" && ok || bad "M1 no misc-file off note in sql mode"

# --- N1 ---------------------------------------------------------------------
copyfx no-retention-entry/fail "$T/n1"
printf '{"source": "prisma", "prisma": "prisma/schema.prisma", "code": ["src"]}\n' > "$T/n1/.schema-check/config.json"
sc --root "$T/n1"
[ "$RC" -eq 0 ] && grep -q '^schema-check: note: no-retention-entry off: no retention_registry' <<<"$OUT" && ok || bad "N1 no registry: rc=$RC: $OUT"
printf '{"source": "prisma", "prisma": "prisma/schema.prisma", "code": ["src"], "retention_registry": ["docs/missing.md"]}\n' > "$T/n1/.schema-check/config.json"
sc --root "$T/n1"
[ "$RC" -eq 2 ] && grep -q 'retention_registry file docs/missing.md is not readable' <<<"$OUT" && ok || bad "N1b missing registry file rc=$RC: $OUT"

# --- R1-R6 ------------------------------------------------------------------
G() { git -C "$1" -c user.email=fixture@example.invalid -c user.name=fixture -c commit.gpgsign=false "${@:2}" >/dev/null 2>&1; }
newrepo() { # newrepo <dir> -> the clone-suffix fail fixture, baseline written, committed on main
  copyfx clone-suffix/fail "$1"
  G "$1" init -q -b main
  python3 "$SC" --root "$1" --write-baseline >/dev/null 2>&1
  G "$1" add -A; G "$1" commit -q -m base
  G "$1" checkout -q -b feature
}
newrepo "$T/r1"
[ "$(grep -vc '^#' "$T/r1/.schema-check/baseline.tsv")" -eq 2 ] && ok || bad "R0 the written baseline has $(grep -vc '^#' "$T/r1/.schema-check/baseline.tsv") rows (want 2)"
sc --root "$T/r1" --base main
[ "$RC" -eq 0 ] && grep -q '^SCHEMA_CHECK: clean' <<<"$OUT" && ok || bad "R0 a baselined tree is clean against main: rc=$RC $OUT"
# R1: the branch adds a violation AND its baseline row
printf '\nmodel InvoiceV3 {\n  id Int @id @default(autoincrement())\n}\n' >> "$T/r1/prisma/schema.prisma"
printf '  await prisma.invoiceV3.create({ data: {} });\n  await prisma.invoiceV3.findMany();\n' >> "$T/r1/src/app.ts"
printf 'clone-suffix\tInvoiceV3\n' >> "$T/r1/.schema-check/baseline.tsv"
G "$T/r1" commit -qam grow
sc --root "$T/r1" --base main
[ "$RC" -eq 1 ] && grep -q '^schema-check: baseline-grew: -: .schema-check/baseline.tsv:[0-9]*: baseline row .clone-suffix InvoiceV3. is not in the baseline at main' <<<"$OUT" && ok || bad "R1 a grown baseline rc=$RC: $OUT"
# R2: the branch fixes a violation and removes its row
newrepo "$T/r2"
python3 - "$T/r2/prisma/schema.prisma" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
s = re.sub(r"model InvoiceV2 \{[^}]*\}\n", "", s); open(p, "w").write(s)
PY
grep -v 'InvoiceV2' "$T/r2/.schema-check/baseline.tsv" > "$T/r2/b" && mv "$T/r2/b" "$T/r2/.schema-check/baseline.tsv"
sed -i '/invoiceV2/d' "$T/r2/src/app.ts"
G "$T/r2" commit -qam shrink
sc --root "$T/r2" --base main
[ "$RC" -eq 0 ] && grep -q '^SCHEMA_CHECK: clean' <<<"$OUT" && ok || bad "R2 a shrunk baseline rc=$RC: $OUT"
# R3: the row goes, the violation stays
newrepo "$T/r3"
grep -v 'InvoiceV2' "$T/r3/.schema-check/baseline.tsv" > "$T/r3/b" && mv "$T/r3/b" "$T/r3/.schema-check/baseline.tsv"
G "$T/r3" commit -qam drop-row
sc --root "$T/r3" --base main
[ "$RC" -eq 1 ] && grep -q '^schema-check: clone-suffix: InvoiceV2: ' <<<"$OUT" && ! grep -q 'baseline-grew' <<<"$OUT" && ok || bad "R3 a removed row with the violation kept rc=$RC: $OUT"
# R4: an allow row with no owner
newrepo "$T/r4"
printf 'clone-suffix\tUserNew\t\tthe import table, kept on purpose\n' > "$T/r4/.schema-check/allow.tsv"
sc --root "$T/r4" --base main
[ "$RC" -eq 1 ] && grep -q '^schema-check: allow-invalid: -: .schema-check/allow.tsv:1: ' <<<"$OUT" && ok || bad "R4 allow row with no owner rc=$RC: $OUT"
# R4b: a valid allow row covers a live finding that is not in the baseline
printf 'clone-suffix\tInvoiceV2\tfixture-owner\tthe v2 import table, kept on purpose\n' > "$T/r4/.schema-check/allow.tsv"
grep -v 'InvoiceV2' "$T/r4/.schema-check/baseline.tsv" > "$T/r4/b" && mv "$T/r4/b" "$T/r4/.schema-check/baseline.tsv"
sc --root "$T/r4" --base main
[ "$RC" -eq 0 ] && ! grep -q 'InvoiceV2' <<<"$OUT" && ok || bad "R4b a valid allow row rc=$RC: $OUT"
# R4c: a baseline row with an unknown rule
printf 'no-such-rule\tX\n' >> "$T/r4/.schema-check/baseline.tsv"
sc --root "$T/r4"
[ "$RC" -eq 1 ] && grep -q '^schema-check: baseline-invalid: ' <<<"$OUT" && ok || bad "R4c baseline row with an unknown rule rc=$RC: $OUT"
# R5: first adoption — the base has no .schema-check/config.json
copyfx clone-suffix/fail "$T/r5"
mv "$T/r5/.schema-check" "$T/r5-sc"
G "$T/r5" init -q -b main; G "$T/r5" add -A; G "$T/r5" commit -q -m pre-adoption
G "$T/r5" checkout -q -b adopt
mv "$T/r5-sc" "$T/r5/.schema-check"
python3 "$SC" --root "$T/r5" --write-baseline >/dev/null 2>&1
G "$T/r5" add -A; G "$T/r5" commit -q -m adopt
sc --root "$T/r5" --base main
[ "$RC" -eq 0 ] && grep -q '^schema-check: note: ratchet off: main has no .schema-check/config.json (first adoption)' <<<"$OUT" && ok || bad "R5 first adoption rc=$RC: $OUT"
sc --root "$T/r5" --base no-such-ref
[ "$RC" -eq 2 ] && grep -q 'could-not-run (--base no-such-ref is not a commit' <<<"$OUT" && ok || bad "R5b a bad --base ref rc=$RC: $OUT"
# R6: --write-baseline round trip, byte-identical on a second write
copyfx clone-suffix/fail "$T/r6"
sc --root "$T/r6" --write-baseline
[ "$RC" -eq 0 ] && grep -q '^SCHEMA_CHECK: baseline written (2 row(s) to .schema-check/baseline.tsv' <<<"$OUT" && ok || bad "R6 write rc=$RC: $OUT"
cp "$T/r6/.schema-check/baseline.tsv" "$T/r6-first.tsv"
sc --root "$T/r6"
[ "$RC" -eq 0 ] && grep -q '^SCHEMA_CHECK: clean' <<<"$OUT" && ok || bad "R6 check after write rc=$RC: $OUT"
sc --root "$T/r6" --write-baseline
cmp -s "$T/r6-first.tsv" "$T/r6/.schema-check/baseline.tsv" && ok || bad "R6 the second write is not byte-identical"
[ "$(grep -v '^#' "$T/r6/.schema-check/baseline.tsv")" = $'clone-suffix\tInvoiceV2\nclone-suffix\tUserNew' ] && ok || bad "R6 baseline rows: $(cat "$T/r6/.schema-check/baseline.tsv")"
# R6b: a fixed violation leaves a note, not a failure
python3 - "$T/r6/prisma/schema.prisma" <<'PY'
import re, sys
p = sys.argv[1]; s = open(p).read()
s = re.sub(r"model UserNew \{[^}]*\}\n", "", s); open(p, "w").write(s)
PY
sc --root "$T/r6"
[ "$RC" -eq 0 ] && grep -q $'^schema-check: note: fixed, remove from baseline: clone-suffix UserNew$' <<<"$OUT" && ok || bad "R6b stale row note rc=$RC: $OUT"

echo "schema-check.bh-9928: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
