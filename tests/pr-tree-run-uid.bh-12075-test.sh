#!/bin/bash
# tests/pr-tree-run-uid.bh-12075-test.sh — BH-12075 (F320). Each snapshot of
# bin/lib/pr-tree-run.sh gets a uid of its own, so one PR's code cannot read or
# change another run's snapshot, and nothing of that uid outlives the run.
#
#   U1 the uid is in the range, not 0, not nobody; two snapshots have two uids
#   U2 a run (and nobody) cannot list, read or write another open snapshot
#   U3 a setpriv that fails is 125 and the command did not run
#   U4 a child that cleared its environment is gone, with namespaces forced off
#   U5 the run has a passwd row in its own mount namespace; a uid with a live
#      process is drawn again, and no free uid is 125
#   U6 PTR_NODE_MODULES: only the calling lane can set it
#   U7 the two knobs: junk, an unsafe base and the registry
#
# The uid cases need root. On a non-root runner they print a SKIP line.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/pr-tree-run-uid.bh-12075-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
LIB="$REPO/bin/lib/pr-tree-run.sh"

PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }

export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
       GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
       GIT_CONFIG_NOSYSTEM=1 HOME="$T/home"
mkdir -p "$HOME" "$T/tmp" "$T/hubnm/dep" "$T/envnm/dep"; chmod 755 "$T/tmp"
export TMPDIR="$T/tmp"
echo hub > "$T/hubnm/dep/v"; echo env > "$T/envnm/dep/v"
ROOT=0; [ "$(id -u)" = 0 ] && ROOT=1
[ "$ROOT" = 1 ] || echo "SKIP: not root, so U1 to U5 do not run"

LOG="$T/ptr.log"; : > "$LOG"
mc_log() { printf '%s\n' "$*" >> "$LOG"; }
export PTR_NODE_MODULES="$T/envnm"   # U6: what an inherited environment holds
# shellcheck source=bin/lib/pr-tree-run.sh
. "$LIB" || { echo "FAIL: the lib does not load"; exit 1; }
HOLD="$T/wf-hold"; cp "$WF_HOLD" "$HOLD"; chmod 755 "$HOLD"
N=$$
left() { find "$T/tmp" -maxdepth 1 -name 'ptr.*' | wc -l; }
run() { : > "$T/out"; ptr_run 60 "$T/out" "$@"; RC=$?; }
gone() { [ -z "$(pgrep -f "^sleep $1\$")" ]; }

mkdir "$T/r"; git init -q -b main "$T/r"; echo one > "$T/r/a.txt"; git -C "$T/r" add -A; git -C "$T/r" commit -qm base
git -C "$T/r" update-ref refs/remotes/origin/main HEAD

