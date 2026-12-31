#!/bin/bash
# bin/lib/rules-pack-snapshot.sh — the rules pack's isolated runner (BH-3477).
# Sourced, never executed. Functions only. No root default (BH-2613 rule 4):
# every path is an argument.
#
# rp_snapshot_probe
#   rc 0 when `setpriv --reuid nobody --regid nogroup --clear-groups` can
#   switch user here, else rc 125 with `setpriv cannot switch` on stderr.
#
# rp_snapshot_build <src_tree> <fork_sha> <head_sha> <workdir> [no-base]
#   Builds <workdir>/repo (two commits, `base` then `head`, with
#   refs/remotes/origin/main at `base`) and <workdir>/base (a one-commit tree of
#   the fork), chowned to nobody. Prints the snapshot's base commit sha.
#   rc 0, or 125 when it cannot build. `no-base`: no <workdir>/base.
#
# rp_snapshot_base <src_tree> <fork_sha> <workdir>
#   Builds <workdir>/base alone, in a <workdir> that must not exist, and prints
#   its commit sha. <workdir> is mode 700 and root's until the last step, so no
#   process of nobody can enter it while root writes (BH-12078). rc 0 or 125.
#
# rp_snapshot_reap <workdir>
#   Kills nobody's processes whose environment has HOME=<workdir>/home: what a
#   command left behind where there is no PID namespace. Never by user alone:
#   other runs on the box share nobody. A child that cleared its environment is
#   missed.
#
# rp_snapshot_reachable <dir>
#   rc 0 when nobody can enter <dir> by its absolute path (search permission on
#   every ancestor), else rc 1. The run's `cd` happens as root, but the suites
#   resolve their own absolute paths (and git, mktemp under TMPDIR) as nobody:
#   a workdir under a root-only parent (/root, mode 700) is a snapshot whose
#   base no component can resolve (BH-5284 pool, PR #5296).
#
# rp_snapshot_run <dir> <cmd...>
#   Runs the command in <dir> as nobody under
#   `env -i PATH HOME TMPDIR LANG LC_ALL RATCHET_BASE TI_BASE`; returns the
#   command's rc. RP_SNAPSHOT_NS=1 (the caller sets it; default off) also puts
#   it in its own PID namespace where the box allows one, so nothing it starts
#   outlives it.
#
# <dir> is <workdir>/repo or <workdir>/base; a run's HOME and TMPDIR are
# <workdir>/home and <workdir>/tmp, which the two build functions make. RATCHET_BASE
# and TI_BASE pass through from the caller, default origin/main — which inside
# the snapshot is the base commit. Every failure before the command runs is rc
# 125 with `rules-pack: snapshot: <step>` on stderr: could not run, never a
# pass and never a red. The caller probes first, and makes the parent of
# <workdir> traversable by nobody; the lib touches nothing outside <workdir>.

rp_snapshot_probe() {
  command -v setpriv >/dev/null 2>&1 \
    || { echo "rules-pack: setpriv cannot switch to nobody (setpriv is not installed)" >&2; return 125; }
  # The exact flags the run uses (#1541 review C1).
  setpriv --reuid nobody --regid nogroup --clear-groups true >/dev/null 2>&1 \
    || { echo "rules-pack: setpriv cannot switch to nobody here (not root, or no CAP_SETUID/SETGID)" >&2; return 125; }
  return 0
}

# _rp_snapshot_extract <src> <sha> <dest> — the committed tree of <sha>, never
# the source's working tree.
_rp_snapshot_extract() {
  local ps
  git -C "$1" archive --format=tar "$2" | tar -x -C "$3"
  ps="${PIPESTATUS[*]}"
  [ "$ps" = "0 0" ] || { echo "rules-pack: snapshot: could not extract $2 into $3 (archive|tar: $ps)" >&2; return 125; }
}

# _rp_snapshot_commit <repo> <subject> — stage everything, one commit. No auto-gc:
# it detaches, and root would still write in <repo> after nobody has it.
_rp_snapshot_commit() {
  git -C "$1" add -A >&2 \
    && git -C "$1" -c user.email=rules-pack@harness -c user.name=rules-pack -c commit.gpgsign=false -c gc.auto=0 -c maintenance.auto=false \
         commit -q --no-verify --allow-empty -m "$2" >&2 \
    || { echo "rules-pack: snapshot: could not commit $2 in $1" >&2; return 125; }
}

# _rp_snapshot_one <src> <sha> <dir> — <dir>, a one-commit repo of <sha>'s tree.
_rp_snapshot_one() {
  mkdir -p "$3" || { echo "rules-pack: snapshot: could not make $3" >&2; return 125; }
  _rp_snapshot_extract "$1" "$2" "$3" || return 125
  git -C "$3" init -q >&2 || { echo "rules-pack: snapshot: could not git-init $3" >&2; return 125; }
  _rp_snapshot_commit "$3" base
}

# _rp_snapshot_give <workdir> — hand it to nobody. chown -R follows no link and
# does a directory after what is in it, so <workdir> itself is last.
_rp_snapshot_give() {
  chown -R nobody:nogroup "$1" \
    || { echo "rules-pack: snapshot: could not hand the snapshot to nobody" >&2; return 125; }
}

