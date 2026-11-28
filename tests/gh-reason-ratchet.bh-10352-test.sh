#!/bin/bash
# tests/gh-reason-ratchet.bh-10352-test.sh — BH-10352: every NEW GitHub read
# in bin/ says why it is made. A read sets GH_REASON on its own call line
# (`GH_REASON=backstop gh_rest GET ...`), and bin/lib/gh-rest-ledger.sh writes
# it in ledger column 16. The vocabulary is closed: event:<kind>:<wake id>,
# record-miss:<why>, backstop, first-seen, write-readback, none.
#
# THE SCAN. Every file under bin/ that is `*.sh` or has a bash shebang, with
# comment lines dropped (first non-blank character `#`). A SITE is a line that
# matches
#   gh_rest [ "]GET[" ]                    (a gh_rest GET call)
#   gh_rest_var <name> [ "]GET              (the same, into a variable)
# with no word character before `gh_rest`. A site is REASONED when the same
# line holds `GH_REASON=`. Known limit: the rule is per line, so a site with
# `GH_REASON=` anywhere on its line (even in a trailing comment) counts as
# reasoned. bin/lib/gh-rest.sh and bin/lib/gh-rest-*.sh are the seam (wrappers
# that pass the caller's reason through) and are never scanned.
#
# THE ALLOWLIST tests/fixtures/gh-reason-allowlist.tsv is `<path>\t<count>`,
# sorted, unique; `#` lines and blank lines are comments. It was seeded from
# this scan on the BH-10352 head: the map of today's unreasoned reads. It may
# only SHRINK.
#   pass  every file's unreasoned count is at or below its line
#   fail  an unlisted file with an unreasoned site, or a count above its line
#         (path, count and the first line printed)
#   NOTE  a listed file below its count: printed, never a failure, so an
#         unrelated refactor does not have to edit the shared list (lower it)
#
#   R1  the scan of this checkout against the allowlist, REPORT ONLY (a NOTE,
#       never a failure; why: the R1 block below)
#   R2  the allowlist shape: sorted, unique, counts >= 1, bin/ paths
#   R3  a scratch tree: a new unreasoned GET fails and is named; the same line
#       with GH_REASON= passes; one more unreasoned GET in a listed file fails
#   R4  the strings on a `#` line do not match
#   R5  near misses do not match
#   R6  a listed file below its count prints a NOTE and passes
#   R7  the seam files are never reported
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
ALLOW="$SRC/tests/fixtures/gh-reason-allowlist.tsv"

# grr_scan <tree> — `<path>\t<line>` for every UNREASONED site under <tree>/bin.
grr_scan() {
  local tree="$1" f rel
  while IFS= read -r f; do
    rel="${f#"$tree"/}"
    case "$rel" in bin/lib/gh-rest.sh|bin/lib/gh-rest-*.sh) continue ;; esac
    case "$rel" in
      *.sh) ;;
      *) head -1 "$f" 2>/dev/null | grep -qE '^#!.*\bbash\b' || continue ;;
    esac
    awk -v rel="$rel" '
      /^[[:space:]]*#/ { next }
      (/(^|[^A-Za-z0-9_])gh_rest[[:space:]]+"?GET"?([[:space:]]|$)/ ||
       /(^|[^A-Za-z0-9_])gh_rest_var[[:space:]]+[A-Za-z_][A-Za-z0-9_]*[[:space:]]+"?GET/) &&
      !/GH_REASON=/ { print rel "\t" $0 }
    ' "$f" 2>/dev/null
  done < <(find "$tree/bin" -type f 2>/dev/null | LC_ALL=C sort)
}

# grr_counts <tree> — `<path>\t<count>` of unreasoned sites, sorted.
grr_counts() { grr_scan "$1" | cut -f1 | LC_ALL=C sort | uniq -c | awk '{printf "%s\t%d\n", $2, $1}'; }

# grr_list <allowlist> — its rows, comments and blank lines dropped.
grr_list() { sed -e 's/[[:space:]]*$//' "$1" | grep -vE '^[[:space:]]*(#|$)'; }