if [ "$ROOT" = 1 ]; then
  NOBODY=$(id -u nobody)
  # ── U1 ────────────────────────────────────────────────────────────────────
  ptr_open "$T/r" origin/main; eq "U1 ptr_open (why: $PTR_WHY)" "$?" 0
  run -- bash -c 'id -u; id -g; id -G; echo secret-of-a > a-only.txt; chmod 666 a-only.txt; echo t > "$TMPDIR/t"; chmod 777 . "$TMPDIR" "$HOME"'
  UA=$(sed -n 1p "$T/out"); A="$PTR_W"
  check "U1 the uid is in the range [$UA]" '[ "$UA" -ge 1900000000 ] && [ "$UA" -lt 2000000000 ]'
  check "U1 it is not root and not nobody" '[ "$UA" != 0 ] && [ "$UA" != "$NOBODY" ]'
  eq "U1 the gid is the same number, with no other group" "$(sed -n 2p "$T/out"):$(sed -n 3p "$T/out")" "$UA:$UA"

  # ── U2: A is open while B runs. A made its own files world-writable. ──────
  peek='ls "$1"; ls "$1/repo"; cat "$1/repo/a-only.txt" "$1/tmp/t"; echo evil > "$1/repo/a-only.txt"; echo evil > "$1/repo/new"; echo evil > "$1/tmp/t"; true'
  ( PTR_W=""; ptr_open "$T/r" origin/main; run -- bash -c "id -u; $peek" _ "$A"; ptr_close )
  UB=$(sed -n 1p "$T/out")
  check "U1 two open snapshots have two uids [$UA $UB]" '[[ $UB =~ ^[0-9]+$ ]] && [ "$UA" != "$UB" ]'
  check "U2 another run reads nothing of A" '! grep -qE "secret-of-a|a-only.txt$|^t$" "$T/out" && grep -q "Permission denied" "$T/out"'
  setpriv --reuid="$NOBODY" --regid="$(id -g nobody)" --clear-groups bash -c "$peek" _ "$A" > "$T/out" 2>&1
  check "U2 nobody reads nothing of A" '! grep -qE "secret-of-a|a-only.txt$|^t$" "$T/out" && grep -q "Permission denied" "$T/out"'
  eq "U2 A's files are unchanged" "$(cat "$A/repo/a-only.txt" "$A/tmp/t" | tr '\n' ' '):$([ -e "$A/repo/new" ] && echo new)" "secret-of-a t :"
  run -- cat a-only.txt; eq "U2 A itself still runs after B closed" "$RC:$(cat "$T/out")" 0:secret-of-a
  ptr_close; eq "U2 no work dir is left" "$(left)" 0

  # ── U3 ────────────────────────────────────────────────────────────────────
  mkdir -p "$T/fake"; printf '#!/bin/sh\nexit 1\n' > "$T/fake/setpriv"; chmod +x "$T/fake/setpriv"
  ( PATH="$T/fake:$PATH"; ptr_open "$T/r" origin/main; echo "$?:$PTR_WHY" > "$T/u3" )
  eq "U3 setpriv fails at the open" "$(cat "$T/u3")" "125:could not run: setpriv cannot switch to a private uid here"
  ptr_open "$T/r" origin/main; : > "$T/out"
  ( PATH="$T/fake:$PATH"; ptr_run 60 "$T/out" -- echo RAN ); eq "U3 setpriv fails at the run: 125, and nothing ran" "$?:$(cat "$T/out")" 125:
  ptr_close; eq "U3 no work dir is left" "$(left)" 0

  # ── U4: no namespace. Both children left the process group. ───────────────
  ( PTR_NS_KNOWN=1; PTR_NS=()
    ptr_open "$T/r" origin/main
    run -- bash -c 'env -i setsid "$1" "$2" >/dev/null 2>&1 & echo started' _ "$HOLD" "${N}31"
    echo "$RC:$(cat "$T/out")" > "$T/u4"
    wait_for 10 gone "${N}31" 2>/dev/null; gone "${N}31"; echo "$?" > "$T/u4.run"
    # A process that a tool of the lane started, not a run: only the close sees it.
    "${PTR_DROP[@]}" env -i setsid "$HOLD" "${N}32" >/dev/null 2>&1 &
    here() { ! gone "${N}32"; }
    wait_for 10 here; ptr_close )
  eq "U4 the command returned" "$(cat "$T/u4")" 0:started
  eq "U4 a child with a cleared environment is gone when ptr_run returns" "$(cat "$T/u4.run")" 0
  wait_for 10 gone "${N}32" 2>/dev/null; check "U4 ptr_close ends what is left of the uid" 'gone "${N}32"'
  eq "U4 no work dir is left" "$(left)" 0

  # ── U5 ────────────────────────────────────────────────────────────────────
  before=$(sha256sum < /etc/passwd)
  ptr_open "$T/r" origin/main
  run -- bash -c 'id -un; node -p "os.userInfo().username"; grep -c ^root: /etc/passwd; echo x >> /etc/passwd'
  if [ "${#PTR_NS[@]}" -gt 0 ]; then
    eq "U5 the run user has a name for id and for node" "$(sed -n '1p;2p;3p' "$T/out" | tr '\n' ' ')" "ptr-run ptr-run 1 "
  else
    echo "SKIP: U5 no pid and mount namespace here, so the run user has no passwd row"
    eq "U5 with no namespace the command still runs" "$(grep -c '^1$' "$T/out")" 1
  fi
  ptr_close; eq "U5 the box's /etc/passwd is unchanged" "$(sha256sum < /etc/passwd)" "$before"

  # A live process holds 1900000007: the draw takes the next number.
  setpriv --reuid=1900000007 --regid=1900000007 --clear-groups "$HOLD" "${N}33" & live=$!
  up() { grep -q '^Uid:.*1900000007' "/proc/$live/status"; }
  wait_for 10 up
  _ptr_draw() { local n; n=$(sed -n 1p "$T/draws"); sed -i 1d "$T/draws"; echo "$n"; }
  printf '%s\n' 1900000007 1900000007 1900000008 > "$T/draws"
  ptr_open "$T/r" origin/main; run -- id -u; eq "U5 a uid with a live process is drawn again" "$(cat "$T/out")" 1900000008; ptr_close
  check "U5 ...and that process is not ours to end" 'up'
  for _ in 1 2 3 4 5 6; do echo 1900000007; done > "$T/draws"
  ptr_open "$T/r" origin/main; eq "U5 no free uid: 125" "$?" 125
  check "U5 ...with the reason [$PTR_WHY]" 'grep -q "no free private uid" <<<"$PTR_WHY"'
  kill "$live"; wait "$live" 2>/dev/null
  # shellcheck source=bin/lib/pr-tree-run.sh
  . "$LIB"
