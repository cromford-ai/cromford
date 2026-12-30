# shellcheck shell=bash
# bin/lib/execute-no-progress.sh — BH-8868: stop an execute session that has
# changed no file. Sourced by bin/agent-call.sh, never run. Defining functions
# is its only effect at source time.
#
# WHY. project-6-os TK-3225: the execute session ran 3510 s and read 54.2M
# context tokens with 0 file changes, until the context kill at its 53.6M
# ceiling. Nothing stopped a session that wrote nothing.
#
# HOW. agent-call's context meter (context_meter) runs beside every metered
# claude session. When np_armed says yes, run_attempt takes a worktree
# fingerprint (np_snapshot) before the CLI starts, and on every meter poll the
# meter takes a new one and asks np_decide. On `stop` it writes $OUT.noprogress
# and TERMs the child. agent-call treats it as a policy stop (rc 143, no model
# escalation, no vendor failover) and bin/lib/rb/execute.sh ends the build with
# RESULT `EXECUTE_EMPTY EXECUTE_NO_PROGRESS: ...` and keeps the transcript.
# One exception (BH-9021): a RESUMED build stopped by rule=time whose branch
# diff is not empty ends as a normal execute result, and the PR path runs.
#
# THE KNOBS (catalog/lanes.d/_lib.execute-no-progress.json, resolved at call
# time by lib_env_apply execute-no-progress: settings row > env > registry):
#   EXECUTE_NO_WRITE_STOP_MIN          default 20 (settings row
#       lib.execute-no-progress.execute_no_write_stop_min). 0 = time rule off.
#   EXECUTE_NO_WRITE_STOP_CEILING_PCT  default 50 (settings row
#       lib.execute-no-progress.execute_no_write_stop_ceiling_pct). 0 = off.
# Both 0 = the check is not armed.
#
# THE FUNCTIONS
#   np_knobs            sets _NP_MIN and _NP_PCT.
#   np_armed <stage> <cwd>   rc 0 only for stage execute, a knob > 0 and a git
#                       worktree at <cwd>. Calls np_knobs.
#   np_snapshot <cwd>   one fingerprint line: HEAD and a sha1 of the porcelain
#                       status (with size and mtime of each listed path), minus
#                       node_modules/, .next/ and __pycache__/. rc 1 and no
#                       output when git fails: the caller counts that as a
#                       change (fail-open, never stop on our own read failure).
#   np_decide <elapsed_s> <total> <ceiling> <changed> <min> <pct>   pure.
#                       stop when changed is 0 AND (elapsed >= min*60, min > 0,
#                       OR total*100 >= ceiling*pct, pct > 0 and ceiling > 0).
#                       Prints `stop<TAB>rule=time|ceiling<TAB>...` or `ok<TAB>...`.
#                       A non-integer input disables only the rule that needs it.
#   _np_now             date -u +%s, or NP_NOW when set (a test clock).
#
# THE SESSION IDLE STOP (BH-11583, slice 2b). A session of ANY stage that shows
# no activity for a rolling window is stopped, so a stage runs while it makes
# progress and no fixed limit on its total time is needed. Activity is a change
# of the fingerprint the meter takes at each poll:
#   <context tokens> | <messages> | <np_snapshot of the cwd> | <bytes of the
#   suite progress side files>
# The last part is why a session that waits on one long suite run is not
# stopped: bin/lib/suite-progress.sh sgp_run writes <outfile>.progress in the
# build dir (and the command gets HARNESS_SUITE_PROGRESS_FILE), and each
# completed test file makes it larger. A poll that cannot read the transcript
# or the worktree is activity: never stop on our own read failure.
# On a stop the meter writes $OUT.idle
#   rule=idle idle_s=<n> window=<n> total=<tokens> calls=<n> wrote=<0|1> session=<id>
# (wrote=1: the worktree changed in the session) and TERMs the child.
# agent-call ends the call as a policy stop (rc 143, no model escalation, no
# vendor failover). The caller checkpoints and calls the stage again
# (bin/lib/rb/execute.sh for execute, CC() in bin/lib/rb/plan.sh for the rest).
# It is a window on NO ACTIVITY, never a limit on total time.
#   SESSION_IDLE_STOP_S  default 2400 (settings row
#       lib.execute-no-progress.session_idle_stop_s). 0 = off.
#   SESSION_IDLE_FLOOR_MARGIN_S  default 300, 60..3600 (settings row
#       lib.execute-no-progress.session_idle_floor_margin_s).
#   SESSION_IDLE_CHECK_POLLS  default 4, 1..40 (settings row
#       lib.execute-no-progress.session_idle_check_polls): the meter makes the
#       idle check, with its worktree snapshot, on each N-th poll.
# THE FLOOR. The effective window is always above the suite stall windows, so
# a session is not stopped while a suite run it waits on is still inside its
# own stall rule. The floor is
#   max(run_build.verify.suite_stall_s, run_build.verify.suite_stall_cpu_only_s)
# (each read with its .<project> override; fallbacks 600 and 1800) plus the
# margin row. The stall rows are read with setting_get, the reader sgp_run
# uses (bin/agent-call.sh loads it with bin/jobs-client.sh). When they cannot
# be read (no reader, or an outage) the stop is OFF for that call and
# _NP_IDLE_NOTE says so: a doubt is never a stop. A row value under the floor
# is raised to the floor and _NP_IDLE_NOTE says so. With the fallbacks the floor is 2,100 s, so the
# default 2,400 s is the value that runs. project-6-os has
# suite_stall_cpu_only_s 7200: its floor, and its window, is 7,500 s.
#   np_idle_window      sets _NP_IDLE_S (the effective window, 0 = off) and
#                       _NP_IDLE_NOTE (one log line when the value was raised).
#   np_idle_armed <cwd> rc 0 when the window is on and <cwd> is a git worktree.
#                       With AGENT_CALL_IDLE_NO_TREE=1 (BH-12040, a caller whose
#                       session writes no file and runs outside a worktree: the
#                       lead review) it is armed there too, and sets
#                       _NP_IDLE_TREE=no-tree: the worktree part of the
#                       fingerprint is that constant, and the tokens, the
#                       messages and the side files decide.
#   np_idle_side <out>  the bytes of the suite progress side files: the file
#                       HARNESS_SUITE_PROGRESS_FILE names, plus each *.progress
#                       in the directory of <out> (the build dir).
#   np_idle_decide <idle_s> <window>   pure. `stop<TAB>rule=idle…` when window
#                       > 0 and idle_s >= window, else `ok…`.