rp_snapshot_build() {
  { [ "$#" -eq 4 ] || { [ "$#" -eq 5 ] && [ "$5" = no-base ]; }; } && [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] && [ -n "$4" ] \
    || { echo "rules-pack: snapshot: usage: rp_snapshot_build <src_tree> <fork_sha> <head_sha> <workdir> [no-base]" >&2; return 125; }
  local src="$1" fork="$2" head="$3" w="$4" sha base
  if [ -e "$w/repo" ] || [ -e "$w/base" ]; then
    echo "rules-pack: snapshot: $w already holds a snapshot, refusing to reuse it" >&2; return 125
  fi
  for sha in "$fork" "$head"; do
    git -C "$src" rev-parse -q --verify "$sha^{commit}" >/dev/null 2>&1 \
      || { echo "rules-pack: snapshot: $sha is not a commit in $src" >&2; return 125; }
  done
  mkdir -p "$w/repo" "$w/home" "$w/tmp" \
    || { echo "rules-pack: snapshot: could not make $w" >&2; return 125; }

  _rp_snapshot_one "$src" "$fork" "$w/repo" || return 125
  base=$(git -C "$w/repo" rev-parse HEAD) || { echo "rules-pack: snapshot: no base commit in $w/repo" >&2; return 125; }

  # The head tree replaces the fork tree whole, so files the head deleted go.
  git -C "$w/repo" rm -rq --cached --ignore-unmatch . >&2 \
    && find "$w/repo" -mindepth 1 -maxdepth 1 ! -name .git -exec rm -rf {} + \
    || { echo "rules-pack: snapshot: could not clear $w/repo for the head tree" >&2; return 125; }
  _rp_snapshot_extract "$src" "$head" "$w/repo" || return 125
  _rp_snapshot_commit "$w/repo" head || return 125
  git -C "$w/repo" update-ref refs/remotes/origin/main "$base" >&2 \
    || { echo "rules-pack: snapshot: could not point origin/main at $base" >&2; return 125; }

  [ "$#" -eq 5 ] || _rp_snapshot_one "$src" "$fork" "$w/base" || return 125

  _rp_snapshot_give "$w" || return 125
  printf '%s\n' "$base"
}

rp_snapshot_base() {
  [ "$#" -eq 3 ] && [ -n "$1" ] && [ -n "$2" ] && [ -n "$3" ] \
    || { echo "rules-pack: snapshot: usage: rp_snapshot_base <src_tree> <fork_sha> <workdir>" >&2; return 125; }
  local src="$1" fork="$2" w="$3" base
  git -C "$src" rev-parse -q --verify "$fork^{commit}" >/dev/null 2>&1 \
    || { echo "rules-pack: snapshot: $fork is not a commit in $src" >&2; return 125; }
  # mkdir with no -p is the check: it refuses anything that is there, a link too.
  mkdir -m 700 "$w" 2>/dev/null \
    || { echo "rules-pack: snapshot: cannot make $w (it must not exist)" >&2; return 125; }
  mkdir "$w/home" "$w/tmp" && _rp_snapshot_one "$src" "$fork" "$w/base" || return 125
  base=$(git -C "$w/base" rev-parse HEAD) || { echo "rules-pack: snapshot: no base commit in $w/base" >&2; return 125; }
  _rp_snapshot_give "$w" || return 125
  printf '%s\n' "$base"
}

rp_snapshot_reap() {
  [ "$#" -eq 1 ] && [ -n "$1" ] || return 1
  local p pass
  # Twice: a child can fork between the listing and the kill.
  for pass in 1 2; do
    while IFS= read -r p; do
      grep -qszxF -- "HOME=$1/home" "/proc/$p/environ" && kill -KILL "$p" 2>/dev/null
    done < <(find /proc -maxdepth 1 -name '[0-9]*' -user nobody -printf '%f\n' 2>/dev/null)
  done
  return 0
}

rp_snapshot_reachable() {
  [ "$#" -eq 1 ] && [ -n "$1" ] || return 1
  setpriv --reuid nobody --regid nogroup --clear-groups test -x "$1/." >/dev/null 2>&1
}

rp_snapshot_run() {
  [ "$#" -ge 2 ] || { echo "rules-pack: snapshot: usage: rp_snapshot_run <dir> <cmd...>" >&2; return 125; }
  local dir="$1" w
  local -a ns=()
  shift
  w=$(dirname "$dir")
  if [ "${RP_SNAPSHOT_NS:-0}" = 1 ]; then
    ns=(unshare --pid --fork --kill-child --mount-proc)
    # The inner bash is the namespace's init: it reaps what the command orphans.
    # shellcheck disable=SC2016
    if "${ns[@]}" true >/dev/null 2>&1; then set -- bash -c '"$@"; rc=$?; exit "$rc"' _ "$@"; else ns=(); fi
  fi
  (
    cd "$dir" 2>/dev/null || { echo "rules-pack: snapshot: cannot enter $dir" >&2; exit 125; }
    # A clean environment: nothing of the caller's (tokens, HARNESS, the env
    # dir) reaches the command.
    "${ns[@]}" setpriv --reuid nobody --regid nogroup --clear-groups \
      env -i PATH="$PATH" HOME="$w/home" TMPDIR="$w/tmp" LANG=C.UTF-8 LC_ALL=C.UTF-8 \
        RATCHET_BASE="${RATCHET_BASE:-origin/main}" TI_BASE="${TI_BASE:-origin/main}" "$@"
  )
}
