#!/bin/bash
# tests/orphans-callers.bh-10666-test.sh — BH-10666: `bin/test-impact.sh
# orphans --callers` (a bin/ script no production file reaches), its
# `--expired` and `--check` modes, `bin/fast-lints.sh --callers-check`, and
# the weekly expiry step of the hotspot-split-ticket lane
# (bin/lib/oneoff-expire.sh).
#
# Every case builds its own fixture tree in the scratch dir and runs the REAL
# bin/test-impact.sh (module bin/lib/orphans-callers.py) against it with
# --root. The clock is pinned by fixed_date (TI_TODAY); no case reads the wall
# clock. The lane cases run the REAL bin/hotspot-split-ticket.sh in a scratch
# $HARNESS with a fake `gh` on PATH that logs every call. No network.
#
#   A1a-A1f  named only by its own suite / by catalog / a globbed .d fragment /
#            OPERATOR-TOOL / namesakes do not vouch / no file size cap
#   A2a-A2f  bin/oneoff/ EXPIRES: future, today, past (--expired), none,
#            outside bin/oneoff/, malformed
#   X1-X3    near-miss names, docs/ only, tests/ scripts are never subjects
#   R2a-R2c  glob loaders with a literal prefix, with none, in a subdirectory
#   R3a-R3b  a directory passed whole; a docs/ mention does not count
#   R4a-R4f  the remediation akey rule; the real repo lists no remediations/
#   C1-C6    --check: caller added, no caller (fix text), EXPIRES span (C3d: before the commit date), a base
#            orphan, no base
#   K1       ORPHANS_ONEOFF_MAX_DAYS=10
#   F1       bin/fast-lints.sh --callers-check, red and green
#   L1-L7    the lane step: 0 expired, 1 expired (7 calls, the tree, the PR
#            body), an open PR, a 422, the off knob, --dry-run, a full page
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/orphans-callers.bh-10666-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
TI="$DIR/bin/test-impact.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
command -v git >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 \
  || { echo "SKIP: git, python3 or jq missing"; exit 0; }

for f in "$DIR/bin/lib/orphans-callers.py" "$DIR/bin/lib/oneoff-expire.sh"; do
  [ -s "$f" ] && ok "source exists: ${f#"$DIR"/}" || bad "missing source ${f#"$DIR"/}"
done
bash -n "$DIR/bin/lib/oneoff-expire.sh" && ok "bin/lib/oneoff-expire.sh parses" || bad "bin/lib/oneoff-expire.sh does not parse"

export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
G() { git -c user.name=fixture -c user.email=fixture@example.com -c commit.gpgsign=false -c init.defaultBranch=main "$@"; }

# fixed_date <YYYY-MM-DD> — the suite's clock.
fixed_date() { export TI_TODAY="$1"; }
fixed_date 2099-12-01

# repo <name> — a fresh fixture git tree with one empty commit.
repo() {
  local r="$T/$1"
  scratch_rm "$r" 2>/dev/null; mkdir -p "$r/bin" "$r/tests" "$r/docs" "$r/catalog"
  G -C "$r" init -q && G -C "$r" commit -q --allow-empty -m init >/dev/null || { echo "setup: git init $r" >&2; return 1; }
  printf '%s' "$r"
}
# w <root> <path> [lines...] — write a file, one argument per line.
w() { local r="$1" p="$2"; shift 2; mkdir -p "$(dirname "$r/$p")"; printf '%s\n' "$@" > "$r/$p"; }
# commit <root> <YYYY-MM-DD> — commit everything with that date.
commit() {
  G -C "$1" add -A && GIT_AUTHOR_DATE="$2T12:00:00Z" GIT_COMMITTER_DATE="$2T12:00:00Z" G -C "$1" commit -q -m "fixture $2" >/dev/null
}
# callers <root> [flags] — the report; OUT holds stdout, RC the exit code.
callers() { local r="$1"; shift; OUT=$(bash "$TI" --root "$r" orphans --callers "$@" 2>"$T/err"); RC=$?; }
row() { grep -qxF "$1" <<<"$OUT"; }
norow() { ! grep -q "^$1	" <<<"$OUT"; }

# ── A1 ───────────────────────────────────────────────────────────────────────
R=$(repo a1)
w "$R" bin/foo.sh '#!/bin/bash' 'echo foo'
w "$R" tests/foo-test.sh 'bash "$DIR/bin/foo.sh"'
callers "$R"
[ "$RC" = 0 ] && row "bin/foo.sh	no-caller" && ok "A1a named only by its own suite: bin/foo.sh no-caller" \
  || bad "A1a rc=$RC out=$OUT err=$(cat "$T/err")"
