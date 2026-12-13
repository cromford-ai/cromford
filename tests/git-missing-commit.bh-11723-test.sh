#!/bin/bash
# tests/git-missing-commit.bh-11723-test.sh — BH-11723: the hub copy of a repo
# (a blob:none partial clone) lost an ancestor commit that its commit-graph
# still names, and every history walk failed with
#   error: commit <sha> exists in commit-graph but not in the object database
# bin/lib/git-missing-commit.sh reads that line (gmc_sha) and fetches the one
# commit back (gmc_fetch); bin/git-copy-check.sh reports each copy.
#
#   G1-G11  gmc_sha: the decision rule, 5 lines that match, 6 near misses
#   F1  a partial clone with one ancestor commit removed: merge-base fails,
#       gmc_fetch rc 0, then merge-base answers the expected sha
#   F2  the server lacks the commit: rc 1, a reason line, no token-shaped text
#   F3  after F1, `git commit-graph verify` passes
#   F4  a full (not partial) clone: rc 1 "not a partial clone", no fetch
#   C1  git-copy-check over one healthy and one broken copy: walk=ok and
#       walk=missing <sha12>, rc 1
#   C2  a .git/gc.log line is printed in gclog=
#   C3  risk=y only for partial + git<2.48 + a gc.log that names a commit
#   C4  --repair on a file:// origin: one `repaired` line, the copy walks ok
#   C5  --repair on a github.com origin: the credential comes from mc_git_auth
#       (the lib is a stub here that points the url at a file:// server)
#   M1  mutation: gmc_fetch with the fetch removed leaves F1 red
# Real git over file:// only. No network, no vendor.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/git-missing-commit.bh-11723-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -f "$DIR/bin/lib/git-missing-commit.sh" ] || { echo "FAIL: bin/lib/git-missing-commit.sh does not exist"; exit 1; }
# shellcheck source=bin/lib/git-missing-commit.sh
. "$DIR/bin/lib/git-missing-commit.sh" || { echo "FAIL: cannot source bin/lib/git-missing-commit.sh"; exit 1; }

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0
# The hub runs git 2.43, where a commit the commit-graph names but the object
# database lacks fails every walk. git 2.44+ turned that check off by default
# (GIT_COMMIT_GRAPH_PARANOIA=0) and walks the graph alone, so the fixture's
# removed commit would not break merge-base on a newer git (the CI runner).
# Pin the 2.43 behaviour so the fixture reproduces the hub on every git version.
export GIT_COMMIT_GRAPH_PARANOIA=1
S40=e72124a2e397fc71eb6091a0717c1baca652eb93

# ── G: the decision rule ──
g() { # g <case> <want sha or -> <text>
  local got rc=0
  got=$(gmc_sha "$3") || rc=$?
  if [ "$2" = - ]; then
    [ "$rc" = 1 ] && [ -z "$got" ] && ok || bad "$1 want no match, got rc $rc '$got'"
  else
    [ "$rc" = 0 ] && [ "$got" = "$2" ] && ok || bad "$1 want $2, got rc $rc '$got'"
  fi
}
g G1 "$S40" "error: commit $S40 exists in commit-graph but not in the object database"
g G2 "$S40" "fatal: Could not read $S40"
g G3 "$S40" "warning: lazy fetching disabled; some objects may not be available
error: commit $S40 exists in commit-graph but not in the object database
fatal: Failed to traverse parents of commit 63d7be759bd53d7be9d710153e215a11f8d76bc4"
g G4 "$S40" "error: could not read $S40"
g G5 - "fatal: Not a valid object name main"
g G6 - "fatal: Could not read from remote repository."
g G7 - "fatal: could not read Password for 'https://x-access-token@github.com': terminal prompts disabled"
g G8 - "fatal: Could not read e72124a2e397"
g G9 - "error: unable to read $S40"
g G10 - ""
g G11 "$S40" "schema-restamp: no merge-base of 0569212377d0 and bb8f458bf8f8: commit $S40 is missing from the object database"