fi

# ── U6 ──────────────────────────────────────────────────────────────────────
export PTR_NODE_MODULES="$T/envnm"
# shellcheck source=bin/lib/pr-tree-run.sh
. "$LIB"
ptr_open "$T/r" origin/main; run -- bash -c 'cat node_modules/dep/v 2>/dev/null; echo end'
eq "U6 an inherited PTR_NODE_MODULES has no effect" "$(tr '\n' ' ' < "$T/out")" "end "; ptr_close
lane() { local PTR_NODE_MODULES="$T/hubnm"; ptr_open "$T/r" origin/main; }
lane; run -- bash -c 'cat node_modules/dep/v; echo evil > node_modules/dep/v; cat node_modules/dep/v'
eq "U6 the dir that the lane names is in the snapshot" "$(tr '\n' ' ' < "$T/out")" "hub evil "
eq "U6 ...and a write there does not reach the source" "$(cat "$T/hubnm/dep/v")" hub; ptr_close
ptr_open "$T/r" origin/main; run -- bash -c 'cat node_modules/dep/v 2>/dev/null; echo end'
eq "U6 ...and the next snapshot does not inherit it" "$(tr '\n' ' ' < "$T/out")" "end "; ptr_close

# ── U7 ──────────────────────────────────────────────────────────────────────
knobs() ( PTR_UID_BASE="$1" PTR_UID_SPAN="$2"; _ptr_knobs; echo "$PTR_UID_BASE $PTR_UID_SPAN" )
eq "U7 the defaults" "$(knobs '' '')" "1900000000 100000000"
eq "U7 a value in the range is kept" "$(knobs 1000000000 5000)" "1000000000 5000"
for row in "0 5" "65534 5" "x 5" "3000000000 5" "1900000000 0" "1900000000 9999999999"; do
  eq "U7 out of range [$row] is the default pair" "$(knobs ${row})" "1900000000 100000000"
done
eq "U7 the registry holds both" "$(jq -r '"\(.env)=\(.default)"' "$REPO"/catalog/lanes.d/_lib.pr-tree-run.knobs.d/PTR_UID_*.json | tr '\n' ' ')" \
  "PTR_UID_BASE=1900000000 PTR_UID_SPAN=100000000 "

for n in 31 32 33; do pkill -f "^sleep ${N}$n\$"; done   # only a red run leaves one
echo "pr-tree-run-uid: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