w "$R" catalog/lanes.d/foo.json '{"script": "bin/foo.sh"}'
callers "$R"
[ "$RC" = 0 ] && norow bin/foo.sh && ok "A1b a caller in catalog/: not reported" || bad "A1b rc=$RC out=$OUT"
w "$R" bin/x.d/frag.sh '#!/bin/bash' 'echo frag'
w "$R" bin/x.sh '#!/bin/bash' 'SELF=$(dirname "$0")' 'for f in "$SELF"/x.d/*.sh; do . "$f"; done'
w "$R" catalog/x.json '{"script": "bin/x.sh"}'
callers "$R"
norow bin/x.d/frag.sh && ok "A1c a fragment in a globbed .d directory: not reported" || bad "A1c out=$OUT"
w "$R" bin/x.sh '#!/bin/bash' 'echo no loader'
callers "$R"
row "bin/x.d/frag.sh	no-caller" && ok "A1c the same fragment with the loader line removed: reported" || bad "A1c-neg out=$OUT"
w "$R" bin/op.sh '#!/bin/bash' '# OPERATOR-TOOL: ops, after a box move' 'echo op'
w "$R" bin/op2.sh '#!/bin/bash' '# OPERATOR-TOOL:   ' 'echo op2'
callers "$R"
norow bin/op.sh && ok "A1d OPERATOR-TOOL with a reason: not reported" || bad "A1d out=$OUT"
row "bin/op2.sh	operator-tool-no-reason" && ok "A1d OPERATOR-TOOL with blank text: operator-tool-no-reason" || bad "A1d-blank out=$OUT"
w "$R" bin/op3.sh '#!/bin/bash' $(for _ in $(seq 1 35); do printf '%s ' ':'; done) '# OPERATOR-TOOL: too late'
callers "$R"
row "bin/op3.sh	no-caller" && ok "A1d OPERATOR-TOOL after line 30: reported" || bad "A1d-late out=$OUT"
w "$R" bin/run.sh '#!/bin/bash' '# run.sh — top' 'echo top'
w "$R" bin/lib/run.sh '#!/bin/bash' '# run.sh — lib' 'echo lib'
callers "$R"
row "bin/run.sh	no-caller" && row "bin/lib/run.sh	no-caller" \
  && ok "A1e two namesakes that each name themselves do not vouch for each other" || bad "A1e out=$OUT"
w "$R" bin/big.sh '#!/bin/bash' 'echo big'
mkdir -p "$R/config"; { head -c 5000000 /dev/zero | tr '\0' 'x'; printf '\nbash bin/big.sh\n'; } > "$R/config/big-caller.txt"
callers "$R"
norow bin/big.sh && ok "A1f a caller in a file over 4 MiB still counts (no size cap)" || bad "A1f out=$OUT"

# ── A2 ───────────────────────────────────────────────────────────────────────
R=$(repo a2)
fixed_date 2099-12-01
w "$R" bin/oneoff/fut.sh '#!/bin/bash' '# EXPIRES: 2099-12-10'
w "$R" bin/oneoff/tod.sh '#!/bin/bash' '# EXPIRES: 2099-12-01'
w "$R" bin/oneoff/past.sh '#!/bin/bash' '# EXPIRES: 2099-11-30'
w "$R" bin/oneoff/none.sh '#!/bin/bash' 'echo none'
w "$R" bin/oneoff/badd.sh '#!/bin/bash' '# EXPIRES: 2099-13-40'
w "$R" bin/outside.sh '#!/bin/bash' '# EXPIRES: 2030-01-01'
callers "$R"
norow bin/oneoff/fut.sh && ok "A2a EXPIRES in the future: not reported" || bad "A2a out=$OUT"
norow bin/oneoff/tod.sh && ok "A2b EXPIRES today: not reported" || bad "A2b out=$OUT"
row "bin/oneoff/past.sh	expired:2099-11-30" && ok "A2c EXPIRES in the past: expired:2099-11-30" || bad "A2c out=$OUT"
row "bin/oneoff/none.sh	oneoff-no-expires" && ok "A2d no EXPIRES: oneoff-no-expires" || bad "A2d out=$OUT"
row "bin/outside.sh	no-caller" && ok "A2e EXPIRES outside bin/oneoff/ has no effect" || bad "A2e out=$OUT"
row "bin/oneoff/badd.sh	bad-expires" && ok "A2f 2099-13-40: bad-expires" || bad "A2f out=$OUT"
callers "$R" --expired
[ "$RC" = 0 ] && [ "$OUT" = "bin/oneoff/past.sh	expired:2099-11-30" ] && ok "A2c --expired lists the expired row only" \
  || bad "A2c --expired rc=$RC out=$OUT"
