#!/bin/bash
# tests/unpriv-run.bh-11957-test.sh — BH-11957: the one unprivileged runner for
# PR code, bin/lib/unpriv-run.sh.
#
#   V  the UPR_ENV table: what may reach PR code and what may not
#   R  what a command sees: uid, environment names, a root-only file, /proc,
#      stdin, inherited fds, no new privileges
#   L  nothing outlives the command; the time limit; `0` = no `timeout` in the
#      process tree; TERM ends the run; the command's own 125 is 1
#   N  rc 125 and the command did not run: uid 0, no such user, no setpriv, no
#      namespace, a refused name, bad arguments, `self` outside the sandbox
#   S  the snapshot: two commits, no remote, no hard link, the same ids twice,
#      the dirty tree without its git-ignored files
#   D  node_modules: read-only, with writable .prisma and client copies that
#      never reach the install; a nested workspace; a moved mount point
#   H  one hand-over: a hard link planted by a first run keeps its owner, and the
#      tree is refused (the rest: tests/check-preview-isolation.bh-11957-test.sh)
#   P  the progress file is read live
#   F  inside the egress fence: a direct connect fails, the forwarder works
#
# As root with namespaces the cases run in the REAL mode (user nobody). Without
# root they run as the caller in a user namespace, and the cases that need a
# second user are skipped with a reason. UPR_NS_REQUIRED=1 turns a skip red.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/unpriv-run.bh-11957-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
LIB="$DIR/bin/lib/unpriv-run.sh"
PASS=0; FAIL=0; SKIP=0
ok()   { PASS=$((PASS+1)); }
bad()  { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
skip() { if [ "${UPR_NS_REQUIRED:-}" = 1 ]; then bad "$1 (UPR_NS_REQUIRED=1)"; else SKIP=$((SKIP+1)); echo "SKIP: $1"; fi; }
fin()  { echo "unpriv-run.bh-11957: $PASS passed, $FAIL failed, $SKIP skipped"; [ "$FAIL" = 0 ]; exit; }
eq()   { if [ "$1" = "$2" ]; then ok; else bad "$3: got '$1', want '$2'"; fi; }
[ -r "$LIB" ] && ok || { bad "bin/lib/unpriv-run.sh does not exist"; fin; }

# The real mode: scratch.sh's test mode is off in this suite.
unset UPR_USER UPR_SANDBOX UPR_SELF_ENV
export TMPDIR="$T/tmp"; mkdir -p "$TMPDIR" "$T/fakebin"
printf '#!/bin/bash\necho "$*" >> "%s/curl-called"; exit 1\n' "$T" > "$T/fakebin/curl"; chmod +x "$T/fakebin/curl"
export PATH="$T/fakebin:$PATH"
. "$LIB" || { bad "the lib does not source"; fin; }

# ── V: the environment table ─────────────────────────────────────────────────
LO=127.0.0.1   # the URLs below are data; nothing connects to them
for w in CI=1 LANG=C HOME=/x GH_TOKEN= npm_config_cache=/x \
         DATABASE_URL=postgresql://harness@$LO:54321/postgres DATABASE_URL=postgresql://u:p@localhost/db \
         'DIRECT_URL=postgresql://u@[::1]:5432/db' DATABASE_URL=file:./dev.db DATABASE_URL=; do
  upr_env_ok "$w" 2>/dev/null && ok || bad "V: $w must pass"
done
for w in GH_TOKEN=tok-fixture-1 api_key=fixture HARNESS_SECRET=fixture PGPASSWORD=fixture MY_KEYRING=fixture \
         DATABASE_URL=postgresql://u:p@db.example.com/x DIRECT_URL=postgresql://u@db.example.com:5432/x \
         DATABASE_URL=postgresql://u:127.0.0.1@db.example.com/x "DATABASE_URL=postgresql://u@$LO:5432@db.example.com/x" DATABASE_URL=postgresql://127.0.0.1@db.example.com/x \
         'DATABASE_URL=postgresql://127.0.0.1#@db.example.com/x' 'DATABASE_URL=postgresql://127.0.0.1?@db.example.com/x' DATABASE_URL=postgresql://u@db.example.com:5432@127.0.0.1/x \
         'DATABASE_URL=postgresql://u@127.0.0.1/x?host=db.example.com' DATABASE_URL=postgresql://127.0.0.1,db.example.com/x \
         DATABASE_URL=postgresql://127.0.0.1.example.com/x TEST_DATABASE_URL=postgresql://u@db.example.com/x \
         DATABASE_URL=db.example.com 'BAD-NAME=1' '1X=1' NOVALUE; do
  upr_env_ok "$w" 2>/dev/null; eq "$?" 125 "V: $w is refused"
done

# ── the mode this box gives ──────────────────────────────────────────────────
MODE=none
if upr_check 2>/dev/null; then MODE=real
else
  export UPR_USER=self UPR_SANDBOX=1
  upr_check 2>/dev/null && [ "${#_UPR_NS[@]}" -gt 0 ] && MODE=self
fi
echo "mode: $MODE (uid $(id -u))"
real() { [ "$MODE" = real ] && return 0; skip "$1: needs root and a second user on $(hostname)"; return 1; }

# ── N: not isolated is 125, and nothing runs ─────────────────────────────────
mkdir -p "$T/n/w"
n_case() { # <label> <reason> <cmd...>: 125, the reason on stderr, nothing ran
  local l="$1" why="$2" rc; shift 2; rm -f "$T/n/w/ran"
  "$@" > "$T/n.out" 2>&1; rc=$?
  eq "$rc" 125 "N $l: rc"
  grep -qF -- "$why" "$T/n.out" && ok || bad "N $l: the reason '$why' is missing: $(cat "$T/n.out")"
  [ ! -e "$T/n/w/ran" ] && ok || bad "N $l: the command ran"
}
sub() { ( for kv in "${@:2:$1}"; do export "${kv?}"; done; shift "$(($1 + 1))"; upr_run "$T/n" "$T/n/w" 5 "$@" ); }
if [ "$(id -u)" = 0 ]; then
  n_case root "is uid 0" sub 1 UPR_USER=root touch ran
  n_case nouser "there is no user" sub 1 UPR_USER=no-such-user-bh11957 touch ran
  mkdir -p "$T/nosp"; for b in bash id tr mktemp mkdir stat chown touch unshare; do ln -sf "$(command -v "$b")" "$T/nosp/$b"; done
  n_case nosetpriv "setpriv is not installed" sub 2 UPR_USER=nobody "PATH=$T/nosp" touch ran
  mkdir -p "$T/nons"; printf '#!/bin/bash\nexit 1\n' > "$T/nons/unshare"; chmod +x "$T/nons/unshare"
  n_case nons "cannot start a PID namespace" sub 2 UPR_USER=nobody "PATH=$T/nons:$PATH" touch ran
else
  n_case notroot "not root" sub 1 UPR_USER=nobody touch ran
fi
n_case selfonly "for the test sandbox only" sub 2 UPR_USER=self UPR_SANDBOX= touch ran
( unset UPR_USER; . "$LIB"; upr_check; echo "${_UPR_UID:-none}" ) > "$T/def.out" 2>&1
if [ "$(id -u)" = 0 ]; then eq "$(tail -n 1 "$T/def.out")" "$(id -u nobody)" "N default: the user is nobody"; fi

if [ "$MODE" = none ]; then skip "R, L, S-run, D, H, P, F: no namespace on $(hostname)"; fin; fi
secret_env() { UPR_ENV=(GH_TOKEN=tok-fixture-2); upr_run "$T/n" "$T/n/w" 5 touch ran; }
n_case secretenv "secret-shaped" secret_env; UPR_ENV=()
n_case nodir "bad arguments" upr_run "$T/n" "$T/no-such-dir" 5 touch ran
n_case badtime "bad arguments" upr_run "$T/n" "$T/n/w" 5s touch ran

# ── R: what the command sees ─────────────────────────────────────────────────
R="$T/r"; mkdir -p "$R/w"
echo "secret-fixture-file" > "$T/planted.env"; chmod 600 "$T/planted.env"
export PLANTED_SECRET=fixture-env-value HARNESS=/fixture/harness
UPR_ENV=(CI=1 EXTRA=two\ words)
tail -f /dev/null & HOSTPID=$!
exec 8> "$T/lockfile"
cat > "$T/probe.sh" <<'P'
id -u
env | cut -d= -f1 | sort | tr '\n' ' '; echo
cat "$1" 2>/dev/null || echo unreadable
[ -e "/proc/$2/cmdline" ] && tr '\0' ' ' < "/proc/$2/cmdline" | grep -q 'tail -f' && echo sees-host || echo own-proc
readlink /proc/self/fd/0
[ -e /proc/self/fd/8 ] && echo fd8-open || echo fd8-closed
grep NoNewPrivs /proc/self/status | tr -d '[:space:]'; echo
echo "$EXTRA"
echo "$HOME"
P
upr_run "$R" "$R/w" 20 bash "$T/probe.sh" "$T/planted.env" "$HOSTPID" > "$T/r.out" 2> "$T/r.err"; eq "$?" 0 "R: rc ($(cat "$T/r.err"))"
exec 8>&-; kill "$HOSTPID" 2>/dev/null; wait "$HOSTPID" 2>/dev/null
line() { sed -n "$1p" "$T/r.out"; }
eq "$(line 2)" "CI EXTRA HOME LANG PATH PWD SHLVL TMPDIR _ " "R: the environment names"
eq "$(line 4)" own-proc "R: /proc is its own"
eq "$(line 5)" /dev/null "R: stdin"
eq "$(line 6)" fd8-closed "R: an inherited fd"
eq "$(line 8)" "two words" "R: a UPR_ENV value"
eq "$(line 9)" "$R/.upr-home" "R: HOME"
if real "R: uid and the root-only file"; then
  eq "$(line 1)" "$(id -u nobody)" "R: uid"
  eq "$(line 3)" unreadable "R: a mode 600 file of root"
  eq "$(line 7)" NoNewPrivs:1 "R: no new privileges"
fi
UPR_ENV=()

# ── L: life and time ─────────────────────────────────────────────────────────
NAME="upr11957-${SCRATCH##*.}"
alive() { pgrep -f "^$NAME" >/dev/null; }
upr_run "$R" "$R/w" 20 bash -c "setsid bash -c 'exec -a $NAME-a tail -f /dev/null' >/dev/null 2>&1 & ( nohup bash -c 'exec -a $NAME-b tail -f /dev/null' >/dev/null 2>&1 & ); sleep 0.5; pgrep -fc '^$NAME'" > "$T/l1.out" 2>&1  # soak-ok: the two children need a moment to exec under their new names
eq "$(tail -n 1 "$T/l1.out")" 2 "L1: the probe sees both detached children while the command runs"
alive && bad "L1: a detached child outlived the command" || ok
SECONDS=0; upr_run "$R" "$R/w" 1 tail -f /dev/null 2>/dev/null; eq "$?" 124 "L2: the time limit"
[ "$SECONDS" -lt 15 ] && ok || bad "L2: the time limit took ${SECONDS}s"
comms='for p in /proc/[0-9]*; do cat "$p/comm" 2>/dev/null; done; :'
upr_run "$R" "$R/w" 0 bash -c "$comms" > "$T/l3.out" 2>&1; eq "$?" 0 "L3: rc"
grep -qx timeout "$T/l3.out" && bad "L3: 0 must mean no timeout in the process tree: $(tr '\n' ' ' < "$T/l3.out")" || ok
upr_run "$R" "$R/w" 9 bash -c "$comms" > "$T/l3b.out" 2>&1
grep -qx timeout "$T/l3b.out" && ok || bad "L3: control: with a limit the probe must see timeout: $(tr '\n' ' ' < "$T/l3b.out")"
for c in 0 1 7 125:1; do upr_run "$R" "$R/w" 9 bash -c "exit ${c%:*}" 2>/dev/null; eq "$?" "${c#*:}" "L4: a command's rc ${c%:*}"; done
# 126 where PATH holds a dir that only root can search.
upr_run "$R" "$R/w" 9 no-such-command-bh11957 >/dev/null 2>&1; rc=$?; [ "$rc" = 126 ] || eq "$rc" 127 "L4: a missing command"
upr_prep "$R" "$R/w" 0 bash -c "exec -a $NAME-t tail -f /dev/null" && { ( upr_go ) & }; LP=$!
wait_for 10 alive && ok || bad "L5: the command did not start"
SECONDS=0; kill -TERM "$LP"; gone() { ! alive; }
wait_for 9 gone && ok || bad "L5: TERM to the run left the command alive"
wait "$LP" 2>/dev/null; upr_rc $? 2>/dev/null; [ $? != 0 ] && ok || bad "L5: a run ended by TERM read as a pass"
pkill -KILL -f "^$NAME" 2>/dev/null

# ── S: the snapshot ──────────────────────────────────────────────────────────
G="$T/src"; git init -q -b main "$G"
g() { git -C "$G" -c user.email=t@example.invalid -c user.name=t -c commit.gpgsign=false "$@"; }
echo one > "$G/a.txt"; echo gone > "$G/old.txt"; printf 'node_modules\n.env\ngen/\n' > "$G/.gitignore"
g add -A; g commit -qm base; B=$(g rev-parse HEAD)
echo two > "$G/a.txt"; rm "$G/old.txt"; g add -A; g commit -qm "TEST-CHANGE: a fixture message"; H=$(g rev-parse HEAD)
g remote add origin https://user:tok-fixture-3@example.invalid/x.git
upr_open "$G" "" "$B" rel; eq "$?" 0 "S: upr_open"
tr1="$UPR_TREE"; id1=$(git -C "$tr1" -c safe.directory='*' rev-parse HEAD HEAD~1)
eq "$(git -C "$tr1" -c safe.directory='*' for-each-ref --format='%(refname)' | tr '\n' ' ')" \
   "refs/heads/$(git -C "$tr1" symbolic-ref --short HEAD) refs/remotes/origin/main refs/remotes/origin/rel " "S: the refs"
eq "$(git -C "$tr1" rev-parse origin/main)" "$(git -C "$tr1" rev-parse HEAD~1)" "S: origin/main is the base commit"
eq "$(git -C "$tr1" diff --name-status origin/main HEAD | tr '\t\n' '  ')" "M a.txt D old.txt " "S: the diff"
grep -q 'TEST-CHANGE: a fixture message' <<<"$(git -C "$tr1" log -1 --format=%B)" && ok || bad "S: the head commit must keep the branch's messages"
grep -rq 'tok-fixture-3' "$tr1/.git" && bad "S: the remote's config is in the snapshot" || ok
eq "$(find "$tr1" -type f -links +1 | wc -l | tr -d ' ')" 0 "S: hard-linked files"
upr_close; [ ! -e "$tr1" ] && ok || bad "S: upr_close left $tr1"
upr_open "$G" "$H" "$B" rel; eq "$(git -C "$UPR_TREE" rev-parse HEAD HEAD~1)" "$id1" "S: the same input gives the same ids"; upr_close
echo dirty > "$G/a.txt"; echo new > "$G/new.txt"; echo "K=fixture" > "$G/.env"; mkdir -p "$G/node_modules/dep"; echo 1 > "$G/node_modules/dep/i.js"
st=$(g status --porcelain)
upr_open "$G"; eq "$?" 0 "S: a dirty tree opens"
eq "$(cat "$UPR_TREE/a.txt" "$UPR_TREE/new.txt" 2>/dev/null | tr '\n' ' ')" "dirty new " "S: the working tree's own edits are in"
[ ! -e "$UPR_TREE/.env" ] && ok || bad "S: a git-ignored .env is in the snapshot"
eq "$(g status --porcelain)" "$st" "S: the source tree did not change"
upr_close
upr_open "$T/fakebin" 2> "$T/s.err"; eq "$?" 125 "S: a dir that is no git work tree"
g checkout -q -- a.txt; rm "$G/new.txt"

# ── D: node_modules ──────────────────────────────────────────────────────────
NM="$G/node_modules"
mkdir -p "$NM/.prisma/client" "$NM/@prisma/client" "$G/packages/p/node_modules/nested" "$NM/.pnpm/@prisma+client@1/node_modules/.prisma/client" "$T/outside/node_modules"
echo shared > "$NM/.prisma/client/index.js"; echo shared > "$NM/@prisma/client/index.js"; echo n > "$G/packages/p/node_modules/nested/i.js"
echo shared > "$NM/.pnpm/@prisma+client@1/node_modules/.prisma/client/index.js"
echo p > "$G/packages/p/p.txt"; g add -A; g commit -qm ws
# packages/q is a real workspace in the checkout, and a link out of the tree in the PR.
ln -s "$T/outside" "$G/packages/q"; g add -A; g commit -qm link; rm "$G/packages/q"; mkdir -p "$G/packages/q/node_modules/x"
scratch_rm "$T/outside/node_modules"
chmod -R a+rwX "$NM" "$G/packages/p/node_modules"   # so only the mount can make it read-only
upr_open "$G" HEAD; eq "$?" 0 "D: upr_open"
[ ! -e "$T/outside/node_modules" ] && ok || bad "D: a committed link made root create a dir outside the snapshot"
cat > "$T/nm.sh" <<'P'
cat node_modules/dep/i.js packages/p/node_modules/nested/i.js | tr '\n' ' '
echo x > node_modules/dep/i.js && echo WROTE; echo x > node_modules/new.js && echo WROTE; echo x > packages/p/node_modules/new.js && echo WROTE
for f in .prisma/client @prisma/client .pnpm/@prisma+client@1/node_modules/.prisma/client; do
  cat "node_modules/$f/index.js"; echo mine > "node_modules/$f/index.js" && cat "node_modules/$f/index.js"; done | tr '\n' ' '
mkdir -p node_modules/.vite/vitest && echo r > node_modules/.vite/vitest/results.json && echo cache-ok
# Vite 6 writes an ESM config to .vite-temp before it loads it; tsc -b keeps its build info in .tmp.
mkdir -p node_modules/.vite-temp node_modules/.tmp && echo t > node_modules/.vite-temp/vitest.config.ts.timestamp-1.mjs && echo t > node_modules/.tmp/tsconfig.app.tsbuildinfo && echo temp-ok
P
upr_cmd 20 bash "$T/nm.sh" > "$T/d.out" 2> "$T/d.err"; eq "$?" 0 "D: rc ($(tail -n 2 "$T/d.err"))"
eq "$(tr '\n' ' ' < "$T/d.out")" "1 n shared mine shared mine shared mine cache-ok temp-ok " "D: read-only install, writable client copies"
upr_cmd 20 cat node_modules/.prisma/client/index.js > "$T/d2.out" 2>&1; eq "$(cat "$T/d2.out")" mine "D: a later command in the snapshot sees the generated client"
eq "$(cat "$NM/dep/i.js" "$NM/.prisma/client/index.js" "$NM/@prisma/client/index.js" "$NM/.pnpm/@prisma+client@1/node_modules/.prisma/client/index.js" | sort -u | tr '\n' ' ')" "1 shared " "D: the shared install"
eq "$(find "$NM" -name new.js -o -name results.json -o -name "*.timestamp-1.mjs" -o -name "*.tsbuildinfo" | wc -l | tr -d ' ')" 0 "D: files written into the shared install"
# A moved mount point: the first command swaps the packages/p dir for a link to
# a dir that has a node_modules too, so a mount there would succeed.
mkdir -p "$T/elsewhere/node_modules"
upr_cmd 20 bash -c 'mv packages/p packages/p2 && ln -s "$1" packages/p' _ "$T/elsewhere" >/dev/null 2>&1
[ -L "$UPR_TREE/packages/p" ] && ok || bad "D: setup: the first command could not move packages/p"
upr_cmd 20 touch ran-after-move > "$T/d3.out" 2>&1; eq "$?" 125 "D: a moved mount point is not isolated"
[ ! -e "$UPR_TREE/ran-after-move" ] && ok || bad "D: the command ran on a moved mount point"
upr_close
# UPR_DEPS names the node_modules that the pool rebase wants, and no other.
UPR_DEPS=(node_modules); upr_open "$G" HEAD; eq "$?" 0 "D: upr_open with UPR_DEPS"
upr_cmd 20 bash -c 'cat node_modules/dep/i.js; [ -e packages/p/node_modules ] && echo other || echo only' > "$T/d4.out" 2>&1
eq "$(tr '\n' ' ' < "$T/d4.out")" "1 only " "D: UPR_DEPS leaves the other node_modules out"
upr_close; UPR_DEPS=()

# ── H: one hand-over ─────────────────────────────────────────────────────────
if real "H: the owner of a planted hard link"; then
  mkdir -p "$T/hh/w"; echo root-file > "$T/root-owned"
  upr_run "$T/hh" "$T/hh/w" 9 true 2>/dev/null; eq "$?" 0 "H: the first run"
  eq "$(stat -c %U "$T/hh/w")" nobody "H: the root is handed over"
  chmod 777 "$T/hh/w"; ln "$T/root-owned" "$T/hh/w/planted"   # what a PR does where protected_hardlinks is off
  upr_run "$T/hh" "$T/hh/w" 9 touch ran 2>/dev/null; eq "$?" 125 "H: the second run"
  [ ! -e "$T/hh/w/ran" ] && ok || bad "H: the command ran in a refused tree"
  eq "$(stat -c %U "$T/root-owned")" root "H: a planted hard link keeps its owner"
fi

# ── P: the progress file ─────────────────────────────────────────────────────
mkdir -p "$T/priv"; chmod 700 "$T/priv"; : > "$T/priv/side"
upr_open "$G" HEAD
( export HARNESS_SUITE_PROGRESS_FILE="$T/priv/side"; upr_cmd 20 bash -c 'echo "done a" >> "$HARNESS_SUITE_PROGRESS_FILE"; until [ -e go ]; do sleep 0.1; done; echo "done b" >> "$HARNESS_SUITE_PROGRESS_FILE"' ) > "$T/p.out" 2>&1 & LP=$!  # soak-ok: the step of a wait that ends on the event or on the time limit around it
one() { [ "$(cat "$T/priv/side")" = "done a" ]; }
wait_for 10 one && ok || bad "P: the line is not readable while the command runs: '$(cat "$T/priv/side")' $(cat "$T/p.out")"
chmod 777 "$UPR_TREE"; touch "$UPR_TREE/go"; wait "$LP"; eq "$?" 0 "P: rc"
eq "$(tr '\n' ' ' < "$T/priv/side")" "done a done b " "P: the lines"

# ── F: inside the egress fence ───────────────────────────────────────────────
. "$DIR/bin/lib/egress.sh"
if ! eg_mechanism && [ "$_UPR_MAP" = 1 ] && [ -z "${UPR_T_NESTED:-}" ]; then
  # Root inside a fence (an agent session): the whole suite again in a mapped user
  # namespace, where root has the direct `unshare --pid` and can start a fence.
  UPR_T_NESTED=1 UPR_NS_REQUIRED=1 bash -c "$_UPR_P0" upr-sup 1 unshare --user --keep-caps -- bash -c "$_UPR_PM" upr-map \
    bash "$DIR/tests/unpriv-run.bh-11957-test.sh" > "$T/nested.out" 2>&1 </dev/null; rc=$?
  sed 's/^/  nested: /' "$T/nested.out"; eq "$rc" 0 "F: the suite in the mapped namespace"
elif ! eg_mechanism; then skip "F: this box cannot fence ($EG_REASON)"; else
  cat > "$T/srv.py" <<'P'
import socket, sys, threading
def serve(s, word):
    while True:
        c, _ = s.accept(); c.sendall(word); c.close()
t = socket.socket(); t.bind(("127.0.0.1", 0)); t.listen(8)
u = socket.socket(socket.AF_UNIX); u.bind(sys.argv[1]); u.listen(8)
threading.Thread(target=serve, args=(u, b"unix-ok"), daemon=True).start()
open(sys.argv[2], "w").write(str(t.getsockname()[1]))
serve(t, b"tcp-ok")
P
  cat > "$T/cli.py" <<'P'
import socket, sys
for p in sys.argv[1:]:
    try:
        s = socket.create_connection(("127.0.0.1", int(p)), 3); print(s.recv(16).decode() or "closed")
    except OSError: print("refused")
P
  python3 "$T/srv.py" "$T/u.sock" "$T/port" >/dev/null 2>&1 & SP=$!
  wait_file "$T/port" 10; TP=$(cat "$T/port")
  upr_cmd 20 python3 "$T/cli.py" "$TP" > "$T/f0.out" 2>&1; eq "$(cat "$T/f0.out")" tcp-ok "F: control: with no fence the direct connect works"
  mkdir -p "$T/fh/state" "$T/fh/builds/b1"; HARNESS="$T/fh"
  jq -nc '{values:{"egress.stage.execute.hosts":"registry.npmjs.org"}}' > "$T/fh/state/settings-cache.json"
  _lg_settings_refresh() { :; }; _lg_settings_file() { echo "$T/fh/state/settings-cache.json"; }
  eg_begin execute "$T/fh/builds/b1/suite.txt" suite
  [ "${#EG_WRAP[@]}" -gt 0 ] && ok || bad "F: the fence did not start: $(cat "$T/fh/builds/b1/egress-state.txt")"
  UPR_WRAP=("${EG_WRAP[@]}"); UPR_FWD="54399 $T/u.sock"
  upr_cmd 20 bash -c 'python3 "$1" "$2" 54399; echo "${HTTPS_PROXY:-no-proxy}"; id -u' _ "$T/cli.py" "$TP" > "$T/f1.out" 2>&1; eq "$?" 0 "F: rc"
  eq "$(sed -n 1,3p "$T/f1.out" | tr '\n' ' ')" "refused unix-ok http://127.0.0.1:3128 " "F: direct connect, forwarder, proxy env"  # soak-ok: the fence's own proxy port, in a network namespace of its own
  [ "$MODE" != real ] || eq "$(sed -n 4p "$T/f1.out")" "$(id -u nobody)" "F: uid"
  UPR_WRAP=(); UPR_FWD=""; eg_end
  grep -q 'state=enforced' "$T/fh/builds/b1/egress-state.txt" && ok || bad "F: the evidence line: $(cat "$T/fh/builds/b1/egress-state.txt")"
  kill "$SP" 2>/dev/null; wait "$SP" 2>/dev/null
fi
u="$UPR_U"; upr_close; [ ! -e "$u" ] && ok || bad "upr_close left $u"
[ ! -e "$T/curl-called" ] && ok || bad "a curl call was made: $(cat "$T/curl-called")"
eq "$(find "$TMPDIR" -mindepth 1 -maxdepth 1 ! -name "bhe.*" | wc -l | tr -d " ")" 0 "temp files left: $(ls "$TMPDIR")"
fin