# fx <dir> — <dir>/srv.git (filters allowed), <dir>/cl: a blob:none clone with
#   its commit-graph written, every pack unpacked to loose objects, and the
#   loose object of the merge-base of main and pr deleted. Sets VICT, MB (that
#   merge-base). It is the merge-base, not an older ancestor, because git 2.55 (the CI runner)
#   stops the merge-base walk at the first base it finds (commit-reach.c,
#   paint_down_to_common) and never reads that base's parents.
fx() {
  local X="$1" i p
  git init -q -b main "$X/w"
  for i in 1 2 3 4; do echo "$i" > "$X/w/f$i"; git -C "$X/w" add -A; git -C "$X/w" commit -qm "c$i"; done
  git -C "$X/w" checkout -qb pr HEAD~1; echo p > "$X/w/p"; git -C "$X/w" add -A; git -C "$X/w" commit -qm pr
  git -C "$X/w" checkout -q main; echo 5 > "$X/w/f5"; git -C "$X/w" add -A; git -C "$X/w" commit -qm c5
  MB=$(git -C "$X/w" merge-base main pr)
  git clone -q --bare "$X/w" "$X/srv.git"
  git -C "$X/srv.git" config uploadpack.allowFilter true; git -C "$X/srv.git" config uploadpack.allowAnySHA1InWant true
  git clone -q --filter=blob:none "file://$X/srv.git" "$X/cl"
  git -C "$X/cl" fetch -q origin pr:refs/remotes/origin/pr
  git -C "$X/cl" commit-graph write --reachable
  VICT=$MB
  mkdir -p "$X/packs"; mv "$X/cl/.git/objects/pack/"* "$X/packs/"
  for p in "$X/packs/"*.pack; do git -C "$X/cl" unpack-objects -q < "$p"; done
  rm -f "$X/cl/.git/objects/${VICT:0:2}/${VICT:2}"
}
present() { GIT_NO_LAZY_FETCH=1 git -C "$1" -c core.commitGraph=false cat-file -e "$2^{commit}" 2>/dev/null; }

# ── F1 / F3: one fetch restores the commit ──
F="$T/f1"; mkdir -p "$F"; fx "$F"
err=$(git -C "$F/cl" merge-base origin/main origin/pr 2>&1 >/dev/null) && bad "F1 the fixture merge-base must fail" || ok
[ "$(gmc_sha "$err")" = "$VICT" ] && ok || bad "F1 the fixture error must name $VICT: $err"
rc=0; why=$(gmc_fetch "$F/cl" "$VICT" 30) || rc=$?
[ "$rc" = 0 ] && ok || bad "F1 gmc_fetch rc $rc: $why"
present "$F/cl" "$VICT" && ok || bad "F1 the commit is not local after gmc_fetch"
[ "$(git -C "$F/cl" merge-base origin/main origin/pr 2>&1)" = "$MB" ] && ok || bad "F1 merge-base after the fetch: $(git -C "$F/cl" merge-base origin/main origin/pr 2>&1)"
git -C "$F/cl" commit-graph verify >/dev/null 2>&1 && ok || bad "F3 commit-graph verify failed after the repair"

# ── F2: the server lacks the commit ──
F="$T/f2"; mkdir -p "$F"; fx "$F"
git init -q --bare -b main "$F/empty.git"; git -C "$F/empty.git" config uploadpack.allowFilter true
git -C "$F/empty.git" config uploadpack.allowAnySHA1InWant true
git -C "$F/cl" remote set-url origin "file://x-access-token:ghs_fixturetokenabcdefghijklmnopqrstuvw@localhost$F/empty.git"
rc=0; why=$(gmc_fetch "$F/cl" "$VICT" 30) || rc=$?
[ "$rc" = 1 ] && ok || bad "F2 want rc 1, got $rc"
[ -n "$why" ] && [ "$(printf '%s\n' "$why" | grep -c .)" = 1 ] && ok || bad "F2 want one reason line, got '$why'"
grep -q 'ghs_fixture' <<<"$why" && bad "F2 the reason carries a token: $why" || ok
present "$F/cl" "$VICT" && bad "F2 the commit cannot be local" || ok

# ── F4: a full clone is refused, no fetch ──
F="$T/f4"; mkdir -p "$F"; git init -q -b main "$F/w"; echo 1 > "$F/w/a"; git -C "$F/w" add -A; git -C "$F/w" commit -qm a
git clone -q "$F/w" "$F/full"
rc=0; why=$(GIT_TRACE="$F/trace" gmc_fetch "$F/full" "$S40" 30) || rc=$?
[ "$rc" = 1 ] && grep -q 'not a partial clone' <<<"$why" && ok || bad "F4 want rc 1 'not a partial clone', got $rc '$why'"
grep -q 'cat-file' "$F/trace" 2>/dev/null && bad "F4 a full clone must run no fetch" || ok