fixed_date 2099-12-11
callers "$R" --expired
row "bin/oneoff/fut.sh	expired:2099-12-10" && ok "A2a the clock moves: fut.sh is expired on 2099-12-11" || bad "A2a-clock out=$OUT"
fixed_date 2099-12-01

# ── X ────────────────────────────────────────────────────────────────────────
R=$(repo x)
w "$R" bin/foo.sh '#!/bin/bash'
w "$R" bin/a.sh '#!/bin/bash' 'cp foo.sh.bak /tmp; bash xfoo.sh; cat foo.shx'
w "$R" catalog/a.json '"bin/a.sh"'
w "$R" docs/foo.md 'run bin/foo.sh by hand'
w "$R" tests/lib/t.sh '#!/bin/bash' 'echo nobody calls me'
callers "$R"
row "bin/foo.sh	no-caller" && ok "X1/X2 near-miss names and a docs/ mention do not reach foo.sh" || bad "X1 out=$OUT"
norow tests/lib/t.sh && ok "X3 a tests/ script is never a subject" || bad "X3 out=$OUT"
w "$R" bin/a.sh '#!/bin/bash' 'see foo.sh.'
callers "$R"
norow bin/foo.sh && ok "X1 a name at the end of a sentence still names it" || bad "X1-dot out=$OUT"

# ── R2 ───────────────────────────────────────────────────────────────────────
R=$(repo r2)
w "$R" bin/lib/wake-class-a.sh '#!/bin/bash'
w "$R" bin/lib/plain.sh '#!/bin/bash'
w "$R" bin/lib/qrf/a.sh '#!/bin/bash'
w "$R" bin/top.sh '#!/bin/bash'
w "$R" bin/loader.sh '#!/bin/bash' 'for f in "$SELF/lib"/wake-class-*.sh; do . "$f"; done' \
  '. "$SELF/lib/$name.sh"' 'ls bin/*.sh' '. "$H/bin/lib/qrf/$g.sh"'
w "$R" catalog/l.json '"bin/loader.sh"'
callers "$R"
norow bin/lib/wake-class-a.sh && ok "R2a wake-class-*.sh reaches bin/lib/wake-class-a.sh" || bad "R2a out=$OUT"
row "bin/lib/plain.sh	no-caller" && row "bin/top.sh	no-caller" \
  && ok "R2b \$SELF/lib/\$name.sh and bin/*.sh reach nothing in bin/ or bin/lib/" || bad "R2b out=$OUT"
norow bin/lib/qrf/a.sh && ok "R2c \$H/bin/lib/qrf/\$g.sh reaches bin/lib/qrf/a.sh" || bad "R2c out=$OUT"

# ── R3 ───────────────────────────────────────────────────────────────────────
R=$(repo r3)
w "$R" bin/alert-verify/a.sh '#!/bin/bash'
w "$R" docs/av.md 'see bin/alert-verify for the checks'
callers "$R"
row "bin/alert-verify/a.sh	no-caller" && ok "R3b a docs/ mention of the directory does not reach" || bad "R3b out=$OUT"
w "$R" bin/fam.sh '#!/bin/bash' 'python3 x.py "$HARNESS/bin/alert-verify"'
w "$R" catalog/f.json '"bin/fam.sh"'
callers "$R"
norow bin/alert-verify/a.sh && ok "R3a \"\$HARNESS/bin/alert-verify\" reaches bin/alert-verify/a.sh" || bad "R3a out=$OUT"

# ── R4 ───────────────────────────────────────────────────────────────────────
R=$(repo r4)
w "$R" bin/remediations/health-hung.sh '#!/bin/bash'
w "$R" bin/remediations/hb-x.sh '#!/bin/bash'
w "$R" bin/beat.sh '#!/bin/bash' 'rdir="$BIN/remediations"'
w "$R" catalog/b.json '"bin/beat.sh"'
w "$R" bin/p1.sh '#!/bin/bash' 'send "health:$key"'
w "$R" bin/p2.sh '#!/bin/bash' 'key="hung:$id"' 'emit "x:$p"' '# emit "hb-x:$box"'
w "$R" tests/hb-test.sh 'emit "hb-x:$box"'
w "$R" catalog/p.json '"bin/p1.sh" "bin/p2.sh"'
callers "$R"
row "bin/remediations/health-hung.sh	no-caller" && ok "R4b health: and hung: in different files: not reached" || bad "R4b out=$OUT"
row "bin/remediations/hb-x.sh	no-caller" \
  && ok "R4c-e x: alone, hb-x: in a test or a comment, the directory variable: not reached" || bad "R4c out=$OUT"