# grr_check <tree> <allowlist> — rc 0 when every count fits its line.
grr_check() {
  local tree="$1" list="$2" scan counts listed p c max rc=0
  scan=$(grr_scan "$tree")
  counts=$(printf '%s\n' "$scan" | grep . | cut -f1 | LC_ALL=C sort | uniq -c | awk '{printf "%s\t%d\n", $2, $1}')
  listed=$(grr_list "$list")
  while IFS=$'\t' read -r p c; do
    [ -n "$p" ] || continue
    max=$(awk -F'\t' -v p="$p" '$1 == p {print $2; exit}' <<<"$listed")
    if [ -z "$max" ] || [ "$c" -gt "$max" ]; then
      printf 'ratchet: NEW %s: %s unreasoned (allowed %s): %s\n' "$p" "$c" "${max:-0}" \
        "$(printf '%s\n' "$scan" | awk -F'\t' -v p="$p" '$1 == p {sub(/^[^\t]*\t[[:space:]]*/, ""); print; exit}')"
      rc=1
    fi
  done <<<"$counts"
  while IFS=$'\t' read -r p max; do
    [ -n "$p" ] || continue
    c=$(awk -F'\t' -v p="$p" '$1 == p {print $2; exit}' <<<"$counts")
    [ "${c:-0}" -lt "$max" ] && printf 'ratchet: %s has %s unreasoned (allowed %s); lower its line\n' "$p" "${c:-0}" "$max"
  done <<<"$listed"
  return "$rc"
}

# ---- R1: this checkout (REPORT ONLY, the operator's decision 2026-11-28) ----------------------
# R1 prints every unreasoned site above the allowlist but does not fail. Why:
# a full scan in the merge queue is not race-free. Mergify tests a PR on top
# of the PRs queued ahead of it, and those never ran this scan, so their new
# unreasoned GETs ejected BH-10352 five times (13 more sat in the queue at
# the fifth). The enforcing check is per PR, on the lines that PR adds, at
# PR time (the follow-up ticket named in the BH-10352 PR body). The ledger's
# reason column shows every `none` read on the hub in the meantime. R3 still
# proves grr_check fails on a new unreasoned GET.
[ -r "$ALLOW" ] && ok || bad "R1 the allowlist $ALLOW is missing"
out=$(grr_check "$SRC" "$ALLOW"); rc=$?
ok
if [ "$rc" != 0 ]; then
  echo "NOTE R1 (report only): GitHub GETs in bin/ with no reason. Put GH_REASON=<reason> on the call line (bin/lib/gh-rest-ledger.sh gh_reason_norm):"
  grep '^ratchet: NEW' <<<"$out"
fi
grep 'lower its line' <<<"$out" | sed 's/^/NOTE: /'

# ---- R2: the allowlist's own shape -------------------------------------------------------
rows=$(grr_list "$ALLOW")
[ -n "$rows" ] && ok || bad "R2 the allowlist lists nothing"
paths=$(cut -f1 <<<"$rows")
[ "$paths" = "$(printf '%s\n' "$paths" | LC_ALL=C sort -u)" ] && ok || bad "R2 the allowlist is not sorted and unique"
bads=$(awk -F'\t' 'NF != 2 || $1 !~ /^bin\// || $2 !~ /^[1-9][0-9]*$/' <<<"$rows")
[ -z "$bads" ] && ok || bad "R2 an allowlist row is not <bin/ path>\\t<count >= 1>: $bads"

# ---- R3, R6, R7: a scratch tree ---------------------------------------------------------
X="$T/x"; mkdir -p "$X/bin/lib"
printf '#!/bin/bash\ngh_rest GET "repos/o/r/pulls/1" > f\n' > "$X/bin/listed.sh"
printf '#!/bin/bash\necho fine\n' > "$X/bin/clean.sh"
printf '#!/bin/bash\ngh_rest GET "$p"\ngh_rest_var body GET "$p"\n' > "$X/bin/lib/gh-rest.sh"
printf '#!/bin/bash\ngh_rest GET "$p"\n' > "$X/bin/lib/gh-rest-pr.sh"
printf 'bin/listed.sh\t1\n' > "$T/allow.tsv"
out=$(grr_check "$X" "$T/allow.tsv"); rc=$?
[ "$rc" = 0 ] && ok || bad "R3 baseline scratch tree must pass: $out"
grep -q 'gh-rest' <<<"$(grr_scan "$X")" && bad "R7 the seam was reported: $(grr_scan "$X")" || ok

