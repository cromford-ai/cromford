#!/bin/bash
# tests/gh-ledger-report-by-reason.bh-10352-test.sh — BH-10352:
# `bin/gh-ledger-report.sh --by-reason`, spent reads (GET rows with counted 1)
# per lane and reason (ledger column 16) over --last.
#
# Rows are written by the REAL writer (bin/lib/gh-rest-ledger.sh
# gh_ledger_append) into a scratch HARNESS; the test then stamps column 1 with a
# fixture time and moves each row into the fixture hour file, so the report's
# window runs on GH_LEDGER_REPORT_NOW and never on the wall clock.
#
#   BR1  3 lanes x reasons -> the RANK SPENT LANE REASON rows and spent_reads
#   BR2  304, cache, 000 and POST rows are not counted
#   BR3  a 15-column row (written before column 16) groups as `-`, not `none`
#   BR4  an empty window prints `no spent reads in window`, rc 0
#   BR5  event:pr:4711 and event:pr:4712 fold into one event:pr row
#   BR6  --by-reason --per-merged-pr is rc 2; the plain report keeps its shape
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/gh-ledger-report-by-reason.bh-10352-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
REPORT="$DIR/bin/gh-ledger-report.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -x "$REPORT" ] || { echo "FAIL: $REPORT missing or not executable"; exit 1; }

mkdir -p "$T/fakebin" "$T/w"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/gh-calls.txt"\nexit 0\n' "$T" > "$T/fakebin/gh"
chmod +x "$T/fakebin/gh"
export PATH="$T/fakebin:$PATH"
unset H GH_REASON HARNESS_LANE GH_LEDGER_CALLER

NOW=$(date -u -d '2026-11-27T06:59:00Z' +%s)
export GH_LEDGER_REPORT_NOW="$NOW"
D="$T/led"; mkdir -p "$D"

# put <ts> <lane> <reason|-unset-> <method> <path> <status> <counted> [source]
# — one row from the real writer, stamped <ts>, into $D/<hour>.tsv.
put() {
  local w="$T/w/state/gh-rest-ledger" r="$3"
  rm -rf "$T/w/state"
  if [ "$r" = -unset- ]; then
    ( unset GH_REASON; HARNESS="$T/w" HARNESS_LANE="$2" bash -c '. "$1/bin/lib/gh-rest.sh"; gh_ledger_append "$2" "$3" "$4" "$5" "$6"' _ \
        "$DIR" "${8:-rest}" "$4" "$5" "$6" "$7" )
  else
    HARNESS="$T/w" HARNESS_LANE="$2" GH_REASON="$r" bash -c '. "$1/bin/lib/gh-rest.sh"; gh_ledger_append "$2" "$3" "$4" "$5" "$6"' _ \
      "$DIR" "${8:-rest}" "$4" "$5" "$6" "$7"
  fi
  awk -F'\t' -v OFS='\t' -v ts="$1" '{ $1 = ts; print }' "$w"/*.tsv >> "$D/${1%%:*}.tsv"
}
puts() { local n=$1 i; shift; for (( i = 0; i < n; i++ )); do put "$@"; done; }
run() { OUT=$("$REPORT" "$@" 2>&1); RC=$?; }
ranked() { printf '%s\n' "$OUT" | awk '$1 ~ /^[0-9]+$/' | tr -s ' ' | sed 's/^ //'; }

# ── BR1 + BR2 + BR5: the fixture hour ─────────────────────────────────────────
puts 4 2026-11-27T06:10:00Z wake-loop event:pr:4711 GET repos/o/r/pulls/1 200 1
puts 2 2026-11-27T06:11:00Z wake-loop event:pr:4712 GET repos/o/r/pulls/2 200 1
puts 3 2026-11-27T06:20:00Z merge-conductor record-miss:stale GET repos/o/r/pulls/3 200 1
puts 1 2026-11-27T06:21:00Z merge-conductor -unset- GET repos/o/r/pulls/3 200 1
puts 2 2026-11-27T06:30:00Z prr-sweep backstop GET repos/o/r/pulls 200 1 gh
# BR2: not spent — 304, cache, 000, a POST, a row 1 s before the window.
put 2026-11-27T06:40:00Z wake-loop event:pr:4713 GET repos/o/r/pulls/4 304 0
put 2026-11-27T06:40:00Z wake-loop event:pr:4713 GET repos/o/r/pulls/4 cache 0 gh
put 2026-11-27T06:40:00Z wake-loop event:pr:4713 GET repos/o/r/pulls/4 000 0
put 2026-11-27T06:40:00Z prr-sweep backstop POST repos/o/r/issues/4/comments 201 1
put 2026-11-27T05:58:59Z prr-sweep backstop GET repos/o/r/pulls 200 1
printf 'torn\trow\n' >> "$D/2026-11-27T06.tsv"

run --last 1h --dir "$D" --by-reason --top 0
[ "$RC" = 0 ] && ok || bad "BR1 rc $RC: $OUT"
grep -q '^BY_REASON  spent_reads=12  per_hour=12$' <<<"$OUT" && ok || bad "BR1/BR2 the BY_REASON line: $OUT"
grep -q '^RANK  SPENT  LANE  *REASON$' <<<"$OUT" && ok || bad "BR1 the column header: $OUT"
want=$(printf '%s\n' "1 6 wake-loop event:pr" "2 3 merge-conductor record-miss:stale" "3 2 prr-sweep backstop" "4 1 merge-conductor none")
[ "$(ranked)" = "$want" ] && ok || bad "BR1/BR5 the ranked rows: want [$want] got [$(ranked)]"
echo "BR1 fixture hour (PR body):"; printf '%s\n' "$OUT" | sed 's/^/  /'

# ── BR3: a 15-column row groups as `-` ──────────────────────────────────────────
printf '2026-11-27T06:50:00Z\told-lane\t-\tGET\trepos/o/r/pulls/N\t200\t1\t4000\t2000000000\tapp-1\tcore\trest\t100\t5000\t200\n' >> "$D/2026-11-27T06.tsv"
run --last 1h --dir "$D" --by-reason --top 0
ranked | grep -qx '[0-9]* 1 old-lane -' && ok || bad "BR3 a 15-column row groups as '-': $(ranked)"
grep -q 'old-lane none' <<<"$(ranked)" && bad "BR3 a 15-column row must not read as none" || ok

# ── BR4: an empty window ────────────────────────────────────────────────────────
E="$T/empty"; mkdir -p "$E"
run --last 1h --dir "$E" --by-reason
[ "$RC" = 0 ] && grep -qx 'no spent reads in window' <<<"$OUT" && ok || bad "BR4 empty window: rc $RC: $OUT"

# ── BR6: flag combinations, and the plain report is unchanged ──────────────────
run --last 1h --dir "$D" --by-reason --per-merged-pr
[ "$RC" = 2 ] && ok || bad "BR6 --by-reason --per-merged-pr must be rc 2, got $RC"
run --last 1h --dir "$D"
grep -q '^TOTAL  calls=' <<<"$OUT" && ! grep -q 'BY_REASON' <<<"$OUT" && ok || bad "BR6 the plain report has no BY_REASON line: $OUT"
[ ! -s "$T/gh-calls.txt" ] && ok || bad "BR6 --by-reason makes no gh call: $(cat "$T/gh-calls.txt")"

echo "gh-ledger-report-by-reason.bh-10352: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
