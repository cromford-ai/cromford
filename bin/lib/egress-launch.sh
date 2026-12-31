#!/bin/bash
# bin/lib/egress-launch.sh — a fenced triage session asks for a build; the
# harness starts it outside the fence (BH-11957, F223). Sourced, never run.
#
# A triage session launches builds with `setsid bin/run-build.sh <project>
# <ticket> <KEY>`. Inside the egress fence that build would run on the stage's
# host list, with no env dir, and would end with the session. So bin/run-build.sh
# sees HARNESS_LAUNCH_REQ (set by bin/lib/egress.sh for stage triage only) and
# files a request there. egl_watch runs OUTSIDE the fence for the life of the
# call and starts the real build.
#
# The request dir belongs to the session, so a request is untrusted. It carries
# five values and nothing else, and each one must match its pattern:
#   project, ticket id, KEY, STACK_BASE (or empty), STACK_PARENT_PR (or empty)
# The project must be in fleet.conf. A session of one fleet project can ask for
# that project only. Who may start a build stays the build gate's decision
# (bin/lib/trigger-actor.sh), as for every other launch.
#
#   egl_request <project> <ticket> <KEY>   inside: file one request. rc 0 filed,
#                                          2 refused (stderr says why)
#   egl_watch <parent pid> <cwd>           outside, started IN the request dir:
#                                          drain until TERM or until the parent is
#                                          gone, then once more. Also keeps ./ps,
#                                          the running builds bin/count-builds.sh
#                                          cannot see inside.
#   egl_drain <cwd> [last]                 outside: start each valid request once,
#                                          from <cwd>. A request that cannot be
#                                          read in time stays for the next pass;
#                                          on the last one it is logged as lost
# Knobs: rows lib.egress.egress_launch_read_s (5) and
# lib.egress.egress_launch_max_bytes (2048), catalog/lanes.d/_lib.egress.json.
#
# The watcher is root outside the fence and the session can put any link in the
# dir. So the watcher holds the dir as its working directory (a dir swapped at the
# old path is never followed), and it never opens a name the session made for
# writing: ./ps.new is created with O_EXCL, the build's output file is opened with
# O_NOFOLLOW.
#
# Root: ${HARNESS:-${H:-}} and nothing else.

_egl_root() { printf '%s' "${HARNESS:-${H:-}}"; }

