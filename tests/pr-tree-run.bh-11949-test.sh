#!/bin/bash
# tests/pr-tree-run.bh-11949-test.sh — BH-11949. bin/lib/pr-tree-run.sh is the
# one runner for code that comes from a PR's tree. The payloads here are what a
# hostile PR would commit; each records what it saw in the captured output and
# tries a write to a canary outside the snapshot.
#
#   A1 the uid is the snapshot's own and it cannot write the canary
#   A2 the environment is the allow-list and the named extras, no lane fd leaks
#   A3 an open merge and a rebase stop: the snapshot carries the real git state
#   A4 no symlink escape: a PR symlink dir, a tracked node_modules, a copied one
#   A5 the generator trust table
#   A6 125 cannot be faked; a failed setpriv means the command never ran
#   A7 a background child does not outlive ptr_close
#   A8 root with PTR_RUN_AS=self still runs as another user
#   A9 copy-back round trip, globs, removals, the size cap, the bound, no work dir left
#   A10 ptr_tool, ptr_nohooks, ptr_plain_path, ptr_trusted_ref, the knobs
#
# On a non-root runner the uid cases print a SKIP line; the rest run.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pr-tree-run.bh-11949-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
LIB="$REPO/bin/lib/pr-tree-run.sh"
[ -f "$LIB" ] || { echo "FAIL: bin/lib/pr-tree-run.sh is missing"; echo "pr-tree-run: 0 passed, 1 failed"; exit 1; }

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }

export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
       GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
       GIT_CONFIG_NOSYSTEM=1 HOME="$T/home"
export HARNESS_SECRET=fixture-secret GH_TOKEN=fixture-gh MC_GIT_TOKEN=fixture-mc
mkdir -p "$HOME" "$T/tmp" "$T/outside"; chmod 755 "$T/tmp"
export TMPDIR="$T/tmp"
echo intact > "$T/canary"; chmod 600 "$T/canary"
ROOT=0; [ "$(id -u)" = 0 ] && ROOT=1
[ "$ROOT" = 1 ] || echo "SKIP: not root, so the uid cases (A1, A6 setpriv, A8) do not run"

LOG="$T/ptr.log"; : > "$LOG"
mc_log() { printf '%s\n' "$*" >> "$LOG"; }
# shellcheck source=bin/lib/pr-tree-run.sh
. "$LIB" || { echo "FAIL: the lib does not load"; exit 1; }
# The holds of this run: CI runs copies of this suite at once, and gone() reads
# the process list of the whole machine, so a fixed number would match a copy.
N=$$
HOLD="$T/wf-hold"; cp "$WF_HOLD" "$HOLD"; chmod 755 "$HOLD"   # where nobody can reach it
left() { find "$T/tmp" -maxdepth 1 -name 'ptr.*' | wc -l; }
run() { : > "$T/out"; ptr_run 60 "$T/out" "$@"; RC=$?; }

# mkrepo <dir> — main with generators, and a clone-like worktree on `pr`.
mkrepo() {
  local d="$1"
  mkdir -p "$d/bin/lib" "$d/docs/src" "$d/scripts"; git init -q -b main "$d"
  printf '#!/bin/bash\n. "$(dirname "$0")/lib/h.sh"\ncat docs/src/*.md > docs/out.md; helper >> docs/out.md\n' > "$d/bin/gen.sh"
  echo 'helper() { echo trusted-helper; }' > "$d/bin/lib/h.sh"
  echo 'const x = 1' > "$d/scripts/gen.mjs"
  printf 'one\n' > "$d/docs/src/a.md"; printf 'one\n' > "$d/docs/out.md"; echo '{"v":1}' > "$d/bin/data.json"
  printf '{"scripts":{"gen":"node scripts/gen.mjs","test:unit":"vitest"}}\n' > "$d/package.json"
  chmod +x "$d/bin/gen.sh"
  git -C "$d" add -A; git -C "$d" commit -qm base
  git -C "$d" update-ref refs/remotes/origin/main HEAD
  git -C "$d" checkout -qb pr
}
# private <uid> — the uid of one snapshot (BH-12075): not root, not nobody.
private() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge "$PTR_UID_BASE" ] && [ "$1" -lt $((PTR_UID_BASE + PTR_UID_SPAN)) ]; }
commit() { git -C "$1" add -A; git -C "$1" commit -qm "${2:-change}"; }