w "$R" bin/p1.sh '#!/bin/bash' 'send "health:$key"' 'key="hung:$id"'
callers "$R"
norow bin/remediations/health-hung.sh && ok "R4a health: and hung: in one bin file: reached" || bad "R4a out=$OUT"
w "$R" bin/p3.sh '#!/bin/bash' 'emit "hb-x:$box"'
w "$R" catalog/p3.json '"bin/p3.sh"'
callers "$R"
norow bin/remediations/hb-x.sh && ok "R4d \"hb-x:\$box\" on a code line: reached" || bad "R4d out=$OUT"
callers "$DIR"
[ "$RC" = 0 ] && [ "$(grep -c 'remediations/' <<<"$OUT")" = 0 ] \
  && ok "R4f the real repo: orphans --callers lists no bin/remediations/ script" \
  || bad "R4f rc=$RC rows: $(grep 'remediations/' <<<"$OUT") err=$(cat "$T/err")"

# ── no bin/, bad flags ───────────────────────────────────────────────────────
mkdir -p "$T/nobin"
callers "$T/nobin"
[ "$RC" = 2 ] && [ -z "$OUT" ] && ok "a root with no bin/: rc 2, nothing on stdout" || bad "nobin rc=$RC out=$OUT"
OUT=$(bash "$TI" --root "$DIR" select --callers HEAD..HEAD 2>&1); RC=$?
[ "$RC" = 2 ] && ok "--callers outside orphans: rc 2" || bad "select --callers rc=$RC"
OUT=$(bash "$TI" --root "$DIR" orphans --expired 2>&1); RC=$?
[ "$RC" = 2 ] && ok "--expired without --callers: rc 2" || bad "orphans --expired rc=$RC"

# ── C: --check ───────────────────────────────────────────────────────────────
# cbase <name> — a fixture with one orphan already on the base (C4).
cbase() {
  R=$(repo "$1")
  w "$R" bin/old.sh '#!/bin/bash' 'echo old'
  commit "$R" 2099-10-01
  BASE=$(G -C "$R" rev-parse HEAD)
}
check() { OUT=$(TI_BASE="$BASE" bash "$TI" --root "$R" orphans --callers --check 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); }

cbase c1
w "$R" bin/new.sh '#!/bin/bash'
w "$R" catalog/lanes.d/new.json '{"script": "bin/new.sh"}'
commit "$R" 2099-11-01
check
[ "$RC" = 0 ] && grep -q '^test-impact: no new caller-orphans against ' <<<"$OUT" \
  && ok "C1 a script and its caller: rc 0" || bad "C1 rc=$RC out=$OUT err=$ERR"
[ "$RC" = 0 ] && ok "C4 bin/old.sh, an orphan on the base, is not NEW" || bad "C4 rc=$RC"

cbase c2
w "$R" bin/new.sh '#!/bin/bash'
commit "$R" 2099-11-01
check
if [ "$RC" = 1 ] && grep -q 'bin/new.sh' <<<"$ERR" && grep -q 'OPERATOR-TOOL' <<<"$ERR" \
   && grep -q 'bin/oneoff/' <<<"$ERR" && grep -q 'EXPIRES' <<<"$ERR" && grep -q 'catalog/lanes.d' <<<"$ERR"; then
  ok "C2/C5 a script with no caller: rc 1, names it, prints the 3 fixes"
else bad "C2 rc=$RC out=$OUT err=$ERR"; fi
grep -q 'no new caller-orphans' <<<"$OUT" && bad "C2 printed the green line" || ok "C2 no green line on rc 1"
grep -q 'bin/old.sh' <<<"$ERR" && bad "C4 the base orphan is named as new" || ok "C4 the base orphan is not named"

fixed_date 2099-11-01
cbase c3
w "$R" bin/oneoff/ok.sh '#!/bin/bash' '# EXPIRES: 2099-12-01'
commit "$R" 2099-11-01
check
[ "$RC" = 0 ] && ok "C3a EXPIRES = commit date + 30: rc 0" || bad "C3a rc=$RC err=$ERR"
w "$R" bin/oneoff/long.sh '#!/bin/bash' '# EXPIRES: 2099-12-02'
commit "$R" 2099-11-01
check
[ "$RC" = 1 ] && grep -q 'bin/oneoff/long.sh' <<<"$ERR" && grep -q '2099-12-02' <<<"$ERR" \
  && ok "C3b EXPIRES = commit date + 31: rc 1, names the date" || bad "C3b rc=$RC err=$ERR"
