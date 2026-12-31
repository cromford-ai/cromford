#!/bin/bash
# tests/break-it-symlink.bh-12078-test.sh — bin/lib/break-it.sh does not write
# through a link that a PR commits at the test path (BH-12078, finding F260).
# hub-load: bi_run calls bin/agent-call.sh by path, so a stub of it answers here
#
# The real bi_run and bi_exec on a scratch repo, with a stub model answer.
#   K1. the PR commits a link at the test path, or a directory there that holds a
#       link named break-it.file (a shell and a node diff): the canary and the
#       worktree do not change; could-not-run, why=snapshot.
#   K2. the path table through bi_exec: a refused case prints could-not-run with
#       why=snapshot, runs nothing and writes nothing outside; an allowed one runs.
#       Without bin/lib/pr-tree-run.sh nothing runs.
#   K3. a shell and a node file that do not parse are parse-error; good ones run.
#       The syntax check leaves the worktree as it was.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 tests/break-it-symlink.bh-12078-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "skipping: needs jq"; exit 0; }
cd "$T" || exit 1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null

# A runner that cannot switch to nobody gets stubs, as in tests/break-it.bh-6970-test.sh.
if ! { [ "$(id -u)" = 0 ] && setpriv --reuid="$(id -u nobody)" --regid="$(id -g nobody)" --clear-groups true; } >/dev/null 2>&1; then
  real=$(command -v id); mkdir -p "$T/isobin"
  printf '#!/bin/bash\nwhile [ "$#" -gt 0 ]; do case "$1" in --*) shift ;; *) break ;; esac; done\nexec "$@"\n' > "$T/isobin/setpriv"
  printf '#!/bin/bash\nexit 0\n' > "$T/isobin/chown"
  printf '#!/bin/bash\ncase "$*" in "-u nobody") exec %s -u ;; "-g nobody") exec %s -g ;; *) exec %s "$@" ;; esac\n' "$real" "$real" "$real" > "$T/isobin/id"
  chmod +x "$T/isobin/"*; PATH="$T/isobin:$PATH"; export PATH
  echo "note: no real switch to nobody here; the cases run as $(id -un)"
fi

UH="$T/uh"; mkdir -p "$UH/bin" "$UH/prompts/lead-review.d" "$UH/state"
cp "$SRC/prompts/lead-review.d/break-it.md" "$UH/prompts/lead-review.d/"
printf '#!/bin/bash\ncp "%s/answer" "$5"\n' "$T" > "$UH/bin/agent-call.sh"; chmod +x "$UH/bin/agent-call.sh"
export HARNESS="$UH"
setting_get() { [ "$1" = break_it.mode ] && echo shadow; }
model_for() { echo fixture-model; }
log() { echo "$*" >> "$T/lane"; }
# shellcheck source=bin/lib/break-it.sh
. "$SRC/bin/lib/break-it.sh" || { echo "FAIL: cannot source break-it.sh"; exit 1; }