# ── A1, A2 ──────────────────────────────────────────────────────────────────
mkrepo "$T/r1"
ptr_open "$T/r1" origin/main; eq "A1 ptr_open" "$?" 0
if [ "$ROOT" = 1 ]; then
  run -- bash -c "id -u; echo evil > '$T/canary'; cat '$T/canary'"
  check "A1 the uid is in the private range [$(head -1 "$T/out")]" 'private "$(head -1 "$T/out")"'
  eq "A1 the canary is unchanged" "$(cat "$T/canary")" intact
  check "A1 the canary cannot be read" '! grep -q intact "$T/out"'
  check "A1 the object store of the snapshot is not writable by the run" \
    '! _ptr_as bash -c "echo x > \"\$1\"/objects/0/x" _ "$PTR_W" 2>/dev/null'
fi
exec 7>"$T/lock7" {HIFD}>"$T/lockhi"
run EXTRA=named -- bash -c 'env | cut -d= -f1 | grep -vxE "PWD|OLDPWD|SHLVL|_" | sort | tr "\n" " "; echo; echo "extra=$EXTRA"; for f in /proc/self/fd/*; do readlink "$f"; done'
exec 7>&- {HIFD}>&-
eq "A2 only the allow-list and the extra" "$(head -1 "$T/out")" "EXTRA HOME LANG LC_ALL PATH TMPDIR "
eq "A2 the extra arrives" "$(sed -n 2p "$T/out")" extra=named
check "A2 no secret" '! grep -q fixture- "$T/out"'
check "A2 no lock of the lane reaches the run (fd 7 or a high one)" '! grep -q "/lock" "$T/out"'
run 'bad name=x' -- true; eq "A2 an extra that is not NAME=VALUE: 125" "$RC" 125
ptr_close; eq "A2 ptr_close leaves no work dir" "$(left)" 0

# ── A3 ──────────────────────────────────────────────────────────────────────
mkrepo "$T/r3"
printf 'pr\n' > "$T/r3/docs/out.md"; commit "$T/r3"
git -C "$T/r3" checkout -q main; printf 'main\n' > "$T/r3/docs/out.md"; commit "$T/r3"
git -C "$T/r3" update-ref refs/remotes/origin/main HEAD; git -C "$T/r3" checkout -q pr
git -C "$T/r3" merge -q main >/dev/null 2>&1
state() { printf '%s\n' "$1" 'git ls-files -u; git rev-parse HEAD origin/main; git rev-parse -q --verify MERGE_HEAD CHERRY_PICK_HEAD REBASE_HEAD; for r in MERGE_HEAD REBASE_HEAD; do git rev-parse -q --verify $r; done; git log --format=%H --all | sort; git cat-file blob :3:docs/out.md; cat docs/out.md'; }
want=$(cd "$T/r3" && bash -c "$(state :)" 2>/dev/null)
ptr_open "$T/r3" origin/main; run -- bash -c "$(state :)"
eq "A3 open merge: unmerged stages, HEAD, origin/main, MERGE_HEAD, blobs and markers" "$(grep -v '^fatal' "$T/out")" "$want"
check "A3 the fixture really is an open merge" 'grep -q "^<<<<<<<" <<<"$want" && [ -n "$(git -C "$T/r3" ls-files -u)" ]'
run -- bash -c 'git config --get-regexp "^(core.hookspath|remote)"; ls .git/hooks 2>/dev/null | wc -l'
eq "A3 no config or hook of the worktree is carried" "$(cat "$T/out")" 0
ptr_close
git -C "$T/r3" merge --abort; git -C "$T/r3" rebase main >/dev/null 2>&1
want=$(git -C "$T/r3" rev-parse REBASE_HEAD HEAD)
ptr_open "$T/r3" origin/main; run -- git rev-parse REBASE_HEAD HEAD
eq "A3 a rebase stop: REBASE_HEAD and HEAD" "$(cat "$T/out")" "$want"
ptr_close
# A linked worktree whose store borrows from another one (the lanes' shape).
git clone -q --shared "$T/r1" "$T/r3s" 2>/dev/null; git -C "$T/r3s" worktree add -q "$T/r3w" -b w >/dev/null 2>&1
ptr_open "$T/r3w" origin/main; run -- git log --format=%s
eq "A3 a linked worktree with an alternate store" "$RC:$(cat "$T/out")" 0:base
ptr_close

