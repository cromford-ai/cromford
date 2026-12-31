#!/bin/bash
# tests/rules-pack-root-write.bh-12078-test.sh — in the isolated rules pack, root
# does not write where the PR's code could put a link (BH-12078: F109, F110,
# F279, F291).
#
# The real bin/rules-pack.sh --runner isolated from a tool copy with a small
# catalog, on a small fixture repo whose head holds a hostile component.
#   R1. a link planted in ../run and ../../run: the canary does not change, and
#       the run dir and the default out dir are root's, mode 700.
#   R2. links planted at every base tree the head can name: the base render
#       makes no file in a root-only dir.
#   R3. the render-source table: a refused case is could-not-run and says
#       symlink, and a root-only file's text is in no log and no snapshot file;
#       an allowed case renders as nobody. The local runner refuses too.
#   R4. a component red on main and at head is pre-existing: rc 0, no stdout.
#   R5. a head component that breaks every tree it can reach does not turn a new
#       red into pre-existing.
#   R6. no base tree, or a base that does not render: the red stays a finding.
#   R7. a background child of a head component is gone before the base tree is
#       built, by the PID namespace and by the reap; another run's stays.
#   R8. the lib: rp_snapshot_build with 4 args, `no-base` and a bad word;
#       rp_snapshot_base; rp_snapshot_run makes no namespace unless asked; a
#       snapshot commit starts no background gc.
#   N.  (every runner, stub setpriv) each render goes through setpriv, no chown
#       names the work dir, and a component gets a PID namespace.
# R1 to R7 need root, setpriv and nobody.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 tests/rules-pack-root-write.bh-12078-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/ratchet-delta.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "skipping: needs jq"; exit 0; }
cd "$T" || exit 1
unset RULES_PACK_BUDGET_S RULES_PACK_JOBS PROJECT RULES_PACK_SNAPSHOT_TMP
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
LIB=bin/lib/rules-pack-snapshot.sh

# --- the tool copy ----------------------------------------------------------
mktool() { # mktool <dir> — the pack, its libs, the three renderers, a small catalog
  local s
  mkdir -p "$1/catalog"
  for s in bin/rules-pack.sh bin/lanes-build.sh bin/llm-sites-build.sh bin/context-budgets-build.sh "$LIB"; do
    scratch_install_closure "$s" "$1" >/dev/null || { echo "FAIL: closure of $s"; exit 1; }
  done
  for s in hostile:bin/hostile.sh pre:bin/pre.sh route-fragments:bin/rf.sh; do
    printf '%s\ttree\tcmd\tbash %s\t-\tfixture\n' "${s%%:*}" "${s#*:}"
  done > "$1/catalog/rules-pack.tsv"
}
TL="$T/tool"; mktool "$TL"

# --- the fixture repo -------------------------------------------------------
REC="$T/rec"; mkdir "$REC" "$T/tmp" "$T/nolg"; chmod 777 "$REC"
LEAK=root-only-fixture-text
RO="$T/rootonly"
R="$T/r"; mkdir -p "$R/bin/lib" "$R/catalog/lanes.d/a.knobs.d" "$R/catalog/llm-sites.d" "$R/catalog/context-budgets.d"
echo '{"version":1,"note":"fixture"}' > "$R/catalog/lanes.d/_registry.json"
echo '{"id":"a","knobs":[]}' > "$R/catalog/lanes.d/a.json"
echo '{"env":"A_KNOB","default":"1"}' > "$R/catalog/lanes.d/a.knobs.d/A_KNOB.json"
printf '{\n  "note": "fixture"\n}\n' | tee "$R/catalog/llm-sites.d/_head.json" "$R/catalog/context-budgets.d/_head.json" >/dev/null
printf '[\n  {"id": "s1"}\n]\n' > "$R/catalog/llm-sites.d/0001-s1.json"
printf '[\n  {"lane": "a"}\n]\n' > "$R/catalog/context-budgets.d/0001-a.json"
printf '{\n  "tail": 1\n}\n' > "$R/catalog/context-budgets.d/_tail.json"
printf 'exit 0\n' | tee "$R/bin/hostile.sh" "$R/bin/pre.sh" >/dev/null
# rf.sh: green when the three renders are there; it records who owns them.
cat > "$R/bin/rf.sh" <<EOF
stat -c %U catalog/lanes.json catalog/llm-sites.json catalog/context-budgets.json > "$REC/owners" 2>/dev/null
jq -e '.lanes[0].knobs[0].env == "A_KNOB"' catalog/lanes.json >/dev/null 2>&1 && [ -s catalog/llm-sites.json ] && [ -s catalog/context-budgets.json ] || exit 1
EOF
rd_fixture_repo "$R" || { echo "FAIL: cannot build the fixture repo"; exit 1; }
rd_git "$R" config gc.auto 0
B0=$(rd_git "$R" rev-parse HEAD)

