#!/bin/bash
# tests/suite-hub-load-ratchet.bh-11460-test.sh — BH-11460: a NEW suite that
# runs or sources a hub script says why, in one line.
# hub-load: fixture text of the BH-11460 lint (this suite names hubs in its fixtures)
#
# A hub is a script in catalog/suite-hubs.txt. A suite that loads a hub is
# selected by every change to every library the hub loads, so a suite that
# tests one function of bin/lib/<x>.sh sources that file instead (rule D74).
#
# THE SCAN. Every tests/*.sh and tests/mc/*.sh is a HUB LOADER when a line that
# is not a comment (first non-blank character `#`) names `bin/<hub>`:
#   - the character before `bin/` is the line start, `/`, `"`, `'`, a space,
#     `=` or `(`;
#   - the character after the hub name is not [A-Za-z0-9_.-];
#   - the line is not a pure read: it matches the read verbs and not the run
#     verbs (copies of TI_READ_RE and TI_RUN_RE in bin/test-impact.sh; R7 pins
#     the copies).
# A suite with a line `# hub-load: <reason>` (3 characters or more) is EXCUSED.
#
# THE ALLOWLIST tests/fixtures/suite-hub-allowlist.txt is one suite path per
# line, sorted, unique; `#` and blank lines are comments. It was seeded from
# this scan on the BH-11460 head. A PR that moves a suite off its hub removes
# the suite's line; no PR adds one.
#   pass  every hub loader is excused or listed
#   fail  a hub loader that is neither (path and line printed)
#   NOTE  a listed suite that no longer loads a hub: printed, never a failure
# The ratchet is per FILE: a changed listed suite stays green.
#
#   R1  the scan of this checkout, minus excused suites, is a subset of the allowlist
#   R2  the allowlist is sorted and unique; a stale line is a NOTE and passes
#   R3  a scratch tree with a new suite that sources bin/fly-pool.sh fails and names it
#   R4  the same suite with a `# hub-load:` reason passes
#   R5  a listed suite with no reason passes
#   R6  the decision table of the scan
#   R7  the copied verb regexes equal the ones in bin/test-impact.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
ALLOW="$SRC/tests/fixtures/suite-hub-allowlist.txt"
HUBS="$SRC/catalog/suite-hubs.txt"

# The read and run verbs, copied from bin/test-impact.sh (R7 pins them).
SHL_READ_RE='(^|[^A-Za-z0-9_.-])(grep|egrep|fgrep|rg|sed|awk|gawk|mawk|diff|cmp|cat|wc|jq|head|tail|sort|comm|cut|md5sum|sha1sum|sha256sum|shasum)([ \t]|$)|open[(]'
SHL_RUN_RE='(^|[^A-Za-z0-9_.-])(source|bash|sh|exec|cp|install|ln|chmod|python|python3)[ \t]|^[ \t]*[.][ \t]|>[ \t]*"?[$]'

# shl_list <file> — its lines, comments and blank lines dropped.
shl_list() { sed -e 's/[[:space:]]*$//' "$1" | grep -vE '^[[:space:]]*(#|$)'; }

