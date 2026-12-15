#!/bin/bash
# tests/schema-check-speed.bh-9928-test.sh — bin/schema-check on the largest
# schema shape the ticket names (project-6: 384 tables) stays under 20 s (BH-9928).
#
#   S1  a generated SQL-only schema of 384 tables (8 to 60 columns, 2 to 6
#       indexes each, 40 `_ext` clones) and a 2,000-file code tree: exit 1
#       (the 40 clones are found) and the script's own measured time, from its
#       summary line, is under 20 s. The suite prints that number.
# The fixture is generated from fixed arithmetic, no randomness. The time is
# the one bin/schema-check measures for itself (time.monotonic), so this suite
# reads no clock.
# Run from anywhere: tests/schema-check-speed.bh-9928-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
SC="$REPO/bin/schema-check"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -n "${T:-}" ] && [ -d "$T" ] || { echo "FAIL: no scratch dir"; exit 1; }

P="$T/big"
python3 - "$P" <<'PY'
import json, os, sys
p = sys.argv[1]
os.makedirs(p + "/.schema-check"); os.makedirs(p + "/migrations")
json.dump({"source": "sql", "migrations": ["migrations"], "code": ["src"]}, open(p + "/.schema-check/config.json", "w"))
names = ["t%03d_item" % i for i in range(344)] + ["t%03d_item_ext" % i for i in range(40)]
out = []
for n, name in enumerate(names):
    ncol = 8 + (n * 7) % 53
    cols = ["  id INTEGER PRIMARY KEY"] + ["  c%02d TEXT" % c for c in range(1, ncol)]
    out.append("CREATE TABLE %s (\n%s\n);" % (name, ",\n".join(cols)))
    for k in range(2 + n % 5):
        a, b = 1 + k, 2 + k
        out.append("CREATE INDEX %s_i%d ON %s (c%02d, c%02d);" % (name, k, name, a, b))
for f in range(8):
    open("%s/migrations/%04d.sql" % (p, f), "w").write("\n".join(out[f::8]) + "\n")
for i in range(2000):
    d = "%s/src/m%02d" % (p, i % 40)
    os.makedirs(d, exist_ok=True)
    t = names[i % len(names)]
    body = "".join("export const q%d = \"SELECT c01 FROM %s WHERE id = ?\";\n" % (j, t) for j in range(20))
    body += "export const w = \"INSERT INTO %s (c01) VALUES (?)\";\n" % t
    open("%s/f%04d.ts" % (d, i), "w").write(body)
PY
[ "$(ls "$P/migrations" | wc -l)" -eq 8 ] && [ "$(find "$P/src" -name '*.ts' | wc -l)" -eq 2000 ] && ok || bad "S0 the generated project is incomplete"

OUT=$(python3 "$SC" --root "$P" 2>&1); RC=$?
SUM=$(grep '^SCHEMA_CHECK: ' <<<"$OUT")
SECS=$(sed -nE 's/^SCHEMA_CHECK: .*, ([0-9]+\.[0-9]+)s\)$/\1/p' <<<"$SUM")
echo "schema-check-speed: 384 tables, 2000 code files: ${SECS:-?} s (budget 20 s)"
[ "$RC" -eq 1 ] && ok || bad "S1 rc=$RC (want 1): $SUM"
grep -q '(384 models, ' <<<"$SUM" && ok || bad "S1 not 384 models parsed: $SUM"
[ "$(grep -c '^schema-check: clone-suffix: ' <<<"$OUT")" -eq 40 ] && ok || bad "S1 want 40 clone-suffix findings, got $(grep -c '^schema-check: clone-suffix: ' <<<"$OUT")"
if [ -n "$SECS" ] && python3 -c "import sys; sys.exit(0 if float(sys.argv[1]) < 20 else 1)" "$SECS"; then ok
else bad "S1 took ${SECS:-?} s, budget 20 s"; fi

echo "schema-check-speed.bh-9928: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
