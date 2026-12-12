#!/bin/bash
# tests/tracker-parity.bh-7925-test.sh — BH-7925: bin/tracker-parity.sh, the
# verb x adapter x rc table for the Jira and Linear adapters, run as shipped
# against the offline stubs (tests/lib/tracker-parity-stub.bh-7925.sh). No
# network: the stubs are first on PATH and refuse any other host.
#
#   P1  each parity setup loads, and tracker_read on its ticket is rc 0
#   P2  --format tsv prints the 11 verbs x {jira, linear}, 22 rows, in order,
#       all rc 0; the default (md) output is the same table
#   P3  each verb reached its stub: the Jira writes hold comment, status,
#       label_add, label_remove, create and link; the Linear mutations hold
#       TrkComment, TrkUpdate, TrkAddLabel, TrkRemoveLabel, TrkAttach,
#       TrkCreate and TrkRelate
#   P4  the --check cell rule on synthetic tables and guides, cases (a)-(k)
#   P5  --check on the live table and the real docs/connecting-a-board.md: 0
#   P6  --doc docs/verification-map/tracker-jira.md is 0; --write-doc restores a
#       copy with one cell changed; 0 or 2 marker pairs are rc 1
#   P7  a request to an unstubbed host fails the run; usage errors exit 2; a
#       checkout with no stub lib exits 2
#   HARNESS_TEST_SANDBOX=1 bash tests/tracker-parity.bh-7925-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
command -v jq >/dev/null 2>&1 || { echo "jq missing — skipping"; exit 0; }
PAR="$DIR/bin/tracker-parity.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
unset HARNESS_ENV_DIR H
VERBS="list read comment transition label_add label_remove link_pr close_out create search waiting_on"

# P1
for a in jira linear; do
  rc=0
  out=$( . "$DIR/tests/lib/tracker-parity-stub.bh-7925.sh" || exit 9
         "parity_setup_$a" "$T/p1-$a" >/dev/null 2>&1 || exit 8
         . "$DIR/bin/lib/tracker.sh" && tracker_load "$a" && "trk_${a}_context" "$PARITY_PROJECT" 2>/dev/null || exit 7
         tracker_read "$PARITY_T" ) || rc=$?
  [ "$rc" = 0 ] && [ "$(printf '%s' "$out" | jq -r .title 2>/dev/null)" = "Ledger export" ] && ok || bad "P1 [$a] setup + tracker_read rc 0 (rc=$rc out=$out)"
done

# P2 + P3 (one run, its stub state kept)
RC=0; "$PAR" --format tsv --scratch "$T/p2" > "$T/p2.tsv" 2> "$T/p2.err" || RC=$?
[ "$RC" = 0 ] && ok || bad "P2 the table run exits 0 (rc=$RC err=$(cat "$T/p2.err"))"
want=""; for a in jira linear; do for v in $VERBS; do want="$want$v $a 0"$'\n'; done; done
[ "$(tr '\t' ' ' < "$T/p2.tsv")"$'\n' = "$want" ] && ok || bad "P2 22 rows in the fixed order, all 0: $(cat "$T/p2.tsv")"
[ "$(grep -c . "$T/p2.tsv")" = 22 ] && ok || bad "P2 exactly 22 rows"
RC=0; md=$("$PAR" 2>/dev/null) || RC=$?
[ "$RC" = 0 ] && [ "$(head -2 <<<"$md" | tr '\n' '#')" = "| verb | jira | linear |#|---|---|---|#" ] \
  && [ "$(printf '%s\n' "$md" | sed -n 3p)" = "| list | 0 | 0 |" ] && [ "$(printf '%s\n' "$md" | grep -c .)" = 13 ] \
  && ok || bad "P2 the md table, no flags, has both adapters (rc=$RC): $md"
JW="$T/p2/jira/js/writes"; LM="$T/p2/linear/ls/mutations"
for w in "^comment CROM-1$" "^status CROM-1 Done$" "^label_add CROM-1 parity-probe$" "^label_remove CROM-1 parity-probe$" "^create CROM-77 CROM-2$" "^link Blocks CROM-3 CROM-77$"; do
  grep -qE "$w" "$JW" 2>/dev/null && ok || bad "P3 [jira] the stub got a write matching $w: $(cat "$JW" 2>/dev/null)"
