#!/bin/bash
# tests/rules-pack-soak-static.bh-12025-test.sh — BH-12025: the rules-pack
# component `soak-static` runs the static half of the new-test soak gate
# (soak_static_check, bin/lib/soak-static.sh) before a PR opens.
#
#   P1  an added test with a bare fixed sleep: rc 1, one finding with file,
#       line, class and how to write the marker; the test never runs
#   P2  the soak-ok marker with a reason, alone and beside the determinism
#       marker in each order: clean
#   P3  only the determinism marker, or a soak-ok marker with no reason: red
#   P4  a sleep in a test the diff does not touch, on the base before or after
#       the branch point: clean
#   P5  a diff with no test file: component green, no test runs
#   P6  a changed test: only the added literal sleep is a finding
#   P7  a .test.js file: the text shows the // form
#   P8  a base that does not resolve, or a lib that is absent: 125 with no
#       finding on stdout, and the pack says could-not-run; a file whose diff
#       cannot be read is 125 too, and a finding beside it stays red; a file
#       list git cannot read is 125, and rc 2 in the CI step
#   P9  tests/fixtures/ and tests/lib/ files are not selected
#
# Every case runs the real bin/rules-pack.sh on its own scratch repo under $T.
# The flagged texts are built from pieces, so this file holds none of them.
# 0 network calls. Run from anywhere:
#   HARNESS_TEST_SANDBOX=1 bash tests/rules-pack-soak-static.bh-12025-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
RP="$DIR/bin/rules-pack.sh"
SELECT="$DIR/bin/lib/soak-select.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -r "$SELECT" ] && ok || bad "bin/lib/soak-select.sh is missing"

unset RULES_PACK_BUDGET_S RULES_PACK_JOBS PROJECT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_AUTHOR_DATE="@1700000000 +0000" GIT_COMMITTER_DATE="@1700000000 +0000"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
mkdir -p "$T/noharness"

SL=sleep
NAP="$SL 5"
SOAK="soak-ok:"
DET="determinism: ok"
WHY="the wait is the fixture"

# mkrepo <tag> — a scratch repo with one commit on `base`, on branch `work`.
mkrepo() {
  R="$T/$1"; mkdir -p "$R/tests" "$R/bin"
  export RAN_MARK="$R/ran"
  git init -q -b base "$R"
  printf '#!/bin/bash\necho x\n' > "$R/bin/x.sh"
  printf '#!/bin/bash\n%s\n' "$NAP" > "$R/tests/old.sh"
  printf '#!/bin/bash\necho one\n' > "$R/tests/other.sh"
  commit base
  git -C "$R" checkout -q -b work
}
commit() { git -C "$R" add -A && git -C "$R" commit -q -m "$1"; }
# newtest <path> <line 3> — a test that leaves a mark if anything runs it. The
# mark's path comes from the environment: a literal scratch path is a finding.
newtest() { mkdir -p "$R/$(dirname "$1")"; printf '#!/bin/bash\n: > "$RAN_MARK"\n%s\n' "$2" > "$R/$1"; }
# pack [script] — the soak-static component on $R. Sets RC, OUT, ERR, O.
pack() {
  O="$R.out"; mkdir -p "$O"
  OUT=$(cd "$T" && HARNESS="$T/noharness" bash "${1:-$RP}" --tree "$R" --base base --runner local \
          --only soak-static --out "$O" 2>"$O/stderr"); RC=$?
  ERR=$(cat "$O/stderr")
}
state() { sed -n 's/.*"id":"soak-static"[^}]*"state":"\([a-z-]*\)".*/\1/p' "$O/summary.json" 2>/dev/null; }
clean() { [ "$RC" = 0 ] && [ -z "$OUT" ] && [ "$(state)" = green ] && ok || bad "$1: want clean, got rc $RC state [$(state)] out [$OUT] err [$ERR]"; }
red()   { [ "$RC" = 1 ] && [ "$(state)" = red ] && ok || bad "$1: want red, got rc $RC state [$(state)] out [$OUT] err [$ERR]"; }
count() { [ "$(grep -c . <<<"$OUT")" = "$2" ] && ok || bad "$1: want $2 finding(s), got [$OUT]"; }
starts() { case "$OUT" in "$2"*) ok ;; *) bad "$1: stdout does not start with [$2]: [$OUT]" ;; esac; }
has()   { case "$OUT" in *"$2"*) ok ;; *) bad "$1: stdout lacks [$2]: [$OUT]" ;; esac; }

