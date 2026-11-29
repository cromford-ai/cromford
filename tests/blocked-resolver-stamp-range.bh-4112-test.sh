#!/bin/bash
# tests/blocked-resolver-stamp-range.bh-4112-test.sh — br_handoff_lines keeps a
# hand-off line only when its stamp has month 01-12, day 01-31 and hour 00-23
# (BH-4112, #6147 item 1).
#
# BH-6044 replaced the per-line `date -d` with one string compare against the
# cutoff. Its stamp pattern accepted hour 24-29, month 00/13-19 and day 00/32-39,
# so a stamp `date -d` refused could pass the window. The clock is pinned to
# 2026-10-12 12:00:00Z and BR_HANDOFF_MAX_AGE_SECS is 400 days, so the cutoff is
# 2025-09-07 and every stamp below but case 18 sorts above it: a dropped row is the
# pattern's doing, not the age test's.
#
#   L3  `2026-10-11 25:00:00` gives no row.
#   R   hour 24, month 00/13/19, day 00/32/39 give no row.
#   R   also day 39, a one-digit month and a valid stamp older than the cutoff.
#   K   00:00:00, 23:59:59, month 01/12, day 31, 02-30 (passes on purpose: it
#       still orders right as a string) and the near miss `2026-10-19 19:00:00`
#       keep their row, with key, reason and url right, next to the bad lines.
#   L   a log of only the L3 line: rc 0 and no row.
# Every case is one log line with its own key, and the run goes under mawk and
# gawk when present (`awk` differs by box).
# Run from anywhere: tests/blocked-resolver-stamp-range.bh-4112-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

H="$T/h"; mkdir -p "$H/logs" "$T/fakebin"
REALDATE=$(command -v date)
# A pinned clock: `date -u +%s` answers 2026-10-12 12:00:00Z; any other call is
# the real date (the cutoff render).
cat > "$T/fakebin/date" <<STUB
#!/bin/bash
[ "\$*" = "-u +%s" ] && { echo 1791806400; exit 0; }
exec $REALDATE "\$@"
STUB
chmod +x "$T/fakebin/date"

awk '/^br_handoff_lines\(\) \{/ {p=1} p{print} p&&/^}$/{exit}' "$DIR/bin/blocked-resolver.sh" > "$T/fn.sh"
grep -q '^br_handoff_lines() {' "$T/fn.sh" && ok || bad "setup: could not extract br_handoff_lines"

# case table: <n> <want rows: 0|1> <label> <stamp>; the key is o/r#<n>
CASES='1|0|L3 hour 25|2026-10-11 25:00:00
2|0|hour 24|2026-10-11 24:00:00
3|0|month 00|2026-00-11 10:00:00
4|0|month 13|2026-13-11 10:00:00
5|0|month 19|2026-19-11 10:00:00
6|0|day 00|2026-10-00 10:00:00
7|0|day 32|2026-10-32 10:00:00
8|0|month 19 day 39|2026-19-39 10:00:00
9|1|00:00:00|2026-10-11 00:00:00
10|1|23:59:59|2026-10-11 23:59:59
11|1|month 01|2026-01-01 12:00:00
12|1|month 12|2026-12-31 12:00:00
13|1|day 31|2026-10-31 12:00:00
14|1|near miss 19|2026-10-19 19:00:00
15|1|day 30 of Feb passes on purpose|2026-02-30 10:00:00
16|0|day 39|2026-10-39 10:00:00
17|0|short month (other format)|2026-1-11 10:00:00
18|0|valid but older than the cutoff|2025-01-01 10:00:00'

# The line shape bin/merge-conductor.sh writes, one per case.
while IFS='|' read -r n _ _ stamp; do
  printf '%sZ o/r#%s BLOCKED_AGENT ci-red-%s: parked — handed to bin/blocked-resolver.sh (rung 1): https://github.com/o/r/pull/%s\n' \
    "$stamp" "$n" "$n" "$n"
done <<<"$CASES" > "$H/logs/merge-conductor.log"

RAN=0
for A in mawk gawk; do
  command -v "$A" >/dev/null || { echo "skip: $A not installed on this box"; continue; }
  RAN=$((RAN+1))
  mkdir -p "$T/awk-$A"; ln -sf "$(command -v "$A")" "$T/awk-$A/awk"
  out=$( export PATH="$T/awk-$A:$T/fakebin:$PATH" H="$H" BR_HANDOFF_MAX_AGE_SECS=34560000
         . "$T/fn.sh" || exit 99
         br_handoff_lines ); rc=$?
  [ "$rc" = 0 ] && ok || bad "[$A] br_handoff_lines rc=$rc, want 0"
  while IFS='|' read -r n want label stamp; do
    row=$(awk -F'\t' -v k="o/r#$n" '$1 == k' <<<"$out")
    if [ "$want" = 1 ]; then
      [ "$row" = "$(printf 'o/r#%s\tci-red-%s\thttps://github.com/o/r/pull/%s' "$n" "$n" "$n")" ] && ok \
        || bad "K [$A] $label: '$stamp' must keep its row (key, reason, url), got: '$row'"
    else
      [ -z "$row" ] && ok || bad "R [$A] $label: '$stamp' must give no row, got: '$row'"
    fi
  done <<<"$CASES"
  n_out=$(grep -c . <<<"$out")
  [ "$n_out" = 7 ] && ok || bad "[$A] want 7 rows in all, got $n_out"
done
# L. a log that holds only the L3 line: the function still exits 0, no row.
mkdir -p "$T/l/logs"
printf '2026-10-11 25:00:00Z o/r#1 BLOCKED_AGENT ci-red-1: parked — handed to bin/blocked-resolver.sh (rung 1): https://github.com/o/r/pull/1\n' \
  > "$T/l/logs/merge-conductor.log"
out=$( export PATH="$T/fakebin:$PATH" H="$T/l" BR_HANDOFF_MAX_AGE_SECS=34560000
       . "$T/fn.sh" || exit 99
       br_handoff_lines ); rc=$?
[ "$rc" = 0 ] && ok || bad "L: br_handoff_lines rc=$rc on an L3-only log, want 0"
[ -z "$out" ] && ok || bad "L: an L3-only log gave rows: '$out'"

[ "$RAN" -ge 1 ] && ok || bad "setup: neither mawk nor gawk is installed"

echo "blocked-resolver-stamp-range.bh-4112-test: $PASS pass, $FAIL fail"
[ "$FAIL" = 0 ]
