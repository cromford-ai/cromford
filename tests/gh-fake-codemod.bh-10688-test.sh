#!/bin/bash
# tests/gh-fake-codemod.bh-10688-test.sh — BH-10688: bin/gh-fake-codemod.py
# turns an inline `gh` heredoc fake into ghfake_* calls on the shared fake in
# tests/lib/gh-rest-stub.bh-10688.sh, and lists every other fake with a reason
# and leaves its file alone.
#
# The fixtures are tests/fixtures/gh-fake.bh-10688/*.sh. Each case copies them
# into its own scratch tests/ dir (lib/ is a link to the real tests/lib), so a
# converted fixture runs against the real shared fake. A convert fixture writes
# every probe call's stdout, stderr and rc to $GHFX_OUT; the case compares
# those files, the fixture's own pass lines and its rc, before and after.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
CM="$DIR/bin/gh-fake-codemod.py"
FX="$DIR/tests/fixtures/gh-fake.bh-10688"
PASS=0; FAIL=0
ok(){ PASS=$((PASS+1)); }
bad(){ FAIL=$((FAIL+1)); echo "FAIL: $1"; }
codemod() { python3 -I "$CM" "$@"; }

CONVERT_FX="api-guard canned-case canned-unquoted exit-only fallthrough status-file"
KEEP_FX="after-esac appended cmdsubst delegates helper indented loop mixed-two-fakes runtime-var stdin subject"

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