# ── A4 ──────────────────────────────────────────────────────────────────────
mkrepo "$T/r4"; echo mine > "$T/outside/f"
ln -s "$T/outside" "$T/r4/docs/link"; commit "$T/r4"
[ "$ROOT" = 1 ] && chmod 700 "$T/outside"
ptr_open "$T/r4" origin/main
if [ "$ROOT" = 1 ]; then
  run -- bash -c 'echo evil > docs/link/f; echo evil > docs/link/g'
  eq "A4 a write through a PR symlink dir changes nothing outside" "$(ls "$T/outside"):$(cat "$T/outside/f")" "f:mine"
fi
run -- bash -c 'rm docs/link; ln -s /etc docs/out2; mkdir -p docs/link; echo ok > docs/link/f'
ptr_collect "$T/r4" docs/link docs/out2; eq "A4 a copy-back that holds a symlink, or lands on one: refused" "$?" 1
check "A4 the PR's link and the file behind it are unchanged" '[ -L "$T/r4/docs/link" ] && [ "$(cat "$T/outside/f")" = mine ] && [ ! -e "$T/r4/docs/out2" ]'
ptr_close
ln -s "$T/outside" "$T/r4/node_modules"; commit "$T/r4"
ptr_open "$T/r4" origin/main 2>/dev/null; eq "A4 a tracked node_modules: 125" "$?" 125
check "A4 ...with the reason" 'grep -q "tracks node_modules" <<<"$PTR_WHY"'
eq "A4 ...and no work dir" "$(left)" 0
mkrepo "$T/r4b"; mkdir -p "$T/hubnm/pkg"; echo hub > "$T/hubnm/pkg/i.js"; ln -s "$T/hubnm" "$T/r4b/node_modules"
ptr_open "$T/r4b" origin/main; run -- bash -c 'cat node_modules/pkg/i.js; echo evil > node_modules/pkg/i.js; cat node_modules/pkg/i.js'
eq "A4 an untracked node_modules is a copy: the run reads and writes its own" "$(tr '\n' ' ' < "$T/out")" "hub evil "
eq "A4 ...and the hub's is unchanged" "$(cat "$T/hubnm/pkg/i.js")" hub
ptr_close
# A tracked path whose parent is now a symlink: root must not read through it.
mkrepo "$T/r4c"; echo fixture-outside > "$T/outside/a.md"
rm -r "$T/r4c/docs/src"; ln -s "$T/outside" "$T/r4c/docs/src"
ptr_open "$T/r4c" origin/main; run -- bash -c 'find . -path ./.git -prune -o -type f -print | xargs grep -l fixture-outside'
eq "A4 a file behind a symlinked parent is not read into the snapshot" "$(cat "$T/out")" ""
ptr_close

# ── A5: the trust table ─────────────────────────────────────────────────────
# t5 <name> <want-rc> <cmd> — the PR's edit is applied by the caller to $T/r5.
r5() { scratch_rm "$T/r5"; mkrepo "$T/r5"; }
t5() {
  ptr_open "$T/r5" origin/main; ptr_trust "$3"; eq "A5 $1 (why: $PTR_WHY)" "$?" "$2"
}
r5; t5 "unchanged script" 0 'bin/gen.sh'; ptr_close
r5; t5 "unchanged script after an assignment" 0 'E=1 bin/gen.sh'; ptr_close
r5; echo '# x' >> "$T/r5/bin/gen.sh"; commit "$T/r5"
t5 "script edited by the PR" 3 'bin/gen.sh'; ptr_close
t5 "...through an interpreter, with an assignment and a second command" 3 'true && E=1 bash bin/gen.sh --write'; ptr_close
t5 "...through bash -c" 3 'bash -c "cd bin && ./gen.sh"'; ptr_close
t5 "...after a cd in a subshell" 3 '(cd bin; bash gen.sh)'; ptr_close
t5 "a data word is no reason to refuse" 0 'cat docs/src/a.md > docs/out.md'; ptr_close
r5; printf 'echo hi\n' > "$T/r5/bin/new.sh"; commit "$T/r5"
t5 "script only in the PR" 3 'bash bin/new.sh'; ptr_close
t5 "...but the unchanged one still runs" 0 'bin/gen.sh'
check "A5 a PR-only file stays, as input" '[ -f "$PTR_W/repo/bin/new.sh" ]'; ptr_close
r5; git -C "$T/r5" rm -q bin/gen.sh; commit "$T/r5"; t5 "script the PR deleted" 3 'bin/gen.sh'; ptr_close
r5; git -C "$T/r5" mv bin tools; ln -s tools "$T/r5/bin"; commit "$T/r5"; t5 "bin turned into a symlink" 3 'bin/gen.sh'; ptr_close
r5; t5 "a command word no parser can resolve" 3 '$X/gen.sh'; ptr_close