_NP_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
# NP_NOW and NP_NOW_FILE (a file that holds the epoch) are the suites' clock
# seams, not knobs.
_np_now() {
  if [ -n "${NP_NOW:-}" ]; then printf '%s' "$NP_NOW"
  elif [ -n "${NP_NOW_FILE:-}" ] && [ -r "$NP_NOW_FILE" ]; then tr -cd '0-9' < "$NP_NOW_FILE"
  else date -u +%s; fi
}
_np_int() { # _np_int <value> -> the value when it is a non-negative integer, else nothing
  case "${1:-}" in ''|*[!0-9]*) return 1 ;; *) printf '%s' "$((10#$1))" ;; esac
}

# The _tw_knobs pattern (bin/lib/build-tripwire.sh): lib_env_apply runs in a
# subshell, so its fail-closed exit cannot stop the caller, and the EXIT trap
# hands back on fd 3 every knob that resolved.
np_knobs() {
  local kv k v
  kv=$(
    exec 3>&1
    command -v lib_env_apply >/dev/null 2>&1 || . "$_NP_LIB/lane-gate.sh" >/dev/null 2>&1 || exit 0
    if [ -z "${LANE_REGISTRY:-}" ] && [ ! -r "$(_lg_registry)" ] && . "$_NP_LIB/lanes-registry.sh" >/dev/null 2>&1; then
      LANE_REGISTRY=$(lanes_json_path "$_NP_LIB/../.." 2>/dev/null) && export LANE_REGISTRY
    fi
    trap 'for k in EXECUTE_NO_WRITE_STOP_MIN EXECUTE_NO_WRITE_STOP_CEILING_PCT SESSION_IDLE_STOP_S SESSION_IDLE_FLOOR_MARGIN_S SESSION_IDLE_CHECK_POLLS; do printf "%s\t%s\n" "$k" "${!k:-}" >&3; done' EXIT
    lib_env_apply execute-no-progress >/dev/null 2>&1) || true
  # Fallbacks: the rows lib.execute-no-progress.execute_no_write_stop_min (20)
  # and lib.execute-no-progress.execute_no_write_stop_ceiling_pct (50).
  _NP_MIN=$(_np_int "${EXECUTE_NO_WRITE_STOP_MIN:-20}") || _NP_MIN=20
  _NP_PCT=$(_np_int "${EXECUTE_NO_WRITE_STOP_CEILING_PCT:-50}") || _NP_PCT=50
  # Fallback: the row lib.execute-no-progress.session_idle_stop_s (2400).
  _NP_IDLE=$(_np_int "${SESSION_IDLE_STOP_S:-2400}") || _NP_IDLE=2400
  # Fallback: the row lib.execute-no-progress.session_idle_floor_margin_s (300).
  _NP_IDLE_MARGIN=$(_np_int "${SESSION_IDLE_FLOOR_MARGIN_S:-300}") || _NP_IDLE_MARGIN=300
  # Fallback: the row lib.execute-no-progress.session_idle_check_polls (4).
  _NP_IDLE_EVERY=$(_np_int "${SESSION_IDLE_CHECK_POLLS:-4}") || _NP_IDLE_EVERY=4
  while IFS=$'\t' read -r k v; do
    v=$(_np_int "$v") || continue
    case "$k" in
      EXECUTE_NO_WRITE_STOP_MIN)         _NP_MIN="$v" ;;
      EXECUTE_NO_WRITE_STOP_CEILING_PCT) _NP_PCT="$v" ;;
      SESSION_IDLE_STOP_S)               _NP_IDLE="$v" ;;
      SESSION_IDLE_FLOOR_MARGIN_S)       _NP_IDLE_MARGIN="$v" ;;
      SESSION_IDLE_CHECK_POLLS)          _NP_IDLE_EVERY="$v" ;;
    esac
  done <<<"$kv"
  return 0
}

