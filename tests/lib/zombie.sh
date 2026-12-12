# shellcheck shell=bash
# tests/lib/zombie.sh — a real zombie process for a suite (BH-11735).
#
#   make_zombie <pidfile> <hold_s>     start a holder in the background (read
#                                      its pid from $! after the call). It writes
#                                      the pid of a child to <pidfile>; that child
#                                      stays a zombie (stat state Z) until the
#                                      holder ends, <hold_s> seconds later
#
# The holder is a bash that execs "$WF_HOLD" (tests/lib/wf-hold), which execs
# /bin/sleep, and /bin/sleep never reaps a child. A child that exits while the
# holder is still a bash (the `bash -c` itself, or wf-hold before its exec) is
# reaped by bash's SIGCHLD handler and its pid is gone: the old recipe
# `sleep 0 & ...; exec "$WF_HOLD" 30` lost its zombie that way on a loaded
# host (13 of 100 tries at load 59). So the child waits until the holder's
# /proc/<pid>/comm reads `sleep`, and only then exits. The wait is bounded
# (200 polls of 0.05 s); after it the child exits anyway, and the caller's own
# setup check reports the missing zombie.
#
# Needs WF_HOLD (export of tests/lib/wait-for.sh): returns 2 with one stderr
# line when it is unset. Test seam: ZOMBIE_PRE_EXEC_DELAY=<s> makes the holder
# wait that long in bash before its exec (tests/fanin-zombie-setup.bh-11735).
#
# Source it with a same-line handler:  . "$(dirname "$0")/lib/zombie.sh" || exit 1
make_zombie() {
  if [ -z "${WF_HOLD:-}" ]; then
    echo "make_zombie: WF_HOLD is not set (source tests/lib/wait-for.sh first)" >&2
    return 2
  fi
  # shellcheck disable=SC2016  # the body is for the inner bash
  bash -c 'p=$$
    ( n=0
      while [ "$(cat "/proc/$p/comm" 2>/dev/null)" != sleep ] && [ "$n" -lt 200 ]; do
        n=$((n+1)); /bin/sleep 0.05
      done ) &
    echo $! > "$1"
    [ -n "${ZOMBIE_PRE_EXEC_DELAY:-}" ] && /bin/sleep "$ZOMBIE_PRE_EXEC_DELAY"
    exec "$WF_HOLD" "$2"' _ "$1" "$2" &
}