# shl_scan <tree> <hubs-file> — `<suite>\t<line>` for the first hub-loading
# line of every suite under <tree>/tests that is not excused, sorted.
shl_scan() {
  local tree="$1" hubs="$2" re
  # bin/a.sh bin/b.sh -> (bin/a\.sh|bin/b\.sh)
  re=$(shl_list "$hubs" | sed 's/[.]/[.]/g' | paste -sd'|' -)
  [ -n "$re" ] || return 1
  ( cd "$tree" && find tests -maxdepth 1 -name '*.sh' -type f; cd "$tree" && find tests/mc -maxdepth 1 -name '*.sh' -type f 2>/dev/null ) \
    | LC_ALL=C sort | ( cd "$tree" && xargs -r awk -v HUB="(^|[/\"' =(])($re)([^A-Za-z0-9_.-]|\$)" -v RR="$SHL_READ_RE" -v XR="$SHL_RUN_RE" '
      function flush() { if (cur != "" && hit != "" && !excused) print cur "\t" hit }
      FNR == 1 { flush(); cur = FILENAME; hit = ""; excused = 0 }
      /^[ \t]*#[ \t]*hub-load:/ {
        r = $0; sub(/^[ \t]*#[ \t]*hub-load:[ \t]*/, "", r); sub(/[ \t]+$/, "", r)
        if (length(r) >= 3) excused = 1
        next }
      /^[ \t]*#/ { next }
      hit == "" && $0 ~ HUB && !($0 ~ RR && $0 !~ XR) { h = $0; sub(/^[ \t]+/, "", h); hit = h }
      END { flush() }' ) | LC_ALL=C sort
}

# shl_check <tree> <hubs-file> <allowlist> — rc 0 when every loader is listed.
shl_check() {
  local tree="$1" hubs="$2" list="$3" scan files listed p rc=0
  scan=$(shl_scan "$tree" "$hubs") || { echo "ratchet: the hub list $hubs is empty or unreadable"; return 1; }
  files=$(printf '%s\n' "$scan" | cut -f1 | grep . | LC_ALL=C sort -u)
  listed=$(shl_list "$list" | LC_ALL=C sort -u)
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    grep -qxF -- "$p" <<<"$listed" && continue
    printf 'ratchet: NEW %s: %s\n' "$p" "$(printf '%s\n' "$scan" | awk -F'\t' -v p="$p" '$1 == p { print $2; exit }')"
    rc=1
  done <<<"$files"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    grep -qxF -- "$p" <<<"$files" || printf 'ratchet: %s loads no hub now; remove its line\n' "$p"
  done <<<"$listed"
  return "$rc"
}

# ---- R1: this checkout ------------------------------------------------------------
[ -r "$ALLOW" ] && ok || bad "R1 the allowlist $ALLOW is missing"
[ -r "$HUBS" ] && ok || bad "R1 the hub list $HUBS is missing"
out=$(shl_check "$SRC" "$HUBS" "$ALLOW"); rc=$?
if [ "$rc" = 0 ]; then ok
else
  bad "R1 a new suite runs or sources a hub script. Source the bin/lib/<x>.sh file it tests (rule D74), or add one '# hub-load: <reason>' line:"
  grep '^ratchet: NEW\|^ratchet: the hub' <<<"$out"
fi
grep 'loads no hub now' <<<"$out" | sed 's/^/NOTE: /'

# ---- R2: the lists' own shape -------------------------------------------------------
paths=$(shl_list "$ALLOW")
[ "$paths" = "$(printf '%s\n' "$paths" | LC_ALL=C sort -u)" ] && ok || bad "R2 the allowlist is not sorted and unique"
[ -n "$paths" ] && ok || bad "R2 the allowlist lists nothing"
bads=$(grep -vE '^tests/(mc/)?[A-Za-z0-9._-]+\.sh$' <<<"$paths")
[ -z "$bads" ] && ok || bad "R2 an allowlist line is not a tests/[mc/]*.sh path: $bads"
hubs=$(shl_list "$HUBS")
[ "$hubs" = "$(printf '%s\n' "$hubs" | LC_ALL=C sort -u)" ] && ok || bad "R2 the hub list is not sorted and unique"
while IFS= read -r h; do
  [ -f "$SRC/$h" ] && [[ $h =~ ^bin/[A-Za-z0-9._-]+\.sh$ ]] && ok || bad "R2 the hub $h is not an existing bin/<name>.sh"
done <<<"$hubs"
printf '# a comment\n\ntests/b-test.sh\n  # indented\ntests/a-test.sh\n' > "$T/parse.txt"
[ "$(shl_list "$T/parse.txt" | paste -sd' ' -)" = "tests/b-test.sh tests/a-test.sh" ] && ok || bad "R2 comments are not dropped: $(shl_list "$T/parse.txt")"

# ---- R3-R5: a scratch tree -------------------------------------------------------------
X="$T/x"; mkdir -p "$X/tests/mc" "$X/catalog"
printf 'bin/fly-pool.sh\nbin/jobs-client.sh\n' > "$X/catalog/suite-hubs.txt"
printf '#!/bin/bash\n. "$DIR/bin/jobs-client.sh"\n' > "$X/tests/listed-test.sh"
printf '#!/bin/bash\n. "$DIR/bin/lib/widget.sh"\n' > "$X/tests/clean-test.sh"
printf '#!/bin/bash\nbash "$DIR/bin/fly-pool.sh" tick\n' > "$X/tests/mc/listed-mc-test.sh"
printf 'tests/listed-test.sh\ntests/mc/listed-mc-test.sh\n' > "$T/allow.txt"
out=$(shl_check "$X" "$X/catalog/suite-hubs.txt" "$T/allow.txt"); rc=$?
[ "$rc" = 0 ] && ok || bad "R3 the baseline scratch tree passes: $out"

printf '#!/bin/bash\nDIR=$(cd "$(dirname "$0")/.." && pwd)\n. "$DIR/bin/fly-pool.sh"\n' > "$X/tests/new-fixture-test.sh"
out=$(shl_check "$X" "$X/catalog/suite-hubs.txt" "$T/allow.txt"); rc=$?
[ "$rc" != 0 ] && ok || bad "R3 a new suite that sources the hub must fail"
grep -qxF 'ratchet: NEW tests/new-fixture-test.sh: . "$DIR/bin/fly-pool.sh"' <<<"$out" && ok || bad "R3 the failure names the suite and its line: $out"
printf '#!/bin/bash\nbash "$DIR/bin/fly-pool.sh" tick\n' > "$X/tests/mc/new-mc-test.sh"
out=$(shl_check "$X" "$X/catalog/suite-hubs.txt" "$T/allow.txt")
grep -q 'ratchet: NEW tests/mc/new-mc-test.sh' <<<"$out" && ok || bad "R3 tests/mc/ is scanned: $out"
rm -f "$X/tests/mc/new-mc-test.sh"

# R4: the same suite with a reason line passes.
sed -i '2i # hub-load: needs the real tick loop' "$X/tests/new-fixture-test.sh"
out=$(shl_check "$X" "$X/catalog/suite-hubs.txt" "$T/allow.txt"); rc=$?
[ "$rc" = 0 ] && ok || bad "R4 a reason line excuses the suite: $out"
for r in '# hub-load:' '# hub-load: x' '#hub-load:   ab   '; do
  printf '#!/bin/bash\n%s\n. "$DIR/bin/fly-pool.sh"\n' "$r" > "$X/tests/new-fixture-test.sh"
  out=$(shl_check "$X" "$X/catalog/suite-hubs.txt" "$T/allow.txt"); rc=$?
  [ "$rc" != 0 ] && ok || bad "R4 a reason under 3 characters does not excuse: [$r]"
done
printf '#!/bin/bash\n  #   hub-load:   abc\n. "$DIR/bin/fly-pool.sh"\n' > "$X/tests/new-fixture-test.sh"
[ -z "$(shl_scan "$X" "$X/catalog/suite-hubs.txt" | grep new-fixture)" ] && ok || bad "R4 an indented 3-character reason excuses"
rm -f "$X/tests/new-fixture-test.sh"

# R5: a listed suite, changed, with no reason: still green.
printf 'bash "$DIR/bin/fly-pool.sh" once more\n' >> "$X/tests/listed-test.sh"
out=$(shl_check "$X" "$X/catalog/suite-hubs.txt" "$T/allow.txt"); rc=$?
[ "$rc" = 0 ] && ok || bad "R5 a changed listed suite stays green: $out"

# R2 (stale): a listed suite that loads no hub now is a NOTE, not a failure.
printf 'tests/clean-test.sh\ntests/listed-test.sh\ntests/mc/listed-mc-test.sh\n' > "$T/allow2.txt"
out=$(shl_check "$X" "$X/catalog/suite-hubs.txt" "$T/allow2.txt"); rc=$?
[ "$rc" = 0 ] && ok || bad "R2 a stale line must not fail: $out"
grep -qx 'ratchet: tests/clean-test.sh loads no hub now; remove its line' <<<"$out" && ok || bad "R2 the stale NOTE: $out"

# ---- R6: the decision table --------------------------------------------------------------
Y="$T/y"; mkdir -p "$Y/tests" "$Y/catalog"
printf 'bin/fly-pool.sh\n' > "$Y/catalog/suite-hubs.txt"
m() { printf '#!/bin/bash\n%s\n' "$2" > "$Y/tests/$1-test.sh"; }
m c1 '. "$DIR/bin/fly-pool.sh"'
m c2 'bash "$DIR/bin/fly-pool.sh" tick'
m c3 '"$DIR/bin/fly-pool.sh" --help'
m c4 'cp "$DIR/bin/fly-pool.sh" "$H/bin/"'
m c5 'out=$("$T/bin/fly-pool.sh" once)'
m c6 'source bin/fly-pool.sh'
m c7 "x='bin/fly-pool.sh'"
m c8 'scratch_install_closure bin/fly-pool.sh "$T"'
m n1 '# runs bin/fly-pool.sh'
m n2 'grep -q x "$DIR/bin/fly-pool.sh"'
m n3 'bash "$DIR/bin/fly-pool-tick.sh"'
m n4 '. "$DIR/bin/lib/fly-pool.sh"'
m n5 'bash mybin/fly-pool.sh'
m n6 'cp "$DIR/bin/fly-pool.sh.bak" "$T"'
m n7 'sed -n 1,5p "$DIR/bin/fly-pool.sh"'
m n8 '   # bash "$DIR/bin/fly-pool.sh"'
got=$(shl_scan "$Y" "$Y/catalog/suite-hubs.txt" | cut -f1 | sed 's#^tests/##; s#-test.sh$##' | paste -sd' ' -)
[ "$got" = "c1 c2 c3 c4 c5 c6 c7 c8" ] && ok || bad "R6 the scan matched '$got', expected c1..c8 and none of n1..n8"

# ---- R7: the regex pin --------------------------------------------------------------------
pin() { sed -n "s/^$1='\\(.*\\)'\$/\\1/p" "$SRC/bin/test-impact.sh" | head -1; }
r=$(pin TI_READ_RE); x=$(pin TI_RUN_RE)
[ -n "$r" ] && [ "$r" = "$SHL_READ_RE" ] && ok || bad "R7 SHL_READ_RE differs from TI_READ_RE in bin/test-impact.sh: [$r]"
[ -n "$x" ] && [ "$x" = "$SHL_RUN_RE" ] && ok || bad "R7 SHL_RUN_RE differs from TI_RUN_RE in bin/test-impact.sh: [$x]"

echo "suite-hub-load-ratchet.bh-11460: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