done
[ "$(grep -c '^comment CROM-1$' "$JW")" = 3 ] && ok || bad "P3 [jira] comment, link_pr and close_out each posted one comment"
grep -q '^POST /rest/api/3/search/jql' "$T/p2/jira/js/requests.all" && ok || bad "P3 [jira] list and search reached the search route"
for m in TrkComment TrkUpdate TrkAddLabel TrkRemoveLabel TrkAttach TrkCreate TrkRelate; do
  grep -qE " $m$" "$LM" 2>/dev/null && ok || bad "P3 [linear] the stub got the mutation $m: $(cat "$LM" 2>/dev/null)"
done
grep -qE ' TrkIssues$' "$T/p2/linear/ls/reqs" && grep -qE ' TrkSearch$' "$T/p2/linear/ls/reqs" && ok || bad "P3 [linear] list and search reached TrkIssues and TrkSearch"
grep -q '^OK$\|^BLOCKED ' "$T/p2/jira/verbs.out" && grep -q '^OK$\|^BLOCKED ' "$T/p2/linear/verbs.out" && ok || bad "P3 waiting_on printed the triage gate's answer on both"

# P4 the --check rule
chk() { # chk <name> <want rc> <tsv text> <guide text>
  printf '%b' "$3" > "$T/p4.tsv"; printf '%b' "$4" > "$T/p4.md"
  local r=0
  "$PAR" --check --table "$T/p4.tsv" --guide "$T/p4.md" > "$T/p4.out" 2> "$T/p4.err" || r=$?
  [ "$r" = "$2" ] && ok || bad "P4 ($1) want rc $2, got $r: $(cat "$T/p4.out" "$T/p4.err")"
}
ALL0=""; for v in $VERBS; do ALL0="$ALL0$v\tjira\t0\n$v\tlinear\t0\n"; done
chk a 0 "$ALL0" "# guide\n"
chk b 0 "create\tjira\t3\n" "- Jira has no create.\n"
chk c 0 "label_add\tlinear\t3\n" "- Linear has no label_add (it has no labels).\n"
chk d 1 "create\tjira\t3\n" "# guide\n"
grep -qx 'UNEXPLAINED create jira rc=3 (no "- … Jira has no create" line in '"$T"'/p4.md)' "$T/p4.out" && ok || bad "P4 (d) the UNEXPLAINED line: $(cat "$T/p4.out")"
chk e 1 "create\tjira\t3\n" "- Linear has no create.\n"
chk f 1 "create\tjira\t3\n" "- Jira has no create_ticket.\n"
chk g 1 "create\tjira\t3\n" "Jira has no create, as a paragraph.\n"
chk h 1 "read\tjira\t1\n" "- Jira has no read.\n"
grep -qx 'NOT-DRIVEN read jira rc=1' "$T/p4.out" && ok || bad "P4 (h) the NOT-DRIVEN line: $(cat "$T/p4.out")"
chk i 1 "list\tlinear\t75\n" "# guide\n"
chk j 1 "search\tjira\t44\n" "# guide\n"
chk k 2 "list\tjira\n" "# guide\n"
chk k2 2 "frob\tjira\t0\n" "# guide\n"
chk k3 2 "list\tgithub-issues\t0\n" "# guide\n"
chk b+d 1 "create\tjira\t3\nsearch\tlinear\t3\n" "- Jira has no create.\n"
[ "$(grep -c '^UNEXPLAINED' "$T/p4.out")" = 1 ] && grep -q '^UNEXPLAINED search linear' "$T/p4.out" && ok || bad "P4 one line per failing cell: $(cat "$T/p4.out")"

# P5 the live table against the real guide (no --guide)
RC=0; "$PAR" --check > "$T/p5.out" 2>&1 || RC=$?
[ "$RC" = 0 ] && grep -qx 'tracker-parity: 22 cells, 0 failing' "$T/p5.out" && ok || bad "P5 --check on the live table: rc 0 (rc=$RC out=$(cat "$T/p5.out"))"

