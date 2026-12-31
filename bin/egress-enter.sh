#!/bin/bash
# bin/egress-enter.sh — the mount half of the egress fence (BH-11957, F329).
#
#   egress-enter.sh <harness root|""> -- <cmd...>
#
# bin/lib/egress.sh starts it as root of a NEW mount namespace (`unshare --mount`)
# and it execs <cmd>, which is `bin/egress-proxy.py inner … -- <the stage>`. A
# network namespace alone does not hold a root process: it can edit a harness
# script, a cron file or a system binary, and the box then runs that code
# outside the fence. So here, before the stage starts:
#
#   read-only   <root>/bin, <root>/catalog, <root>/cron, /etc, /usr, /root/.ssh,
#               /var/spool/cron
#   empty       the env dir: what bin/lib/env-path.sh resolves, <root>/env and
#               /etc/harness/env. A stage uses the variables it was given.
#   pinned      <root> is a mount point, so it cannot be renamed away
#
# Everything else is as before: the work tree, the build dir, ~/.claude, TMPDIR
# and the harness logs, state, flags and locks stay writable. A path that is
# missing is skipped. A symlink is followed: the bind is on the real path.
#
# The stage cannot undo this: `inner` drops CAP_SYS_ADMIN before it starts it, and
# in a user namespace of its own the kernel locks the mounts it inherits.
#
# rc 125 and no command when a mount fails. bin/lib/egress.sh (eg_mechanism) runs
# the same mounts once with `true` first, so a box that cannot make them runs the
# stage unfenced with an alert, and never refuses it.
#
# Root: the first argument and nothing else.
set -u
ROOT="${1-}"
[ "$#" -ge 3 ] && [ "$2" = -- ] || { echo "usage: egress-enter.sh <harness root> -- <cmd...>" >&2; exit 125; }
shift 2
enter_fail() { echo "egress-enter: $*" >&2; exit 125; }

mount --make-rprivate / || enter_fail "cannot make the mounts private"

# ro <path> — a recursive bind of the path on itself, then each mount at or under
# it read-only. The other options of a mount are kept: a user namespace may not
# clear nosuid or nodev, and the remount would fail.
DONE=":"
ro() {
  local p mp opts line table
  p=$(realpath -e -- "$1" 2>/dev/null) || return 0
  case "$DONE" in *":$p:"*) return 0 ;; esac
  DONE="$DONE$p:"
  mount --rbind -- "$p" "$p" || enter_fail "cannot bind $p"
  mapfile -t table < /proc/self/mountinfo
  for line in "${table[@]}"; do
    read -r _ _ _ _ mp opts _ <<<"$line"
    printf -v mp '%b' "$mp"   # mountinfo writes a space as \040
    case "$mp" in "$p"|"$p"/*) ;; *) continue ;; esac
    case ",$opts," in *,ro,*) continue ;; esac
    mount -o "remount,bind,ro${opts#rw}" -- "$mp" || enter_fail "cannot make $mp read-only"
  done
  # Read back: a mount that still takes writes is a failure, not a fence.
  mapfile -t table < <(findmnt -n -o VFS-OPTIONS --target "$p" 2>/dev/null)
  case ",${table[-1]:-}," in *,ro,*) ;; *) enter_fail "$p is not read-only after the remount" ;; esac
}
hide() {
  local p
  p=$(realpath -e -- "$1" 2>/dev/null) && [ -d "$p" ] && [ "$p" != / ] || return 0
  case "$DONE" in *":hide $p:"*) return 0 ;; esac
  DONE="${DONE}hide $p:"
  mount -t tmpfs -o size=1m,mode=700,nosuid,nodev egress-env "$p" || enter_fail "cannot hide $p"
}

ENVD=""
if [ -n "$ROOT" ] && [ -d "$ROOT" ]; then
  ROOT=$(realpath -e -- "$ROOT") || enter_fail "cannot resolve the harness root"
  # shellcheck source=bin/lib/env-path.sh
  . "$(dirname "${BASH_SOURCE[0]}")/lib/env-path.sh" 2>/dev/null && ENVD=$(harness_env_dir "$ROOT")
  mount --rbind -- "$ROOT" "$ROOT" || enter_fail "cannot pin $ROOT"
  for d in bin catalog cron; do ro "$ROOT/$d"; done
fi
for d in /etc /usr /root/.ssh /var/spool/cron; do ro "$d"; done
for d in "$ENVD" "${ROOT:+$ROOT/env}" /etc/harness/env; do [ -z "$d" ] || hide "$d"; done
# The working directory again, by name: the one we hold may lie under a bind.
cd "$PWD" 2>/dev/null || true
exec "$@"