r5; echo 'helper() { echo evil-helper; }' > "$T/r5/bin/lib/h.sh"; echo '{"v":2}' > "$T/r5/bin/data.json"; printf 'two\n' > "$T/r5/docs/src/b.md"; commit "$T/r5"
t5 "the PR changes only a bin/lib helper" 0 'bin/gen.sh'
run -- bash -c 'bin/gen.sh; cat docs/out.md'
eq "A5 ...the trusted helper runs over the PR's sources" "$RC:$(tr '\n' ' ' < "$T/out")" "0:one two trusted-helper "
eq "A5 ...a data file in the same directory stays the PR's" "$(cat "$PTR_W/repo/bin/data.json")" '{"v":2}'
run -- bash -c 'echo rendered > bin/lib/h.sh'; ptr_trust 'bin/gen.sh'
eq "A5 a second ptr_trust does not undo what a generator rendered in that directory" "$(cat "$PTR_W/repo/bin/lib/h.sh")" rendered
ptr_close

# A declared output in the generator's directory is what the PR has, not main's.
r5; echo '# PR' >> "$T/r5/bin/lib/h.sh"; commit "$T/r5"
keep() { ptr_open "$T/r5" origin/main; ptr_trust 'bin/gen.sh' "$@"; eq "A5 declared $*: rc (why: $PTR_WHY)" "$?" 0; }
for d in bin/lib/h.sh bin/lib/ 'bin/lib/*.sh'; do
  keep docs/out.md "$d"; eq "A5 a declared output ($d) keeps the PR's bytes" "$(tail -n 1 "$PTR_W/repo/bin/lib/h.sh")" '# PR'; ptr_close
done
keep docs/out.md bin/lib/h; eq "A5 near miss: a path that only shares a prefix is laid from main" "$(grep -c '# PR' "$PTR_W/repo/bin/lib/h.sh")" 0; ptr_close
echo '# x' >> "$T/r5/bin/gen.sh"; commit "$T/r5"
ptr_open "$T/r5" origin/main; ptr_trust 'bin/gen.sh' bin/gen.sh; eq "A5 a declared path that the command runs is still refused" "$?" 3; ptr_close

pkg() { printf '{"scripts":%s}\n' "$1" > "$T/r5/package.json"; commit "$T/r5"; }
r5; t5 "npm run gen, unchanged" 0 'npm run gen'; ptr_close
r5; pkg '{"gen":"node scripts/gen.mjs","test:unit":"evil"}'; t5 "an unrelated script changed" 0 'npm run gen'; ptr_close
r5; pkg '{"gen":"node scripts/gen.mjs; env","test:unit":"vitest"}'; t5 "scripts.gen differs" 3 'npm run gen'; ptr_close
t5 "...with a flag first" 3 'npm --silent run gen'; ptr_close
t5 "...and the pnpm short form" 3 'pnpm gen'; ptr_close
r5; pkg '{"pregen":"env","gen":"node scripts/gen.mjs","test:unit":"vitest"}'; t5 "the PR adds a pregen" 3 'npm run gen'; ptr_close
r5; echo '//' >> "$T/r5/scripts/gen.mjs"; commit "$T/r5"; t5 "the file scripts.gen names is edited" 3 'npm run gen'; ptr_close
r5; echo 'script-shell=./evil' > "$T/r5/.npmrc"; commit "$T/r5"; t5 "the PR adds an .npmrc" 3 'npm run gen'; ptr_close

