#!/bin/bash
# tests/gh-fake-codemod.bh-10956-test.sh — BH-10956 (C1 of #10688):
# bin/gh-fake-codemod.py converts the canned file-guard idioms
# ([ -f F ] && exit N, [ -s F ] || { …; exit N; }, if [ -f F ]; then …; else
# …; fi, cat F 2>/dev/null || echo X, cat F 2>/dev/null || { …; exit N; }) to
# the shared fake's --if/--else/--fi and --cat-or actions, and keeps every near
# miss with a named reason.
#
# The fixtures are tests/fixtures/gh-fake.bh-10956/*.sh. Each case copies them
# into its own scratch tests/ dir (lib/ is a link to the real tests/lib), so a
# converted fixture runs against the real shared fake. A convert fixture writes
# every probe call's stdout, stderr and rc to $GHFX_OUT, with the guard files
# absent and then present; the case compares those files before and after.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
CM="$DIR/bin/gh-fake-codemod.py"
FX="$DIR/tests/fixtures/gh-fake.bh-10956"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
codemod() { python3 -I "$CM" "$@"; }

CONVERT_FX="cond-arm no-case prelude-guard"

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
REL=tests/fixtures/gh-fake.bh-10956
codemod list "$FX"/*.sh > "$T/list.tsv"; RC=$?
[ "$RC" = 0 ] && ok || bad "list-verdicts: rc $RC"
row_of() { grep -F "$REL/$1.sh	" "$T/list.tsv"; }
for f in $CONVERT_FX; do
  ROWS=$(row_of "$f")
  [ -n "$ROWS" ] && ! grep -qv '	convert	canned$' <<<"$ROWS" && ok || bad "list-verdicts: $f want every row convert canned, got: $ROWS"
done

# ── near misses: each heredoc keeps, with its named reason ──────────────────
# want_keep <target dir> <reason> — the heredoc that writes "$T/<dir>/gh".
want_keep() {
  local line got
  line=$(grep -n "^cat > \"\$T/$1/gh\"" "$FX/near-miss.sh" | cut -d: -f1)
  got=$(grep -F "$REL/near-miss.sh	$line	" "$T/list.tsv" | cut -f3,4)
  [ -n "$line" ] && [ "$got" = "keep	$2" ] && ok || bad "near-miss $1: want 'keep $2' (line $line), got '$got'"
}
want_keep cond-op cond-op
want_keep cond-cmp cond-op
want_keep three-part pipeline
want_keep cat-pipe pipeline
want_keep elif control-flow
want_keep nested-if cond-nested
want_keep if-not control-flow
want_keep dbl-bracket control-flow
want_keep cat-dir cat-or-group
want_keep no-exit pipeline
want_keep group-nested cond-nested
want_keep if-jq control-flow
want_keep cat-or-n pipeline
[ "$(grep -c "^$REL/near-miss.sh	" "$T/list.tsv")" = 13 ] && ok || bad "near-miss: want 13 rows, got $(grep -c "^$REL/near-miss.sh	" "$T/list.tsv")"
# mixed: the first heredoc converts, the second keeps
MROWS=$(row_of mixed | cut -f3,4)
[ "$MROWS" = $'convert\tcanned\nkeep\tcmdsubst' ] && ok || bad "mixed: want 'convert canned' then 'keep cmdsubst', got: $MROWS"

# ── round trip: inline fake vs converted fake, guard files absent + present ─
# shellcheck disable=SC2086  # the fixture lists split on purpose
tree equiv $CONVERT_FX
for f in $CONVERT_FX; do
  mkdir -p "$T/equiv-a/$f" "$T/equiv-b/$f"
  GHFX_OUT="$T/equiv-a/$f" bash "$R/tests/$f.sh" > "$T/equiv-a/$f.lines" 2>&1; echo "rc=$?" >> "$T/equiv-a/$f.lines"
done
codemod convert --root "$R" --write > "$T/equiv.conv"; RC=$?
[ "$RC" = 0 ] && [ "$(grep -c '^converted ' "$T/equiv.conv")" = 3 ] && ok || bad "round-trip: want 3 files converted rc 0, got rc $RC: $(cat "$T/equiv.conv")"
for f in $CONVERT_FX; do
  grep -q '/fakebin/gh" <<' "$R/tests/$f.sh" && bad "round-trip: $f still has its inline gh heredoc"
  grep -q -- '--if \|--cat-or ' "$R/tests/$f.sh" && ok || bad "round-trip: $f emitted no --if/--cat-or action"
  GHFX_OUT="$T/equiv-b/$f" bash "$R/tests/$f.sh" > "$T/equiv-b/$f.lines" 2>&1; echo "rc=$?" >> "$T/equiv-b/$f.lines"
  n=$(find "$T/equiv-a/$f" -name '*.rc' | wc -l)
  [ "$n" -ge 3 ] && ok || bad "round-trip: $f probed $n argvs, want >= 3"
  diff -r "$T/equiv-a/$f" "$T/equiv-b/$f" > "$T/equiv-$f.diff" && ok || bad "round-trip: $f answers differ: $(head -20 "$T/equiv-$f.diff")"
  cmp -s "$T/equiv-a/$f.lines" "$T/equiv-b/$f.lines" && ok || bad "round-trip: $f pass lines or rc differ: $(diff "$T/equiv-a/$f.lines" "$T/equiv-b/$f.lines")"
  grep -qx 'rc=0' "$T/equiv-b/$f.lines" && ok || bad "round-trip: $f is not green after the convert: $(cat "$T/equiv-b/$f.lines")"
done
# the emitted shapes (the fields this ticket owns)
grep -qF -- '--if -f "${T}/fail" --rc 1 --fi --out and-ok' "$R/tests/cond-arm.sh" && ok || bad "emit: want the and-exit arm as --if -f … --rc 1 --fi"
grep -qF -- '--if -s "${T}/need" --else --rc 2 --fi' "$R/tests/cond-arm.sh" && ok || bad "emit: want the or-exit arm as --if … --else --rc 2 --fi"
grep -qF -- "--if -f \"\${T}/fail\" --printf 'on\\n' --else --printf 'off\\n' --fi" "$R/tests/cond-arm.sh" && ok || bad "emit: want if/else as --if … --else … --fi"
grep -qF -- '--if -d "${T}/dir" --out dir --rc 3 --else --true --fi' "$R/tests/cond-arm.sh" && ok || bad "emit: want an if with no else to carry --else --true"
grep -qF -- '--cat-or "${T}/state" OPEN' "$R/tests/cond-arm.sh" && ok || bad "emit: want cat || echo as --cat-or"
grep -qF -- '--if -r "${T}/issue.json" --cat-q "${T}/issue.json" --else --err' "$R/tests/cond-arm.sh" && ok || bad "emit: want cat || { …; exit; } as --if -r … --cat-q … --else"
# the prelude guard runs before every route, the catch-all included
[ "$(grep -c -- "^ghfake_route .* --if -e '\${GHX_T}/down' " "$R/tests/prelude-guard.sh")" = 3 ] && ok || bad "emit: want the prelude guard on all 3 routes, got: $(grep '^ghfake_route' "$R/tests/prelude-guard.sh")"

# break-it: the converted suite goes red when the guard's answer changes
sed -i '/^ghfake_route /s/--rc 4 --fi/--rc 5 --fi/' "$R/tests/prelude-guard.sh"
OUT=$(GHFX_OUT="$T/break" bash "$R/tests/prelude-guard.sh" 2>&1); RC=$?
[ "$RC" != 0 ] && grep -q '^FAIL: 5.rc' <<<"$OUT" && ok || bad "break-it: a changed guard rc must turn the converted suite red, got rc $RC: $OUT"

# ── keep fixtures are not changed by convert --write ────────────────────────
tree keep near-miss mixed
sums "$R" > "$T/keep.before"
OUT=$(codemod convert --root "$R" --write); RC=$?
sums "$R" > "$T/keep.after"
[ "$RC" = 0 ] && [ -z "$OUT" ] && cmp -s "$T/keep.before" "$T/keep.after" && ok || bad "keep-untouched: want rc 0, no file converted, no byte changed; got rc $RC '$OUT': $(diff "$T/keep.before" "$T/keep.after")"

# ── report names the new keep reasons ───────────────────────────────────────
OUT=$(codemod report --root "$R"); RC=$?
[ "$RC" = 0 ] && grep -qP '^  cond-op\t2$' <<<"$OUT" && grep -qP '^  cond-nested\t2$' <<<"$OUT" && grep -qP '^  cat-or-group\t1$' <<<"$OUT" \
  && ok || bad "report: want cond-op 2, cond-nested 2, cat-or-group 1, got rc $RC: $OUT"

# ── batches stay converted: no C0 or C1 suite holds an inline gh heredoc ────
# report exits 1 when a config/gh-fake.d/*.txt row names a suite with an inline
# gh fake left, so the new guard parsing must not turn a converted suite back.
OUT=$(codemod report --root "$DIR" 2>&1); RC=$?
[ "$RC" = 0 ] && ok || bad "batches: report on the repo must exit 0 (every batch suite converted), got rc $RC: $(tail -5 <<<"$OUT")"
for b in bh-10688-c0 bh-10956-c1; do
  [ -s "$DIR/config/gh-fake.d/$b.txt" ] && ok || bad "batches: config/gh-fake.d/$b.txt is missing or empty"
done

echo "gh-fake-codemod.bh-10956: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