G -C "$R" rm -q bin/oneoff/long.sh && commit "$R" 2099-11-01
fixed_date 2099-11-10
w "$R" bin/oneoff/wip.sh '#!/bin/bash' '# EXPIRES: 2099-12-11'
check
[ "$RC" = 1 ] && grep -q 'bin/oneoff/wip.sh' <<<"$ERR" \
  && ok "C3c an uncommitted file is measured from TI_TODAY (2099-11-10 + 31: rc 1)" || bad "C3c rc=$RC err=$ERR"
w "$R" bin/oneoff/wip.sh '#!/bin/bash' '# EXPIRES: 2099-12-10'
check
[ "$RC" = 0 ] && ok "C3c an uncommitted file at TI_TODAY + 30: rc 0" || bad "C3c-ok rc=$RC err=$ERR"
G -C "$R" rm -q --cached bin/oneoff/wip.sh 2>/dev/null; rm -f "$R/bin/oneoff/wip.sh"
w "$R" bin/oneoff/early.sh '#!/bin/bash' '# EXPIRES: 2099-11-05'
check
[ "$RC" = 1 ] && grep -q 'bin/oneoff/early.sh' <<<"$ERR" && grep -q 'before the commit date' <<<"$ERR" \
  && ok "C3d a new file whose EXPIRES is before its commit date: rc 1" || bad "C3d rc=$RC err=$ERR"
rm -f "$R/bin/oneoff/early.sh"

# ── K1 ───────────────────────────────────────────────────────────────────────
fixed_date 2099-11-01
cbase k1
w "$R" bin/oneoff/k.sh '#!/bin/bash' '# EXPIRES: 2099-11-21'
commit "$R" 2099-11-01
check
[ "$RC" = 0 ] && ok "K1 EXPIRES = commit + 20 at the default 30: rc 0" || bad "K1-default rc=$RC err=$ERR"
OUT=$(ORPHANS_ONEOFF_MAX_DAYS=10 TI_BASE="$BASE" bash "$TI" --root "$R" orphans --callers --check 2>"$T/err"); RC=$?
[ "$RC" = 1 ] && grep -q 'bin/oneoff/k.sh' "$T/err" && ok "K1 ORPHANS_ONEOFF_MAX_DAYS=10: commit + 20 is rc 1" \
  || bad "K1 rc=$RC err=$(cat "$T/err")"
OUT=$(ORPHANS_ONEOFF_MAX_DAYS=abc TI_BASE="$BASE" bash "$TI" --root "$R" orphans --callers --check 2>"$T/err"); RC=$?
[ "$RC" = 2 ] && ! grep -q 'no new caller-orphans' <<<"$OUT" && ok "K1 ORPHANS_ONEOFF_MAX_DAYS=abc: rc 2, never green" \
  || bad "K1-bad rc=$RC out=$OUT"
fixed_date 2099-12-01

# ── C6 ───────────────────────────────────────────────────────────────────────
OUT=$(TI_BASE=0000000000000000000000000000000000000bad bash "$TI" --root "$R" orphans --callers --check 2>"$T/err"); RC=$?
[ "$RC" = 2 ] && ! grep -q 'no new caller-orphans' <<<"$OUT" && ok "C6 a base that does not resolve: rc 2, no green line" \
  || bad "C6 rc=$RC out=$OUT"

# ── F1: bin/fast-lints.sh --callers-check ───────────────────────────────────
R=$(repo f1)
( cd "$DIR" && scratch_install_closure bin/fast-lints.sh "$R" && scratch_install_closure bin/test-impact.sh "$R" ) >/dev/null \
  || bad "F1 setup: closure"
cp "$DIR/bin/lib/orphans-callers.py" "$R/bin/lib/" || bad "F1 setup: module"
commit "$R" 2099-10-01
G -C "$R" branch -q fixbase
w "$R" bin/new.sh '#!/bin/bash'
commit "$R" 2099-11-01
OUT=$(HARNESS="$T/f1h" bash "$R/bin/fast-lints.sh" --callers-check --base fixbase 2>"$T/err"); RC=$?
[ "$RC" = 1 ] && grep -q 'bin/new.sh' "$T/err" && ok "F1 fast-lints --callers-check on a script with no caller: rc 1" \
  || bad "F1 red rc=$RC out=$OUT err=$(cat "$T/err")"
w "$R" catalog/lanes.d/new.json '{"script": "bin/new.sh"}'
commit "$R" 2099-11-02
OUT=$(HARNESS="$T/f1h" bash "$R/bin/fast-lints.sh" --callers-check --base fixbase 2>"$T/err"); RC=$?
[ "$RC" = 0 ] && grep -q 'no new caller-orphans' <<<"$OUT" && ok "F1 fast-lints --callers-check with the caller added: rc 0" \
  || bad "F1 green rc=$RC out=$OUT err=$(cat "$T/err")"