# ── C1-C3: the copy check ──
R="$T/repos"; mkdir -p "$R"
F="$T/c"; mkdir -p "$F"; fx "$F"
git clone -q --filter=blob:none "file://$F/srv.git" "$R/good"
mv "$F/cl" "$R/broken"
printf 'error: Could not read %s\nfatal: Failed to traverse parents of commit %s\n' "$VICT" "$MB" > "$R/broken/.git/gc.log"
mkdir -p "$R/notarepo"
rc=0; out=$(GIT_COPY_CHECK_GIT_VERSION=2.43.0 "$DIR/bin/git-copy-check.sh" --repos "$R" 2>&1) || rc=$?
[ "$rc" = 1 ] && ok || bad "C1 want rc 1 with a broken copy, got $rc: $out"
[ "$(grep -c . <<<"$out")" = 2 ] && ok || bad "C1 want two lines (one per copy), got: $out"
grep -q "^good partial=y git=2.43.0 walk=ok risk=n gclog=none$" <<<"$out" && ok || bad "C1 the healthy line: $out"
grep -q "^broken partial=y git=2.43.0 walk=missing ${VICT:0:12} risk=y gclog=error: Could not read $VICT$" <<<"$out" && ok || bad "C1/C2/C3 the broken line: $out"
out=$(GIT_COPY_CHECK_GIT_VERSION=2.48.1 "$DIR/bin/git-copy-check.sh" --repos "$R" 2>&1)
grep -q "^broken .* risk=n " <<<"$out" && ok || bad "C3 git 2.48 is not a risk: $out"
mv "$R/broken/.git/gc.log" "$T/gc.log.keep"
out=$(GIT_COPY_CHECK_GIT_VERSION=2.43.0 "$DIR/bin/git-copy-check.sh" --repos "$R" 2>&1)
grep -q "^broken .* risk=n gclog=none$" <<<"$out" && ok || bad "C3 no gc.log is not a risk: $out"
mv "$T/gc.log.keep" "$R/broken/.git/gc.log"
present "$R/broken" "$VICT" && bad "C1 the read-only check must not fetch the commit" || ok
rc=0; "$DIR/bin/git-copy-check.sh" --bogus >/dev/null 2>&1 || rc=$?
[ "$rc" = 2 ] && ok || bad "C1 an unknown flag is rc 2, got $rc"

# ── C4: --repair on a file:// origin ──
rc=0; out=$(GIT_COPY_CHECK_GIT_VERSION=2.43.0 "$DIR/bin/git-copy-check.sh" --repos "$R" --repair 2>&1) || rc=$?
grep -q "^broken repaired commit=${VICT:0:12}" <<<"$out" && ok || bad "C4 want one repaired line: $out"
present "$R/broken" "$VICT" && ok || bad "C4 the commit is not local after --repair"
out=$(GIT_COPY_CHECK_GIT_VERSION=2.48.1 "$DIR/bin/git-copy-check.sh" --repos "$R" 2>&1)
grep -q "^broken partial=y git=2.48.1 walk=ok " <<<"$out" && ok || bad "C4 the copy must walk ok after the repair: $out"

# ── C5: --repair on a github.com origin takes the conductor credential ──
R5="$T/repos5"; mkdir -p "$R5"; F="$T/c5"; mkdir -p "$F"; fx "$F"; mv "$F/cl" "$R5/proj"
git -C "$R5/proj" remote set-url origin https://x-access-token@github.com/o/r.git
cat > "$T/mclib.sh" <<EOF
mc_git_auth() { echo "auth \$1" >> "$T/auth.calls"; export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=url.file://$F/srv.git.insteadOf GIT_CONFIG_VALUE_0=https://x-access-token@github.com/o/r.git; }
mc_git_auth_clear() { echo clear >> "$T/auth.calls"; unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0; }
mc_git_locked() { shift; echo locked >> "$T/auth.calls"; "\$@"; }
EOF
out=$(GIT_COPY_CHECK_MC_LIB="$T/mclib.sh" "$DIR/bin/git-copy-check.sh" --repos "$R5" --repair 2>&1)
grep -q "^proj repaired commit=${VICT:0:12}" <<<"$out" && ok || bad "C5 want a repaired line: $out"
[ "$(cat "$T/auth.calls" 2>/dev/null | tr '\n' ' ')" = "auth o/r locked clear " ] && ok || bad "C5 want auth o/r, locked, clear: $(cat "$T/auth.calls" 2>/dev/null)"

# ── M1: without the fetch, F1 goes red ──
(
  eval "$(declare -f gmc_fetch | sed 's/cat-file -t/rev-parse -q --verify/')"
  F="$T/m1"; mkdir -p "$F"; fx "$F"
  gmc_fetch "$F/cl" "$VICT" 30 >/dev/null 2>&1 && echo "m1=rc0" || echo "m1=rc1"
  present "$F/cl" "$VICT" && echo present || echo absent
) > "$T/m1.out" 2>&1
grep -qx 'm1=rc1' "$T/m1.out" && grep -qx absent "$T/m1.out" && ok || bad "M1 with the lazy fetch removed F1 must go red: $(cat "$T/m1.out")"

echo "git-missing-commit: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