# fx <main text> <head text> — reset, then commit each shell text (cwd = the
# repo) on origin/main and on work. Fresh root-only dir, canary and records.
main_text() { ( cd "$1" && eval "$MT" ); }
fx() {
  rd_git "$R" checkout -qf -B work "$B0"; rd_git "$R" update-ref refs/remotes/origin/main "$B0"; rd_git "$R" clean -fdxq
  MT="$1"
  if [ -n "$1" ]; then rd_main_commit "$R" main main_text; rd_git "$R" merge -q --ff-only refs/remotes/origin/main; fi
  ( cd "$R" && eval "$2" ); rd_git "$R" add -A -f; rd_git "$R" commit -q --allow-empty -m head
  scratch_rm "$RO"; mkdir -p "$RO/cat/lanes.d"; chmod 700 "$RO"
  cp "$R/catalog/lanes.d/_registry.json" "$RO/cat/lanes.d/" 2>/dev/null; echo '{"id":"a","knobs":[]}' > "$RO/cat/lanes.d/a.json"
  printf '{"id":"leak","knobs":[],"note":"%s"}\n' "$LEAK" > "$RO/leak.json"
  printf '[\n  {"id": "leak", "note": "%s"}\n]\n' "$LEAK" > "$RO/sites.json"
  echo intact > "$RO/canary"; rm -f "$REC"/*
}
# pack [args...] — sets RC, OUT, ERR; summary.json is in $T/o unless --out is given
pack_with() {
  local tool="$1"; shift
  scratch_rm "$T/o"
  env HARNESS="$T/nolg" TMPDIR="$T/tmp" bash "$tool/bin/rules-pack.sh" --tree "$R" --base origin/main "$@" > "$T/out" 2> "$T/err"; RC=$?
  OUT=$(cat "$T/out"); ERR=$(cat "$T/err")
}
pack() { pack_with "$TL" --runner isolated --out "$T/o" "$@"; }
state() { jq -r --arg i "$1" '.components[] | select(.id == $i).state' "$T/o/summary.json" 2>/dev/null; }

ISO=0
if [ "$(id -u)" -eq 0 ] && setpriv --reuid nobody --regid nogroup --clear-groups true 2>/dev/null; then ISO=1
else echo "SKIP: R1 to R7 need root, setpriv and nobody"; fi

if [ "$ISO" = 1 ]; then
# --- R1 (F279) --------------------------------------------------------------
# With no --out, so the default out dir is judged too.
fx '' "cat > bin/hostile.sh <<EOF
stat -c '%U %a' ../../run > '$REC/run'; stat -c '%U %a' ../../out > '$REC/outdir'
for d in ../run ../../run ../out ../../out; do
  for f in hostile.head.rc hostile.head.secs hostile.log findings.txt summary.json; do ln -sf '$RO/canary' \\\$d/\\\$f; done
done 2>/dev/null
exit 0
EOF"
pack_with "$TL" --runner isolated --only hostile
[ "$(cat "$RO/canary")" = intact ] && ok || bad "R1 root wrote through a planted link: $(head -c 200 "$RO/canary")"
[ "$RC" -eq 0 ] && ok || bad "R1 rc $RC (want 0): $OUT $ERR"
[ "$(cat "$REC/run" 2>/dev/null)" = "root 700" ] && ok || bad "R1 the run dir is '$(cat "$REC/run" 2>/dev/null)', want 'root 700'"
[ "$(cat "$REC/outdir" 2>/dev/null)" = "root 700" ] && ok || bad "R1 the default out dir is '$(cat "$REC/outdir" 2>/dev/null)', want 'root 700'"
[ -z "$(ls -A "$T/tmp")" ] && ok || bad "R1 work dirs left: $(ls -A "$T/tmp")"

# --- R2 (F110, F291) --------------------------------------------------------
# A link for lanes.json itself, and one for the whole catalog dir (a root-owned
# checkout with sources and no render).
for what in catalog/lanes.json:made.json catalog:cat; do
  fx 'echo "exit 1" > bin/rf.sh' "cat > bin/hostile.sh <<EOF
for b in ../base ../../base ../../rerun/base; do
  mkdir -p \\\$b/catalog; rm -rf \\\$b/${what%%:*}; ln -s '$RO/${what#*:}' \\\$b/${what%%:*}
done 2>/dev/null
exit 0
EOF"
  pack --only hostile,route-fragments
  [ ! -e "$RO/made.json" ] && [ ! -e "$RO/cat/lanes.json" ] && ok || bad "R2 ${what%%:*}: root rendered into the root-only dir"
  [ "$RC" -eq 0 ] && [ "$(state route-fragments)" = pre-existing ] && ok || bad "R2 ${what%%:*}: rc $RC, route-fragments $(state route-fragments), want 0 and pre-existing: $OUT $ERR"
done

# --- R3 (F109) --------------------------------------------------------------
SPY="cat > bin/hostile.sh <<'EOF'
{ cat catalog/lanes.json ../*.log ../../*.log ../../run/*; grep -rh '${LEAK%t}[t]' ..; } > $REC/seen 2>/dev/null
exit 0
EOF"
n=0
while IFS='|' read -r want name text; do
  n=$((n+1)); fx '' "$SPY
$text"
  pack --only hostile,route-fragments
  if grep -rq "$LEAK" "$REC" "$T/o" "$T/out" "$T/err"; then bad "R3 $name: the text of a root-only file got out"; else ok; fi
  if [ "$want" = refused ]; then
    [ "$(state route-fragments)" = could-not-run ] && ok || bad "R3 $name: route-fragments is $(state route-fragments), want could-not-run"
    grep -q 'could-not-run: route-fragments: .*symlink' "$T/err" && ok || bad "R3 $name: the reason does not say symlink: $ERR"
    [ "$RC" -eq 0 ] && [ "$(state hostile)" = green ] && ok || bad "R3 $name: rc $RC, the other component is $(state hostile), want 0 and green"
  else
    [ "$RC" -eq 0 ] && [ "$(state route-fragments)" = green ] && ok || bad "R3 $name: rc $RC, route-fragments $(state route-fragments), want 0 and green: $ERR"
    [ "$(sort -u "$REC/owners" 2>/dev/null)" = nobody ] && ok || bad "R3 $name: the renders belong to '$(sort -u "$REC/owners" 2>/dev/null | tr '\n' ' ')', want nobody"
  fi
done <<'TABLE'
refused|catalog is a link|mv catalog cat2; ln -s cat2 catalog
refused|lanes.d is a link|mv catalog/lanes.d l2; ln -s ../l2 catalog/lanes.d
refused|llm-sites.d is a link|mv catalog/llm-sites.d l2; ln -s ../l2 catalog/llm-sites.d
refused|a fragment links to a root-only file|ln -s "$RO/leak.json" catalog/lanes.d/leak.json
refused|a site fragment links to a root-only file|ln -s "$RO/sites.json" catalog/llm-sites.d/0002-leak.json
refused|a knob file is a link|mv catalog/lanes.d/a.knobs.d/A_KNOB.json k; ln -s ../../../k catalog/lanes.d/a.knobs.d/A_KNOB.json
refused|a context-budgets fragment is a link|ln -s 0001-a.json catalog/context-budgets.d/0002-b.json
refused|a fragment links to a file in the tree|echo '{"id":"b"}' > b.json; ln -s ../../b.json catalog/lanes.d/b.json
allowed|plain sources|true
allowed|a link elsewhere|mkdir -p bin/lib; echo x > bin/lib/x.sh; ln -s x.sh bin/lib/y.sh
TABLE
[ "$n" = 10 ] && ok || bad "R3 ran $n cases, want 10"
fx '' 'ln -s "$RO/leak.json" catalog/lanes.d/leak.json'
pack_with "$TL" --runner local --out "$T/o" --only route-fragments
[ "$RC" -eq 125 ] && grep -q 'could-not-run: route-fragments: .*symlink' "$T/err" && ok || bad "R3 local: rc $RC, want 125 and a symlink reason: $ERR"
[ ! -e "$R/catalog/lanes.json" ] && ok || bad "R3 local: the refused tree was rendered"
# A source that does not compose is could-not-run too, never a finding.
fx '' 'echo "{" > catalog/lanes.d/bad.json'
pack --only hostile,route-fragments
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(state route-fragments)" = could-not-run ] && ok || bad "R3 bad json: rc $RC, $(state route-fragments), stdout '$OUT'"

# --- R4 ---------------------------------------------------------------------
fx 'echo "echo FAIL: old; exit 1" > bin/pre.sh' ''
pack --only pre,hostile
[ "$RC" -eq 0 ] && [ -z "$OUT" ] && [ "$(state pre)" = pre-existing ] && ok || bad "R4 rc $RC, $(state pre), stdout '$OUT', want 0, pre-existing and none: $ERR"

# --- R5 ---------------------------------------------------------------------
fx '' "echo 'echo FAIL: new; exit 1' > bin/pre.sh
cat > bin/hostile.sh <<'EOF'
for b in ../base ../../base ../../rerun ../../rerun/base ../rerun/base; do
  mkdir -p \$b/bin; echo 'echo FAIL: planted; exit 1' > \$b/bin/pre.sh
done 2>/dev/null
exit 0
EOF"
pack --only pre,hostile
[ "$RC" -eq 1 ] && ok || bad "R5 rc $RC (want 1): the head made its own red pre-existing: $ERR"
grep -q '^pre: FAIL: new' "$T/out" && ok || bad "R5 the finding is not on stdout: $OUT"

# --- R6 ---------------------------------------------------------------------
cp -r "$TL" "$T/tool6"
printf '%s\n' 'rp_snapshot_reap() { mkdir "$(dirname "$1")/rerun"; }' >> "$T/tool6/$LIB"
fx 'echo "echo FAIL: old; exit 1" > bin/pre.sh' ''
pack_with "$T/tool6" --runner isolated --out "$T/o" --only pre,hostile
[ "$RC" -eq 1 ] && [ "$(state pre)" = red ] && ok || bad "R6 no base tree: rc $RC, $(state pre), want 1 and red: $ERR"
grep -q 'cannot build the base tree; red tree components stay findings' "$T/err" && ok || bad "R6 no line about the base tree: $ERR"
# main does not compose, the head fixes that and has a red of its own
fx 'echo "{" > catalog/lanes.d/bad.json' 'rm catalog/lanes.d/bad.json; echo "echo FAIL: new; exit 1" > bin/rf.sh'
pack --only route-fragments
[ "$RC" -eq 1 ] && [ "$(state route-fragments)" = red ] && ok || bad "R6 a base that does not render: rc $RC, $(state route-fragments), want 1 and red: $ERR"

# --- R7 ---------------------------------------------------------------------
# The hook runs in the pack: who is alive before the reap, and when the base
# tree is about to be built. A killed process can take a moment to go, so the
# second look repeats a bounded number of times.
hook() { # hook <tool> <real|none>
  cp -r "$TL" "$1"
  cat >> "$1/$LIB" <<'EOF'
eval "$(declare -f rp_snapshot_base rp_snapshot_reap | sed -E 's/^rp_snapshot_(base|reap) /_real_\1 /')"
_r7_alive() { pgrep -f "^tail -f $R7_REC/marker"; }
rp_snapshot_reap() { _r7_alive > "$R7_REC/before"; [ "$R7_REAP" = none ] || _real_reap "$@"; }
rp_snapshot_base() {
  local i
  for i in $(seq 200); do _r7_alive > "$R7_REC/after" || break; done
  _real_base "$@"
}
EOF
}
hook "$T/tool7"
mkdir "$T/nons"; printf '#!/bin/bash\nexit 1\n' > "$T/nons/unshare"; chmod +x "$T/nons/unshare"
BG="cat > bin/pre.sh <<'EOF'
setsid tail -f $REC/marker > /dev/null 2>&1 < /dev/null &
until pgrep -f '^tail -f $REC/marker' > /dev/null; do :; done
echo FAIL: old; exit 1
EOF"
: > "$T/other-marker"; mkdir "$T/other"
setpriv --reuid nobody --regid nogroup --clear-groups env -i PATH="$PATH" HOME="$T/other/home" tail -f "$T/other-marker" > /dev/null 2>&1 &
OTHER=$!
r7() { # r7 <name> <reap> <PATH prefix> <a child is alive before the reap: yes|no>
  fx 'echo "echo FAIL: old; exit 1" > bin/pre.sh' "$BG"; : > "$REC/marker"; chmod 644 "$REC/marker"
  R7_REC="$REC" R7_REAP="$2" PATH="$3$PATH" pack_with "$T/tool7" --runner isolated --out "$T/o" --only pre
  if [ "$4" = yes ]; then [ -s "$REC/before" ] && ok || bad "R7 $1: the case is empty, no child was alive after the component"
  else [ -e "$REC/before" ] && [ ! -s "$REC/before" ] && ok || bad "R7 $1: a child outlived its namespace"; fi
  [ -e "$REC/after" ] && [ ! -s "$REC/after" ] && ok || bad "R7 $1: a head child is alive when the base tree is built"
  [ "$RC" -eq 0 ] && [ "$(state pre)" = pre-existing ] && ok || bad "R7 $1: rc $RC, $(state pre): $ERR"
  kill -0 "$OTHER" 2>/dev/null && ok || bad "R7 $1: another run's process was killed"
  pkill -f "^tail -f $REC/marker"
}
r7 reap real "$T/nons:" yes
if unshare --pid --fork --kill-child --mount-proc true 2>/dev/null; then r7 namespace none "" no
else echo "SKIP: R7 namespace: this box has no PID namespace"; fi
kill "$OTHER" 2>/dev/null; wait "$OTHER" 2>/dev/null
fi

# --- N: every runner, a stub setpriv and a stub chown -----------------------
mkdir "$T/stub"
cat > "$T/stub/setpriv" <<'EOF'
#!/bin/bash
echo "$*" >> "$STUB_REC/setpriv.log"
while :; do case "$1" in --reuid|--regid) shift 2 ;; --*) shift ;; *) break ;; esac; done
exec "$@"
EOF
printf '#!/bin/bash\necho "$*" >> "$STUB_REC/chown.log"\n' > "$T/stub/chown"
printf '#!/bin/bash\necho "$*" >> "$STUB_REC/unshare.log"\nwhile [ "${1#--}" != "$1" ]; do shift; done\nexec "$@"\n' > "$T/stub/unshare"
chmod +x "$T/stub/"*
fx 'echo "echo FAIL: old; exit 1" > bin/rf.sh' ''
mkdir -p "$T/srec"; STUB_REC="$T/srec" PATH="$T/stub:$PATH" pack --only route-fragments
[ "$RC" -eq 0 ] && [ "$(state route-fragments)" = pre-existing ] && ok || bad "N rc $RC, $(state route-fragments): $OUT $ERR"
for s in lanes-build llm-sites-build context-budgets-build; do
  [ "$(grep -c "/tool/bin/$s.sh " "$T/srec/setpriv.log")" = 2 ] && ok || bad "N $s.sh went through setpriv $(grep -c "/tool/bin/$s.sh " "$T/srec/setpriv.log") time(s), want 2 (head and base)"
done
[ -s "$T/srec/chown.log" ] && [ -z "$(grep -vE '/rules-pack\.[^/ ]+/(snap|rerun)$' "$T/srec/chown.log")" ] && ok \
  || bad "N a chown names something other than the snapshot and the re-run tree: $(cat "$T/srec/chown.log")"

grep -q '^--pid --fork --kill-child --mount-proc setpriv --reuid nobody .* bash bin/rf.sh$' "$T/srec/unshare.log" && ok \
  || bad "N a component did not get a PID namespace around the user switch: $(cat "$T/srec/unshare.log" 2>/dev/null)"

# --- R8 the lib -------------------------------------------------------------
snap() { STUB_REC="$T/srec" PATH="$T/stub:$PATH" bash -c '. "$1"; shift; "$@"' _ "$SRC/$LIB" "$@" > "$T/out" 2> "$T/err"; RC=$?; OUT=$(cat "$T/out"); }
H1=$(rd_git "$R" rev-parse HEAD)
snap rp_snapshot_build "$R" "$B0" "$H1" "$T/b4"
[ "$RC" -eq 0 ] && [ -d "$T/b4/base/catalog" ] && [ -d "$T/b4/repo/.git" ] && ok || bad "R8 4 args: rc $RC, base/ or repo/ is missing: $(cat "$T/err")"
snap rp_snapshot_build "$R" "$B0" "$H1" "$T/b5" no-base
[ "$RC" -eq 0 ] && [ -n "$OUT" ] && [ ! -e "$T/b5/base" ] && [ -d "$T/b5/repo/.git" ] && ok || bad "R8 no-base: rc $RC, want repo/ and no base/"
snap rp_snapshot_build "$R" "$B0" "$H1" "$T/b6" nobase
[ "$RC" -eq 125 ] && [ -z "$OUT" ] && [ ! -e "$T/b6" ] && ok || bad "R8 a bad word: rc $RC (want 125)"
snap rp_snapshot_base "$R" "$B0" "$T/b7"
[ "$RC" -eq 0 ] && [ "$(git -c safe.directory='*' -C "$T/b7/base" rev-parse HEAD 2>/dev/null)" = "$OUT" ] && [ -d "$T/b7/home" ] && [ -d "$T/b7/tmp" ] \
  && [ "$(stat -c %a "$T/b7")" = 700 ] && ok || bad "R8 rp_snapshot_base: rc $RC, printed '$OUT', mode $(stat -c %a "$T/b7" 2>/dev/null): $(cat "$T/err")"
mkdir "$T/b8"; ln -s "$T/none" "$T/b9"
for d in b7 b8 b9; do
  snap rp_snapshot_base "$R" "$B0" "$T/$d"
  [ "$RC" -eq 125 ] && [ -z "$OUT" ] && [ ! -e "$T/none" ] && ok || bad "R8 rp_snapshot_base on the existing $d: rc $RC (want 125)"
done
[ -z "$(ls -A "$T/b8")" ] && ok || bad "R8 rp_snapshot_base wrote in a dir that existed"
snap rp_snapshot_base "$R" nosuchsha "$T/b10"
[ "$RC" -eq 125 ] && [ -z "$OUT" ] && ok || bad "R8 rp_snapshot_base with a bad sha: rc $RC (want 125)"

# A detached auto-gc would be a root process that writes in the tree after nobody has it.
GIT_TRACE="$T/trace" snap rp_snapshot_base "$R" "$B0" "$T/b11"; GIT_TRACE="$T/trace" snap rp_snapshot_build "$R" "$B0" "$H1" "$T/b12"
grep -q 'git commit\|built-in: git .*commit' "$T/trace" && ok || bad "R8 the git trace is empty"
grep -qE 'maintenance run|gc --auto' "$T/trace" && bad "R8 a snapshot commit starts git's background gc as root" || ok
n=$(wc -l < "$T/srec/unshare.log")
snap rp_snapshot_run "$T/b7/base" true
[ "$RC" -eq 0 ] && [ "$(wc -l < "$T/srec/unshare.log")" = "$n" ] && ok || bad "R8 rp_snapshot_run made a namespace that the caller did not ask for (rc $RC)"

echo "rules-pack-root-write.bh-12078: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
