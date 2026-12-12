#!/bin/bash
# tests/fanin-zombie-setup.bh-11735-test.sh — make_zombie keeps its zombie (BH-11735).
#
# tests/fanin-zombie.bh-2247-test.sh made its zombie with
# `sleep 0 & ...; exec "$WF_HOLD" 30`. When the child exited before the parent
# had become /bin/sleep, bash reaped it, and the suite failed setup on a
# loaded host. tests/lib/zombie.sh make_zombie makes the child wait for the
# parent's exec.
#
#   S1  make_zombie: the pid in the pidfile is state Z, child of the holder
#   S2  the holder stays in bash 0.3 s before its exec: the child is still Z
#   S3  control: the old recipe with the same 0.3 s delay loses the zombie
#   S4  WF_HOLD unset: return 2, one stderr line
#   S5  the holder is alive 1 s after setup
#
# Run from anywhere: tests/fanin-zombie-setup.bh-11735-test.sh   (exit 0 = all pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
. "$(dirname "$0")/lib/zombie.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
[ -d /proc/self ] || { echo "no /proc — skipping"; exit 0; }

HOLDERS=""
cleanup() { for p in $HOLDERS; do kill "$p" 2>/dev/null; done; wait 2>/dev/null; }
trap cleanup EXIT

pstate() { local s; s=$(cat "/proc/$1/stat" 2>/dev/null) || return 0; s=${s##*) }; echo "${s%% *}"; }
ppid_of() { local s; s=$(cat "/proc/$1/stat" 2>/dev/null) || return 0; s=${s##*) }; s=${s#* }; echo "${s%% *}"; }
# wait_z <pidfile>: up to 20 s for the pid in <pidfile> to reach state Z; prints the pid
wait_z() {
  local z=""
  for _ in $(seq 400); do
    z=$(cat "$1" 2>/dev/null)
    [ -n "$z" ] && [ "$(pstate "$z")" = Z ] && break
    sleep 0.05
  done
  echo "$z"
}

# S1
make_zombie "$T/z1" 30; H1=$!; HOLDERS="$HOLDERS $H1"
Z1=$(wait_z "$T/z1")
[ -n "$Z1" ] && [ "$(pstate "$Z1")" = Z ] && ok || bad "S1: the child ${Z1:-none} is a zombie (state $(pstate "${Z1:-0}"))"
[ -n "$Z1" ] && [ "$(ppid_of "$Z1")" = "$H1" ] && ok || bad "S1: the zombie's parent is the holder $H1 (ppid $(ppid_of "${Z1:-0}"))"

# S5
sleep 1
kill -0 "$H1" 2>/dev/null && ok || bad "S5: the holder $H1 is alive 1 s after setup"
[ "$(pstate "$Z1")" = Z ] && ok || bad "S5: the child $Z1 is still a zombie 1 s after setup"

# S2
ZOMBIE_PRE_EXEC_DELAY=0.3 make_zombie "$T/z2" 30; H2=$!; HOLDERS="$HOLDERS $H2"
wait_file "$T/z2" 20
sleep 1
Z2=$(wait_z "$T/z2")
[ -n "$Z2" ] && [ "$(pstate "$Z2")" = Z ] && ok \
  || bad "S2: with 0.3 s in bash before the exec, the child ${Z2:-none} is still a zombie (state '$(pstate "${Z2:-0}")')"

# S3: the old recipe (tests/fanin-zombie.bh-2247-test.sh:47 before BH-11735)
# with the same delay. Bash reaps the child before the exec.
# shellcheck disable=SC2016  # the body is for the inner bash
bash -c 'sleep 0 & echo $! > "$1"; /bin/sleep 0.3; exec "$WF_HOLD" 30' _ "$T/z3" &
H3=$!; HOLDERS="$HOLDERS $H3"
wait_file "$T/z3" 20
sleep 1
Z3=$(cat "$T/z3" 2>/dev/null)
[ -n "$Z3" ] && [ "$(pstate "$Z3")" != Z ] && ok \
  || bad "S3: control: the old recipe lost its child ${Z3:-none} to a bash reap (state '$(pstate "${Z3:-0}")'); if bash stopped reaping, S2 still holds"

# S4
(
  unset WF_HOLD
  make_zombie "$T/z4" 30 2> "$T/s4.err"
  echo "rc=$?" > "$T/s4.rc"
)
[ "$(cat "$T/s4.rc" 2>/dev/null)" = rc=2 ] && ok || bad "S4: WF_HOLD unset returns 2 ($(cat "$T/s4.rc" 2>/dev/null))"
[ "$(grep -c . "$T/s4.err")" = 1 ] && grep -q 'WF_HOLD' "$T/s4.err" && ok \
  || bad "S4: WF_HOLD unset writes one stderr line: $(cat "$T/s4.err")"
[ ! -e "$T/z4" ] && ok || bad "S4: WF_HOLD unset starts no holder"

echo "fanin-zombie-setup.bh-11735: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
