#!/bin/bash
# shellcheck shell=bash
# bin/lib/pr-tree-run.sh — the one runner for code that comes from a PR's tree
# (BH-11949). Sourced, never executed. Functions only, prefix ptr_.
#
# WHY. The merge lanes run as root beside the fleet's secrets, and they run a
# PR's generators, typecheck and lint drivers. Here that code runs under a uid
# that only this snapshot has, under `env -i` with an allow-list, on a snapshot;
# root reads back only declared plain files. One snapshot, any number of commands,
# one checked copy-back:
#
#   ptr_open "$wt" "$(ptr_trusted_ref "$wt" "$ref")" || return   # sets PTR_W
#   ptr_trust "$cmd" "${paths[@]}" && ptr_run "$PTR_GEN_TIMEOUT_S" "$out" -- bash -c "$cmd" \
#     && ptr_collect "$wt" "${paths[@]}"
#   ptr_close
#
# ptr_open <wt> <trusted-ref>
#   Snapshot <wt> as it stands, an open merge or rebase stop included: the
#   tracked files, HEAD, origin/main, MERGE_HEAD / CHERRY_PICK_HEAD /
#   REBASE_HEAD and the index with its conflict stages. The merge guards of the
#   generators read those; a two-commit snapshot would let them pass and drop a
#   hand edit. Never copied: .git/config, hooks. An open snapshot is closed first.
#   The installed packages come from <wt>/node_modules, or from the directory in
#   PTR_NODE_MODULES when the calling lane sets that as a local around this call
#   (a value in the environment is dropped when this file is sourced). They are
#   copied, never linked.
# ptr_trust <cmd> [declared-path-or-glob...]
#   Put the trusted ref's copy of the generator <cmd> names over the snapshot.
#   Pass the paths that ptr_collect will read: a declared output keeps the PR's
#   bytes, or a hand edit of it is lost before the generator's guard can see it.
#   rc 3 when the PR changed or added a script <cmd> names, or the text of an
#   npm script it runs. See "GENERATOR TRUST" below.
# ptr_run <bound-s> <outfile> [NAME=VALUE ...] -- <cmd...>
#   Run <cmd> in the snapshot; output is appended to <outfile>. Returns the
#   command's rc, except: 124 the bound ended it (only then), and a command that
#   itself exits 124 or 125 is 1, so PR code cannot fake "could not run".
# ptr_tool <ref>
#   Extract bin/ config/ catalog/ of <ref> to PTR_TOOL, root-owned, for a lint
#   driver that judges the snapshot as data.
# ptr_read <path> <dest>
#   One plain file a run wrote (under $PTR_W/tmp or the snapshot), read as the
#   runner user into the root-owned <dest>, at most PTR_OUT_MAX_MB. rc 1 = it is
#   not a readable plain file, and <dest> is gone.
# ptr_ships <wt> <fallback-ref> <script>
#   Does the trusted ref ship <script> as an executable file? rc 0 yes, 1 no
#   (what the PR adds does not count), 2 = there is no trusted ref to ask.
# ptr_judge <wt> <base-ref> <bound-s> <out-dir> <script> [NAME=VALUE ...] -- [args...]
#   Run the trusted ref's copy of a lint driver on a snapshot of <wt>, as
#   `<script> --tree <snapshot> --base <base> --out <dir> [args...]`. <out-dir>
#   receives stdout, stderr, what the driver wrote of findings.txt, summary.json,
#   steps.tsv and preexisting.txt, and its *.log files joined as logs.txt. rc as
#   ptr_run; on 125 the reason is in <out-dir>/stderr. It opens and closes its
#   own snapshot and leaves one that the caller holds open alone.
# ptr_collect <wt> <path-or-glob...>
#   Copy the declared paths back over <wt>, all or nothing; a declared tracked
#   file the snapshot no longer has is removed. rc 1 = the output was refused.
# ptr_close            end what is left of the run, remove PTR_W. Call it on
#                      every exit path and from the lane's signal trap.
# ptr_nohooks <cmd...> run a git command or a function with repo hooks and
#                      fsmonitor off. Per call: bin/lane-fence.sh needs repo
#                      hooks in agent sessions.
# ptr_plain_path <wt> <rel>       rc 1 when a component is a symlink or .git
# ptr_trusted_ref <wt> <fallback> origin/main when it resolves, else <fallback>
#
# rc 125 is "could not run" for every function: PR code did NOT run (no root, no
# setpriv, no free uid, no snapshot). PTR_WHY holds the last reason. A caller must
# never read 125 as a pass.
#
# INVARIANTS. Root never writes inside $PTR_W/repo and never runs git there.
# $PTR_W/objects can share inodes with the real object store: never chown or
# chmod a file in it.
#
# THE UID (BH-12075). ptr_open draws one per snapshot from PTR_UID_BASE and
# PTR_UID_SPAN. $PTR_W is mode 710 with the run's group, so another run, and
# `nobody`, cannot reach a file in it. A box that cannot switch to such a uid runs
# nothing (125); there is no fallback to `nobody`. The uid has no row in the box's
# /etc/passwd. With a PID namespace the run sees a copy that has one (`ptr-run`).
# With none, a lookup of its own name fails (`id -un`, node's os.userInfo()).
#
# Not covered: the network stays open.
#
# PTR_RUN_AS=self (tests on a non-root runner) is read only when the caller is
# not root, so it can never weaken a root lane.

PTR_W=""; PTR_TOOL=""; PTR_WHY=""; PTR_PID=""; PTR_UID=""
PTR_DROP=(); PTR_NS=(); PTR_TOPS=()
PTR_NODE_MODULES=""   # only the calling lane sets it, never an inherited env
# Absolute, now: a caller can source this by a relative path and cd later.
PTR_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

_ptr_log() {
  if command -v mc_log >/dev/null 2>&1; then mc_log "ptr: $*"; else echo "ptr: $*" >&2; fi
}

