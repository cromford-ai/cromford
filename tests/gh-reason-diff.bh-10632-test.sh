#!/bin/bash
# tests/gh-reason-diff.bh-10632-test.sh — BH-10632: the per-PR GH_REASON check.
# bin/lib/gh-reason-diff.sh judges only the lines a branch ADDS under bin/
# since its merge base with origin/main. An added GitHub GET site (the grr_scan
# matcher of tests/gh-reason-ratchet.bh-10352-test.sh) with no GH_REASON= on
# its line is a finding (rc 1). bin/fast-lints.sh --run (the PR lint step)
# runs it; a Mergify batch and a merge_group event skip it.
#
# Every case builds its own scratch repo under $T with a local bare origin
# (file://, 0 network calls). No case reads another case's repo.
#   G1  an added unreasoned GET -> rc 1, file and line named; with GH_REASON= -> rc 0
#   G2  an unreasoned GET already on main is not judged; line numbers across hunks
#   G3  the R4/R5/R7 fixtures: comments, near misses, the seam, non-bash files
#   G4  no merge base after one fetch, not a repo -> one NOTE, rc 0; bad args -> rc 2
#   G5  a shallow clone with no origin/main fetches the base and judges (rc 1)
#   G6  the merge-queue skip (Mergify head ref, merge_group), and its near miss
#   G7  parity with grr_scan, extracted from the BH-10352 suite
#   G8  bin/fast-lints.sh --run: rc 1 on a finding, rc 0 reasoned, lib missing,
#       --set does not run the check
#   G9  the lib holds no GET site of its own
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REAL="$(cd "$(dirname "$0")/.." && pwd)"
GRD="$REAL/bin/lib/gh-reason-diff.sh"
PASS=0 FAIL=0
ok()  { PASS=$((PASS + 1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL + 1)); echo "  FAIL $1"; }

# The CI job that runs this suite sets these; the check reads them.
unset GITHUB_HEAD_REF GITHUB_EVENT_NAME FAST_LINTS_MAX_S FAST_LINTS_BUDGET_S PROJECT
mkdir -p "$T/h"
export HARNESS="$T/h"
: > "$T/gitconfig"
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
export GIT_AUTHOR_DATE=2026-12-04T00:00:00Z GIT_COMMITTER_DATE=2026-12-04T00:00:00Z

N=0
# mkrepo -> R: a work repo on branch ticket/x, one commit on main pushed to
# the bare origin O. Files under $R before the call are part of that commit.
mkrepo() {
  N=$((N + 1)); O="$T/o$N.git"; R="$T/r$N"
  git init -q --bare -b main "$O"
  git init -q -b main "$R"
  mkdir -p "$R/bin"
  printf '#!/bin/bash\necho base\n' > "$R/bin/base.sh"
}
pushmain() {
  git -C "$R" add -A && git -C "$R" commit -qm base \
    && git -C "$R" remote add origin "file://$O" && git -C "$R" push -q origin main \
    && git -C "$R" checkout -qb ticket/x
}
commit() { git -C "$R" add -A && git -C "$R" commit -qm "$1"; }
amend() { git -C "$R" add -A && git -C "$R" commit -q --amend -m "$1"; }
# grd [args...] — run the CLI from $R; RC, OUT, ERR.
grd() {
  (cd "$R" && bash "$GRD" "$@") > "$T/out" 2> "$T/err"
  RC=$?; OUT=$(cat "$T/out"); ERR=$(cat "$T/err")
}
paths() { sed -E 's/^gh-reason-diff: ([^:]*):[0-9]+: .*/\1/' <<<"$OUT" | grep . | LC_ALL=C sort -u | paste -sd' ' -; }

# ── G1 ──────────────────────────────────────────────────────────────────────
echo "G1: an added unreasoned GET"
mkrepo; pushmain
printf '#!/bin/bash\ngh_rest GET "repos/o/r/pulls/1" > f\n' > "$R/bin/new-lane.sh"
commit red
grd --base origin/main "$R"
[ "$RC" = 1 ] && ok "G1a rc 1" || bad "G1a rc=$RC out=$OUT err=$ERR"
[ "$OUT" = 'gh-reason-diff: bin/new-lane.sh:2: gh_rest GET "repos/o/r/pulls/1" > f' ] \
  && ok "G1a the file, line and text are named" || bad "G1a out='$OUT'"
