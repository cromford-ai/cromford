#!/bin/bash
# shellcheck shell=bash
# bin/lib/unpriv-run.sh — the one unprivileged runner for PR code (BH-11957).
# Sourced, never executed. No side effect at source time but its own globals.
#
# WHY. A PR's package.json scripts, test files and workflow steps are code that
# nobody has reviewed yet. They ran as root beside the box's env files
# (bin/ci-local.sh, the suite run, the reproduction gate, the pool rebase). Here
# they run as another user, on a snapshot, with a clean environment, in their
# own PID and mount namespaces.
#
# THE ONE RULE: rc 125 means "not isolated", and then the command did not run.
# There is no fallback to root. A caller records 125 as could-not-run: it is
# never a pass and never a red. A command's own 125 is returned as 1.
#
# WHAT THE COMMAND GETS
#   user       UPR_USER (default nobody). uid 0 is refused. No new privileges.
#   env        PATH, HOME, TMPDIR, LANG and the NAME=VALUE words of UPR_ENV.
#              A name that holds TOKEN, SECRET, KEY or PASSWORD is refused unless
#              its value is empty. So is a *DATABASE_URL or *DIRECT_URL whose host
#              is not loopback. A refusal is rc 125.
#   processes  its own PID namespace with its own /proc: it sees no process of
#              the box, and nothing it starts outlives it.
#   fds        stdin is /dev/null; only stdout and stderr are inherited.
#   node_modules  a read-only bind of the source copy. .prisma, @prisma/client,
#              .cache, .vite, .vite-temp, .vitest and .tmp are writable copies bound over it, so
#              `prisma generate` works and never writes the shared install.
#
# FUNCTIONS
#   upr_run <root> <workdir> <timeout s|0> <cmd...>
#       Runs <cmd> in <workdir>, which is <root> or under it. <root> is handed to
#       the user the first time only (_upr_give). 0 = no time limit: the caller's
#       stall watch is the stop. 124 = timed out.
#   upr_prep <same>; upr_go; upr_rc <rc>
#       The three parts of upr_run, for a caller that needs the pid: upr_prep in
#       its own shell, `( upr_go ) & wait`, then upr_rc maps the wait's rc. TERM
#       to that pid ends the whole run.
#   upr_treeish <dir>
#       Prints a tree-ish of <dir>: HEAD when the tree is clean, else a tree
#       object of the working tree (tracked and untracked, never git-ignored).
#   upr_snapshot <src> <tree-ish> <dest> [base] [base-ref]
#       <tree-ish> as a new git repo in <dest> (its own object pack: no hard links,
#       no remote, no config, no history). With [base] it holds two commits, `base` then `head`,
#       and refs/remotes/origin/main (and origin/[base-ref]) point at `base`. The
#       head commit's message holds the messages of base..<tree-ish>. The same
#       input gives the same commit ids.
#   upr_deps <src> <tree>
#       Adds each node_modules of <src> (and .venv, venv) to UPR_BINDS. When
#       UPR_DEPS holds relative paths, only those.
#   upr_open <src> [tree-ish] [base] [base-ref]; upr_close
#       A snapshot of <src> with its deps. Sets UPR_U (root-owned), UPR_ROOT and
#       UPR_TREE. upr_close removes it: the caller's exit trap calls it.
#   upr_rm <dir>
#       rm -rf of a tree the user owns; it also works inside the egress fence.
#   upr_cmd <timeout s|0> [env] [-u NAME] [NAME=VALUE]... <cmd...>
#       upr_run in the open snapshot. A leading `env` prefix is read as UPR_ENV
#       words (a -u matters in the test mode only: the environment is clean).
#   upr_pass [NAME...]
#       Adds the caller's own value of each name that is set to UPR_ENV. No name:
#       CI, NODE_OPTIONS, NODE_ENV, TZ and HARNESS_TEST_SANDBOX.
#   upr_base <src> <ref>
#       Prints the merge base of <ref> and HEAD, or nothing: upr_open's [base].
#
# INPUT GLOBALS (arrays unless said)
#   UPR_ENV    NAME=VALUE words for the command.
#   UPR_BINDS  triples: ro|rw, source, target.
#   UPR_WRAP   a prefix that runs as root inside the namespaces and starts the
#              command: EG_WRAP of bin/lib/egress.sh. Its proxy env is kept.
#   UPR_FWD    (string) "<port> <unix socket>": 127.0.0.1:<port> inside a UPR_WRAP
#              network namespace reaches that socket (the throwaway Postgres).
#   UPR_NAME, UPR_DOT  (strings) the error prefix and the HOME/TMPDIR dir prefix.
#   HARNESS_SUITE_PROGRESS_FILE  when set, that file is bound into the namespace
#              and handed to the user, so the stall watch reads it live.
#
# THE TEST MODE. UPR_USER=self with UPR_SANDBOX=1 runs as the caller. It needs
# both, and only tests/lib/scratch.sh and cpv_run_unpriv's own sandbox mode set
# them. UPR_SELF_ENV=1 then also keeps the caller's environment, for the fake
# npm and git of a suite. It uses the namespaces when this box gives them.
#
# Root: no path of its own. egress-proxy.py is read beside this lib.