# ── P1 ──────────────────────────────────────────────────────────────────────
mkrepo p1; newtest tests/n.sh "$NAP"; commit p1; pack
red P1; count P1 1
starts P1 "soak-static: tests/n.sh:3: soak: static: $SL."
has P1 "\"# $SOAK <reason>\""
has P1 "\"# $DET <reason>\" does not count"
has P1 "one line can carry both"
[ "$(cat "$O/findings.txt" 2>/dev/null)" = "$OUT" ] && [ -n "$OUT" ] && ok || bad "P1: findings.txt is not stdout"
[ ! -e "$R/ran" ] && ok || bad "P1: the test file ran"

# ── P2 ──────────────────────────────────────────────────────────────────────
i=0
for line in "$NAP # $SOAK $WHY" "$NAP # $SOAK $WHY # $DET $WHY" "$NAP # $DET $WHY # $SOAK $WHY"; do
  i=$((i+1)); mkrepo "p2$i"; newtest tests/n.sh "$line"; commit p2; pack
  clean "P2.$i"
done

# ── P3 ──────────────────────────────────────────────────────────────────────
i=0
for line in "$NAP # $DET $WHY" "$NAP # $SOAK"; do
  i=$((i+1)); mkrepo "p3$i"; newtest tests/n.sh "$line"; commit p3; pack
  red "P3.$i"; count "P3.$i" 1; starts "P3.$i" "soak-static: tests/n.sh:3: "
done

# ── P4 ──────────────────────────────────────────────────────────────────────
mkrepo p4; printf 'echo two\n' >> "$R/tests/other.sh"; commit p4; pack
clean "P4 a sleep on the base, untouched"
git -C "$R" checkout -q base; newtest tests/later.sh "$NAP"; commit later
git -C "$R" checkout -q work; pack
clean "P4 the base moved on"

# ── P5 ──────────────────────────────────────────────────────────────────────
mkrepo p5; newtest bin/x.sh "$NAP"; commit p5; pack
clean P5
[ ! -e "$R/ran" ] && ok || bad "P5: a file ran"

# ── P6 ──────────────────────────────────────────────────────────────────────
mkrepo p6; printf 'X=1\n%s "$X"\n%s\n' "$SL" "$NAP" >> "$R/tests/old.sh"; commit p6; pack
red P6; count P6 1; starts P6 "soak-static: tests/old.sh:5: soak: static: $SL."

# ── P7 ──────────────────────────────────────────────────────────────────────
mkrepo p7; mkdir -p "$R/worker/jobs/test"
printf 'const a = 1;\nawait %s(500);\n' "$SL" > "$R/worker/jobs/test/x.test.js"; commit p7; pack
red P7; count P7 1; starts P7 "soak-static: worker/jobs/test/x.test.js:2: soak: static: $SL."
has P7 "\"// $SOAK <reason>\""
has P7 "\"// $DET <reason>\" does not count"