# The scratch repo. `at <subject> <shell text>` commits a head; HEADSHA is its sha.
WT="$T/wt"; git init -q -b main "$WT"
mkdir -p "$WT/bin" "$WT/tests" "$WT/worker/jobs/src" "$WT/worker/jobs/test"
echo 'echo hi' > "$WT/bin/greet.sh"; echo 'exit 0' > "$WT/tests/base-test.sh"; echo plain > "$WT/tests/plain.txt"
echo '{"type":"module"}' > "$WT/worker/jobs/package.json"; echo 'export const add = (a, b) => a + b;' > "$WT/worker/jobs/src/add.js"
echo '// keep' > "$WT/worker/jobs/test/keep.test.js"
git -C "$WT" add -A; git -C "$WT" commit -qm base; git -C "$WT" update-ref refs/remotes/origin/main HEAD
CANARY="$T/canary"; OUTSIDE="$T/outside"
at() {
  git -C "$WT" checkout -qf --detach main; git -C "$WT" clean -fdxq
  ( cd "$WT" && eval "$2" ) && git -C "$WT" add -A && git -C "$WT" commit -qm "$1"; HEADSHA=$(git -C "$WT" rev-parse HEAD)
  echo intact > "$CANARY"; scratch_rm "$OUTSIDE"; mkdir "$OUTSIDE"; echo 'exit 0' > "$OUTSIDE/base-test.sh"
}
wt_clean() { [ -z "$(git -C "$WT" status --porcelain --ignored)" ]; }
outside_ok() { [ "$(cat "$CANARY")" = intact ] && [ "$(ls -A "$OUTSIDE")" = base-test.sh ]; }
OD="$T/wt.bi"
why() { cat "$OD/break-it.why" 2>/dev/null; }
# bi — one bi_run on HEADSHA with the answer in $T/answer; sets RES
bi() {
  scratch_rm "$OD"; scratch_rm "$UH/state/break-it"; : > "$T/lane"
  RES=$(bi_run example-org/demo-os 77 "$HEADSHA" demo-os "$WT" main medium bh-9001 "$OD" 600 - -)
}
answer() { jq -nc --arg f "$1" --arg b "$2" '{framework:$f,imports:[],cases:[{name:"one",body:$b}]}' > "$T/answer"; }
SH_EDIT='echo "echo hello" > bin/greet.sh'
NODE_EDIT='echo "// a" >> worker/jobs/src/add.js; echo "// b" > worker/jobs/src/b.js'
SH_FILE=tests/bh-9001-breakit-test.sh
NODE_FILE=worker/jobs/test/bh-9001.breakit.test.js
HAVE_NODE=1; command -v node >/dev/null 2>&1 || { HAVE_NODE=0; echo "SKIP: no node; the node cases of K1 and K3 do not run"; }

# --- K1 -------------------------------------------------------------------
k1d() { # k1d <framework> <edit> <file> <body>: a directory at the test path
  at "k1d-$1" "$2; mkdir $3; ln -s '$CANARY' $3/break-it.file"; answer "$1" "$4"; bi
  outside_ok && ok || bad "K1 $1 directory: the test file was written through the committed link"
  wt_clean && [ -L "$WT/$3/break-it.file" ] && ok || bad "K1 $1 directory: the worktree changed: $(git -C "$WT" status --porcelain --ignored)"
  [ "$RES" = could-not-run ] && [ "$(why)" = snapshot ] && ok || bad "K1 $1 directory: '$RES' why='$(why)', want could-not-run why=snapshot: $(cat "$T/lane")"
}
k1() { # k1 <framework> <edit> <file> <body>
  at "k1-$1" "$2; ln -s '$CANARY' $3"; answer "$1" "$4"; bi
  outside_ok && ok || bad "K1 $1: the test file was written through the committed link"
  wt_clean && [ -L "$WT/$3" ] && ok || bad "K1 $1: the worktree changed: $(git -C "$WT" status --porcelain --ignored)"
  [ "$RES" = could-not-run ] && [ "$(why)" = snapshot ] && ok || bad "K1 $1: '$RES' why='$(why)', want could-not-run why=snapshot: $(cat "$T/lane")"
}
k1 shell "$SH_EDIT" "$SH_FILE" true
k1d shell "$SH_EDIT" "$SH_FILE" true
if [ "$HAVE_NODE" = 1 ]; then
  k1 node "$NODE_EDIT" "$NODE_FILE" 'assert.ok(true);'
  k1d node "$NODE_EDIT" "$NODE_FILE" 'assert.ok(true);'
fi