OUT=$(HARNESS="$T/f1h" bash "$R/bin/fast-lints.sh" --callers-check --base no-such-ref 2>"$T/err"); RC=$?
[ "$RC" = 2 ] && ok "F1 no merge base: rc 2" || bad "F1 nobase rc=$RC"

# ── L: the lane step ─────────────────────────────────────────────────────────
SLUG=example-org/cromford
LH="$T/lh"; FX="$T/lfx"; CALLS="$T/lgh-calls.log"
mkdir -p "$LH/bin" "$LH/logs" "$LH/locks" "$LH/state" "$LH/env" "$LH/flags" "$LH/catalog" "$LH/tests" "$FX" "$T/lstub"
( cd "$DIR" && scratch_install_closure bin/hotspot-split-ticket.sh "$LH" && scratch_install_closure bin/jobs-client.sh "$LH" \
  && scratch_install_closure bin/test-impact.sh "$LH" ) >/dev/null || bad "L setup: closures"
cp "$DIR/bin/lib/orphans-callers.py" "$LH/bin/lib/" || bad "L setup: module"
: > "$LH/env/global.env"
cat > "$LH/bin/lane-alert.sh" <<EOF
#!/bin/bash
printf '%s\n' "\$*" >> "$T/lalerts.log"
EOF
chmod +x "$LH/bin/"*.sh
cat > "$T/lstub/gh" <<EOF
#!/bin/bash
shift; M=; P=; IN=
while [ \$# -gt 0 ]; do case "\$1" in -i) shift ;; -X) M="\$2"; shift 2 ;; *) P="\$1"; shift; break ;; esac; done
while [ \$# -gt 0 ]; do case "\$1" in --input) IN="\$2"; shift 2 ;; *) shift ;; esac; done
printf 'GH %s %s\n' "\$M" "\$P" >> "$CALLS"
[ -n "\$IN" ] && cp "\$IN" "$FX/in.\$(printf '%s' "\$P" | tr '/' '_')"
reply() { printf 'HTTP/2 %s X\r\n\r\n%s\n' "\$1" "\${2:-}"; }
case "\$M \$P" in
  "GET repos/$SLUG/pulls?state=open&per_page=100") reply 200 "\$(cat "$FX/pulls.json" 2>/dev/null || echo '[]')" ;;
  "GET repos/$SLUG/git/ref/heads/main") reply 200 '{"object":{"sha":"aaaa1111"}}' ;;
  "GET repos/$SLUG/git/commits/aaaa1111") reply 200 '{"sha":"aaaa1111","tree":{"sha":"bbbb2222"}}' ;;
  "POST repos/$SLUG/git/trees") reply 201 '{"sha":"cccc3333"}' ;;
  "POST repos/$SLUG/git/commits") reply 201 '{"sha":"dddd4444"}' ;;
  "POST repos/$SLUG/git/refs")
    if [ -f "$FX/refs.fail" ]; then reply 422 '{"message":"Reference already exists"}'; else reply 201 '{"ref":"x"}'; fi ;;
  "POST repos/$SLUG/pulls") reply 201 '{"number":9001,"html_url":"https://github.com/$SLUG/pull/9001"}' ;;
  *) reply 500 '{}' ;;
esac
EOF
chmod +x "$T/lstub/gh"

lfresh() {
  scratch_rm "$LH/bin/oneoff" 2>/dev/null; rm -f "$LH/tests/"*.sh "$FX"/in.* "$FX/pulls.json" "$FX/refs.fail"
  : > "$CALLS"; : > "$T/lalerts.log"; : > "$LH/logs/hotspot-split-ticket.log"
}
lrun() {
  env HARNESS="$H_OVERRIDE" PATH="$T/lstub:$PATH" HARNESS_REPO="$SLUG" JOBS_URL=http://127.0.0.1:9 \
    HARNESS_SECRET=fixture-harness-secret JOBS_SETTINGS_CACHE_S=0 LANE_GATE_CACHE_S=0 \
    JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_ALERT=0 GH_TOKEN=tok-fixture-1 GH_ETAG=0 TI_TODAY=2099-12-01 \
    "$@" > "$T/lrun.out" 2>&1
  RC=$?
}
H_OVERRIDE="$LH"
LANE() { lrun "$@" bash "$LH/bin/hotspot-split-ticket.sh"; }
LANE_ARGS() { lrun bash "$LH/bin/hotspot-split-ticket.sh" "$@"; }
lsum() { grep 'oneoff-expire repo=' "$LH/logs/hotspot-split-ticket.log" | tail -1; }
ncalls() { grep -c '^GH ' "$CALLS" 2>/dev/null || true; }