np_armed() { # np_armed <stage> <cwd>
  [ "${1:-}" = execute ] || return 1
  np_knobs
  [ "${_NP_MIN:-0}" -gt 0 ] || [ "${_NP_PCT:-0}" -gt 0 ] || return 1
  [ -n "${2:-}" ] && git -C "$2" rev-parse --is-inside-work-tree >/dev/null 2>&1
}

np_snapshot() { # np_snapshot <cwd>
  local cwd="${1:-}" head st p sz
  [ -n "$cwd" ] || return 1
  head=$(git -C "$cwd" rev-parse HEAD 2>/dev/null) || return 1
  st=$(git -C "$cwd" status --porcelain=v1 -uall 2>/dev/null) || return 1
  st=$(printf '%s\n' "$st" | grep -vE '(^|/)(node_modules|\.next|__pycache__)/' \
    | while IFS= read -r p; do
        [ -n "$p" ] || continue
        # Size and mtime too: an edit to a file already dirty at the start
        # leaves its porcelain line the same.
        sz=$(stat -c '%s %Y' "$cwd/${p:3}" 2>/dev/null || stat -f '%z %m' "$cwd/${p:3}" 2>/dev/null)
        printf '%s %s\n' "$p" "$sz"
      done | sha1sum | cut -c1-40)
  printf '%s %s\n' "$head" "$st"
}

np_decide() { # np_decide <elapsed_s> <total> <ceiling> <changed> <min> <pct>
  local el tot cap ch="${4:-}" min pct
  el=$(_np_int "${1:-}") || el=""
  tot=$(_np_int "${2:-}") || tot=""
  cap=$(_np_int "${3:-}") || cap=""
  min=$(_np_int "${5:-}") || min=0
  pct=$(_np_int "${6:-}") || pct=0
  local tail="elapsed_s=${el:-?}	total=${tot:-?}	ceiling=${cap:-?}	min=$min	pct=$pct"
  # Only an explicit 0 is "no change": anything else is fail-open.
  if [ "$ch" != 0 ]; then printf 'ok\t%s\n' "$tail"; return 0; fi
  if [ "$min" -gt 0 ] && [ -n "$el" ] && [ "$el" -ge $((min * 60)) ]; then
    printf 'stop\trule=time\t%s\n' "$tail"; return 0
  fi
  if [ "$pct" -gt 0 ] && [ -n "$tot" ] && [ -n "$cap" ] && [ "$cap" -gt 0 ] && [ $((tot * 100)) -ge $((cap * pct)) ]; then
    printf 'stop\trule=ceiling\t%s\n' "$tail"; return 0
  fi
  printf 'ok\t%s\n' "$tail"
}