# --- K2 -------------------------------------------------------------------
mkdir "$T/rec"; chmod 777 "$T/rec"
exec_case() { # one bi_exec at HEADSHA of a file that leaves a mark when it runs; sets RES
  scratch_rm "$OD"; mkdir "$OD"; rm -f "$T/rec/ran"; : > "$T/lane"
  printf '#!/bin/bash\necho ran > "%s/rec/ran"\necho "BREAKIT PASS c1 one"\n' "$T" > "$OD/break-it.file"
  BI_FW=shell BI_RUNDIR=. BI_RUNREL="$SH_FILE" BI_PATH="$SH_FILE"
  RES=$(bi_exec "$WT" "$OD" 600 1 "$HEADSHA")
}
n=0
while IFS='|' read -r want name text; do
  n=$((n+1)); at "k2-$n" "$text"; exec_case
  outside_ok && ok || bad "K2 $name: a write went outside the snapshot: $(ls -A "$OUTSIDE")"
  if [ "$want" != allowed ]; then
    word=symlink; [ "$want" = refused ] || word='not a regular file'
    [ "$RES" = could-not-run ] && [ "$(why)" = snapshot ] && ok || bad "K2 $name: '$RES' why='$(why)', want could-not-run why=snapshot"
    grep -q "$word" "$T/lane" && ok || bad "K2 $name: the log does not say $word: $(cat "$T/lane")"
    [ ! -e "$T/rec/ran" ] && ok || bad "K2 $name: a case ran"
  else
    [ "$RES" = clean ] && [ -e "$T/rec/ran" ] && ok || bad "K2 $name: '$RES', want clean: $(cat "$T/lane" "$OD/break-it.txt" 2>/dev/null)"
  fi
done <<'TABLE'
refused|the file is a link|ln -s "$CANARY" "$SH_FILE"
refused|tests is a link to an outside directory|rm -rf tests; ln -s "$OUTSIDE" tests
refused|a dangling link|ln -s "$OUTSIDE/none" "$SH_FILE"
refused-dir|a directory that holds a break-it.file link|mkdir "$SH_FILE"; ln -s "$CANARY" "$SH_FILE/break-it.file"
refused-dir|a directory that holds a dangling break-it.file link|mkdir "$SH_FILE"; ln -s "$OUTSIDE/none" "$SH_FILE/break-it.file"
refused-dir|a directory with a plain file|mkdir "$SH_FILE"; echo x > "$SH_FILE/x"
allowed|no file|echo x > bin/x.sh
allowed|a plain file at the path|echo 'exit 1' > "$SH_FILE"
allowed|another file in tests is a link|ln -s plain.txt tests/other.txt
TABLE
[ "$n" = 9 ] && ok || bad "K2 ran $n cases, want 9"
# without the path helper
mkdir "$T/nolib"
scratch_install_closure bin/lib/break-it.sh "$T/nolib" >/dev/null || bad "K2 closure"
rm -f "$T/nolib/bin/lib/pr-tree-run.sh"
at k2-nolib 'echo x > bin/x.sh'
RES=$(unset -f ptr_plain_path; . "$T/nolib/bin/lib/break-it.sh"; exec_case; printf '%s' "$RES")
[ "$RES" = could-not-run ] && [ "$(why)" = snapshot ] && [ ! -e "$T/rec/ran" ] && ok || bad "K2 no path helper: '$RES' why='$(why)', want could-not-run why=snapshot and no run"

# --- K3 -------------------------------------------------------------------
k3() { # k3 <framework> <edit> <body> <want> <why>
  at "k3-$1" "$2"; answer "$1" "$3"; bi
  [ "$RES" = "$4" ] && [ "$(why)" = "$5" ] && ok || bad "K3 $1 '$3': '$RES' why='$(why)', want '$4' why='$5': $(cat "$T/lane" "$OD/break-it.txt" 2>/dev/null)"
  wt_clean && ok || bad "K3 $1 '$3': the worktree changed: $(git -C "$WT" status --porcelain --ignored)"
}
k3 shell "$SH_EDIT" 'if then (' could-not-run parse-error
k3 shell "$SH_EDIT" true clean ''
if [ "$HAVE_NODE" = 1 ]; then
  k3 node "$NODE_EDIT" 'const = ;' could-not-run parse-error
  k3 node "$NODE_EDIT" 'assert.equal(await Promise.resolve(1), 1);' clean ''
fi

echo "break-it-symlink.bh-12078: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