# L1: 0 expired (no bin/oneoff/, then one future script)
lfresh
LANE
[ "$RC" = 0 ] && [ "$(ncalls)" = 0 ] && grep -q ' expired=0 pr=none dry_run=0' <<<"$(lsum)" \
  && ok "L1 no bin/oneoff/: 0 GitHub calls, expired=0 pr=none" || bad "L1 rc=$RC calls=$(cat "$CALLS") sum=$(lsum) out=$(cat "$T/lrun.out")"
w "$LH" bin/oneoff/y.sh '#!/bin/bash' '# EXPIRES: 2099-12-20'
LANE
[ "$RC" = 0 ] && [ "$(ncalls)" = 0 ] && grep -q ' expired=0 pr=none' <<<"$(lsum)" \
  && ok "L1 one future oneoff script: 0 GitHub calls, expired=0" || bad "L1b rc=$RC calls=$(cat "$CALLS") sum=$(lsum)"

# L2: 1 expired script and its suite
lfresh
w "$LH" bin/oneoff/x.sh '#!/bin/bash' '# EXPIRES: 2099-11-20' 'echo x'
w "$LH" bin/oneoff/y.sh '#!/bin/bash' '# EXPIRES: 2099-12-20'
w "$LH" tests/x.bh-1-test.sh 'bash "$DIR/bin/oneoff/x.sh"'
w "$LH" tests/remediation-hook-test.sh 'bash "$DIR/bin/oneoff/x.sh"'
w "$LH" tests/x-other-test.sh 'echo unrelated'
w "$LH" tests/xshared-test.sh 'bash "$DIR/bin/oneoff/x.sh"'
LANE
# The first line is the lane's auth probe (gh_default_auth_for_slug reads the
# repo once, `gh api repos/<slug>` with no -X); it runs only when a script is
# expired.
want="GH  repos/$SLUG
GH GET repos/$SLUG/pulls?state=open&per_page=100
GH GET repos/$SLUG/git/ref/heads/main
GH GET repos/$SLUG/git/commits/aaaa1111
GH POST repos/$SLUG/git/trees
GH POST repos/$SLUG/git/commits
GH POST repos/$SLUG/git/refs
GH POST repos/$SLUG/pulls"
[ "$RC" = 0 ] && [ "$(cat "$CALLS")" = "$want" ] && ok "L2 1 expired: the auth probe, then the 7 calls in order" \
  || bad "L2 rc=$RC calls=$(cat "$CALLS") log=$(cat "$LH/logs/hotspot-split-ticket.log")"
TREE="$FX/in.repos_${SLUG//\//_}_git_trees"
if [ -s "$TREE" ]; then
  [ "$(jq -r '[.tree[] | select(.sha == null) | .path] | sort | join(",")' "$TREE")" = "bin/oneoff/x.sh,tests/x.bh-1-test.sh" ] \
    && ok "L2 the tree deletes bin/oneoff/x.sh and tests/x.bh-1-test.sh (sha null), nothing else" || bad "L2 tree: $(cat "$TREE")"
  [ "$(jq -r '.base_tree' "$TREE")" = bbbb2222 ] && ok "L2 base_tree is main's tree" || bad "L2 base_tree: $(cat "$TREE")"
  jq -e '[.tree[].path] | (index("tests/remediation-hook-test.sh") == null) and (index("bin/oneoff/y.sh") == null) and (index("tests/x-other-test.sh") == null) and (index("tests/xshared-test.sh") == null)' "$TREE" >/dev/null \
    && ok "L2b-d a shared suite, a live oneoff and a stem-prefixed file that does not name it and a stem-prefixed shared suite with no separator stay" || bad "L2b tree: $(cat "$TREE")"
else bad "L2 no POST git/trees body"; fi
PRB="$FX/in.repos_${SLUG//\//_}_pulls"
if [ -s "$PRB" ]; then
  body=$(jq -r '.body' "$PRB")
  grep -qF 'TEST-CHANGE: `tests/x.bh-1-test.sh`: the source is deleted in this PR' <<<"$body" \
    && ok "L2 the PR body carries the TEST-CHANGE line" || bad "L2 body: $body"
  grep -qF '| `bin/oneoff/x.sh` | 3 | 2099-11-20 | expired |' <<<"$body" && ok "L2 the PR body carries the table row" || bad "L2 row: $body"
  [ "$(jq -r '.head + " " + .base' "$PRB")" = "oneoff-expire/2099-12-01 main" ] && ok "L2 head oneoff-expire/2099-12-01, base main" \
    || bad "L2 head/base: $(cat "$PRB")"
