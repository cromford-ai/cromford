#!/bin/bash
# shellcheck shell=bash
# bin/lib/std/lock.sh — std_lock_fd: take a file lock on an open fd, with a
# timeout, and say so when the lock is not held (BH-10658).
#
# Sourced, never executed. Nothing runs on sourcing.
#
# THE PATTERN IT REPLACES. A bare `flock 9` with its stderr dropped, at the
# top of a `( … ) 9>>"$lockfile"` subshell, never checked flock's result. So
# a box with no flock (a Mac, a slim container) or a failed call ran the body
# with no lock and logged nothing, and a hung holder
# made every later caller wait with no limit. A converted site reads:
#
#   ( std_lock_fd 9 <name> || exit $?
#     ...body...
#   ) 9>>"$lockfile"
#
# so the body runs only when the lock is held, and the caller sees 75 or 69.
#
# std_lock_fd <fd> <name> [timeout_s]
#   rc 0   the lock is held. No log line.
#   rc 75  the wait reached the timeout (EX_TEMPFAIL: try again next tick).
#   rc 69  flock is missing, the fd is not a number, or flock failed
#          (EX_UNAVAILABLE).
#   Each non-zero return writes ONE line to stderr, and to
#   $root/logs/std-lock.log when the root is set:
#   <UTC ISO> std-lock name=<name> fd=<fd> rc=<rc> reason=<timeout|flock-missing|flock-failed rc=N|bad-fd> timeout=<t>s waited=<n>s pid=<pid>
#
# Timeout: arg 3 when it is all digits, else the knob STD_LOCK_TIMEOUT_S, else
# 30 (row lib.std-lock.std_lock_timeout_s in catalog/lanes.d/_lib.std-lock.json;
# 30 is the documented fallback). A non-digit value falls back to 30.
#
# Timeout vs failure: util-linux flock returns 1 on a timeout. rc 1 counts as a
# timeout only when the wait reached the timeout; an instant rc 1 is a failure.
# `-E` is not used: the discoteq flock on a Mac may not take it.
#
# Root: ${HARNESS:-${H:-}} only (rule D43). With no root, the line goes to
# stderr only and no file is written.

_std_lock_log() { # _std_lock_log <fd> <name> <rc> <reason> <timeout> <waited>
  local root="${HARNESS:-${H:-}}" line ts
  # The printf builtin, not date: the line works with no date on PATH. %()T
  # prints local time, so TZ=UTC0 is set for this one call.
  ts=$(TZ=UTC0 printf '%(%Y-%m-%dT%H:%M:%SZ)T' -1 2>/dev/null) || ts=-
  line="$ts std-lock name=$2 fd=$1 rc=$3 reason=$4 timeout=$5s waited=$6s pid=${BASHPID:-$$}"
  printf '%s\n' "$line" >&2
  if [ -n "$root" ]; then
    mkdir -p "$root/logs" 2>/dev/null
    printf '%s\n' "$line" >> "$root/logs/std-lock.log" 2>/dev/null
  fi
  return 0
}

std_lock_fd() {
  local fd="${1:-}" name="${2:-unnamed}" t="${3:-}" t0 rc waited
  case "$t" in
    ''|*[!0-9]*) t="${STD_LOCK_TIMEOUT_S:-30}" ;;  # row lib.std-lock.std_lock_timeout_s; 30 is the documented fallback
  esac
  case "$t" in ''|*[!0-9]*) t=30 ;; esac
  case "$fd" in
    ''|*[!0-9]*) _std_lock_log "$fd" "$name" 69 bad-fd "$t" 0; return 69 ;;
  esac
  if ! command -v flock >/dev/null 2>&1; then
    _std_lock_log "$fd" "$name" 69 flock-missing "$t" 0; return 69
  fi
  t0=$SECONDS
  flock -w "$t" "$fd" 2>/dev/null
  rc=$?
  waited=$((SECONDS - t0))
  [ "$rc" = 0 ] && return 0
  if [ "$rc" = 1 ] && [ "$waited" -ge "$t" ]; then
    _std_lock_log "$fd" "$name" 75 timeout "$t" "$waited"; return 75
  fi
  _std_lock_log "$fd" "$name" 69 "flock-failed rc=$rc" "$t" "$waited"
  return 69
}
