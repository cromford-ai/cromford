#!/bin/bash
# tests/cost-rows-acct-backfill.bh-11692-test.sh — the suite of
# bin/oneoff/cost-rows-acct-backfill.sh (BH-3986 one-shot SQL printer).
#
# BH-11692 moved the script to bin/oneoff/ with an EXPIRES date. Its cases
# moved here, verbatim, from tests/cost-row-attribution.bh-3986-test.sh (AC3)
# and its race-sigpipe-echo lint case from
# tests/determinism-lint-bin-batch1.bh-6652-test.sh (D1). The file name starts
# with the script's stem and the text names the oneoff path, so the weekly
# expiry step (bin/lib/oneoff-expire.sh) deletes this suite with the script.
#
#   AC3  the dry-run SQL a human applies: (a) blocks per labelled account,
#        (b) quoting and refusal, (c) nothing to emit, --out, (d) the SQL
#        applied to a scratch SQLite built from the worker's schema,
#        (e) no token in the SQL.
#   D1   race-sigpipe-echo lint with the bin/ scope line: rc 0; bash -n clean.
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/cost-rows-acct-backfill.bh-11692-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/jobs-schema.sh" && jobs_schema_render || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset HARNESS_ENV_DIR ACCOUNTS_DIR
mkdir -p "$T/env/accounts.d"

# THE REGISTRY. max1 and max5 carry an ACCOUNT_LABEL, max9 does not. A token
# sits in max1's file so a read that sources it (or copies it) is visible.
cat > "$T/env/accounts.d/max1.env" <<'EOF'
ACCOUNT_NAME=max1
ACCOUNT_VENDOR=claude
ACCOUNT_LABEL=max1@example.com
CLAUDE_CODE_OAUTH_TOKEN=tok-max1-fixture
EOF
cat > "$T/env/accounts.d/max5.env" <<'EOF'
ACCOUNT_NAME=max5
ACCOUNT_VENDOR=claude
ACCOUNT_LABEL="max5@example.com"
EOF
cat > "$T/env/accounts.d/max9.env" <<'EOF'
ACCOUNT_NAME=max9
ACCOUNT_VENDOR=claude
EOF
# The file `accounts.d/../x.env` would hit. A name that escapes the dir must
# never read it.
echo 'ACCOUNT_LABEL=SENTINEL-OUTSIDE-ACCOUNTS-D' > "$T/env/x.env"

# ============================================================================
# AC3 — the backfill generator, dry-run only
# ============================================================================
BF="$DIR/bin/oneoff/cost-rows-acct-backfill.sh"
if [ ! -x "$BF" ]; then
  bad "AC3 bin/oneoff/cost-rows-acct-backfill.sh is missing or not executable"