# _np_stall_row <name> <fallback> -> the integer of row
# run_build.verify.<name>[.<project>] (0..86400), the way sgp_int of
# bin/lib/suite-progress.sh reads it: the same reader (setting_get of
# bin/lib/jobs/settings.sh, which bin/jobs-client.sh loads) and the same
# order, so the suite stall rule and this floor read one value.
# rc 1 = DOUBT: setting_get is not loaded, or a read ended in an outage
# (any rc but 0 = value and 2 = no row). The caller turns the stop off.
_np_stall_row() {
  local v="" rc k
  command -v setting_get >/dev/null 2>&1 || return 1
  for k in ${PROJECT:+"run_build.verify.$1.$PROJECT"} "run_build.verify.$1"; do
    v=$(setting_get "$k" 2>/dev/null); rc=$?
    [ "$rc" = 0 ] && [ -n "$v" ] && break
    v=""
    [ "$rc" = 0 ] || [ "$rc" = 2 ] || return 1
  done
  v=$(_np_int "$(printf '%s' "$v" | tr -d '[:space:]')") || { echo "$2"; return 0; }
  if [ "$v" -gt 86400 ]; then echo "$2"; else echo "$v"; fi
}

np_idle_window() {
  local w a b f m
  _NP_IDLE_S=0; _NP_IDLE_NOTE=""
  np_knobs
  w="${_NP_IDLE:-2400}"
  [ "$w" -gt 0 ] || return 0
  # Fallback 300: the row lib.execute-no-progress.session_idle_floor_margin_s (60..3600).
  m="${_NP_IDLE_MARGIN:-300}"
  { [ "$m" -ge 60 ] && [ "$m" -le 3600 ]; } 2>/dev/null || m=300
  # Fallbacks 600 and 1800: rows run_build.verify.suite_stall_s and
  # run_build.verify.suite_stall_cpu_only_s. DOUBT = NO STOP: when the rows
  # cannot be read, the floor is not known, and a window under the suite's
  # own stall window would stop a session that waits on a live suite run.
  if ! a=$(_np_stall_row suite_stall_s 600) || ! b=$(_np_stall_row suite_stall_cpu_only_s 1800); then
    _NP_IDLE_S=0
    _NP_IDLE_NOTE="session idle stop is OFF for this call: the rows run_build.verify.suite_stall_s and run_build.verify.suite_stall_cpu_only_s could not be read ($(command -v setting_get >/dev/null 2>&1 && echo "the settings read failed" || echo "setting_get is not loaded: no bin/jobs-client.sh")), so the floor of the idle window is not known"
    return 0
  fi
  f="$a"; [ "$b" -gt "$f" ] && f="$b"
  if [ "$w" -lt $(( f + m )) ]; then
    _NP_IDLE_S=$(( f + m ))
    _NP_IDLE_NOTE="session idle window: row lib.execute-no-progress.session_idle_stop_s is ${w}s, under the floor of the suite stall window ${f}s (run_build.verify.suite_stall_s ${a}s, suite_stall_cpu_only_s ${b}s) plus the margin ${m}s (row lib.execute-no-progress.session_idle_floor_margin_s) — the effective idle window is ${_NP_IDLE_S}s"
  else
    _NP_IDLE_S="$w"
  fi
  return 0
}

np_idle_armed() { # np_idle_armed <cwd>
  np_idle_window
  _NP_IDLE_TREE=""
  [ "${_NP_IDLE_S:-0}" -gt 0 ] || return 1
  [ -n "${1:-}" ] && git -C "$1" rev-parse --is-inside-work-tree >/dev/null 2>&1 && return 0
  [ "${AGENT_CALL_IDLE_NO_TREE:-}" = 1 ] || return 1
  _NP_IDLE_TREE=no-tree
}

np_idle_side() { # np_idle_side <out-file>
  local d f n=0 z
  d=$(dirname "${1:-/nonexistent/x}")
  for f in "${HARNESS_SUITE_PROGRESS_FILE:-}" "$d"/*.progress; do
    [ -n "$f" ] && [ -f "$f" ] || continue
    z=$(wc -c < "$f" 2>/dev/null | tr -d '[:space:]'); case "$z" in ''|*[!0-9]*) z=0 ;; esac
    n=$(( n + z ))
  done
  printf '%s' "$n"
}

np_idle_decide() { # np_idle_decide <idle_s> <window>
  local i w
  i=$(_np_int "${1:-}") || i=""
  w=$(_np_int "${2:-}") || w=0
  if [ "$w" -gt 0 ] && [ -n "$i" ] && [ "$i" -ge "$w" ]; then
    printf 'stop\trule=idle\tidle_s=%s\twindow=%s\n' "$i" "$w"
  else
    printf 'ok\tidle_s=%s\twindow=%s\n' "${i:-?}" "$w"
  fi
}
