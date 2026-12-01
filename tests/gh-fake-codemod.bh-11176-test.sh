#!/bin/bash
# tests/gh-fake-codemod.bh-11176-test.sh — BH-11176 (C2 of #10688):
# bin/gh-fake-codemod.py converts two more canned idioms to the shared fake:
#   restpr <args…> (literal or write-time args)  -> --restpr [--with <arg>]…
#   printf … "$(cat F 2>/dev/null || echo D)"     -> --with-cat-or F D
# and keeps every near miss with a named reason.
#
# The fixtures are tests/fixtures/gh-fake.bh-11176/*.sh. Each case copies them
# into its own scratch tests/ dir (lib/ is a link to the real tests/lib), so a
# converted fixture runs against the real shared fake. A convert fixture writes
# every probe call's stdout, stderr and rc to $GHFX_OUT; the case compares
# those files before and after the convert.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
CM="$DIR/bin/gh-fake-codemod.py"
FX="$DIR/tests/fixtures/gh-fake.bh-11176"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
codemod() { python3 -I "$CM" "$@"; }

CONVERT_FX="restpr cat-or-printf"

# tree <case> <fixture…> — a scratch repo root with tests/<fixture>.sh copies.
tree() {
  local r="$T/$1"; shift
  scratch_rm "$r" || exit 1
  mkdir -p "$r/tests"
  ln -s "$DIR/tests/lib" "$r/tests/lib"
  local f
  for f in "$@"; do cp "$FX/$f.sh" "$r/tests/$f.sh"; done
  R="$r"
}
sums() { (cd "$1" && sha256sum tests/*.sh); }

# ── list-verdicts: every convert fixture converts ───────────────────────────
REL=tests/fixtures/gh-fake.bh-11176
codemod list "$FX"/*.sh > "$T/list.tsv"; RC=$?
[ "$RC" = 0 ] && ok || bad "list-verdicts: rc $RC"
row_of() { grep -F "$REL/$1.sh	" "$T/list.tsv"; }
for f in $CONVERT_FX; do
  ROWS=$(row_of "$f")
  [ "$(grep -c . <<<"$ROWS")" = 2 ] && ! grep -qv '	convert	canned$' <<<"$ROWS" && ok || bad "list-verdicts: $f want 2 rows, each convert canned, got: $ROWS"
done

# ── near misses: each heredoc keeps, with its named reason ──────────────────
# want_keep <target dir> <reason> — the heredoc that writes "$T/<dir>/gh".
want_keep() {
  local line got
  line=$(grep -n "^cat > \"\$T/$1/gh\"" "$FX/near-miss.sh" | cut -d: -f1)
  got=$(grep -F "$REL/near-miss.sh	$line	" "$T/list.tsv" | cut -f3,4)
  [ -n "$line" ] && [ "$got" = "keep	$2" ] && ok || bad "near-miss $1: want 'keep $2' (line $line), got '$got'"
}
want_keep restpr-runtime runtime-var
want_keep restpr-cmdsub cmdsubst
want_keep restpr-redirect redirect
want_keep restprx helper:restprx
want_keep restpr-loop control-flow
want_keep restpr-glob glob
want_keep cat-no-fallback cmdsubst
want_keep cat-runtime-default cmdsubst
want_keep cat-prefix cmdsubst
want_keep cat-unquoted cmdsubst
want_keep cat-no-quiet cmdsubst
want_keep cat-jq cmdsubst
want_keep cat-or-log cmdsubst
want_keep cat-or-fmt cmdsubst
want_keep echo-cat-or cmdsubst
want_keep cat-or-echo-n cmdsubst
want_keep cat-or-echo-qopt cmdsubst
want_keep cat-or-wt-default cmdsubst
N=$(grep -c "^$REL/near-miss.sh	" "$T/list.tsv")
[ "$N" = 18 ] && ok || bad "near-miss: want 18 rows, got $N"

# ── round trip: inline fake vs converted fake over the same argv set ────────
# shellcheck disable=SC2086  # the fixture lists split on purpose
tree equiv $CONVERT_FX
for f in $CONVERT_FX; do
  mkdir -p "$T/equiv-a/$f" "$T/equiv-b/$f"
  GHFX_OUT="$T/equiv-a/$f" bash "$R/tests/$f.sh" > "$T/equiv-a/$f.lines" 2>&1; echo "rc=$?" >> "$T/equiv-a/$f.lines"
done
codemod convert --root "$R" --write > "$T/equiv.conv"; RC=$?
[ "$RC" = 0 ] && [ "$(grep -c '^converted ' "$T/equiv.conv")" = 2 ] && ok || bad "round-trip: want 2 files converted rc 0, got rc $RC: $(cat "$T/equiv.conv")"
for f in $CONVERT_FX; do
  grep -q '/gh" <<' "$R/tests/$f.sh" && bad "round-trip: $f still has an inline gh heredoc"
  GHFX_OUT="$T/equiv-b/$f" bash "$R/tests/$f.sh" > "$T/equiv-b/$f.lines" 2>&1; echo "rc=$?" >> "$T/equiv-b/$f.lines"
  n=$(find "$T/equiv-a/$f" -name '*.rc' | wc -l)
  [ "$n" -ge 7 ] && ok || bad "round-trip: $f probed $n argvs, want >= 7"
  diff -r "$T/equiv-a/$f" "$T/equiv-b/$f" > "$T/equiv-$f.diff" && ok || bad "round-trip: $f answers differ: $(head -20 "$T/equiv-$f.diff")"
  cmp -s "$T/equiv-a/$f.lines" "$T/equiv-b/$f.lines" && ok || bad "round-trip: $f pass lines or rc differ: $(diff "$T/equiv-a/$f.lines" "$T/equiv-b/$f.lines")"
  grep -qx 'rc=0' "$T/equiv-b/$f.lines" && ok || bad "round-trip: $f is not green after the convert: $(cat "$T/equiv-b/$f.lines")"
done
# the emitted shapes (the fields this ticket owns)
P="$R/tests/restpr.sh"
grep -qF -- "--restpr --with OPEN --with deadbeef --with ticket/x --with main --with '' --with MERGEABLE --with CLEAN --with operator --with '' --with 'a PR body'" "$P" && ok || bad "emit: want the restpr args as --with pairs, got: $(grep '^ghfake_route' "$P")"
grep -qF -- "--restpr --with --raw --with 200 --cat '\${GHX_ISSUE}'" "$P" && ok || bad "emit: want 'restpr --raw 200; cat F' as --restpr … --cat"
grep -qF -- '--restpr --with MERGED --with "${SHA}" --with ticket/y' "$P" && ok || bad "emit: want a write-time arg as \"\${SHA}\""
grep -qxF -- "ghfake_route \"\$T/fakebin/gh\" '*' --restpr" "$P" && ok || bad "emit: want a bare restpr as --restpr with no --with"
C="$R/tests/cat-or-printf.sh"
grep -qF -- "--with-cat-or '\${GHX_U}/write-status' 201 --with '{\"written\":true}' --rc 0" "$C" && ok || bad "emit: want --with-cat-or F 201 then the literal --with, got: $(grep '^ghfake_route' "$C")"
grep -qF -- "--with-cat-or '\${GHX_U}/rows.json' '[]'" "$C" && ok || bad "emit: want a single-quoted default as its value"
grep -qF -- "--errf 'code %s\\n' --with-cat-or '\${GHX_U}/code' 9 --rc 1" "$C" && ok || bad "emit: want --errf with --with-cat-or"
grep -qF -- '--with-cat-or "${T}/u/a" none --with-cat-or "${T}/u/b" '"'b default'" "$C" && ok || bad "emit: want write-time files and two --with-cat-or"

# break-it: the converted suite goes red when a --with-cat-or default changes
sed -i '/^ghfake_route /s/--with-cat-or \(.*\) 201 /--with-cat-or \1 202 /' "$C"
OUT=$(GHFX_OUT="$T/break" bash "$C" 2>&1); RC=$?
[ "$RC" != 0 ] && grep -q '^FAIL: 0-post.out' <<<"$OUT" && ok || bad "break-it: a changed default must turn the converted suite red, got rc $RC: $OUT"

# ── keep fixtures are not changed by convert --write ────────────────────────
tree keep near-miss
sums "$R" > "$T/keep.before"
OUT=$(codemod convert --root "$R" --write); RC=$?
sums "$R" > "$T/keep.after"
[ "$RC" = 0 ] && [ -z "$OUT" ] && cmp -s "$T/keep.before" "$T/keep.after" && ok || bad "keep-untouched: want rc 0, no file converted, no byte changed; got rc $RC '$OUT': $(diff "$T/keep.before" "$T/keep.after")"

# ── batches stay converted: no C2 suite holds an inline gh heredoc ──────────
B="$DIR/config/gh-fake.d/bh-11176-c2.txt"
[ -s "$B" ] && ok || bad "batch: config/gh-fake.d/bh-11176-c2.txt is missing or empty"
while IFS= read -r s; do
  case "$s" in ''|'#'*) continue ;; esac
  [ -f "$DIR/$s" ] || { bad "batch: $s is listed and absent"; continue; }
  grep -qE 'cat[ \t]*>[ \t]*"?[^"[:space:]]*/gh"?[ \t]*<<' "$DIR/$s" && bad "batch: $s still holds an inline gh heredoc" || ok
  grep -q 'gh-rest-stub.bh-10688.sh' "$DIR/$s" && ok || bad "batch: $s does not source the shared fake"
done < "$B"
OUT=$(codemod report --root "$DIR" 2>&1); RC=$?
[ "$RC" = 0 ] && ok || bad "batches: report on the repo must exit 0 (every batch suite converted), got rc $RC: $(tail -5 <<<"$OUT")"

echo "gh-fake-codemod.bh-11176: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