# _ptr_fail <rc> <reason> — record and log the reason, return <rc>.
_ptr_fail() { PTR_WHY="$2"; _ptr_log "$2"; return "$1"; }

# _ptr_knobs — settings row, else env, else the fallback here.
_ptr_knobs() {
  if command -v lib_env_apply >/dev/null 2>&1; then lib_env_apply pr-tree-run >/dev/null 2>&1 || true; fi
  PTR_GEN_TIMEOUT_S="${PTR_GEN_TIMEOUT_S:-600}"     # lib.pr-tree-run.ptr_gen_timeout_s
  PTR_GATE_TIMEOUT_S="${PTR_GATE_TIMEOUT_S:-3600}"  # lib.pr-tree-run.ptr_gate_timeout_s
  PTR_OUT_MAX_MB="${PTR_OUT_MAX_MB:-256}"           # lib.pr-tree-run.ptr_out_max_mb
  [[ $PTR_GEN_TIMEOUT_S =~ ^[1-9][0-9]*$ ]] || PTR_GEN_TIMEOUT_S=600
  [[ $PTR_GATE_TIMEOUT_S =~ ^[1-9][0-9]*$ ]] || PTR_GATE_TIMEOUT_S=3600
  [[ $PTR_OUT_MAX_MB =~ ^[1-9][0-9]*$ ]] || PTR_OUT_MAX_MB=256
  # Above the login, system and container ranges, and below 2^31.
  PTR_UID_BASE="${PTR_UID_BASE:-1900000000}"        # lib.pr-tree-run.ptr_uid_base
  PTR_UID_SPAN="${PTR_UID_SPAN:-100000000}"         # lib.pr-tree-run.ptr_uid_span
  if ! { [[ $PTR_UID_BASE =~ ^[1-9][0-9]{6,9}$ ]] && [[ $PTR_UID_SPAN =~ ^[1-9][0-9]{2,8}$ ]] \
         && [ $((PTR_UID_BASE + PTR_UID_SPAN)) -le 2147483647 ]; }; then
    PTR_UID_BASE=1900000000; PTR_UID_SPAN=100000000
  fi
}

# _ptr_git <wt> <args...> — the lane's own git on a PR worktree.
_ptr_git() { local d="$1"; shift; git -C "$d" -c core.hooksPath=/dev/null -c core.fsmonitor=false "$@"; }