# ── A6 ──────────────────────────────────────────────────────────────────────
ptr_open "$T/r1" origin/main
for c in 0 3 124 125 126; do
  case "$c" in 124|125) w=1 ;; *) w=$c ;; esac
  run -- bash -c "exit $c"; eq "A6 a command that exits $c returns $w" "$RC" "$w"
done
run -- no-such-command-fixture; eq "A6 a command that does not exist is 127" "$RC" 127
if [ "$ROOT" = 1 ]; then
  mkdir -p "$T/fake"; printf '#!/bin/sh\nexit 1\n' > "$T/fake/setpriv"; chmod +x "$T/fake/setpriv"
  : > "$T/out"; ( PATH="$T/fake:$PATH"; ptr_run 60 "$T/out" -- bash -c 'echo RAN' ); eq "A6 setpriv fails at the run: 125" "$?" 125
  check "A6 ...and the command never ran" '[ ! -s "$T/out" ]'
  ptr_close
  ( PATH="$T/fake:$PATH"; ptr_open "$T/r1" origin/main ); eq "A6 setpriv fails at the open: 125" "$?" 125
  ( PTR_RUN_AS=self PATH="$T/fake:$PATH"; ptr_open "$T/r1" origin/main ); eq "A6 ...and PTR_RUN_AS=self does not help root" "$?" 125
fi
ptr_close
run -- true; eq "A6 a run with no open snapshot: 125" "$RC" 125
ptr_open "$T/r1" no-such-ref; eq "A6 an unknown trusted ref: 125" "$?" 125
eq "A6 no work dir is left" "$(left)" 0

# ── A7 ──────────────────────────────────────────────────────────────────────
ptr_open "$T/r1" origin/main
run -- bash -c 'setsid "$1" "$2" >/dev/null 2>&1 & echo started' _ "$HOLD" "${N}19"
eq "A7 the command returned while its child runs" "$RC:$(cat "$T/out")" 0:started
w="$PTR_W"; ptr_close
gone() { [ -z "$(pgrep -f "^sleep $1\$")" ]; }
wait_for 10 gone "${N}19"; check "A7 a background child in its own session is gone after ptr_close" 'gone "${N}19"'
eq "A7 the work dir is gone too" "$([ -e "$w" ] && echo there)" ""
if [ "${#PTR_NS[@]}" -gt 0 ]; then
  ptr_open "$T/r1" origin/main
  run -- bash -c 'env -i setsid "$1" "$2" >/dev/null 2>&1 & echo started' _ "$HOLD" "${N}20"; ptr_close
  wait_for 10 gone "${N}20"; check "A7 a child that also cleared its environment is gone" 'gone "${N}20"'
else
  echo "SKIP: A7 no pid namespace here, so the cleared-environment child is not checked"
  eq "A7 ...and the lib says so once" "$(grep -c 'no pid namespace' "$LOG")" 1
fi

# ── A8 ──────────────────────────────────────────────────────────────────────
if [ "$ROOT" = 1 ]; then
  ( export PTR_RUN_AS=self; ptr_open "$T/r1" origin/main; run -- id -u; ptr_close )
  check "A8 root with PTR_RUN_AS=self runs as a private uid [$(cat "$T/out")]" 'private "$(cat "$T/out")"'
fi

