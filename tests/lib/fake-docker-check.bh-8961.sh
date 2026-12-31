#!/bin/bash
# tests/lib/fake-docker-check.bh-8961.sh — the `docker` seam of bin/run-check.sh
# for tests/run-check.bh-8961-test.sh. The suite puts it on PATH as `docker`.
# It never talks to a docker daemon. Every call appends its argv to
# $FAKE_DOCKER_LOG as one line.
#
#   info                  rc 1 when $FAKE_DOCKER_NO_DAEMON exists, else rc 0
#   image inspect <img>   rc 1 when $FAKE_DOCKER_NO_IMAGE exists, else rc 0
#   run [opts] <img> <argv...>
#                         Needs --rm, --name, one -v <dir>:/work, one
#                         -v <dir>/.git:/work/.git:ro, one
#                         -v <file>:/check/cmd.sh:ro, -w /work, --user
#                         65534:65534, --cap-drop ALL and --security-opt
#                         no-new-privileges (BH-11957), else rc 125.
#                         Runs <argv> with /check/cmd.sh read as the mounted
#                         file, in <dir>, in a new session, under `env -i` with
#                         the -e NAME=VALUE words (no other variable of the
#                         caller reaches it), with PATH set to a dir whose `sleep`
#                         sleeps for its argument / $FAKE_DOCKER_TIME_SCALE
#                         (default 1). The session id goes to
#                         $FAKE_DOCKER_STATE/<name>.pid while it runs. A TERM
#                         to this process kills the session; rc 143.
#   rm -f <name>          kills that session (KILL), rc 0
#   ps                    the names whose session still runs, one per line
set -uo pipefail
printf '%s\n' "$*" >> "${FAKE_DOCKER_LOG:?}"
STATE="${FAKE_DOCKER_STATE:?}"
mkdir -p "$STATE"
case "${1:-}" in
  info) [ -e "${FAKE_DOCKER_NO_DAEMON:-/nonexistent}" ] && exit 1; exit 0 ;;
  image)
    [ "${2:-}" = inspect ] || exit 1
    [ -e "${FAKE_DOCKER_NO_IMAGE:-/nonexistent}" ] && exit 1
    exit 0 ;;
  rm)
    shift
    [ "${1:-}" = -f ] && shift
    for n in "$@"; do
      if [ -f "$STATE/$n.pid" ]; then
        kill -KILL -- "-$(cat "$STATE/$n.pid")" 2>/dev/null
        rm -f "$STATE/$n.pid"
      fi
    done
    exit 0 ;;
  ps)
    for f in "$STATE"/*.pid; do
      [ -f "$f" ] || continue
      kill -0 -- "-$(cat "$f")" 2>/dev/null && basename "$f" .pid
    done
    exit 0 ;;
  run) shift ;;
  *) exit 1 ;;
esac

[ -e "${FAKE_DOCKER_NO_IMAGE:-/nonexistent}" ] && { echo "fake docker: no such image" >&2; exit 125; }
rm_flag=""; name=""; work=""; cmdfile=""; wdir=""; gitro=""; user=""; caps=""; sec=""; envs=()
while [ $# -gt 0 ]; do
  case "$1" in
    --rm) rm_flag=1; shift ;;
    --name) name="$2"; shift 2 ;;
    --label|--cpus|--network) shift 2 ;;
    --cpus=*|--label=*|--network=*) shift ;;
    -w) wdir="$2"; shift 2 ;;
    --user) user="$2"; shift 2 ;;
    --cap-drop) caps="$2"; shift 2 ;;
    --security-opt) sec="$2"; shift 2 ;;
    -e) case "$2" in *=*) envs+=("$2") ;; *) echo "fake docker: -e $2 would pass a variable of the box" >&2; exit 125 ;; esac; shift 2 ;;
    -v)
      case "$2" in
        *:/work) work="${2%:/work}" ;;
        *:/work/.git:ro) gitro="${2%:/work/.git:ro}" ;;
        *:/check/cmd.sh:ro) cmdfile="${2%:/check/cmd.sh:ro}" ;;
        *) echo "fake docker: unexpected mount $2" >&2; exit 125 ;;
      esac
      shift 2 ;;
    -*) echo "fake docker: unexpected option $1" >&2; exit 125 ;;
    *) break ;;
  esac
done
image="${1:-}"; shift || true
if [ -z "$rm_flag" ] || [ -z "$name" ] || [ -z "$work" ] || [ -z "$cmdfile" ] || [ "$wdir" != /work ] || [ -z "$image" ]; then
  echo "fake docker: run needs --rm, --name, -v <dir>:/work, -v <file>:/check/cmd.sh:ro and -w /work" >&2
  exit 125
fi
if [ "$gitro" != "$work/.git" ] || [ "$user" != 65534:65534 ] || [ "$caps" != ALL ] || [ "$sec" != no-new-privileges ]; then
  echo "fake docker: run needs --user 65534:65534, --cap-drop ALL, --security-opt no-new-privileges and a read-only .git mount" >&2
  exit 125
fi
args=()
for a in "$@"; do [ "$a" = /check/cmd.sh ] && a="$cmdfile"; args+=("$a"); done

shim="$STATE/shim"
mkdir -p "$shim"
cat > "$shim/sleep" <<EOF
#!/bin/bash
exec /bin/sleep "\$(awk -v s="\$1" -v k="${FAKE_DOCKER_TIME_SCALE:-1}" 'BEGIN { printf "%.3f", s / k }')"
EOF
chmod +x "$shim/sleep"

cd "$work" || exit 125
setsid env -i PATH="$shim:/usr/bin:/bin" HOME=/nonexistent "${envs[@]}" "${args[@]}" &
child=$!
echo "$child" > "$STATE/$name.pid"
trap 'kill -KILL -- "-$child" 2>/dev/null; rm -f "$STATE/$name.pid"; exit 143' TERM INT
wait "$child"; rc=$?
rm -f "$STATE/$name.pid"
exit "$rc"