# ── list-verdicts ───────────────────────────────────────────────────────────
REL=tests/fixtures/gh-fake.bh-10688
codemod list "$FX"/*.sh > "$T/list.tsv"; RC=$?
[ "$RC" = 0 ] && ok || bad "list-verdicts: rc $RC"
want_row() { # <fixture> <line> <verdict> <reason>
  grep -qxF "$REL/$1.sh	$2	$3	$4" "$T/list.tsv" && ok \
    || bad "list-verdicts: want '$1.sh $2 $3 $4', got: $(grep -F "/$1.sh	" "$T/list.tsv" | tr '\t' ' ')"
}
want_row canned-unquoted 16 convert canned
want_row canned-case 15 convert canned
want_row fallthrough 15 convert canned
want_row fallthrough 32 convert canned
want_row status-file 15 convert canned
want_row exit-only 15 convert canned
want_row exit-only 24 convert canned
want_row api-guard 15 convert canned
want_row subject 8 keep subject
want_row cmdsubst 8 keep cmdsubst
want_row helper 8 keep helper:fx_emit
want_row runtime-var 8 keep runtime-var
want_row loop 8 keep control-flow
want_row after-esac 8 keep after-esac
want_row mixed-two-fakes 8 convert canned
want_row mixed-two-fakes 16 keep computes-output:jq
want_row delegates 9 keep source
want_row indented 8 keep indented-heredoc
want_row appended 8 keep path-reused
want_row stdin 8 keep stdin
[ "$(wc -l < "$T/list.tsv")" = 21 ] && ok || bad "list-verdicts: want 21 rows, got $(wc -l < "$T/list.tsv")"

# curl-fake-ignored: a curl heredoc is out of scope and is not listed.
OUT=$(codemod list "$FX/curl-only.sh")
[ -z "$OUT" ] && ok || bad "curl-fake-ignored: want no row for a curl fake, got '$OUT'"

# ── convert-equivalence + fixture-suite-same-lines ─────────────────────────
# shellcheck disable=SC2086  # the fixture lists split on purpose
tree equiv $CONVERT_FX
for f in $CONVERT_FX; do
  mkdir -p "$T/equiv-a/$f" "$T/equiv-b/$f"
  GHFX_OUT="$T/equiv-a/$f" bash "$R/tests/$f.sh" > "$T/equiv-a/$f.lines" 2>&1; echo "rc=$?" >> "$T/equiv-a/$f.lines"
done
codemod convert --root "$R" --write > "$T/equiv.conv"; RC=$?
[ "$RC" = 0 ] && [ "$(grep -c '^converted ' "$T/equiv.conv")" = 6 ] && ok || bad "convert-equivalence: want 6 files converted rc 0, got rc $RC: $(cat "$T/equiv.conv")"
for f in $CONVERT_FX; do
  grep -q 'cat > "$T/fakebin/gh"' "$R/tests/$f.sh" && bad "convert-equivalence: $f still has its inline gh heredoc"
  grep -q '^ghfake_install ' "$R/tests/$f.sh" && ok || bad "convert-equivalence: $f has no ghfake_install"
  GHFX_OUT="$T/equiv-b/$f" bash "$R/tests/$f.sh" > "$T/equiv-b/$f.lines" 2>&1; echo "rc=$?" >> "$T/equiv-b/$f.lines"
  # every probe: stdout, stderr and rc byte-identical (3+ argvs per fixture)
  n=$(find "$T/equiv-a/$f" -name '*.rc' | wc -l)
  [ "$n" -ge 3 ] && ok || bad "convert-equivalence: $f probed $n argvs, want >= 3"
  diff -r "$T/equiv-a/$f" "$T/equiv-b/$f" > "$T/equiv-$f.diff" && ok || bad "convert-equivalence: $f answers differ: $(head -20 "$T/equiv-$f.diff")"
  cmp -s "$T/equiv-a/$f.lines" "$T/equiv-b/$f.lines" && ok || bad "fixture-suite-same-lines: $f pass lines or rc differ: $(diff "$T/equiv-a/$f.lines" "$T/equiv-b/$f.lines")"
  grep -qx 'rc=0' "$T/equiv-b/$f.lines" && ok || bad "fixture-suite-same-lines: $f is not green after the convert: $(cat "$T/equiv-b/$f.lines")"
done
# The source line: once, right after the scratch line.
L=$(grep -n 'lib/scratch.sh' "$R/tests/canned-case.sh" | head -1 | cut -d: -f1)
[ "$(sed -n "$((L + 1))p" "$R/tests/canned-case.sh")" = '. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1' ] \
  && ok || bad "source-line: want the lint-shape source line after scratch.sh, got '$(sed -n "$((L + 1))p" "$R/tests/canned-case.sh")'"
[ "$(grep -c 'gh-rest-stub.bh-10688.sh' "$R/tests/fallthrough.sh")" = 1 ] && ok || bad "source-line: two heredocs must add ONE source line"
# The fake's own chmod line goes with it; a shared one stays.
grep -q 'chmod +x "$T/fakebin/gh"' "$R/tests/canned-case.sh" && bad "convert: the heredoc's own chmod line must go" || ok

# break-it: a converted fixture suite still fails when a canned answer changes.
sed -i '/^ghfake_route /s/"state":"open"/"state":"shut"/' "$R/tests/canned-case.sh"
OUT=$(GHFX_OUT="$T/break" bash "$R/tests/canned-case.sh" 2>&1); RC=$?
[ "$RC" != 0 ] && grep -q '^FAIL: 1.out' <<<"$OUT" && ok || bad "break-it: a changed route must turn the converted suite red, got rc $RC: $OUT"

# ── dry run, second write, keep fixtures untouched ─────────────────────────
# shellcheck disable=SC2086
tree dry $CONVERT_FX $KEEP_FX
sums "$R" > "$T/dry.before"
codemod convert --root "$R" > "$T/dry.diff"; RC=$?
sums "$R" > "$T/dry.after"
[ "$RC" = 0 ] && cmp -s "$T/dry.before" "$T/dry.after" && ok || bad "dry-run-writes-nothing: rc $RC, files changed: $(diff "$T/dry.before" "$T/dry.after")"
grep -q '^+ghfake_install "\$T/fakebin/gh"' "$T/dry.diff" && ok || bad "dry-run-writes-nothing: the dry run must print the diff"
[ "$(grep -c '^+++ b/' "$T/dry.diff")" = 6 ] && ok || bad "dry-run: want a diff for the 6 convert fixtures only, got $(grep -c '^+++ b/' "$T/dry.diff")"
codemod convert --root "$R" --write > /dev/null
sums "$R" > "$T/dry.written"
for f in $KEEP_FX; do
  grep -F " tests/$f.sh" "$T/dry.before" | cmp -s - <(grep -F " tests/$f.sh" "$T/dry.written") \
    && ok || bad "keep-untouched: $f changed under convert --write"
done
OUT=$(codemod convert --root "$R" --write); RC=$?
sums "$R" > "$T/dry.second"
[ "$RC" = 0 ] && [ -z "$OUT" ] && cmp -s "$T/dry.written" "$T/dry.second" && ok || bad "second-write-noop: want rc 0, no output, no change; got rc $RC '$OUT'"

# ── skip-file ──────────────────────────────────────────────────────────────
tree skip open-pr canned-case
printf 'tests/open-pr.sh\n' > "$T/skip.txt"
sums "$R" > "$T/skip.before"
OUT=$(codemod list --root "$R" --skip-file "$T/skip.txt")
grep -qxF "tests/open-pr.sh	8	keep	open-pr" <<<"$OUT" && ok || bad "skip-file: want open-pr keep, got: $OUT"
codemod convert --root "$R" --skip-file "$T/skip.txt" --write > /dev/null
sums "$R" > "$T/skip.after"
grep -F tests/open-pr.sh "$T/skip.before" | cmp -s - <(grep -F tests/open-pr.sh "$T/skip.after") && ok || bad "skip-file: a file in the skip file must not change"
grep -F tests/canned-case.sh "$T/skip.before" | cmp -s - <(grep -F tests/canned-case.sh "$T/skip.after") && bad "skip-file: a file not in the skip file must still convert" || ok

# --max: the first N candidates in file-name order.
# shellcheck disable=SC2086
tree max $CONVERT_FX
OUT=$(codemod convert --root "$R" --names --max 2)
[ "$OUT" = $'tests/api-guard.sh\ntests/canned-case.sh' ] && ok || bad "max: want the first 2 by name, got: $OUT"

# tests/mc/: the source line keeps the suite's own ../lib shape.
tree mc
mkdir -p "$R/tests/mc"
sed 's#"$(dirname "$0")/lib/scratch.sh"#"$(dirname "$0")/../lib/scratch.sh"#' "$FX/canned-case.sh" > "$R/tests/mc/canned-case.sh"
codemod convert --root "$R" --write > /dev/null
grep -qxF '. "$(dirname "$0")/../lib/gh-rest-stub.bh-10688.sh" || exit 1' "$R/tests/mc/canned-case.sh" && ok || bad "mc: want the ../lib source line"
OUT=$(GHFX_OUT="$T/mc-out" bash "$R/tests/mc/canned-case.sh" 2>&1); RC=$?
[ "$RC" = 0 ] && ok || bad "mc: the converted tests/mc suite must pass, got rc $RC: $OUT"

# ── report-counts ──────────────────────────────────────────────────────────
tree report canned-case fallthrough helper
codemod convert --root "$R" --write > /dev/null
mkdir -p "$R/config/gh-fake.d"
printf 'tests/canned-case.sh\ntests/fallthrough.sh\n' > "$R/config/gh-fake.d/x.txt"
OUT=$(codemod report --root "$R"); RC=$?
[ "$RC" = 0 ] && grep -qx 'suites with an inline gh fake: 3 -> 1' <<<"$OUT" && ok || bad "report-counts: want '3 -> 1' rc 0, got rc $RC: $OUT"
grep -qx 'converted (batch files): 2' <<<"$OUT" && ok || bad "report-counts: want 2 converted, got: $OUT"
[ "$(grep -c '^TEST-CHANGE: tests/' <<<"$OUT")" = 2 ] && ok || bad "report-counts: want 2 TEST-CHANGE lines, got: $OUT"
grep -qP '^  helper:fx_emit\t1$' <<<"$OUT" && ok || bad "report-counts: want the keep reason helper:fx_emit 1, got: $OUT"
# A batch file that names a suite still holding a fake is refused.
printf 'tests/helper.sh\n' > "$R/config/gh-fake.d/y.txt"
codemod report --root "$R" > /dev/null 2>&1; RC=$?
[ "$RC" = 1 ] && ok || bad "report-counts: a batch row with an inline fake left must exit 1, got $RC"

# ── write-fail-leaves-file ─────────────────────────────────────────────────
tree wfail canned-case
sums "$R" > "$T/wfail.before"
if [ "$(id -u)" = 0 ]; then
  chmod 755 "$T" "$R" "$R/tests"; chmod 644 "$R/tests/canned-case.sh"
  OUT=$(setpriv --reuid=65534 --regid=65534 --clear-groups python3 -I "$CM" convert --root "$R" --write 2>&1); RC=$?
else
  chmod 555 "$R/tests"
  OUT=$(codemod convert --root "$R" --write 2>&1); RC=$?
  chmod 755 "$R/tests"
fi
sums "$R" > "$T/wfail.after"
[ "$RC" = 3 ] && grep -q 'cannot write tests/canned-case.sh' <<<"$OUT" && ok || bad "write-fail-leaves-file: want rc 3 and the file named, got rc $RC: $OUT"
cmp -s "$T/wfail.before" "$T/wfail.after" && ok || bad "write-fail-leaves-file: the file changed"
[ -z "$(find "$R/tests" -name '.gh-fake-codemod.*')" ] && ok || bad "write-fail-leaves-file: a temp file was left behind"

# ── usage, no-network, the real tree ───────────────────────────────────────
codemod frobnicate > /dev/null 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "usage: an unknown verb must exit 2, got $RC"
codemod list --skip-file "$T/no-such-file" > /dev/null 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "usage: an unreadable skip file must exit 2, got $RC"

mkdir -p "$T/netbin"
for b in gh curl wget; do
  printf '#!/bin/bash\necho "%s $*" >> "%s/net.calls"\nexit 1\n' "$b" "$T" > "$T/netbin/$b"; chmod +x "$T/netbin/$b"
done
tree net canned-case helper
PATH="$T/netbin:$PATH" python3 -I "$CM" list --root "$R" > /dev/null
PATH="$T/netbin:$PATH" python3 -I "$CM" convert --root "$R" --write > /dev/null
PATH="$T/netbin:$PATH" python3 -I "$CM" report --root "$R" > /dev/null
[ ! -e "$T/net.calls" ] && ok || bad "no-network: the codemod called a network tool: $(cat "$T/net.calls")"

# The production entry point over this checkout's real suites: a dry run
# that parses every suite and changes nothing.
(cd "$DIR" && git status --porcelain -- tests) > "$T/real.before"
codemod convert --names > "$T/real.names"; RC=$?
(cd "$DIR" && git status --porcelain -- tests) > "$T/real.after"
[ "$RC" = 0 ] && cmp -s "$T/real.before" "$T/real.after" && ok || bad "real-tree: convert --names must exit 0 and change nothing, got rc $RC"

echo "gh-fake-codemod.bh-10688: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