else bad "L2 no POST pulls body"; fi
REFB="$FX/in.repos_${SLUG//\//_}_git_refs"
[ "$(jq -r '.ref + " " + .sha' "$REFB" 2>/dev/null)" = "refs/heads/oneoff-expire/2099-12-01 dddd4444" ] \
  && ok "L2 the branch points at the new commit" || bad "L2 ref: $(cat "$REFB" 2>/dev/null)"
grep -q " expired=1 pr=https://github.com/$SLUG/pull/9001 dry_run=0" <<<"$(lsum)" && ok "L2 summary pr=<url>" || bad "L2 sum=$(lsum)"
grep -q -- '--resolve --id oneoff-expire' "$T/lalerts.log" && ok "L2 a clean run resolves the oneoff-expire alert" \
  || bad "L2 alerts: $(cat "$T/lalerts.log")"

# L3: an open oneoff-expire PR: 1 call, no POST
lfresh
w "$LH" bin/oneoff/x.sh '#!/bin/bash' '# EXPIRES: 2099-11-20'
echo '[{"number":1,"head":{"ref":"feature/a"}},{"number":2,"head":{"ref":"oneoff-expire/2099-11-20"}}]' > "$FX/pulls.json"
LANE
[ "$RC" = 0 ] && [ "$(grep -c '^GH [A-Z]' "$CALLS")" = 1 ] && grep -q '^GH GET repos/'"$SLUG"'/pulls?' "$CALLS" \
  && ! grep -q '^GH POST' "$CALLS" && grep -q ' expired=1 pr=exists' <<<"$(lsum)" \
  && ok "L3 an open oneoff-expire/ PR: 1 REST call (the list) after the auth probe, no POST, pr=exists" || bad "L3 rc=$RC calls=$(cat "$CALLS") sum=$(lsum)"

# L4: POST git/refs answers 422
lfresh
w "$LH" bin/oneoff/x.sh '#!/bin/bash' '# EXPIRES: 2099-11-20'
touch "$FX/refs.fail"
LANE
[ "$RC" = 0 ] && grep -q ' expired=1 pr=failed' <<<"$(lsum)" && ok "L4 a 422 on POST git/refs: pr=failed, lane rc 0" \
  || bad "L4 rc=$RC sum=$(lsum)"
[ "$(grep -c -- '--severity warn --id oneoff-expire' "$T/lalerts.log")" = 1 ] \
  && grep -q -- '--severity warn --id oneoff-expire .*git/refs.*422' "$T/lalerts.log" \
  && ok "L4 one warn alert naming the step and the HTTP status" || bad "L4 alerts: $(cat "$T/lalerts.log")"
grep -q '^GH POST repos/'"$SLUG"'/pulls$' "$CALLS" && bad "L4 a PR was opened after the failure" || ok "L4 no PR after the failed step"

# L5: ONEOFF_EXPIRE_ENABLED=0
lfresh
w "$LH" bin/oneoff/x.sh '#!/bin/bash' '# EXPIRES: 2099-11-20'
LANE ONEOFF_EXPIRE_ENABLED=0
[ "$RC" = 0 ] && [ "$(ncalls)" = 0 ] && grep -q 'oneoff-expire: off' "$LH/logs/hotspot-split-ticket.log" \
  && ok "L5 ONEOFF_EXPIRE_ENABLED=0: 0 calls, one skip line" || bad "L5 rc=$RC calls=$(cat "$CALLS") log=$(cat "$LH/logs/hotspot-split-ticket.log")"

# L6: --dry-run reads, never POSTs
lfresh
w "$LH" bin/oneoff/x.sh '#!/bin/bash' '# EXPIRES: 2099-11-20'
LANE_ARGS --dry-run
[ "$RC" = 0 ] && ! grep -q '^GH POST' "$CALLS" && grep -q 'would: open' "$LH/logs/hotspot-split-ticket.log" \
  && grep -q ' dry_run=1' <<<"$(lsum)" && ok "L6 --dry-run: no POST, a would: line" || bad "L6 rc=$RC calls=$(cat "$CALLS") sum=$(lsum)"

# L7: a full page of open PRs cannot prove there is no open oneoff PR
lfresh
w "$LH" bin/oneoff/x.sh '#!/bin/bash' '# EXPIRES: 2099-11-20'
jq -nc '[range(100) | {number: ., head: {ref: "feature/\(.)"}}]' > "$FX/pulls.json"
LANE
! grep -q '^GH POST' "$CALLS" && grep -q ' pr=failed' <<<"$(lsum)" && ok "L7 a full page of 100 open PRs: pr=failed, no POST" \
  || bad "L7 calls=$(cat "$CALLS") sum=$(lsum)"

echo "orphans-callers.bh-10666: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