grep -q '1 added GitHub GET line(s) with no GH_REASON=' <<<"$ERR" && ok "G1a the hint is on stderr" || bad "G1a err='$ERR'"
grd
[ "$RC" = 1 ] && [ -n "$OUT" ] && ok "G1b the defaults (origin/main, the current dir) judge the same" || bad "G1b rc=$RC out=$OUT err=$ERR"
printf '#!/bin/bash\nGH_REASON=backstop gh_rest GET "repos/o/r/pulls/1" > f\n' > "$R/bin/new-lane.sh"
amend green
grd --base origin/main "$R"
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok "G1c with GH_REASON= -> rc 0, stdout empty" || bad "G1c rc=$RC out=$OUT err=$ERR"
grep -qE '^gh-reason-diff: 0 unreasoned GitHub GETs in the lines this branch adds \(base [0-9a-f]{12}\)$' <<<"$ERR" \
  && ok "G1c the clean line names the base" || bad "G1c err='$ERR'"

# ── G2 ──────────────────────────────────────────────────────────────────────
echo "G2: only added lines are judged"
mkrepo
printf '#!/bin/bash\ngh_rest GET "repos/o/r/pulls/9" > f\n' > "$R/bin/old.sh"
pushmain
printf 'echo fine\n' >> "$R/bin/old.sh"
printf '#!/bin/bash\nGH_REASON=first-seen gh_rest GET x\n' > "$R/bin/ok.sh"
commit g2
grd --base origin/main
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok "G2a a GET already on main does not fail" || bad "G2a rc=$RC out=$OUT err=$ERR"
mkrepo
printf '#!/bin/bash\necho a2\necho a3\necho a4\necho a5\necho a6\n' > "$R/bin/two.sh"
pushmain
printf '#!/bin/bash\n++ echo ins1\necho ins2\necho a2\necho a3\necho a4\ngh_rest GET y\necho a6\n' > "$R/bin/two.sh"
commit g2b
grd --base origin/main
[ "$RC" = 1 ] && [ "$OUT" = 'gh-reason-diff: bin/two.sh:7: gh_rest GET y' ] \
  && ok "G2b a GET in the second hunk is named at its HEAD line (7)" || bad "G2b rc=$RC out='$OUT' err=$ERR"

# ── G3 ──────────────────────────────────────────────────────────────────────
# The R4, R5 and R7 fixture strings of tests/gh-reason-ratchet.bh-10352-test.sh.
echo "G3: the R4/R5/R7 fixtures"
mkrepo; pushmain
mkdir -p "$R/bin/lib" "$R/tests"
m() { printf '#!/bin/bash\n%s\n' "$2" > "$R/bin/$1"; }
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
printf 'gh_rest GET x\n' > "$R/bin/notes.txt"
printf '#!/usr/bin/env bash\ngh_rest GET x\n' > "$R/bin/shebang-only"
printf '#!/bin/bash\ngh_rest GET "$p"\ngh_rest_var body GET "$p"\n' > "$R/bin/lib/gh-rest.sh"
printf '#!/bin/bash\ngh_rest GET "$p"\n' > "$R/bin/lib/gh-rest-pr.sh"
printf '#!/bin/bash\ngh_rest GET x\n' > "$R/tests/x.sh"
commit g3
grd --base origin/main
G3PATHS=$(paths)
[ "$RC" = 1 ] && [ "$G3PATHS" = "bin/m1.sh bin/m2.sh bin/m3.sh bin/m4.sh bin/m5.sh bin/shebang-only" ] \
  && ok "G3 only the five m*.sh shapes and the bash shebang file are named" || bad "G3 rc=$RC paths='$G3PATHS' out=$OUT"
[ "$(grep -c . <<<"$OUT")" = 6 ] && ok "G3 one line per site" || bad "G3 out=$OUT"

# ── G7: parity with grr_scan, on the G3 tree ────────────────────────────────
echo "G7: parity with grr_scan"
sed -n '/^grr_scan() {/,/^}/p' "$REAL/tests/gh-reason-ratchet.bh-10352-test.sh" > "$T/grr_scan.sh"
if [ -s "$T/grr_scan.sh" ]; then
  ok "G7 grr_scan extracted"
  # shellcheck source=/dev/null
  . "$T/grr_scan.sh"
  got=$(grr_scan "$R" | cut -f1 | LC_ALL=C sort -u | paste -sd' ' -)
  [ "$got" = "$G3PATHS" ] && ok "G7 grr_scan and the diff check name the same paths" || bad "G7 grr_scan='$got' diff='$G3PATHS'"
else
  bad "G7 no grr_scan() in tests/gh-reason-ratchet.bh-10352-test.sh"
fi