# ── P8 ──────────────────────────────────────────────────────────────────────
mkrepo p8; newtest tests/n.sh "$NAP"; commit p8
# builtin <checks lib> <base> — the function as the pack calls it.
builtin_rc() {
  OUT=$(cd "$R" && bash -c '. "$1" || exit 99; rp_soak_static "$2" "$3"' _ "$1" "$R" "$2" 2>"$T/p8.err"); RC=$?
  ERR=$(cat "$T/p8.err")
}
cnr() { [ "$RC" = 125 ] && [ -z "$OUT" ] && ok || bad "$1: want 125 and no stdout, got rc $RC out [$OUT] err [$ERR]"; }
CHK="$DIR/bin/lib/rules-pack-checks.sh"
builtin_rc "$CHK" no-such-ref; cnr "P8 a base that does not resolve"
builtin_rc "$CHK" "";          cnr "P8 an empty base"
git -C "$R" checkout -q --orphan alone; commit alone
builtin_rc "$CHK" base;        cnr "P8 no merge base"
git -C "$R" checkout -q work
for gone in soak-static.sh soak-select.sh; do
  K="$T/kit-$gone"; mkdir -p "$K/catalog"
  scratch_install_closure bin/rules-pack.sh "$K" > "$T/p8.closure" || bad "P8: the closure install failed"
  scratch_install_closure bin/lib/rules-pack-checks.sh "$K" > "$T/p8.closure" || bad "P8: the closure install failed"
  cp "$DIR/catalog/rules-pack.tsv" "$K/catalog/rules-pack.tsv"
  pack "$K/bin/rules-pack.sh"
  [ "$RC" = 1 ] && ok || bad "P8 the whole kit judges (control for $gone): rc $RC out [$OUT] err [$ERR]"
  scratch_rm "$K/bin/lib/$gone"
  builtin_rc "$K/bin/lib/rules-pack-checks.sh" base; cnr "P8 no $gone"
  pack "$K/bin/rules-pack.sh"
  [ "$RC" = 125 ] && [ -z "$OUT" ] && [ "$(state)" = could-not-run ] && ok \
    || bad "P8 the pack without $gone: want could-not-run, got rc $RC state [$(state)] out [$OUT]"
done
# An unreadable diff: the kit's library answers its documented rc 2 for n.sh.
unread="soak: static: could-not-read"
printf 'soak_static_check() { case "$1" in */n.sh) echo "%s $1"; return 2 ;; */z.sh) echo "soak: static: %s $1:3"; return 1 ;; esac; }\n' \
  "$unread" "$SL" > "$T/kit-soak-static.sh/bin/lib/soak-static.sh"
builtin_rc "$T/kit-soak-static.sh/bin/lib/rules-pack-checks.sh" base; cnr "P8 an unreadable diff"
case "$ERR" in *"$unread tests/n.sh"*) ok ;; *) bad "P8: stderr does not name the unread file: [$ERR]" ;; esac
newtest tests/z.sh "$NAP"; commit z
pack "$T/kit-soak-static.sh/bin/rules-pack.sh"
red "P8 a finding beside an unreadable diff"; count "P8 beside" 1; starts "P8 beside" "soak-static: tests/z.sh:3: "

# Git fails on the file list alone, after the base and merge-base reads passed:
# the pack component and the CI step both say could-not-run, never green.
REALGIT=$(command -v git); mkdir -p "$T/badgit"
printf '#!/bin/bash\nfor a; do [ "$a" = --raw ] && { echo "fatal: bad object" >&2; exit 128; }; done\nexec "%s" "$@"\n' "$REALGIT" > "$T/badgit/git"
chmod +x "$T/badgit/git"
PATH="$T/badgit:$PATH" builtin_rc "$CHK" base; cnr "P8 the file list could not be read"
case "$ERR" in *"could not read the diff"*) ok ;; *) bad "P8: stderr does not say why: [$ERR]" ;; esac
G=$(cd "$R" && PATH="$T/badgit:$PATH" bash "$DIR/bin/soak-gate.sh" --base base 2>/dev/null); GRC=$?
case "$GRC:$G" in "2:soak: could-not-run (git could not read the diff"*) ok ;; *) bad "P8 the CI step: want rc 2 could-not-run, got rc $GRC [$G]" ;; esac

# ── P9 ──────────────────────────────────────────────────────────────────────
mkrepo p9; newtest tests/fixtures/f.sh "$NAP"; newtest tests/lib/l.sh "$NAP"; commit p9; pack
clean P9

echo "rules-pack-soak-static.bh-12025: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