_UPR_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)
UPR_ENV=(); UPR_DEPS=(); _UPR_UNSET=(); UPR_BINDS=(); UPR_WRAP=(); UPR_FWD=""
UPR_U=""; UPR_ROOT=""; UPR_TREE=""; UPR_CMD=(); UPR_MARK=""; UPR_WD=""
_UPR_PRIV=(); _UPR_NS=(); _UPR_UID=""; _UPR_GID=""; _UPR_MAP=0

_upr_say() { echo "${UPR_NAME:-upr_run}: $*" >&2; }

# upr_check — who runs the command, and can this box isolate it? Sets _UPR_UID,
# _UPR_GID, _UPR_PRIV (the setpriv prefix) and _UPR_NS (the unshare prefix).
upr_check() {
  local who="${UPR_USER:-nobody}"   # fallback: knob UPR_USER, catalog/lanes.d/_lib.unpriv-run.json
  local pidns=(unshare --pid --fork --kill-child --mount-proc --)
  local userns=(unshare --user --map-root-user --pid --fork --kill-child --mount-proc --)
  local mapns=(unshare --user --keep-caps -- bash -c "$_UPR_PM" upr-map "${pidns[@]}")
  _UPR_PRIV=(); _UPR_NS=(); _UPR_UID=""; _UPR_GID=""; _UPR_MAP=0
  if [ "$who" = self ]; then
    [ "${UPR_SANDBOX:-}" = 1 ] || { _upr_say "user 'self' is for the test sandbox only"; return 125; }
    _UPR_UID=$(id -u); _UPR_GID=$(id -g)
    if "${pidns[@]}" true >/dev/null 2>&1; then _UPR_NS=("${pidns[@]}")
    elif "${userns[@]}" true >/dev/null 2>&1; then _UPR_NS=("${userns[@]}")
    else _upr_say "self mode without a PID namespace (test sandbox)"; fi
    return 0
  fi
  [ "$(id -u)" = 0 ] || { _upr_say "not root, so the command cannot drop to '$who'"; return 125; }
  command -v setpriv >/dev/null 2>&1 || { _upr_say "setpriv is not installed"; return 125; }
  _UPR_UID=$(id -u "$who" 2>/dev/null) && _UPR_GID=$(id -g "$who" 2>/dev/null) \
    || { _upr_say "there is no user '$who'"; return 125; }
  [ "$_UPR_UID" != 0 ] || { _upr_say "user '$who' is uid 0"; return 125; }
  _UPR_PRIV=(setpriv --reuid="$_UPR_UID" --regid="$_UPR_GID" --clear-groups --no-new-privs)
  "${_UPR_PRIV[@]}" true >/dev/null 2>&1 || { _upr_say "setpriv cannot switch to '$who' here"; return 125; }
  if command -v unshare >/dev/null 2>&1; then
    if "${pidns[@]}" true >/dev/null 2>&1; then _UPR_NS=("${pidns[@]}"); return 0; fi
    # Root without CAP_SYS_ADMIN (an agent session inside the egress fence): a
    # user namespace of its own, with uids 0-65535 mapped to themselves. It gives
    # no right over the namespaces that exist, so the fence stays closed.
    if bash -c "$_UPR_P0" upr-sup 1 "${mapns[@]}" "${_UPR_PRIV[@]}" true >/dev/null 2>&1 </dev/null; then
      _UPR_NS=("${mapns[@]}"); _UPR_MAP=1; return 0
    fi
  fi
  _upr_say "this box cannot start a PID namespace (unshare --pid refused), so the command cannot be isolated"; return 125
}