# ── G4 ──────────────────────────────────────────────────────────────────────
echo "G4: no base, no repo, bad args"
mkrepo; pushmain
printf '#!/bin/bash\ngh_rest GET x\n' > "$R/bin/new-lane.sh"
commit g4
grd --base origin/nope
[ "$RC" = 0 ] && [ -z "$OUT" ] && [ "$(grep -c . <<<"$ERR")" = 1 ] && grep -q 'no merge base for origin/nope after one fetch; check skipped' <<<"$ERR" \
  && ok "G4a no base after one fetch -> one NOTE, rc 0" || bad "G4a rc=$RC out=$OUT err=$ERR"
grd --base nope
[ "$RC" = 0 ] && [ -z "$OUT" ] && [ "$(grep -c . <<<"$ERR")" = 1 ] && grep -q 'check skipped' <<<"$ERR" \
  && ok "G4b a base that is not origin/<branch> -> one NOTE, rc 0" || bad "G4b rc=$RC out=$OUT err=$ERR"
mkdir -p "$T/notrepo"
grd --base origin/main "$T/notrepo"
[ "$RC" = 0 ] && [ -z "$OUT" ] && grep -q 'not a git work tree; check skipped' <<<"$ERR" \
  && ok "G4c not a repo -> one NOTE, rc 0" || bad "G4c rc=$RC out=$OUT err=$ERR"
grd --bogus
[ "$RC" = 2 ] && ok "G4d an unknown option -> rc 2" || bad "G4d rc=$RC err=$ERR"
grd --base
[ "$RC" = 2 ] && ok "G4e --base with no value -> rc 2" || bad "G4e rc=$RC err=$ERR"

# ── G5 ──────────────────────────────────────────────────────────────────────
echo "G5: a shallow clone fetches the base"
mkrepo; pushmain
printf '#!/bin/bash\ngh_rest GET x\n' > "$R/bin/new-lane.sh"
commit g5
git -C "$R" push -q origin ticket/x
S="$T/shallow"
git clone -q --depth 1 -b ticket/x "file://$O" "$S" 2>/dev/null
git -C "$S" update-ref -d refs/remotes/origin/main 2>/dev/null
pre=$(git -C "$S" rev-parse --is-shallow-repository)
git -C "$S" rev-parse -q --verify refs/remotes/origin/main >/dev/null && hadmain=1 || hadmain=0
R="$S" grd --base origin/main
[ "$pre" = true ] && [ "$hadmain" = 0 ] && ok "G5 the clone starts shallow with no origin/main" || bad "G5 shallow=$pre hadmain=$hadmain"
[ "$RC" = 1 ] && [ "$OUT" = 'gh-reason-diff: bin/new-lane.sh:2: gh_rest GET x' ] \
  && ok "G5 the base was fetched and the added GET judged (rc 1)" || bad "G5 rc=$RC out=$OUT err=$ERR"
[ "$(git -C "$S" rev-parse --is-shallow-repository)" = false ] && ok "G5 the fetch unshallowed the clone" || bad "G5 still shallow"

# ── G6 ──────────────────────────────────────────────────────────────────────
echo "G6: the merge-queue skip"
mkrepo; pushmain
printf '#!/bin/bash\ngh_rest GET x\n' > "$R/bin/new-lane.sh"
commit g6
GITHUB_HEAD_REF=mergify/merge-queue/main/x grd --base origin/main
[ "$RC" = 0 ] && [ -z "$OUT" ] && [ "$(grep -c . <<<"$ERR")" = 1 ] && grep -q 'merge queue.*check skipped' <<<"$ERR" \
  && ok "G6a a Mergify batch head ref -> skipped, rc 0" || bad "G6a rc=$RC out=$OUT err=$ERR"
GITHUB_EVENT_NAME=merge_group grd --base origin/main
[ "$RC" = 0 ] && [ -z "$OUT" ] && grep -q 'merge queue.*check skipped' <<<"$ERR" \
  && ok "G6b a merge_group event -> skipped, rc 0" || bad "G6b rc=$RC out=$OUT err=$ERR"
GITHUB_HEAD_REF=ticket/bh-1 GITHUB_EVENT_NAME=pull_request grd --base origin/main
[ "$RC" = 1 ] && ok "G6c an ordinary PR head ref still judges (rc 1)" || bad "G6c rc=$RC out=$OUT err=$ERR"