# P6 the doc block
RC=0; "$PAR" --doc "$DIR/docs/verification-map/tracker-jira.md" > "$T/p6.out" 2>&1 || RC=$?
[ "$RC" = 0 ] && ok || bad "P6 the committed parity table is the script output (rc=$RC): $(cat "$T/p6.out")"
cp "$DIR/docs/verification-map/tracker-jira.md" "$T/doc.md"
sed -i 's/^| create | 0 | 0 |$/| create | 3 | 0 |/' "$T/doc.md"
RC=0; "$PAR" --doc "$T/doc.md" >/dev/null 2>&1 || RC=$?
[ "$RC" = 1 ] && ok || bad "P6 a changed cell is rc 1 (rc=$RC)"
RC=0; "$PAR" --write-doc "$T/doc.md" >/dev/null 2>&1 || RC=$?
[ "$RC" = 0 ] && cmp -s "$T/doc.md" "$DIR/docs/verification-map/tracker-jira.md" && ok || bad "P6 --write-doc restores the block (rc=$RC)"
RC=0; "$PAR" --doc "$T/doc.md" >/dev/null 2>&1 || RC=$?
[ "$RC" = 0 ] && ok || bad "P6 --doc reads back what --write-doc wrote (rc=$RC)"
grep -v 'tracker-parity:' "$DIR/docs/verification-map/tracker-jira.md" > "$T/nomark.md"
for mode in --doc --write-doc; do
  RC=0; "$PAR" "$mode" "$T/nomark.md" >/dev/null 2>&1 || RC=$?
  [ "$RC" = 1 ] && ok || bad "P6 $mode with no markers is rc 1 (rc=$RC)"
done
{ cat "$DIR/docs/verification-map/tracker-jira.md"; printf '<!-- tracker-parity:begin -->\n<!-- tracker-parity:end -->\n'; } > "$T/twomark.md"
cp "$T/twomark.md" "$T/twomark.keep"
RC=0; "$PAR" --write-doc "$T/twomark.md" >/dev/null 2>&1 || RC=$?
[ "$RC" = 1 ] && cmp -s "$T/twomark.md" "$T/twomark.keep" && ok || bad "P6 two marker pairs: rc 1 and the file unchanged (rc=$RC)"

# P7 no network, usage
RC=0; PARITY_LINEAR_API=https://unstubbed.example/graphql "$PAR" --adapters linear --format tsv > "$T/p7.out" 2> "$T/p7.err" || RC=$?
[ "$RC" = 1 ] && grep -q 'left the stubs: OFFBASE POST https://unstubbed.example/graphql' "$T/p7.err" && ok || bad "P7 an unstubbed host fails the run (rc=$RC err=$(cat "$T/p7.err"))"
for args in "--format html" "--adapters github-issues" "--adapters jira,board" "--frob" "--table" "--doc" "--scratch $T/p2"; do
  # shellcheck disable=SC2086 # the words, split on purpose
  RC=0; "$PAR" $args >/dev/null 2>&1 || RC=$?
  [ "$RC" = 2 ] && ok || bad "P7 '$args' must exit 2 (rc=$RC)"
done
RC=0; "$PAR" --check --guide "$T/no-such.md" --table "$T/p4.tsv" >/dev/null 2>&1 || RC=$?
[ "$RC" = 2 ] && ok || bad "P7 an unreadable guide exits 2 (rc=$RC)"
scratch_install_closure bin/tracker-parity.sh "$T/tree" >/dev/null || bad "P7 closure install"
rm -f "$T/tree/tests/lib/tracker-parity-stub.bh-7925.sh"
RC=0; "$T/tree/bin/tracker-parity.sh" > /dev/null 2> "$T/p7b.err" || RC=$?
[ "$RC" = 2 ] && grep -q 'no stub lib' "$T/p7b.err" && ok || bad "P7 no stub lib in the checkout exits 2 (rc=$RC err=$(cat "$T/p7b.err"))"
RC=0; "$PAR" --adapters jira --format tsv > "$T/p7c.tsv" 2>/dev/null || RC=$?
[ "$RC" = 0 ] && [ "$(cut -f2 "$T/p7c.tsv" | sort -u)" = jira ] && [ "$(grep -c . "$T/p7c.tsv")" = 11 ] && ok || bad "P7 --adapters jira drives jira only (rc=$RC)"

echo "tracker-parity.bh-7925: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