printf '#!/bin/bash\ngh_rest GET "repos/o/r/pulls/1" > "$W/pr.json"\n' > "$X/bin/new-lane.sh"
out=$(grr_check "$X" "$T/allow.tsv"); rc=$?
[ "$rc" != 0 ] && ok || bad "R3 a new unreasoned GET must fail the ratchet"
grep -q '^ratchet: NEW bin/new-lane.sh: 1 unreasoned (allowed 0): gh_rest GET "repos/o/r/pulls/1"' <<<"$out" && ok \
  || bad "R3 the failure must name bin/new-lane.sh and its line: $out"
printf '#!/bin/bash\nGH_REASON=backstop gh_rest GET "repos/o/r/pulls/1" > "$W/pr.json"\n' > "$X/bin/new-lane.sh"
out=$(grr_check "$X" "$T/allow.tsv"); rc=$?
[ "$rc" = 0 ] && ok || bad "R3 the same GET with GH_REASON= must pass: $out"
rm -f "$X/bin/new-lane.sh"
printf 'gh_rest GET "repos/o/r/pulls/2" > g\n' >> "$X/bin/listed.sh"
out=$(grr_check "$X" "$T/allow.tsv"); rc=$?
[ "$rc" != 0 ] && ok || bad "R3 one more unreasoned GET in a listed file must fail (count granularity)"
grep -q '^ratchet: NEW bin/listed.sh: 2 unreasoned (allowed 1)' <<<"$out" && ok || bad "R3 the over-count must be named: $out"

printf 'bin/clean.sh\t1\nbin/listed.sh\t3\n' > "$T/allow2.tsv"
out=$(grr_check "$X" "$T/allow2.tsv"); rc=$?
[ "$rc" = 0 ] && ok || bad "R6 a listed file below its count must not fail: $out"
grep -qx 'ratchet: bin/clean.sh has 0 unreasoned (allowed 1); lower its line' <<<"$out" && ok || bad "R6 the NOTE for clean.sh is missing: $out"
grep -qx 'ratchet: bin/listed.sh has 2 unreasoned (allowed 3); lower its line' <<<"$out" && ok || bad "R6 the NOTE for listed.sh is missing: $out"

# ---- R4, R5: the patterns ---------------------------------------------------------------
Y="$T/y"; mkdir -p "$Y/bin"
m() { printf '#!/bin/bash\n%s\n' "$2" > "$Y/bin/$1"; }
m m1.sh 'gh_rest GET "x"'
m m2.sh '  gh_rest GET x > f || rc=$?'
m m3.sh 'if gh_rest GET x; then :; fi'
m m4.sh 'gh_rest "GET" x'
m m5.sh 'gh_rest_var body GET x'
m r1.sh 'GH_REASON=backstop gh_rest GET x'
m r2.sh 'GH_REASON="record-miss:$r" gh_rest GET x'
m r3.sh 'GH_REASON="$w" gh_rest_var body GET x'
m n1.sh 'gh_rest POST x'
m n2.sh 'gh_rest PATCH x'
m n3.sh 'gh_rest_get x'
m n4.sh 'my_gh_rest GET x'
m n5.sh 'echo "gh_rest"'
m n6.sh 'gh_rest GETX x'
m c1.sh '# gh_rest GET x'
m c2.sh '  # gh_rest_var body GET x'
printf 'gh_rest GET x\n' > "$Y/bin/notes.txt"
printf '#!/usr/bin/env bash\ngh_rest GET x\n' > "$Y/bin/shebang-only"
got=$(grr_scan "$Y" | cut -f1 | paste -sd' ' -)
[ "$got" = "bin/m1.sh bin/m2.sh bin/m3.sh bin/m4.sh bin/m5.sh bin/shebang-only" ] && ok \
  || bad "R4/R5 the scan matched '$got', expected the five m*.sh shapes and the bash shebang file, no r*/n*/c*.sh, no .txt"

echo "gh-reason-ratchet.bh-10352: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