# _ptr_draw — one number from the uid range.
_ptr_draw() {
  local n
  n=$(od -An -N4 -tu4 /dev/urandom | tr -d ' ') && [[ $n =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "$((PTR_UID_BASE + n % PTR_UID_SPAN))"
}

# _ptr_pids <uid> — the processes that hold <uid>. By the Uid line: a process can
# make its /proc directory root's (PR_SET_DUMPABLE), but not that line.
_ptr_pids() { grep -lsE "^Uid:.*[[:space:]]$1([[:space:]]|\$)" /proc/[0-9]*/status | cut -d/ -f3; }

# _ptr_who — PTR_UID, a uid of this snapshot's own, and PTR_DROP, the command
# prefix that switches to it (both empty for self).
_ptr_who() {
  local uid _
  PTR_DROP=(); PTR_UID=""
  if [ "$(id -u)" != 0 ]; then
    [ "${PTR_RUN_AS:-}" = self ] && return 0
    _ptr_fail 125 "could not run: not root, so it cannot switch to a private uid"; return
  fi
  command -v setpriv >/dev/null 2>&1 || { _ptr_fail 125 "could not run: setpriv is not installed"; return; }
  for _ in 1 2 3 4 5 6; do
    uid=$(_ptr_draw) || uid=""
    [ -n "$uid" ] && [ -z "$(_ptr_pids "$uid")" ] && break
    uid=""
  done
  [ -n "$uid" ] || { _ptr_fail 125 "could not run: no free private uid in $PTR_UID_BASE+$PTR_UID_SPAN"; return; }
  PTR_DROP=(setpriv --reuid="$uid" --regid="$uid" --clear-groups --no-new-privs)
  [ "$("${PTR_DROP[@]}" id -u 2>/dev/null)" = "$uid" ] \
    || { PTR_DROP=(); _ptr_fail 125 "could not run: setpriv cannot switch to a private uid here"; return; }
  PTR_UID="$uid"
}

# _ptr_close_fds — for a subshell: no lock or pipe of the lane reaches the child.
# set +x first: a traced caller (BASH_XTRACEFD) would trace to stderr once that fd
# is closed, and stderr is the command's output.
_ptr_close_fds() {
  set +x
  local f n
  for f in /proc/"$BASHPID"/fd/*; do
    n="${f##*/}"
    [[ $n =~ ^[0-9]+$ ]] && [ "$n" -gt 2 ] && { eval "exec $n>&-"; } 2>/dev/null
  done
  return 0
}

# _ptr_as <cmd...> — a tool of ours, as the runner user, in the snapshot.
_ptr_as() (
  _ptr_close_fds
  umask 022
  cd "$PTR_W/repo" || exit 125
  exec "${PTR_DROP[@]}" env -i PATH="$PATH" HOME="$PTR_W/home" TMPDIR="$PTR_W/tmp" LANG=C.UTF-8 LC_ALL=C.UTF-8 "$@"
)
# shellcheck disable=SC2016
_ptr_put() { _ptr_as bash -c 'cat > "$1"' _ "$1"; }

# _ptr_workdir — make PTR_W where the runner user can reach it, and no other
# unprivileged user can (mode 710, the run's own group).
_ptr_workdir() {
  local base
  for base in "${TMPDIR:-/tmp}" /tmp; do
    PTR_W=$(mktemp -d "$base/ptr.XXXXXX" 2>/dev/null) || { PTR_W=""; continue; }
    PTR_W=$(cd "$PTR_W" && pwd -P)
    if mkdir "$PTR_W/repo" "$PTR_W/home" "$PTR_W/tmp" \
       && { [ -z "$PTR_UID" ] || chgrp "$PTR_UID" "$PTR_W"; } && chmod 710 "$PTR_W" \
       && { [ -z "$PTR_UID" ] || chown "$PTR_UID" "$PTR_W/repo" "$PTR_W/home" "$PTR_W/tmp"; } \
       && _ptr_as test -w "$PTR_W/repo" 2>/dev/null; then
      return 0
    fi
    rm -rf "${PTR_W:?}"; PTR_W=""
  done
  return 1
}

# _ptr_objects <objects-dir> — link (or copy) the store and every store its
# alternates name to $PTR_W/objects/<n>; prints the new paths.
_ptr_objects() {
  local -a queue=("$1"); local -A seen=(); local i=0 n=0 src dst line
  mkdir "$PTR_W/objects" || return 1
  while [ "$i" -lt "${#queue[@]}" ]; do
    src=$(cd "${queue[$i]}" 2>/dev/null && pwd -P) || return 1
    i=$((i + 1))
    [ -z "${seen[$src]:-}" ] || continue
    seen[$src]=1; dst="$PTR_W/objects/$n"; n=$((n + 1))
    if ! { cp -al "$src" "$dst" 2>/dev/null && find "$dst" -type d -exec chmod 755 {} + \
           && [ -z "$(_ptr_as find "$dst" -type f ! -readable -print -quit 2>&1)" ]; }; then
      rm -rf "${dst:?}"
      cp -a --reflink=auto "$src" "$dst" 2>/dev/null && chmod -R a+rX "$dst" || return 1
    fi
    if [ -f "$src/info/alternates" ]; then
      while IFS= read -r line; do
        case "$line" in ''|'#'*) ;; /*) queue+=("$line") ;; *) queue+=("$src/$line") ;; esac
      done < "$src/info/alternates"
      rm -f "${dst:?}/info/alternates"   # our name for it; the store keeps its own
    fi
    printf '%s\n' "$dst"
  done
}

# _ptr_files <wt> — NUL list of the tracked files to copy: plain files and
# symlinks, each one reached through real directories only.
_ptr_files() {
  _ptr_git "$1" ls-files -z | python3 -I -c '
import os, stat, sys
wt, ok, seen = sys.argv[1], {}, set()
def plain_dir(d):
    if d not in ok:
        try:
            ok[d] = not d or (plain_dir(os.path.dirname(d)) and stat.S_ISDIR(os.lstat(os.path.join(wt, d)).st_mode))
        except OSError:
            ok[d] = False
    return ok[d]
for p in sys.stdin.buffer.read().split(b"\0"):
    p = os.fsdecode(p)
    if not p or p in seen or not plain_dir(os.path.dirname(p)):
        continue
    seen.add(p)
    try:
        m = os.lstat(os.path.join(wt, p)).st_mode
    except OSError:
        continue
    if stat.S_ISREG(m) or stat.S_ISLNK(m):
        sys.stdout.buffer.write(os.fsencode(p) + b"\0")
' "$1"
  [ "${PIPESTATUS[*]}" = "0 0" ]
}

# _ptr_gitstate <wt> <trusted-ref> — the snapshot's .git, written as the runner user.
_ptr_gitstate() {
  local wt="$1" ref="$2" f p sha stores
  stores=$(_ptr_objects "$(_ptr_git "$wt" rev-parse --path-format=absolute --git-path objects)") || return 1
  _ptr_as git init -q --template= --object-format="$(_ptr_git "$wt" rev-parse --show-object-format)" . >/dev/null 2>&1 \
    && _ptr_as mkdir -p .git/objects/info && _ptr_put .git/objects/info/alternates <<<"$stores" || return 1
  # `shallow` before the refs: git reads it when it checks a commit.
  for f in shallow MERGE_HEAD CHERRY_PICK_HEAD REBASE_HEAD index; do
    p=$(_ptr_git "$wt" rev-parse --path-format=absolute --git-path "$f") || return 1
    [ -f "$p" ] || continue
    _ptr_put ".git/$f" < "$p" || return 1
  done
  sha=$(_ptr_git "$wt" rev-parse -q --verify 'HEAD^{commit}') \
    && _ptr_as git update-ref --no-deref HEAD "$sha" 2>/dev/null || return 1
  for f in origin/main "$ref"; do
    case "$f" in origin/*) ;; *) continue ;; esac
    sha=$(_ptr_git "$wt" rev-parse -q --verify "refs/remotes/$f^{commit}") || continue
    _ptr_as git update-ref "refs/remotes/$f" "$sha" 2>/dev/null || return 1
  done
  _ptr_as git ls-files -s >/dev/null 2>&1
}

ptr_open() {
  local wt="${1:-}" ref="${2:-}"
  [ -z "$PTR_W" ] || ptr_close
  PTR_WHY=""; PTR_TOOL=""; PTR_TOPS=(); PTR_NM=0
  wt=$(cd "$wt" 2>/dev/null && pwd -P) && [ -n "$ref" ] || { _ptr_fail 125 "could not run: usage: ptr_open <worktree> <trusted-ref>"; return; }
  PTR_WT="$wt"; PTR_NM_SRC="${PTR_NODE_MODULES:-$wt/node_modules}"
  PTR_SHA=$(_ptr_git "$wt" rev-parse -q --verify "$ref^{commit}" 2>/dev/null) \
    || { _ptr_fail 125 "could not run: the trusted ref $ref does not resolve in $wt"; return; }
  # A tracked node_modules is PR content where the runner puts installed packages.
  [ -z "$(_ptr_git "$wt" ls-files -- node_modules | head -c1)" ] \
    || { _ptr_fail 125 "could not run: the PR tracks node_modules in git"; return; }
  _ptr_knobs
  _ptr_who || return
  _ptr_workdir || { _ptr_fail 125 "could not run: no work dir that the run user can reach (TMPDIR, /tmp)"; return; }
  if ! _ptr_files "$wt" > "$PTR_W/files.lst"; then
    ptr_close; _ptr_fail 125 "could not run: cannot list the tracked files of $wt"; return
  fi
  tar -C "$wt" --no-recursion --null --verbatim-files-from -T "$PTR_W/files.lst" -cf - 2>/dev/null \
    | _ptr_as tar --no-same-owner -xf - 2>/dev/null
  if [ "${PIPESTATUS[*]}" != "0 0" ]; then
    ptr_close; _ptr_fail 125 "could not run: cannot copy the tree of $wt"; return
  fi
  if ! _ptr_gitstate "$wt" "$ref"; then
    ptr_close; _ptr_fail 125 "could not run: cannot carry the git state of $wt"; return
  fi
}

# _ptr_node_modules — the lane's installed packages, copied before the first
# command (a snapshot that runs nothing pays nothing for them).
_ptr_node_modules() {
  local src ps
  [ "$PTR_NM" = 0 ] || return 0
  [ -d "$PTR_NM_SRC" ] || { PTR_NM=1; return 0; }
  src=$(realpath -e "$PTR_NM_SRC") && _ptr_as mkdir node_modules 2>/dev/null || return 1
  tar -C "$src" -cf - . 2>/dev/null | _ptr_as tar --no-same-owner -C node_modules -xf - 2>/dev/null
  ps="${PIPESTATUS[*]}"
  # tar -c rc 1: a file changed while it was read (a shared cache); not fatal.
  case "$ps" in "0 0"|"1 0") PTR_NM=1 ;; *) return 1 ;; esac
}

# GENERATOR TRUST (ptr_trust). A script the command names is a tracked file that
# is run: the command word, the word after an interpreter, or any word that has
# an exec bit or a code extension. `npm|pnpm|yarn run X` (or a bare X that is a
# script) names the text of scripts.X, preX and postX and the scripts in them,
# and the package-manager config that can change what runs.
#   Refused (rc 3): such a file that the trusted ref lacks or that differs from
#   it, a script text that differs, a script path this parser cannot resolve.
#   Else every CODE file of the script's top directory is laid over the snapshot
#   from the trusted ref, once per directory (a second lay would undo what an
#   earlier generator rendered there). Data files (a fragment, a .json, a .md)
#   stay the PR's: they are what the generator renders. So does a declared output,
#   a code file too: main's render there would hide the PR's hand edit from the
#   generator's merge guard, and the copy-back would then drop that edit.
#   Limit: a generator that reads code of its own top directory as data (an
#   inventory of bin/) sees main's copy of what the PR changed there. Its render
#   can be stale, and the PR's CI drift check then says so.
# A data word of the command (`cat a.txt b.txt > c`) is never a reason to refuse.
_ptr_trust_py() {
  python3 -I - "$@" <<'PY'
import fnmatch, json, os, posixpath, re, shlex, subprocess, sys
wt, sha, listfile, cmd = sys.argv[1:5]
split = sys.argv.index("--", 5)
laid = set(sys.argv[5:split])
declared = [p.rstrip("/") for p in sys.argv[split + 1:]]
CODE = (".sh", ".bash", ".js", ".mjs", ".cjs", ".ts", ".mts", ".cts", ".tsx", ".jsx", ".py", ".rb", ".pl", ".awk", ".sed", ".jq")
SHELLS = {"bash", "sh", "dash", "eval"}
RUNNERS = SHELLS | {"node", "python", "python3", "tsx", "ts-node", "npx", "bunx", "deno", "ruby", "perl", "env", "exec",
                    "command", "time", "nohup", "source", ".", "!", "then", "do", "else", "if", "while", "{"}
PMS = {"npm", "pnpm", "yarn", "bun"}
PM_FILES = (".npmrc", ".yarnrc", ".yarnrc.yml", ".pnpmfile.cjs", "pnpm-workspace.yaml", "bunfig.toml")


def git(*a):
    return subprocess.run(["git", "-C", wt, "-c", "core.fsmonitor=false"] + list(a), check=True, stdout=subprocess.PIPE).stdout


def refuse(why):
    print(why, file=sys.stderr)
    sys.exit(3)


trusted = {}
for row in git("ls-tree", "-r", "-z", sha).split(b"\0"):
    if row:
        meta, path = row.split(b"\t", 1)
        mode, _, oid = meta.decode().split()
        trusted[os.fsdecode(path)] = (mode, oid)
tracked = {os.fsdecode(p) for p in git("ls-files", "-z").split(b"\0") if p}
scripts, texts = set(), set()


def blob(path):
    return git("cat-file", "blob", trusted[path][1]) if path in trusted and trusted[path][0] != "160000" else None


def mine(path):
    """The PR tree's bytes, None when absent; a symlink on the way refuses."""
    parts = path.split("/")
    for i in range(1, len(parts) + 1):
        if os.path.islink(os.path.join(wt, *parts[:i])):
            refuse("%s is reached through a symlink" % path)
    try:
        with open(os.path.join(wt, path), "rb") as fh:
            return fh.read()
    except (FileNotFoundError, NotADirectoryError, IsADirectoryError):
        return None


def same(path):
    t = blob(path)
    if t is None:
        refuse("%s is not in the trusted ref: the PR adds it" % path)
    if trusted[path][0] == "120000":
        refuse("%s is a symlink in the trusted ref" % path)
    if mine(path) != t:
        refuse("%s differs from the trusted ref: the PR changes it" % path)


def known(path):
    return path in trusted or path in tracked


def runnable(path):
    """Named code: an exec bit on either side, or a code extension."""
    if trusted.get(path, ("",))[0] == "100755" or path.lower().endswith(CODE):
        return True
    try:
        return bool(os.lstat(os.path.join(wt, path)).st_mode & 0o100)
    except OSError:
        return False


def is_code(path):
    """What is laid from the trusted ref: runnable there, or no extension."""
    return (trusted[path][0] == "100755" or path.lower().endswith(CODE)
            or "." not in posixpath.basename(path).lstrip("."))


def is_output(path):
    """Declared by the caller, by the same rule as _ptr_declared."""
    return any(path == d or path.startswith(d + "/") or fnmatch.fnmatchcase(path, d) for d in declared)


def join(cwd, w):
    return posixpath.normpath(posixpath.join(cwd, w))


def word(w, cwd, position):
    if position and re.search(r"[$`*?]", w):
        refuse("cannot tell which script %r is" % w)
    p = join(cwd, w)
    if known(p):
        if position or runnable(p):
            scripts.add(p)
    elif position:
        for tail in (".js", ".mjs", ".cjs", ".ts", ".py", "/index.js", "/index.ts", "/__main__.py", "/package.json"):
            if known(p + tail):
                scripts.add(p + tail)


def pkg(raw, path):
    if raw is None:
        return {}
    try:
        s = json.loads(raw).get("scripts") or {}
        return s if isinstance(s, dict) else {}
    except (ValueError, AttributeError):
        refuse("%s does not parse" % path)


def npm(words, cwd):
    """The words after npm|pnpm|yarn|bun, to the end of the simple command."""
    i, run, name = 0, False, None
    while i < len(words):
        w = words[i]
        if w in ("--prefix", "-C", "--dir", "--cwd") and i + 1 < len(words):
            cwd = join(cwd, words[i + 1])
            i += 2
            continue
        if re.match(r"(--prefix|--dir|--cwd)=", w):
            cwd = join(cwd, w.split("=", 1)[1])
        elif re.match(r"(-w|--workspaces?|-F|--filter|-r|--recursive)(=|$)", w) or w in ("workspace", "workspaces"):
            refuse("cannot tell which package %r selects" % w)
        elif w.startswith("-"):
            pass
        elif w in ("run", "run-script") and not run:
            run = True
        elif w in ("exec", "x", "dlx") and not run:
            simple(words[i + 1:], cwd)
            return
        else:
            name = w
            break
        i += 1
    if name is None:
        return
    path = join(cwd, "package.json")
    t, m = pkg(blob(path), path), pkg(mine(path), path)
    if not run and name not in t and name not in m:
        return
    for f in PM_FILES:
        f = join(cwd, f)
        if blob(f) != mine(f):
            refuse("%s differs from the trusted ref: the PR changes it" % f)
    for n in ("pre" + name, name, "post" + name):
        if t.get(n) != m.get(n):
            refuse("scripts.%s of %s differs from the trusted ref" % (n, path))
        if isinstance(t.get(n), str) and (path, n) not in texts:
            texts.add((path, n))
            parse(t[n], cwd)
    for w in words[i + 1:]:
        word(w, cwd, False)


def simple(words, cwd):
    """One simple command; returns the directory a `cd` leaves behind."""
    position, runner = True, ""
    for i, w in enumerate(words):
        if position and re.match(r"[A-Za-z_][A-Za-z0-9_]*=", w):
            continue
        if position and w.startswith("-"):
            if "=" in w:
                word(w.split("=", 1)[1], cwd, False)
            continue
        if position and runner in SHELLS and re.search(r"\s", w):
            parse(w, cwd)  # bash -c "<text>"
            position = False
            continue
        if position and not known(join(cwd, w)):
            base = posixpath.basename(w)
            if w in ("cd", "pushd"):
                d = next((x for x in words[i + 1:] if not x.startswith("-")), "")
                if not d or re.search(r"[$`~*?]", d):
                    refuse("cannot tell which directory %r is" % d)
                return join(cwd, d)
            if base in PMS:
                npm(words[i + 1:], cwd)
                return cwd
            if base in ("make", "gmake"):
                scripts.update(f for f in (join(cwd, x) for x in ("GNUmakefile", "makefile", "Makefile")) if known(f))
                position = False
                continue
            if base in RUNNERS:
                runner = base
                continue
        word(w, cwd, position)
        if "=" in w:
            word(w.split("=", 1)[1], cwd, False)
        position = False
    return cwd


def parse(text, cwd):
    lx = shlex.shlex(text.replace("\n", " ; "), posix=True, punctuation_chars=";|&()<>")
    lx.whitespace_split = True
    lx.commenters = ""
    try:
        toks = list(lx)
    except ValueError as e:
        refuse("the command does not parse: %s" % e)
    stack, cur, skip = [], [], False
    for t in toks + [";"]:
        if t and all(c in ";|&()<>" for c in t):
            if "<" in t or ">" in t:  # the word after a redirect is a file, not a script
                skip = True
                if cur and cur[-1].isdigit():
                    cur.pop()
                continue
            if cur:
                cwd = simple(cur, cwd)
                cur = []
            for c in t:
                if c == "(":
                    stack.append(cwd)
                elif c == ")" and stack:
                    cwd = stack.pop()
            skip = False
        elif skip:
            skip = False
        else:
            cur.append(t)


parse(cmd, "")
for s in sorted(scripts):
    same(s)
tops = {s.split("/", 1)[0] for s in scripts} - laid
with open(listfile, "wb") as fh:
    for p, (mode, _) in trusted.items():
        if p.split("/", 1)[0] in tops and mode in ("100644", "100755") and (p in scripts or is_code(p) and not is_output(p)):
            fh.write(os.fsencode(p) + b"\0")
print("\n".join(sorted(tops)))
PY
}

ptr_trust() {
  local cmd="${1:-}" tops rc
  local -a t=()
  [ -n "$PTR_W" ] || { _ptr_fail 125 "could not run: no open snapshot"; return; }
  [ "$#" -eq 0 ] || shift
  tops=$(_ptr_trust_py "$PTR_WT" "$PTR_SHA" "$PTR_W/trust.lst" "$cmd" "${PTR_TOPS[@]}" -- "$@" 2>"$PTR_W/trust.err"); rc=$?
  case "$rc" in
    0) ;;
    3) _ptr_fail 3 "refused: $cmd: $(head -c 300 "$PTR_W/trust.err" | tr '\n' ' ')"; return ;;
    *) _ptr_fail 125 "could not run: cannot check the scripts of $cmd: $(tail -n 1 "$PTR_W/trust.err" | head -c 300)"; return ;;
  esac
  [ -n "$tops" ] || return 0
  mapfile -t t <<<"$tops"
  _ptr_git "$PTR_WT" --literal-pathspecs archive --format=tar "$PTR_SHA" -- "${t[@]}" 2>/dev/null \
    | _ptr_as tar --no-same-owner --null --verbatim-files-from -T "$PTR_W/trust.lst" -xf - 2>/dev/null
  [ "${PIPESTATUS[*]}" = "0 0" ] || { _ptr_fail 125 "could not run: cannot lay the trusted ${t[*]} over the snapshot"; return; }
  PTR_TOPS+=("${t[@]}")
}

# _ptr_ns — PTR_NS: the PID namespace prefix, probed once per process.
_ptr_ns() {
  [ -z "${PTR_NS_KNOWN:-}" ] || return 0
  PTR_NS_KNOWN=1; PTR_NS=(unshare --pid --fork --kill-child --mount-proc)
  "${PTR_NS[@]}" true >/dev/null 2>&1 && return 0
  PTR_NS=()
  _ptr_log "no pid namespace on this box; the run still drops the user and the environment"
}

# _ptr_passwd — PTR_SEE: the prefix that shows the run a passwd file with a row for
# its uid. It binds in the mount namespace that PTR_NS made, never on the box. A
# bind that fails is not fatal: the run then has no name.
_ptr_passwd() {
  PTR_SEE=()
  [ -n "$PTR_UID" ] && [ "${#PTR_NS[@]}" -gt 0 ] || return 0
  { cat /etc/passwd && echo "ptr-run:x:$PTR_UID:$PTR_UID::$PTR_W/home:/bin/sh"; } > "$PTR_W/passwd" 2>/dev/null \
    && chmod 644 "$PTR_W/passwd" || return 0
  # shellcheck disable=SC2016
  PTR_SEE=(bash -c 'mount --bind "$1" /etc/passwd 2>/dev/null; shift; exec "$@"' _ "$PTR_W/passwd")
}

ptr_run() {
  local bound="${1:-}" out="${2:-}" rc=0 start
  local -a extra=()
  [ -n "$PTR_W" ] || { _ptr_fail 125 "could not run: no open snapshot"; return; }
  [[ $bound =~ ^[1-9][0-9]*$ ]] && [ -n "$out" ] && shift 2 \
    || { _ptr_fail 125 "could not run: usage: ptr_run <bound-s> <outfile> [NAME=VALUE ...] -- <cmd...>"; return; }
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    [[ $1 =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || { _ptr_fail 125 "could not run: an extra is not NAME=VALUE"; return; }
    extra+=("$1"); shift
  done
  [ "$#" -gt 1 ] || { _ptr_fail 125 "could not run: no command after --"; return; }
  shift
  { : >> "$out"; } 2>/dev/null || { _ptr_fail 125 "could not run: cannot write $out"; return; }
  # Probe the drop now: after this line an rc is the command's own.
  _ptr_as true 2>/dev/null || { _ptr_fail 125 "could not run: cannot switch to the runner user"; return; }
  _ptr_node_modules || { _ptr_fail 125 "could not run: cannot copy node_modules"; return; }
  _ptr_ns
  _ptr_passwd
  start=$SECONDS
  # KILL at once: untrusted code gets no grace, and the init of a PID namespace
  # ignores TERM. The inner bash is that init: it reaps. The file cap is set
  # here and not in it: timeout adds a line to $out when the command dumps core.
  # shellcheck disable=SC2016
  ( _ptr_close_fds
    umask 022
    cd "$PTR_W/repo" || exit 125
    ulimit -f "$((PTR_OUT_MAX_MB * 1024))" 2>/dev/null
    exec setsid --wait timeout -s KILL "$bound" "${PTR_NS[@]}" "${PTR_SEE[@]}" "${PTR_DROP[@]}" \
      env -i PATH="$PATH" HOME="$PTR_W/home" TMPDIR="$PTR_W/tmp" LANG=C.UTF-8 LC_ALL=C.UTF-8 "${extra[@]}" \
      bash -c '"$@"; rc=$?; exit "$rc"' _ "$@"
  ) >> "$out" 2>&1 </dev/null &
  PTR_PID=$!
  { wait "$PTR_PID" || rc=$?
    # A trapped signal ends `wait` early; the run is still there.
    while kill -0 "$PTR_PID"; do rc=0; wait "$PTR_PID" || rc=$?; done
  } 2>/dev/null
  PTR_PID=""
  [ "${#PTR_NS[@]}" -gt 0 ] || _ptr_leftovers
  if [ "$rc" = 137 ] && [ $((SECONDS - start)) -ge "$bound" ]; then
    _ptr_fail 124 "stopped after ${bound}s: $1"; return
  fi
  case "$rc" in 124|125) rc=1 ;; esac
  return "$rc"
}

ptr_tool() {
  local ref="${1:-}" sha p
  local -a have=()
  [ -n "$PTR_W" ] || { _ptr_fail 125 "could not run: no open snapshot"; return; }
  sha=$(_ptr_git "$PTR_WT" rev-parse -q --verify "$ref^{commit}" 2>/dev/null) \
    || { _ptr_fail 125 "could not run: $ref does not resolve"; return; }
  for p in bin config catalog; do
    [ "$(_ptr_git "$PTR_WT" cat-file -t "$sha:$p" 2>/dev/null)" = tree ] && have+=("$p")
  done
  [ "${#have[@]}" -gt 0 ] || { _ptr_fail 125 "could not run: $ref has no bin, config or catalog"; return; }
  PTR_TOOL=""
  rm -rf "${PTR_W:?}/trusted"
  ( umask 022; set -o pipefail
    mkdir "$PTR_W/trusted" \
      && _ptr_git "$PTR_WT" archive --format=tar "$sha" -- "${have[@]}" 2>/dev/null \
         | tar --no-same-owner --no-same-permissions -C "$PTR_W/trusted" -xf - ) \
    || { _ptr_fail 125 "could not run: cannot extract the trusted tools of $ref"; return; }
  PTR_TOOL="$PTR_W/trusted"
}

ptr_read() {
  local src="${1:-}" dest="${2:-}"
  [ -n "$PTR_W" ] || { _ptr_fail 125 "could not run: no open snapshot"; return; }
  # The bound is for a FIFO put there after the test.
  # shellcheck disable=SC2016
  _ptr_as timeout -s KILL "$PTR_GEN_TIMEOUT_S" bash -c '[ -f "$1" ] && exec head -c "$2" -- "$1"' _ \
    "$src" "$((PTR_OUT_MAX_MB * 1048576))" > "$dest" 2>/dev/null </dev/null && return 0
  rm -f -- "$dest"
  return 1
}

ptr_ships() {
  local wt="${1:-}" ref
  ref=$(ptr_trusted_ref "$wt" "${2:-}")
  if ! _ptr_git "$wt" rev-parse -q --verify "$ref^{commit}" >/dev/null 2>&1; then
    if [ -e "$wt/$3" ]; then return 2; else return 1; fi
  fi
  [ "$(_ptr_git "$wt" ls-tree "$ref" -- "$3" 2>/dev/null | cut -c1-6)" = 100755 ]
}

# _ptr_driver_knobs — sets KNOBS: the settings the lint drivers read. They run as
# the runner user and cannot reach the settings, so the lane resolves them: row, then env.
_ptr_driver_knobs() {
  local _LG_KIND k v
  KNOBS=()
  for k in lanes:fly-pool:RULES_PACK_BUDGET_S lanes:fly-pool:RULES_PACK_JOBS libs:ci-env:CI_LOCALE; do
    _LG_KIND="${k%%:*}"; k="${k#*:}"; v=""
    if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob "${k%%:*}" "${k#*:}" "${PROJECT:-}" 2>/dev/null); fi
    k="${k#*:}"
    [ -n "$v" ] || v="${!k:-}"
    [ -z "$v" ] || KNOBS+=("$k=$v")
  done
}

# A subshell, so its own trap removes the snapshot on every way out.
ptr_judge() (
  wt="${1:-}" base="${2:-}" bound="${3:-}" out="${4:-}" script="${5:-}"; rc=0; extra=()
  PTR_W=""; PTR_PID=""   # an open snapshot is the caller's
  trap ptr_close EXIT; trap 'exit 143' TERM INT HUP
  shift 5 && [ -n "$out" ] && mkdir -p "$out" || { _ptr_fail 125 "could not run: usage: ptr_judge <wt> <base> <bound-s> <out-dir> <script> ... -- ..."; exit 125; }
  : > "$out/stdout"; : > "$out/stderr"
  cannot() { printf '%s\n' "$PTR_WHY" >> "$out/stderr"; exit 125; }
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do extra+=("$1"); shift; done
  shift
  ptr_open "$wt" "$base" || cannot
  ptr_tool "$(ptr_trusted_ref "$wt" "$base")" || cannot
  # The snapshot carries origin/<base> by name and any other ref as its commit.
  case "$base" in origin/*) ;; *) base="$PTR_SHA" ;; esac
  # The box's ShellCheck and its per-file results, or every run fetches and lints
  # from nothing. One way: what a run writes there goes away with the snapshot.
  cache="${BH_SHELLCHECK_CACHE:-${XDG_CACHE_HOME:-${HOME:-}/.cache}/bh-shellcheck-cache}"
  if [ -d "$cache" ] && _ptr_as mkdir -p "$PTR_W/home/.cache/bh-shellcheck-cache"; then
    tar -C "$cache" -cf - . 2>/dev/null | _ptr_as tar --no-same-owner -C "$PTR_W/home/.cache/bh-shellcheck-cache" -xf - 2>/dev/null
  fi
  _ptr_as mkdir "$PTR_W/tmp/judge" 2>/dev/null || { _ptr_fail 125 "could not run: no output dir in the snapshot"; cannot; }
  _ptr_driver_knobs
  # shellcheck disable=SC2016
  ptr_run "$bound" "$out/stdout" HARNESS_TEST_SANDBOX=1 "${KNOBS[@]}" "${extra[@]}" -- \
    bash -c 'exec 2>"$1"; shift; exec "$@"' _ "$PTR_W/tmp/judge.err" \
    "$PTR_TOOL/$script" --tree "$PTR_W/repo" --base "$base" --out "$PTR_W/tmp/judge" "$@" || rc=$?
  [ "$rc" != 125 ] || cannot
  ptr_read "$PTR_W/tmp/judge.err" "$out/stderr"
  for f in findings.txt summary.json steps.tsv preexisting.txt; do ptr_read "$PTR_W/tmp/judge/$f" "$out/$f"; done
  # Joined as the runner user, then read like any other file.
  # shellcheck disable=SC2016
  _ptr_as timeout -s KILL "$PTR_GEN_TIMEOUT_S" bash -c '
    ulimit -f "$2" 2>/dev/null; cd "$1" || exit 0
    for f in *.log; do [ -f "$f" ] && { printf "== %s ==\n" "$f"; cat -- "$f"; }; done > ../judge.logs' _ \
    "$PTR_W/tmp/judge" "$((PTR_OUT_MAX_MB * 1024))" >/dev/null 2>&1 </dev/null
  ptr_read "$PTR_W/tmp/judge.logs" "$out/logs.txt"
  exit "$rc"
)

# _ptr_declared <name> <path-or-glob...> — is <name> at, under or matched by one.
_ptr_declared() {
  local n="$1" p; shift
  for p in "$@"; do
    p="${p%/}"
    # shellcheck disable=SC2053
    if [[ $n == "$p" || $n == "$p"/* || $n == $p ]]; then return 0; fi
  done
  return 1
}

ptr_collect() {
  local wt="${1:-}" lib cap size p rc
  local -a names=() lit=() mine=()
  local -A have=()
  [ -n "$PTR_W" ] || { _ptr_fail 125 "could not run: no open snapshot"; return; }
  [ "$#" -gt 1 ] && [ -d "$wt" ] || { _ptr_fail 125 "could not run: usage: ptr_collect <worktree> <path>..."; return; }
  shift
  lib="$PTR_LIB_DIR/archie-fm-union.py"
  [ -f "$lib" ] || lib="${HARNESS:-${H:-}}/bin/lib/archie-fm-union.py"
  [ -f "$lib" ] || { _ptr_fail 125 "could not run: archie-fm-union.py is missing"; return; }
  # git's own pathspec rules, as `git add -A -- <path>` reads the same cell.
  _ptr_as git ls-files -z -c -o -- "$@" > "$PTR_W/names" 2>/dev/null \
    || { _ptr_fail 125 "could not run: cannot list the output"; return; }
  while IFS= read -r -d '' p; do
    [ -z "${have[$p]:-}" ] && { [ -e "$PTR_W/repo/$p" ] || [ -L "$PTR_W/repo/$p" ]; } || continue
    _ptr_declared "$p" "$@" || { _ptr_fail 1 "output refused: $p is not declared"; return; }
    have[$p]=1; names+=("$p")
  done < "$PTR_W/names"
  # A literal path is declared as it is; a glob is declared as what it matched.
  for p in "$@"; do case "$p" in *[*?[]*) ;; *) lit+=("$p") ;; esac; done
  for p in "${names[@]}"; do
    _ptr_declared "$p" "${lit[@]}" || lit+=("$p")
  done
  if [ "${#names[@]}" -gt 0 ]; then
    printf '%s\0' "${names[@]}" > "$PTR_W/names"
    cap=$((PTR_OUT_MAX_MB * 1048576))
    _ptr_as tar --no-recursion --null --verbatim-files-from -T - -cf - < "$PTR_W/names" 2>/dev/null \
      | head -c "$((cap + 1))" > "$PTR_W/out.tar"
    rc="${PIPESTATUS[*]}"; size=$(stat -c %s "$PTR_W/out.tar" 2>/dev/null) || size=0
    [ "$size" -le "$cap" ] || { _ptr_fail 1 "output refused: over PTR_OUT_MAX_MB ($PTR_OUT_MAX_MB)"; return; }
    [ "$rc" = "0 0" ] || { _ptr_fail 125 "could not run: cannot read the output"; return; }
    rc=0
    python3 -I "$lib" untar "$PTR_W/out.tar" "$wt" "${lit[@]}" 2>"$PTR_W/untar.err" || rc=$?
    case "$rc" in
      0) ;;
      1) _ptr_fail 1 "output $(head -c 300 "$PTR_W/untar.err" | tr '\n' ' ')"; return ;;
      *) _ptr_fail 125 "could not run: copy back: $(tail -n 1 "$PTR_W/untar.err" | head -c 300)"; return ;;
    esac
  fi
  mapfile -d '' -t mine < <(_ptr_git "$wt" ls-files -z -- "$@")
  for p in "${mine[@]}"; do
    if [ -z "${have[$p]:-}" ] && [ -f "$wt/$p" ] && ptr_plain_path "$wt" "$p"; then rm -f -- "${wt:?}/${p:?}"; fi
  done
  return 0
}

# _ptr_leftovers — end each process of the run's uid. Nothing else has that uid, so
# a child that left the process group or cleared its environment is ended too.
# Twice: a child can fork between the listing and the kill. For self the uid is the
# caller's, so only a process whose environment names this work dir is ended.
_ptr_leftovers() {
  local p _
  for _ in 1 2; do
    while IFS= read -r p; do
      [ -n "$p" ] && [ "$p" != "$$" ] && [ "$p" != "$BASHPID" ] || continue
      [ -n "$PTR_UID" ] || grep -qsF "HOME=$PTR_W/home" "/proc/$p/environ" || continue
      kill -KILL "$p" 2>/dev/null
    done < <(_ptr_pids "${PTR_UID:-$(id -u)}")
  done
  return 0
}

ptr_close() {
  [ -n "$PTR_W" ] || return 0
  if [ -n "$PTR_PID" ]; then kill -KILL -- "-$PTR_PID" 2>/dev/null; PTR_PID=""; fi
  # With a namespace too: a tool of the lane that runs in the snapshot has none.
  _ptr_leftovers
  rm -rf "${PTR_W:?}" 2>/dev/null || rm -rf "${PTR_W:?}"
  PTR_W=""; PTR_TOOL=""
  return 0
}

ptr_nohooks() {
  # Named _ptr_i: a bash local is seen by all that "$@" calls, whole lanes too.
  local _ptr_i="${GIT_CONFIG_COUNT:-0}"
  [[ $_ptr_i =~ ^[0-9]+$ ]] || _ptr_i=0
  local -x GIT_CONFIG_COUNT=$((_ptr_i + 2)) \
    "GIT_CONFIG_KEY_$_ptr_i=core.hooksPath" "GIT_CONFIG_VALUE_$_ptr_i=/dev/null" \
    "GIT_CONFIG_KEY_$((_ptr_i + 1))=core.fsmonitor" "GIT_CONFIG_VALUE_$((_ptr_i + 1))=false"
  "$@"
}

ptr_plain_path() {
  local cur="${1:-}" part
  local -a parts
  [ -n "$cur" ] && [ -n "${2:-}" ] && [[ $2 != /* ]] && [[ $2 != *$'\n'* ]] || return 1
  IFS=/ read -r -a parts <<<"$2"
  for part in "${parts[@]}"; do
    case "${part,,}" in ''|.) continue ;; ..|.git) return 1 ;; esac
    cur="$cur/$part"
    [ ! -L "$cur" ] || return 1
  done
  return 0
}

ptr_trusted_ref() {
  if git -C "${1:-.}" rev-parse -q --verify 'refs/remotes/origin/main^{commit}' >/dev/null 2>&1; then
    printf 'origin/main\n'
  else
    printf '%s\n' "${2:-}"
  fi
}