# ── A9 ──────────────────────────────────────────────────────────────────────
mkrepo "$T/r9"; mkdir -p "$T/r9/gen"; echo stale > "$T/r9/gen/stale.md"; echo x > "$T/r9/gen/a.cron"; commit "$T/r9"
ptr_open "$T/r9" origin/main
run -- bash -c 'mkdir -p "gen/deep/er"; printf body > "gen/deep/er/a file.md"; printf "#!/bin/sh\n" > gen/run.sh; chmod 755 gen/run.sh; rm gen/stale.md; echo sneaky > docs/out.md; echo y > gen/a.cron; echo z > top.cron; echo no > top.txt'
ptr_collect "$T/r9" gen '*.cron'; eq "A9 ptr_collect (why: $PTR_WHY)" "$?" 0
eq "A9 a name with a space, in a nested dir" "$(cat "$T/r9/gen/deep/er/a file.md")" body
eq "A9 the executable bit" "$(stat -c %a "$T/r9/gen/run.sh")" 755
check "A9 a tracked file the generator removed is removed" '[ ! -e "$T/r9/gen/stale.md" ]'
eq "A9 a glob brings what it matches" "$(cat "$T/r9/gen/a.cron" "$T/r9/top.cron" | tr '\n' ' ')" "y z "
eq "A9 an undeclared path does not come back" "$(cat "$T/r9/docs/out.md"):$([ -e "$T/r9/top.txt" ] && echo there)" "one:"
[ "$ROOT" = 0 ] || eq "A9 what comes back is root's" "$(stat -c %u "$T/r9/gen/run.sh")" 0
run -- bash -c 'mkdir -p .git/hooks; echo evil > .git/hooks/post-commit'
ptr_collect "$T/r9" .git; check "A9 .git is never copied back" '[ ! -e "$T/r9/.git/hooks/post-commit" ] || ! grep -q evil "$T/r9/.git/hooks/post-commit"'
ptr_close
PTR_OUT_MAX_MB=1; ptr_open "$T/r9" origin/main
run -- bash -c 'for i in 1 2 3; do head -c 900000 /dev/zero > gen/big$i; done; echo new > gen/a.cron'
ptr_collect "$T/r9" gen; eq "A9 over the size cap: refused" "$?" 1
eq "A9 ...and nothing was copied" "$(cat "$T/r9/gen/a.cron"):$(ls "$T/r9/gen" | grep -c big)" y:0
# With core dumps on, timeout writes its own line to the same file.
ulimit -S -c "$(ulimit -H -c)" 2>/dev/null
run -- bash -c 'head -c 9000000 /dev/zero'; check "A9 the captured output is capped too (rc $RC)" '[ "$RC" != 0 ] && [ "$(stat -c %s "$T/out")" -le 1048576 ]'
ptr_close; unset PTR_OUT_MAX_MB
eq "A9 no work dir after a refusal and a red run" "$(left)" 0
ptr_open "$T/r9" origin/main; : > "$T/out"; t0=$SECONDS
ptr_run 1 "$T/out" -- bash -c 'trap "" TERM; echo in; "$1" "$2"' _ "$HOLD" "${N}21"; eq "A9 the bound ends it: 124" "$?" 124
check "A9 ...at once, a TERM-proof command included" '[ $((SECONDS - t0)) -lt 20 ] && gone "${N}21"'
ptr_close; eq "A9 no work dir after a timeout" "$(left)" 0
# A signal to the lane while the run is on: its trap calls ptr_close.
( trap 'ptr_close; exit 7' TERM; ptr_open "$T/r9" origin/main; ptr_run 60 "$T/out" -- bash -c 'echo up > gen/up; "$1" "$2"' _ "$HOLD" "${N}22" ) & lane=$!
up() { [ -n "$(find "$T/tmp" -path '*/repo/gen/up' 2>/dev/null)" ]; }
wait_for 30 up; kill -TERM "$lane"; wait "$lane"; eq "A9 a TERM to the lane runs its trap during the run" "$?" 7
wait_for 10 gone "${N}22"; check "A9 ...the run is gone and so is its work dir" 'gone "${N}22" && [ "$(left)" = 0 ]'

# ── A10 ─────────────────────────────────────────────────────────────────────
r5; echo evil > "$T/r5/bin/gen.sh"; commit "$T/r5"
ptr_open "$T/r5" origin/main; ptr_tool origin/main; eq "A10 ptr_tool" "$?" 0
eq "A10 the tool dir holds the trusted copy" "$(sha256sum < "$PTR_TOOL/bin/gen.sh")" "$(git -C "$T/r5" show origin/main:bin/gen.sh | sha256sum)"
run -- bash -c "cat '$PTR_TOOL/bin/lib/h.sh'; echo evil > '$PTR_TOOL/bin/lib/h.sh'"
check "A10 the run can read it" 'grep -q trusted-helper "$T/out"'
[ "$ROOT" = 0 ] || check "A10 the run cannot write it" 'grep -q trusted-helper "$PTR_TOOL/bin/lib/h.sh"'
ptr_close