# _egl_valid <project> <ticket> <key> <base> <pr> — rc 1 + EGL_WHY (a fixed word,
# never the value).
_egl_valid() {
  local LC_ALL=C
  EGL_WHY=""
  if   ! [[ "$1" =~ ^[a-z0-9][a-z0-9-]{0,63}$ ]]; then EGL_WHY=bad-project
  elif ! [[ "$2" =~ ^[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]]; then EGL_WHY=bad-ticket
  elif ! [[ "$3" =~ ^[A-Za-z][A-Za-z0-9]*-[A-Za-z0-9][A-Za-z0-9_-]{0,63}$ ]]; then EGL_WHY=bad-key
  elif [ -n "$4" ] && { ! [[ "$4" =~ ^[A-Za-z0-9][A-Za-z0-9._/-]{0,199}$ ]] || [[ "$4" == *..* ]]; }; then EGL_WHY=bad-stack-base
  elif [ -n "$5" ] && ! [[ "$5" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+$ ]]; then EGL_WHY=bad-stack-parent
  fi
  [ -z "$EGL_WHY" ]
}

egl_request() {
  local d="${HARNESS_LAUNCH_REQ:-}" f
  [ -n "${RESUME_BUILD:-}" ] && { echo "run-build: RESUME_BUILD is not relayed from a fenced session" >&2; return 2; }
  _egl_valid "${1:-}" "${2:-}" "${3:-}" "${STACK_BASE:-}" "${STACK_PARENT_PR:-}" \
    || { echo "run-build: launch request refused ($EGL_WHY)" >&2; return 2; }
  f=$(mktemp "$d/.tmp.XXXXXX" 2>/dev/null) || { echo "run-build: cannot file a launch request in $d" >&2; return 2; }
  printf '%s\n' "$1" "$2" "$3" "${STACK_BASE:-}" "${STACK_PARENT_PR:-}" > "$f" && mv "$f" "$d/req.${f##*.tmp.}" \
    || { rm -f "$f"; echo "run-build: cannot file a launch request in $d" >&2; return 2; }
  echo "BUILD_LAUNCH_REQUESTED $3: the harness starts this build outside the session. Do not wait and do not launch it again."
}

# One line in the log of the project that owns the call. The session can write
# logs/, so a link or a pipe at that name is not opened: the line is lost.
_egl_log() {
  local root; root=$(_egl_root)
  mkdir -p "$root/logs" 2>/dev/null
  printf '%s [%s] FENCED-LAUNCH %s\n' "$(date -u '+%Y-%m-%d %H:%M:%SZ')" "${PROJECT:-?}" "$1" \
    | dd of="$root/logs/${PROJECT:-harness}.log" oflag=append,nofollow,nonblock conv=notrunc status=none 2>/dev/null
  return 0
}

# _egl_start <out> <cwd> <cmd...> — replace this process with cmd in its own
# session, output appended to <out>, which must not be a link.
_egl_start() {
  exec python3 -I -c '
import os, sys
out, cwd, cmd = sys.argv[1], sys.argv[2], sys.argv[3:]
try:
    fd = os.open(out, os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK, 0o644)
    os.set_blocking(fd, True)
except OSError:
    fd = os.open("/dev/null", os.O_WRONLY)
os.dup2(fd, 1); os.dup2(fd, 2)
os.chdir(cwd)
os.setsid()
os.execv(cmd[0], cmd)' "$@"
}

egl_drain() {
  local cwd="$1" last="${2:-}" root f p t k b u text rc s="${EGRESS_LAUNCH_READ_S:-5}" n="${EGRESS_LAUNCH_MAX_BYTES:-2048}"
  root=$(_egl_root)
  [[ "$s" =~ ^[1-9][0-9]*$ ]] || s=5
  [[ "$n" =~ ^[1-9][0-9]*$ ]] || n=2048
  for f in ./req.*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    p=""; t=""; k=""; b=""; u=""
    if [ -f "$f" ] && [ ! -L "$f" ]; then
      rc=0; text=$(timeout "$s" head -c "$n" -- "$f" 2>/dev/null | tr -d '\0'; exit "${PIPESTATUS[0]}") || rc=$?
      if [ "$rc" = 124 ]; then
        [ -n "$last" ] || continue
        rm -f -- "$f"; _egl_log "lost: a request could not be read in $s s"; continue
      fi
      { IFS= read -r p; IFS= read -r t; IFS= read -r k; IFS= read -r b; IFS= read -r u; } <<<"$text"
    fi
    # Gone before the launch: one request can never start two builds.
    rm -rf -- "$f" 2>/dev/null; [ ! -e "$f" ] || continue
    if _egl_valid "$p" "$t" "$k" "$b" "$u"; then
      if [ -z "$("$root/bin/fleet-conf.sh" "$p" repo 2>/dev/null)" ]; then EGL_WHY=unknown-project
      elif [ "$p" != "${PROJECT:-}" ] && [ -n "$("$root/bin/fleet-conf.sh" "${PROJECT:-}" repo 2>/dev/null)" ]; then EGL_WHY=other-project; fi
    fi
    if [ -n "$EGL_WHY" ]; then _egl_log "refused: $EGL_WHY"; continue; fi
    _egl_log "$p $k (ticket $t)${b:+ stacked on $b}"
    # Orphaned and in its own session: it outlives this call and its kill.
    (
      unset STACK_BASE STACK_PARENT_PR HARNESS_LAUNCH_REQ EGRESS_LAUNCH_READ_S EGRESS_LAUNCH_MAX_BYTES EGRESS_LOG_KEEP_DAYS
      [ -z "$b" ] || export STACK_BASE="$b"
      [ -z "$u" ] || export STACK_PARENT_PR="$u"
      ( _egl_start "$root/logs/$p.$(printf '%s' "$k" | tr 'A-Z' 'a-z')-build.out" "$cwd" "$root/bin/run-build.sh" "$p" "$t" "$k" ) </dev/null >/dev/null 2>&1 &
    )
  done
  return 0
}

egl_watch() {
  local parent="$1" cwd="$2" n stop=0
  trap 'stop=1' TERM
  # No lock, pipe or log of the caller may live on in a build started here.
  for n in /proc/"$BASHPID"/fd/*; do
    n="${n##*/}"; case "$n" in 0|1|2|255|*[!0-9]*) ;; *) eval "exec $n>&-" 2>/dev/null ;; esac
  done
  while [ "$stop" = 0 ] && kill -0 "$parent" 2>/dev/null; do
    # Only the build pipelines' own argv: another process may carry a secret.
    rm -f ./ps.new
    ( set -C; ps -ww -eo args= | awk '$1 ~ /(^|\/)bash$/ && $2 ~ /(^|\/)bin\/run-build\.sh$/ {print $1, $2, $3, $4, $5}' > ./ps.new ) 2>/dev/null \
      && mv -T ./ps.new ./ps 2>/dev/null
    egl_drain "$cwd"
    sleep 1
  done
  egl_drain "$cwd" last
}
