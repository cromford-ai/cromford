#!/bin/bash
# bin/lib/runner-start-watch.sh — BH-10264: a runner CLI that cannot START is
# an alert, not a silent failed shard every tick.
#
# The incident (project-3-2, 2026-11-26): a full disk left /usr/bin/claude a
# 500-byte stub (rc=126) and codex without @openai/codex-linux-x64. Every triage
# shard failed from 17:54Z to 18:38Z, and each one only wrote its own
# "shard exited rc=126" line.
#
#   rsw_is_start_failure <runner> <rc> <out-file>  -> rc 0 when the call failed
#       at the runner start: rc 126 or 127, or a nonzero rc whose FIRST
#       TRIAGE_START_HEAD_LINES lines (settings row
#       lane.run-triage.triage_start_head_lines, code fallback 20; a start
#       failure prints at once, a model reply comes later) hold
#       `Cannot find module`, `MODULE_NOT_FOUND`, `ERR_MODULE_NOT_FOUND`,
#       `cannot execute binary file`, `Exec format error`, or
#       `<runner>: Permission denied` on the runner's own path. rc 0, 74
#       (call-guard refusal) and 75 (no route) are never a start failure.
#   rsw_note <harness> <runner> <rc> <out-file> [project/key]  -> always rc 0.
#       Counts start failures IN A ROW per runner. At exactly
#       TRIAGE_START_FAIL_N (settings row lane.run-triage.triage_start_fail_n,
#       code fallback 3; not a whole number >= 1 reads as 3) it raises ONE
#       critical alert, id runner-start-<host>-<runner>, through
#       bin/lane-alert.sh. Any other outcome (rc 0, or a failure that is not a
#       start failure) resets the count; a reset from >= N resolves the id.
#       rc 74 and 75 mean nothing ran: they neither count nor reset.
#
# The counter is one line, `count=<n> since=<epoch> last_rc=<rc>`, in tmpfs
# (/dev/shm/harness-rsw/<runner>), because the root disk is full in exactly the
# case this watches. When /dev/shm is not writable it falls back to
# $HARNESS/state/runner-start-watch/. Each update holds a flock on <file>.lock.
# A reboot loses the count: that costs at most N-1 more failures before the
# alert. Test seams: RSW_DIR (the counter dir), RSW_SHM (the tmpfs dir). Under
# HARNESS_TEST_SANDBOX=1 with no RSW_DIR the count lives in the (scratch)
# $HARNESS/state/runner-start-watch/, never in the box's /dev/shm.
# The lock wait is TRIAGE_START_LOCK_WAIT_S seconds (settings row
# lane.run-triage.triage_start_lock_wait_s, code fallback 10; not a whole number
# >= 1 reads as 10).

rsw_is_start_failure() {
  local runner="${1:-}" rc="${2:-}" out="${3:-}" head hl="${TRIAGE_START_HEAD_LINES:-20}"
  case "$rc" in 126|127) return 0 ;; ''|0|74|75|*[!0-9]*) return 1 ;; esac
  [ -n "$runner" ] && [ -f "$out" ] || return 1
  case "$hl" in ''|*[!0-9]*) hl=20 ;; *) if [ "${#hl}" -gt 6 ] || [ "$((10#$hl))" -lt 1 ]; then hl=20; else hl=$((10#$hl)); fi ;; esac
  head=$(head -n "$hl" -- "$out" 2>/dev/null) || return 1
  grep -qE 'Cannot find module|MODULE_NOT_FOUND|ERR_MODULE_NOT_FOUND|cannot execute binary file|Exec format error' <<<"$head" && return 0
  grep -qF -- "/$runner: Permission denied" <<<"$head" && return 0
  grep -qE -- "(^|[[:space:]])$runner: Permission denied" <<<"$head" && return 0
  return 1
}

# _rsw_dir <harness> -> the counter dir (created), or nothing.
_rsw_dir() {
  local h="$1" d
  if [ -n "${RSW_DIR:-}" ]; then d="$RSW_DIR"
  elif [ "${HARNESS_TEST_SANDBOX:-}" = 1 ]; then d="$h/state/runner-start-watch"   # a suite never touches the box's tmpfs count
  else
    d="${RSW_SHM:-/dev/shm/harness-rsw}"
    if ! { mkdir -p "$d" 2>/dev/null && [ -w "$d" ]; }; then d="$h/state/runner-start-watch"; fi
  fi
  mkdir -p "$d" 2>/dev/null && [ -w "$d" ] && printf '%s\n' "$d"
}

rsw_note() {
  local h="${1:-}" runner rc="${3:-}" out="${4:-}" ctx="${5:-}" n d f host lw
  runner=$(printf '%s' "${2:-}" | tr -dc 'A-Za-z0-9._-')
  [ -n "$h" ] && [ -n "$runner" ] || return 0
  case "$rc" in ''|74|75|*[!0-9]*) return 0 ;; esac
  n="${TRIAGE_START_FAIL_N:-3}"
  case "$n" in ''|*[!0-9]*) n=3 ;; *) if [ "${#n}" -gt 6 ] || [ "$((10#$n))" -lt 1 ]; then n=3; else n=$((10#$n)); fi ;; esac
  lw="${TRIAGE_START_LOCK_WAIT_S:-10}"
  case "$lw" in ''|*[!0-9]*) lw=10 ;; *) if [ "${#lw}" -gt 6 ] || [ "$((10#$lw))" -lt 1 ]; then lw=10; else lw=$((10#$lw)); fi ;; esac
  d=$(_rsw_dir "$h") || return 0
  [ -n "$d" ] || return 0
  f="$d/$runner"
  host=$(hostname -s 2>/dev/null || echo unknown)
  (
    flock -w "$lw" 9 || exit 0
    local count=0 since now line
    now=$(date +%s)
    line=$(head -1 "$f" 2>/dev/null)
    count=$(sed -nE 's/^count=([0-9]+).*/\1/p' <<<"$line"); case "$count" in ''|*[!0-9]*) count=0 ;; esac
    count=$((10#$count))
    since=$(sed -nE 's/.* since=([0-9]+).*/\1/p' <<<"$line"); case "$since" in ''|*[!0-9]*) since=$now ;; esac
    if rsw_is_start_failure "$runner" "$rc" "$out"; then
      [ "$count" -eq 0 ] && since=$now
      count=$((count + 1))
      printf 'count=%s since=%s last_rc=%s\n' "$count" "$since" "$rc" > "$f.tmp" 2>/dev/null && mv -f "$f.tmp" "$f" 2>/dev/null
      if [ "$count" -eq "$n" ] && [ -x "$h/bin/lane-alert.sh" ]; then
        "$h/bin/lane-alert.sh" --severity critical --id "runner-start-$host-$runner" run-triage \
          "$host: $runner fails at start on $n triage shards in a row (last rc=$rc${ctx:+, $ctx}) - run bin/cli-update.sh or reinstall $runner" \
          >/dev/null 2>&1 || :
      fi
    else
      if [ "$count" -ge "$n" ] && [ -x "$h/bin/lane-alert.sh" ]; then
        "$h/bin/lane-alert.sh" --resolve --id "runner-start-$host-$runner" run-triage \
          "$host: $runner starts again (rc=$rc${ctx:+, $ctx}) after $count start failures in a row" >/dev/null 2>&1 || :
      fi
      [ "$count" -eq 0 ] || rm -f "$f" 2>/dev/null
    fi
  ) 9>"$f.lock"
  return 0
}