# _upr_url_local <url> — rc 0 when the URL's host is this machine. Clients do not
# agree on where the userinfo ends (libpq: the first @, and a ? or # before it is
# userinfo), so a URL they can read in two ways is refused. libpq also lets a
# query name another host.
_upr_url_local() {
  local a="$1"
  case "$a" in ''|file:*) return 0 ;; *://*) ;; *) return 1 ;; esac
  case "$a" in *[?\&]host=*|*[?\&]hostaddr=*|*[?\&]service=*|*%68*|*\\*) return 1 ;; esac
  a=${a#*://}
  case "${a%%/*}" in *@*@*|*[?#]*@*) return 1 ;; esac
  a=${a%%[/?#]*}; a=${a##*@}
  [[ "$a" =~ ^(127\.0\.0\.1|localhost|\[::1\])(:[0-9]{1,5})?$ ]]
}

# upr_env_ok <NAME=VALUE> — rc 0 when the word may reach PR code.
upr_env_ok() {
  local n="${1%%=*}" v="${1#*=}" u
  [ "$1" != "$n" ] && [[ "$n" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || { _upr_say "'$n' is not a NAME=VALUE word"; return 125; }
  u=$(printf '%s' "$n" | tr '[:lower:]' '[:upper:]')
  case "$u" in
    *DATABASE_URL*|*DIRECT_URL*)
      _upr_url_local "$v" || { _upr_say "$n names a host that is not loopback, so it is refused"; return 125; } ;;
    *TOKEN*|*SECRET*|*KEY*|*PASSWORD*)
      [ -z "$v" ] || { _upr_say "$n is a secret-shaped name, so it is refused"; return 125; } ;;
  esac
  return 0
}

# The supervisor, outside the namespaces. It writes the uid map (mode 1), and it
# makes TERM work: `unshare --fork` blocks TERM, so the supervisor sends it to the
# namespace's first process, and 8 s later kills that process and with it all.
# shellcheck disable=SC2016
# The graces of 5, 8 and 10 s and the 30 s margin below only order the kills of one
# stop. They do not limit how long a command may run, so they are no knobs.
_UPR_P0='
map=$1; shift
"$@" & c=$!; k=""
term() {
  local p=$c me; me=$(readlink /proc/self/ns/pid)
  while [ -n "$p" ] && [ "$(readlink "/proc/$p/ns/pid")" = "$me" ]; do p=$(pgrep -P "$p" | head -n 1); done
  [ -n "$p" ] || p=$c
  kill -TERM "$p" 2>/dev/null
  [ -n "$k" ] || { ( sleep 8; kill -KILL "$p" "$c" ) >/dev/null 2>&1 & k=$!; }
}
trap term TERM INT
if [ "$map" = 1 ]; then
  me=$(readlink /proc/self/ns/user); i=0
  while [ "$(readlink "/proc/$c/ns/user")" = "$me" ] && [ "$i" -lt 100 ]; do sleep 0.05; i=$((i + 1)); done
  { echo "0 0 65536" > "/proc/$c/uid_map" && echo "0 0 65536" > "/proc/$c/gid_map"; } 2>/dev/null || kill -KILL "$c"
fi
while :; do wait "$c"; r=$?; kill -0 "$c" 2>/dev/null || break; done
[ -z "$k" ] || kill "$k" 2>/dev/null
exit "$r"'
# Inside a new user namespace: wait for the map. --keep-caps carries root's rights
# in that namespace over the exec: the fence sets no new privileges, and then an
# exec gives none back.
# shellcheck disable=SC2016
_UPR_PM='
for i in $(seq 1 100); do read -r _ < /proc/self/gid_map && exec "$@"; sleep 0.05; done
exit 125'
# The namespace's first process, as root: close the inherited fds, make the
# binds, then start the wrap (or the second part). Every failure is 125. A
# target that is not its own real path was moved by the PR's code: refused.
# A traced caller (the CI shards) comes first: with its trace fd closed, bash
# would trace to stderr, and that is the output of the command.
# shellcheck disable=SC2016
_UPR_P1='
[ -z "${BASH_XTRACEFD:-}" ] || { set +x; unset BASH_ENV BASH_XTRACEFD; }
for f in /proc/self/fd/*; do f=${f##*/}; [ "$f" -gt 2 ] 2>/dev/null && { exec {f}>&-; } 2>/dev/null; done
n=$1; shift
while [ "$n" -gt 0 ]; do
  [ "$(realpath -e -- "$3" 2>/dev/null)" = "$3" ] || { echo "upr: the mount point $3 is missing or moved" >&2; exit 125; }
  mount --bind -- "$2" "$3" || { echo "upr: cannot bind $3" >&2; exit 125; }
  [ "$1" = rw ] || mount -o remount,bind,ro -- "$3" || { echo "upr: cannot make $3 read-only" >&2; exit 125; }
  shift 3; n=$((n - 1))
done
exec "$@"'
# The second part, still as root: the loopback forwarder, then the command as
# the user. It writes the marker just before it starts the command: no marker
# is 125 (upr_rc). It stays the parent, so TERM ends the command, and in 5 s
# the namespace.
# shellcheck disable=SC2016
_UPR_P2='
mark=$1 to=$2 fwd=$3 py=$4 wrapped=$5 clean=$6 np=$7; shift 7
priv=(); while [ "$np" -gt 0 ]; do priv+=("$1"); shift; np=$((np - 1)); done
e=(); while [ "$1" != -- ]; do e+=("$1"); shift; done; shift
if [ "$wrapped" = 1 ]; then
  for k in HTTPS_PROXY HTTP_PROXY https_proxy http_proxy npm_config_https_proxy npm_config_proxy NO_PROXY no_proxy; do
    [ -n "${!k:-}" ] && e+=("$k=${!k}")
  done
fi
if [ -n "$fwd" ]; then
  python3 -B "$py" fwd --listen "127.0.0.1:${fwd%% *}" --sock "${fwd#* }" --port-file "$mark.port" </dev/null >/dev/null 2>&1 &
  for i in $(seq 1 50); do [ -s "$mark.port" ] && break; sleep 0.1; done
  [ -s "$mark.port" ] || { echo "upr: the loopback forwarder did not start" >&2; exit 125; }
fi
t=(); [ "$to" = 0 ] || t=(timeout -k 5 "$to")
i=(); [ "$clean" = 1 ] && i=(-i)
echo started > "$mark" || exit 125
"${t[@]}" "${priv[@]}" env --default-signal=INT --default-signal=QUIT "${i[@]}" "${e[@]}" "$@" </dev/null & c=$!
trap "kill -TERM $c 2>/dev/null; ( sleep 5; kill -KILL $c ) >/dev/null 2>&1 &" TERM INT
while :; do wait "$c"; r=$?; kill -0 "$c" 2>/dev/null || break; done
[ "$r" != 125 ] || r=1
exit "$r"'

# _upr_give <root> — ONE hand-over of the tree to the user (BH-11957). A second
# chown -R would follow a hard link that the PR's code planted, and give it a
# file of root. The record is an empty file of this caller beside the tree, named
# by the tree's device and inode; removing the parent dir removes it. rc 125:
#   - a file with more than one link that another user owns: the tree is refused,
#     before the first command and before each later one;
#   - a tree the user owns with no record: somebody else filled it.
# A tree of this caller is handed over whatever an old record says (inodes are
# used again): only root can give a dir, so this one was never handed over.
_upr_give() {
  local root="$1" me own key rec odd
  me=$(id -u)
  [ "$_UPR_UID" != "$me" ] || return 0   # the test mode: nothing changes hands
  own=$(stat -c %u -- "$root") && key=$(stat -c %d.%i -- "$root") || { _upr_say "could not read $root"; return 125; }
  rec="$(dirname -- "$root")/.upr-own.$key"
  odd=$(find "$root" -type f -links +1 ! -uid "$_UPR_UID" -print -quit 2>/dev/null) || { _upr_say "could not check the links in $root"; return 125; }
  [ -z "$odd" ] || { _upr_say "${odd#"$root"/} is a hard link to a file of another user, so the tree is refused"; return 125; }
  if [ "$own" = "$_UPR_UID" ]; then
    [ -f "$rec" ] && [ ! -L "$rec" ] && [ -O "$rec" ] && return 0
    _upr_say "$root belongs to uid $_UPR_UID and there is no record of a hand-over, so the tree is refused"; return 125
  fi
  # noclobber: a new file, never a write through a link somebody left there.
  chown -hR "$_UPR_UID:$_UPR_GID" "$root" && rm -f -- "$rec" && ( set -C; : > "$rec" ) 2>/dev/null \
    || { _upr_say "could not hand $root to uid $_UPR_UID"; return 125; }
}

upr_prep() {
  local root="${1:-}" wd="${2:-}" to="${3:-}" kv dot="${UPR_DOT:-.upr}" binds=() ns=() e=() clean=1 side="${HARNESS_SUITE_PROGRESS_FILE:-}"
  UPR_CMD=(); UPR_MARK=""; UPR_WD="$wd"
  shift 3 2>/dev/null || { _upr_say "bad arguments"; return 125; }
  [ -d "$root" ] && [ -d "$wd" ] && [ "$#" -gt 0 ] || { _upr_say "bad arguments"; return 125; }
  case "$to" in ''|*[!0-9]*) _upr_say "bad arguments"; return 125 ;; esac
  for kv in ${UPR_ENV[@]+"${UPR_ENV[@]}"}; do upr_env_ok "$kv" || return 125; done
  upr_check || return 125
  mkdir -p "$root/$dot-home" "$root/$dot-tmp" || return 125
  _upr_give "$root" || return 125
  ${_UPR_PRIV[@]+"${_UPR_PRIV[@]}"} test -w "$wd" 2>/dev/null || { _upr_say "'${UPR_USER:-nobody}' cannot write $wd"; return 125; }
  e=("PATH=$PATH" "HOME=$root/$dot-home" "TMPDIR=$root/$dot-tmp" LANG=C.UTF-8)
  [ "${UPR_USER:-nobody}" = self ] && [ "${UPR_SELF_ENV:-}" = 1 ] && { clean=0; e=(${_UPR_UNSET[@]+"${_UPR_UNSET[@]}"} "TMPDIR=$root/$dot-tmp"); }
  e+=(${UPR_ENV[@]+"${UPR_ENV[@]}"})
  if [ "${#_UPR_NS[@]}" -gt 0 ]; then
    ns=("${_UPR_NS[@]}"); binds=(${UPR_BINDS[@]+"${UPR_BINDS[@]}"})
    # The side file itself is bound in: the watch reads it live, and root never
    # opens a path that the PR's code can replace.
    if [ -n "$side" ] && [ -f "$side" ] && [ -n "$UPR_U" ] && [ -f "$UPR_U/progress" ]; then
      chown "$_UPR_UID:$_UPR_GID" "$side" || return 125
      binds+=(rw "$side" "$UPR_U/progress"); side="$UPR_U/progress"
    fi
  fi
  [ -z "$side" ] || e+=("HARNESS_SUITE_PROGRESS_FILE=$side")
  UPR_MARK=$(mktemp "${UPR_U:-${TMPDIR:-/tmp}}/upr-mark.XXXXXX") || { UPR_MARK=""; _upr_say "no marker file"; return 125; }
  # The outer limit is the backstop; the inner one runs as root, so the
  # command cannot end it.
  UPR_CMD=(bash -c "$_UPR_P0" upr-sup "$_UPR_MAP" ${ns[@]+"${ns[@]}"})
  [ "$to" = 0 ] || UPR_CMD+=(timeout -k 10 "$((to + 30))")
  UPR_CMD+=(bash -c "$_UPR_P1" upr-ns "$(( ${#binds[@]} / 3 ))" ${binds[@]+"${binds[@]}"}
            ${UPR_WRAP[@]+"${UPR_WRAP[@]}"} bash -c "$_UPR_P2" upr-cmd "$UPR_MARK" "$to" "$UPR_FWD" "${_UPR_LIB%/lib}/egress-proxy.py"
            "$([ "${#UPR_WRAP[@]}" -gt 0 ] && echo 1 || echo 0)" "$clean" "${#_UPR_PRIV[@]}" ${_UPR_PRIV[@]+"${_UPR_PRIV[@]}"}
            "${e[@]}" -- "$@")
}

upr_go() { cd "$UPR_WD" && exec "${UPR_CMD[@]}" </dev/null; }

upr_rc() {
  local rc="${1:-125}" m=""
  [ -z "$UPR_MARK" ] || { m=$(cat "$UPR_MARK" 2>/dev/null); rm -f -- "$UPR_MARK" "$UPR_MARK.port"; UPR_MARK=""; }
  [ "$m" = started ] || { _upr_say "the command did not start isolated (rc $rc)"; return 125; }
  [ "$rc" != 125 ] || rc=1
  return "$rc"
}

upr_run() {
  local rc
  upr_prep "$@" || return 125
  ( upr_go ); rc=$?
  upr_rc "$rc"
}

# --- the snapshot -------------------------------------------------------------

# _upr_git <args> — git for the snapshot: no hook, no box config, and none of a
# caller's GIT_DIR or index.
_upr_git() {
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 \
    git -c core.hooksPath=/dev/null -c user.email=unpriv-run@harness -c user.name=unpriv-run -c commit.gpgsign=false -c gc.auto=0 "$@"
}

upr_treeish() {
  local d="${1:-.}" top idx t rc dirty
  top=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null) && [ "$top" = "$(cd "$d" && pwd -P)" ] || return 1
  # A status that cannot be read is no answer, and never "clean".
  dirty=$(git -C "$d" status --porcelain 2>/dev/null) || return 1
  if git -C "$d" rev-parse -q --verify 'HEAD^{commit}' >/dev/null && [ -z "$dirty" ]; then
    git -C "$d" rev-parse HEAD; return
  fi
  idx=$(mktemp -d "${TMPDIR:-/tmp}/upr-idx.XXXXXX") || return 1
  { ! git -C "$d" rev-parse -q --verify 'HEAD^{commit}' >/dev/null || GIT_INDEX_FILE="$idx/i" git -C "$d" read-tree HEAD; } \
    && GIT_INDEX_FILE="$idx/i" git -C "$d" add -A -- . ':(exclude,glob)**/node_modules/**' ':(exclude,glob)**/node_modules' \
         ':(exclude).venv' ':(exclude)venv' >/dev/null 2>&1 \
    && t=$(GIT_INDEX_FILE="$idx/i" git -C "$d" write-tree); rc=$?
  rm -rf -- "$idx"
  [ "$rc" = 0 ] && [ -n "$t" ] && printf '%s\n' "$t"
}

upr_snapshot() {
  local src="${1:-}" head="${2:-}" d="${3:-}" base="${4:-}" ref="${5:-main}" when ht bt="" c="" m ps
  [ -d "$src" ] && [ -n "$head" ] && [ -n "$d" ] && [ ! -e "$d/.git" ] || { _upr_say "bad snapshot arguments"; return 125; }
  ht=$(git -C "$src" rev-parse -q --verify "$head^{tree}") && { [ -z "$base" ] || bt=$(git -C "$src" rev-parse -q --verify "$base^{tree}"); } \
    || { _upr_say "$head or $base is no tree in $src"; return 125; }
  mkdir -p "$d" && _upr_git -C "$d" init -q || { _upr_say "could not git-init the snapshot"; return 125; }
  # The objects of the two trees and nothing else: no history, no other branch.
  printf '%s\n' "$ht" $bt | git -C "$src" pack-objects -q --revs --stdout --window=0 --delta-base-offset 2>/dev/null \
    | _upr_git -C "$d" index-pack --stdin >/dev/null 2>&1; ps="${PIPESTATUS[*]}"
  [ "$ps" = "0 0 0" ] || { _upr_say "could not copy the objects of $head (pack|index: $ps)"; return 125; }
  when=$(git -C "$src" log -1 --format=%ct "${base:-$head}" 2>/dev/null) || when=0
  local -x GIT_AUTHOR_DATE="@${when:-0} +0000" GIT_COMMITTER_DATE="@${when:-0} +0000"
  if [ -n "$bt" ]; then
    c=$(_upr_git -C "$d" commit-tree -m base "$bt") && _upr_git -C "$d" update-ref refs/remotes/origin/main "$c" \
      && _upr_git -C "$d" update-ref "refs/remotes/origin/$ref" "$c" || { _upr_say "could not commit the snapshot's base"; return 125; }
  fi
  m=$(echo head; echo; [ -z "$base" ] || git -C "$src" log --format=%B "$base..$head" 2>/dev/null)
  c=$(_upr_git -C "$d" commit-tree ${c:+-p "$c"} "$ht" <<<"$m") && _upr_git -C "$d" -c checkout.workers=0 reset -q --hard "$c" \
    || { _upr_say "could not commit the snapshot's head"; return 125; }
}

# _upr_rw <source dir> <target dir under the read-only bind> — a writable copy.
_upr_rw() {
  local c
  c=$(mktemp -d "$UPR_ROOT/rw.XXXXXX") && { [ ! -d "$1" ] || cp -a --no-preserve=links --reflink=auto -- "$1/." "$c/"; } || return 1
  UPR_BINDS+=(rw "$c" "$2")
}

upr_deps() {
  local src="$1" tree="$2" rel s d x r
  src=$(cd "$src" && pwd -P) || return 125
  while IFS= read -r -d '' rel; do
    rel=${rel#"$src"/}; d="$tree/$rel"
    [ "${#UPR_DEPS[@]}" = 0 ] || case $'\n'"$(printf '%s\n' "${UPR_DEPS[@]}")"$'\n' in *$'\n'"$rel"$'\n'*) ;; *) continue ;; esac
    [ -d "$src/$rel" ] && [ -d "${d%/*}" ] && [ ! -e "$d" ] && [ ! -L "$d" ] || continue
    # The parent must be its own real path: a PR can commit packages/x as a link.
    [ "$(realpath -e -- "${d%/*}")" = "${d%/*}" ] || continue
    s=$(realpath -e -- "$src/$rel") || continue
    if [ "${#_UPR_NS[@]}" = 0 ]; then ln -s -- "$s" "$d" || return 125; continue; fi
    mkdir -- "$d" || return 125
    UPR_BINDS+=(ro "$s" "$d")
    case "$rel" in *node_modules) ;; *) continue ;; esac
    # A mount point must exist under a read-only bind. An empty cache dir in the
    # install is the only thing made there.
    for x in .prisma .cache .vite .vite-temp .vitest .tmp; do
      [ -d "$s/$x" ] || mkdir -- "$s/$x" 2>/dev/null || continue
      _upr_rw "$s/$x" "$d/$x" || return 125
    done
    # npm keeps the client at the top, pnpm in .pnpm/@prisma+client*/node_modules.
    for x in "$s"/@prisma/client "$s"/.pnpm/@prisma+client*/node_modules/.prisma "$s"/.pnpm/@prisma+client*/node_modules/@prisma/client; do
      [ -d "$x" ] && [ ! -L "$x" ] || continue
      r=${x#"$s"/}; _upr_rw "$x" "$d/$r" || return 125
    done
  done < <(find "$src" -mindepth 1 -maxdepth 5 \( -name .git -prune \) -o \( \( -name node_modules -o -path "$src/.venv" -o -path "$src/venv" \) -prune -print0 \) 2>/dev/null)
}

# _upr_base — the dir a snapshot goes under: TMPDIR when the user can enter it,
# else /tmp (/root is mode 700).
_upr_base() {
  local b
  for b in "${TMPDIR:-/tmp}" /tmp; do
    [ -d "$b" ] && ${_UPR_PRIV[@]+"${_UPR_PRIV[@]}"} test -x "$b/." 2>/dev/null && { realpath -e -- "$b"; return; }
  done
  return 1
}

# upr_new — an empty UPR_U (root-owned, others can enter it) and UPR_ROOT.
upr_new() {
  local b
  UPR_BINDS=(); UPR_U=""; UPR_ROOT=""; UPR_TREE=""
  upr_check || return 125
  b=$(_upr_base) && UPR_U=$(mktemp -d "$b/upr.XXXXXX") || { UPR_U=""; _upr_say "no snapshot dir"; return 125; }
  UPR_ROOT="$UPR_U/r"; UPR_TREE="$UPR_ROOT/tree"
  chmod 755 "$UPR_U" && mkdir "$UPR_ROOT" && : > "$UPR_U/progress" || { upr_close; return 125; }
}

upr_open() {
  local src="${1:-.}" head="${2:-}" base="${3:-}" ref="${4:-main}"
  upr_new || return 125
  if [ -z "$head" ] && ! head=$(upr_treeish "$src"); then
    # A suite's fixture dir that is no git repo runs in place, in test mode only.
    if [ "${UPR_USER:-}" = self ] && [ "${UPR_SELF_ENV:-}" = 1 ]; then
      UPR_TREE=$(cd "$src" && pwd); return 0
    fi
    upr_close; _upr_say "$src is not a readable git work tree"; return 125
  fi
  upr_snapshot "$src" "$head" "$UPR_TREE" "$base" "$ref" && upr_deps "$src" "$UPR_TREE" || { upr_close; return 125; }
}

# upr_rm <dir> — rm -rf of a tree that another user owns. Root inside the egress
# fence has no CAP_DAC_OVERRIDE, so it cannot remove a file from a directory of
# the user. It takes the directories back first (never the files: a hard link
# could name a file of somebody else).
upr_rm() {
  rm -rf -- "$1" 2>/dev/null && return 0
  find "$1" -type d -exec chown -h "$(id -u)" {} \; -exec chmod u+rwx {} \; 2>/dev/null
  rm -rf -- "$1"
}
upr_close() {
  case "${UPR_U:-}" in */upr.??????) upr_rm "$UPR_U" ;; esac
  UPR_U=""; UPR_ROOT=""; UPR_TREE=""; UPR_BINDS=()
}

upr_pass() {
  local n
  [ "$#" -gt 0 ] || set -- CI NODE_OPTIONS NODE_ENV TZ HARNESS_TEST_SANDBOX
  for n in "$@"; do [ -z "${!n+x}" ] || UPR_ENV+=("$n=${!n}"); done
}

upr_base() { [ -z "${2:-}" ] || git -C "$1" merge-base "$2" HEAD 2>/dev/null || true; }

upr_cmd() {
  local to="${1:-0}" words=(${UPR_ENV[@]+"${UPR_ENV[@]}"}) unset_=(); shift
  if [ "${1:-}" = env ]; then
    shift
    while [ "$#" -gt 0 ]; do
      case "$1" in -u) unset_+=(-u "$2"); shift 2 ;; [A-Za-z_]*=*) words+=("$1"); shift ;; *) break ;; esac
    done
  fi
  [ -n "$UPR_ROOT" ] || { _upr_say "no snapshot is open"; return 125; }
  local UPR_ENV _UPR_UNSET; UPR_ENV=(${words[@]+"${words[@]}"}); _UPR_UNSET=(${unset_[@]+"${unset_[@]}"})
  upr_run "$UPR_ROOT" "$UPR_TREE" "$to" "$@"
}