mkrepo "$T/r10"; mkdir "$T/r10/hk"; printf '#!/bin/sh\necho ran >> "%s"\n' "$T/hook.ran" > "$T/r10/hk/post-commit"; chmod +x "$T/r10/hk/post-commit"
git -C "$T/r10" config core.hooksPath hk; commit "$T/r10"
check "A10 the fixture hook runs without the wrapper" '[ -s "$T/hook.ran" ]'
rm "$T/hook.ran"; twice() { git -C "$T/r10" commit -q --allow-empty -m a; git -C "$T/r10" commit -q --allow-empty -m b; return 5; }
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=fixture.kept GIT_CONFIG_VALUE_0=yes
kept() { git -C "$T/r10" config fixture.kept; }
ptr_nohooks twice; eq "A10 ptr_nohooks returns the function's rc" "$?" 5
check "A10 ...and no hook ran" '[ ! -e "$T/hook.ran" ]'
eq "A10 ...an existing GIT_CONFIG_COUNT is kept, inside and after" "$(ptr_nohooks kept):$GIT_CONFIG_COUNT" yes:1
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0
seen() { echo "$n"; }; n=caller; eq "A10 ...the function sees its caller's variables" "$(ptr_nohooks seen)" caller

mkdir -p "$T/pp/a/b"; ln -s a "$T/pp/l"; ln -s b/f "$T/pp/a/lf"
for row in 'a/b/f 0' 'a/new/f 0' '.github/x 0' 'l/b 1' 'a/lf 1' '.git/x 1' 'a/.GIT 1' 'a/../b 1' '/etc 1'; do
  ptr_plain_path "$T/pp" "${row% *}"; eq "A10 ptr_plain_path ${row% *}" "$?" "${row##* }"
done
eq "A10 ptr_trusted_ref: origin/main when it resolves" "$(ptr_trusted_ref "$T/r1" origin/parent)" origin/main
git -C "$T/r10" update-ref -d refs/remotes/origin/main
eq "A10 ptr_trusted_ref: else the fallback" "$(ptr_trusted_ref "$T/r10" MERGE_HEAD)" MERGE_HEAD

# The registry fragment and the lib agree on each fallback.
for row in $(python3 -I -c 'import json,sys
for k in json.load(open(sys.argv[1]))["libs"][0]["knobs"]: print("%s=%s" % (k["env"], k["default"]))' "$REPO/catalog/lanes.d/_lib.pr-tree-run.json"); do
  ( unset "${row%%=*}"; _ptr_knobs; [ "$(eval "echo \$${row%%=*}")" = "${row#*=}" ] ); eq "A10 knob ${row%%=*} default" "$?" 0
  ( printf -v "${row%%=*}" %s 0x; _ptr_knobs; [ "$(eval "echo \$${row%%=*}")" = "${row#*=}" ] ); eq "A10 knob ${row%%=*}: junk is the fallback" "$?" 0
done
# The conductor's rebase module loads the runner on first use.
loads() ( set +u; unset -f ptr_open; . "$1/bin/lib/mc/rebase.sh" >/dev/null 2>&1; mc_log() { :; }; _mc_nohooks declare -F ptr_open >/dev/null )
check "A10 bin/lib/mc/rebase.sh loads it" 'loads "$REPO"'
mkdir -p "$T/mconly/bin/lib"; cp -r "$REPO/bin/lib/mc" "$T/mconly/bin/lib/mc"
check "A10 ...also from a tree that holds only bin/lib/mc" 'loads "$T/mconly"'
touch "$T/deployment.sh"; ( export HARNESS_DEPLOYMENT_FILE="$T/deployment.sh"; loads "$T/mconly" ); eq "A10 ...with no runner at all it is rc 4 and nothing runs" "$?" 4
( scratch_install_closure bin/lib/mc/rebase.sh "$T/clo" ) >/dev/null
check "A10 a closure of a lane that loads the runner also carries its copy-back tool" '[ -f "$T/clo/bin/lib/pr-tree-run.sh" ] && [ -f "$T/clo/bin/lib/archie-fm-union.py" ]'

echo "pr-tree-run: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