# ── G8: the production entry point, bin/fast-lints.sh --run ─────────────────
echo "G8: bin/fast-lints.sh --run"
mkrepo
F="$R"
scratch_install_closure bin/fast-lints.sh "$F" > /dev/null || bad "G8 cannot install the fast-lints closure"
scratch_install_closure bin/lib/gh-reason-diff.sh "$F" > /dev/null || bad "G8 cannot install bin/lib/gh-reason-diff.sh"
cp "$REAL/bin/test-impact.sh" "$F/bin/"
mkdir -p "$F/tests" "$F/catalog" "$F/set"
printf '#!/bin/bash\nexit 0\n' > "$F/tests/a-test.sh"
printf 'tests/a-test.sh a\n' > "$F/catalog/test-impact-always.txt"
printf 'tests/a-test.sh\t1\t1\n' > "$F/dur.tsv"
printf 'tests/a-test.sh\n' > "$F/set/a.txt"
pushmain
printf '#!/bin/bash\ngh_rest GET "repos/o/r/pulls/1" > f\n' > "$F/bin/new-lane.sh"
commit g8
fl() { FAST_LINTS_DURATIONS="$F/dur.tsv" "$F/bin/fast-lints.sh" "$@" > "$T/fl.out" 2> "$T/fl.err"; RC=$?; FERR=$(cat "$T/fl.err"); }
fl --run --out "$T/fo1"
[ "$RC" = 1 ] && grep -qF 'gh-reason-diff: bin/new-lane.sh:2: gh_rest GET "repos/o/r/pulls/1" > f' <<<"$FERR" \
  && ok "G8a an added unreasoned GET -> --run rc 1, the site on stderr" || bad "G8a rc=$RC err=$FERR"
grep -q 'fast-lints: GH_REASON diff check rc=1' <<<"$FERR" && ok "G8a the rc line" || bad "G8a err=$FERR"
[ "$(grep -c . "$T/fo1/timings.tsv")" = 1 ] && [ "$(cat "$T/fo1/suites.txt")" = tests/a-test.sh ] \
  && ok "G8a timings.tsv and suites.txt hold the suite only" || bad "G8a timings=$(cat "$T/fo1/timings.tsv")"
grep -q 'gh-reason-diff' "$T/fl.out" && bad "G8a the check wrote to --run stdout: $(cat "$T/fl.out")" || ok "G8a --run stdout stays the done lines"
fl --run --set "$F/set" --out "$T/fo2"
[ "$RC" = 0 ] && ! grep -q 'gh-reason-diff' <<<"$FERR" && ok "G8b --set does not run the check" || bad "G8b rc=$RC err=$FERR"
mv "$F/bin/lib/gh-reason-diff.sh" "$T/grd.moved"
fl --run --out "$T/fo3"
[ "$RC" = 0 ] && [ "$(grep -c 'bin/lib/gh-reason-diff.sh missing; skipped' <<<"$FERR")" = 1 ] \
  && ok "G8c the lib missing -> one skip line, rc 0" || bad "G8c rc=$RC err=$FERR"
mv "$T/grd.moved" "$F/bin/lib/gh-reason-diff.sh"
printf '#!/bin/bash\nGH_REASON=backstop gh_rest GET "repos/o/r/pulls/1" > f\n' > "$F/bin/new-lane.sh"
amend g8-green
fl --run --out "$T/fo4"
[ "$RC" = 0 ] && grep -q '^gh-reason-diff: 0 unreasoned GitHub GETs' <<<"$FERR" \
  && ok "G8d reasoned -> --run rc 0 and the clean line" || bad "G8d rc=$RC err=$FERR"

# ── G9: the lib holds no GET site of its own ────────────────────────────────
echo "G9: the lib itself"
mkrepo
rm -f "$R/bin/base.sh"
printf 'x\n' > "$R/README"
pushmain
# Only the lib itself: the closure also brings bin/lib/std/, removed here.
scratch_install_closure bin/lib/gh-reason-diff.sh "$R" > /dev/null || bad "G9 cannot install bin/lib/gh-reason-diff.sh"
scratch_rm "$R/bin/lib/std"
commit g9
G9D=$(git -C "$R" diff --name-only origin/main HEAD)  # determinism: ok the scratch repo $R under $T, not this PR's branch
[ "$G9D" = bin/lib/gh-reason-diff.sh ] \
  && ok "G9 the branch adds bin/lib/gh-reason-diff.sh only" || bad "G9 diff=$G9D"
grd --base origin/main
[ "$RC" = 0 ] && [ -z "$OUT" ] && grep -q '0 unreasoned' <<<"$ERR" \
  && ok "G9 bin/lib/gh-reason-diff.sh added whole -> no site" || bad "G9 rc=$RC out=$OUT err=$ERR"

echo "gh-reason-diff.bh-10632: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