else
  SQL=$(bash "$BF" --accounts-dir "$T/env/accounts.d" 2>"$T/bf.err"); brc=$?
  [ "$brc" = 0 ] && ok || bad "AC3(a) rc $brc: $(cat "$T/bf.err")"
  [ "$(grep -c '^UPDATE cost_rows' <<<"$SQL")" = 2 ] && ok || bad "AC3(a) want exactly 2 UPDATE blocks: $SQL"
  grep -qF "SET auth_account = 'max1@example.com'" <<<"$SQL" && grep -qF "SET auth_account = 'max5@example.com'" <<<"$SQL" \
    && ok || bad "AC3(a) max1/max5 targets missing: $SQL"
  grep -qF "raw = REPLACE(raw, ',acct:max1,', ',max1@example.com,')" <<<"$SQL" && ok || bad "AC3(a) the raw REPLACE clause is missing: $SQL"
  grep -qF "before_max1" <<<"$SQL" && grep -qF "after_max1" <<<"$SQL" && ok || bad "AC3(a) before_/after_ SELECTs missing"
  grep -q max9 <<<"$SQL" && bad "AC3(a) an unlabelled account got a block: $SQL" || ok
  grep -q tok-max1-fixture <<<"$SQL" && bad "AC3(e) the fixture token is in the SQL" || ok
  # (b) quoting and refusal
  mkdir -p "$T/bfq" "$T/bfc" "$T/bfe"
  printf 'ACCOUNT_NAME=max2\nACCOUNT_LABEL=o'"'"'neil@x.test\n' > "$T/bfq/max2.env"
  SQLQ=$(bash "$BF" --accounts-dir "$T/bfq" 2>/dev/null)
  grep -qF "'o''neil@x.test'" <<<"$SQLQ" && ok || bad "AC3(b) a quote in the label must be doubled: $SQLQ"
  printf 'ACCOUNT_NAME=max3\nACCOUNT_LABEL=a,b@x.test\n' > "$T/bfc/max3.env"
  SQLC=$(bash "$BF" --accounts-dir "$T/bfc" 2>/dev/null); crc=$?
  [ "$crc" = 2 ] && [ -z "$SQLC" ] && ok || bad "AC3(b) a comma label must be rc 2 with no SQL (rc $crc): $SQLC"
  # (c) nothing to emit
  bash "$BF" --accounts-dir "$T/bfe" >"$T/bfe.out" 2>&1; erc=$?
  [ "$erc" = 1 ] && grep -qi 'no account' "$T/bfe.out" && ok || bad "AC3(c) an empty dir must be rc 1 with a message (rc $erc): $(cat "$T/bfe.out")"
  # --out writes the same SQL to a file
  bash "$BF" --accounts-dir "$T/env/accounts.d" --out "$T/bf.sql" >/dev/null 2>&1
  [ "$(cat "$T/bf.sql" 2>/dev/null)" = "$SQL" ] && ok || bad "AC3 --out did not write the printed SQL"
  # (d) apply it to a scratch table built from the worker's own schema
  if command -v python3 >/dev/null && python3 -c 'import sqlite3' 2>/dev/null; then
    DOUT=$(python3 - "$DIR/worker/jobs/schema.sql" "$T/bf.sql" <<'PY'
import sqlite3, sys
db = sqlite3.connect(':memory:')
db.executescript(open(sys.argv[1]).read())
def line(acct, i):
    return ','.join(['2026-10-01T00:00:0%dZ' % i, 'orgo-desktop', 'p', 'triage', 'claude', 'm', '0', '1',
                     '1', '1', '0', '0', '0.01', 'subscription', 'fp', acct, 's', 'transcript', '', '', '', '', '', 'acct=max1', '', ''])
rows = [('acct:max1', 1), ('acct:max1', 2), ('acct:max1', 3), ('max1@example.com', 4), ('acct:max10', 5)]
for a, i in rows:
    db.execute("INSERT INTO cost_rows (box,row_hash,line_no,auth_account,raw,inserted_at) VALUES ('b',?,?,?,?,'2026-10-01T00:00:00Z')", ('h%d' % i, i, a, line(a, i)))
sql = open(sys.argv[2]).read()
db.executescript(sql)
left = db.execute("SELECT COUNT(*) FROM cost_rows WHERE auth_account='acct:max1'").fetchone()[0]
same = db.execute("SELECT COUNT(DISTINCT auth_account), COUNT(*) FROM cost_rows WHERE row_hash IN ('h1','h2','h3','h4')").fetchone()
raw_ok = all(r.split(',')[15] == a for a, r in db.execute("SELECT auth_account, raw FROM cost_rows"))
ten = db.execute("SELECT auth_account FROM cost_rows WHERE row_hash='h5'").fetchone()[0]
before = db.total_changes
db.executescript(sql)
print('left=%d distinct=%d n=%d raw=%s ten=%s rerun=%d' % (left, same[0], same[1], raw_ok, ten, db.total_changes - before))
PY
)
    [ "$DOUT" = "left=0 distinct=1 n=4 raw=True ten=acct:max10 rerun=0" ] && ok || bad "AC3(d) applied SQL result: $DOUT"
  else
    echo "AC3(d) skipped: no python3 sqlite3 module on this box"
  fi
fi

# ============================================================================
# D1 — race-sigpipe-echo lint (moved from determinism-lint-bin-batch1.bh-6652)
# ============================================================================
cp "$DIR/catalog/determinism-lint.conf" "$T/scope.conf"
printf 'scope race-sigpipe-echo (^|/)bin/.*\\.sh$\n' >> "$T/scope.conf"
( cd "$DIR" && DETERMINISM_LINT_CONF="$T/scope.conf" bin/test-determinism-lint.sh bin/oneoff/cost-rows-acct-backfill.sh ) > "$T/lint.out" 2>&1
lrc=$?
[ "$lrc" = 0 ] && ok || bad "D1 lint rc $lrc: $(head -3 "$T/lint.out")"
grep -q ': race-sigpipe-echo:' "$T/lint.out" && bad "D1 race-sigpipe-echo finding left: $(cat "$T/lint.out")" || ok
bash -n "$DIR/bin/oneoff/cost-rows-acct-backfill.sh" 2>/dev/null && ok || bad "D1 bash -n failed"

echo "cost-rows-acct-backfill.bh-11692: $PASS pass, $FAIL fail"; [ "$FAIL" -eq 0 ]
