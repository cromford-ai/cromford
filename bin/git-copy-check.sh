#!/bin/bash
# bin/git-copy-check.sh — IS EACH GIT COPY UNDER /root/repos WHOLE? (BH-11723)
#
#   bin/git-copy-check.sh [--repos DIR] [--repair]
#
# WHY. The hub copy /root/repos/cromford (a blob:none partial clone) lost
# two ancestor commits of main that its commit-graph still named. Every history
# walk failed, and the conductor's restamp step held READY PRs for 9 days. Its
# .git/gc.log named the same commits. This command checks every copy the same
# way, and with --repair fetches each missing commit once.
#
# One line per copy (<DIR>/*/.git), read-only, no network:
#   <name> partial=<y|n> git=<ver> walk=<ok|missing <sha12>|error> risk=<y|n> gclog=<first line|none>
#   partial  a promisor remote (bin/lib/git-missing-commit.sh gmc_partial)
#   walk     `git rev-list origin/main` with lazy fetch off (GIT_NO_LAZY_FETCH=1):
#            ok only on rc 0; missing names the first commit git could not read
#   risk     y when partial AND git is older than 2.48 AND .git/gc.log names a
#            commit: the combination that lost the two commits (git's repack of
#            a partial clone could drop a commit reached only from promisor
#            objects, fixed upstream in 2.48; source: assumed, see
#            docs/notes/2026-12-12-BH-11723-missing-commit-repair.md)
#   gclog    the first line of .git/gc.log, token shapes redacted (gmc_redact)
# --repair: for each copy with walk=missing, fetch that commit once (gmc_fetch,
#   bounded by MC_GIT_REPAIR_FETCH_SECS, fallback 60), walk again, and repeat
#   for the next missing commit until the walk is ok, a fetch fails or a commit
#   repeats. One line per fetch:
#   <name> <repaired|failed> commit=<sha12> reason=<text>
#   A github.com origin takes the conductor's credential: the conductor lib
#   (bin/lib/merge-conductor-lib.sh; GIT_COPY_CHECK_MC_LIB names another file,
#   the test seam), mc_git_auth <owner/repo>, the project's git lock
#   (mc_git_locked), then mc_git_auth_clear. Any other origin (file://, a path)
#   needs no credential.
# GIT_COPY_CHECK_GIT_VERSION overrides the git version read (the test seam).
# rc 0 every copy ok and no risk | 1 any copy not ok or at risk | 2 usage.
set -uo pipefail
DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=bin/lib/git-missing-commit.sh
. "$DIR/bin/lib/git-missing-commit.sh" || { echo "git-copy-check: cannot load bin/lib/git-missing-commit.sh" >&2; exit 2; }

REPOS="${MC_REPOS:-/root/repos}"; REPAIR=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repos) [ $# -ge 2 ] || { echo "usage: $0 [--repos DIR] [--repair]" >&2; exit 2; }; REPOS="$2"; shift 2 ;;
    --repair) REPAIR=1; shift ;;
    -h|--help) sed -n '2,36p' "$0"; exit 0 ;;
    *) echo "usage: $0 [--repos DIR] [--repair]" >&2; exit 2 ;;
  esac
done
[ -d "$REPOS" ] || { echo "git-copy-check: no directory $REPOS" >&2; exit 2; }

GITV="${GIT_COPY_CHECK_GIT_VERSION:-$(git --version 2>/dev/null | awk '{print $3}')}"
# git_older <a> <b> — rc 0 when version a sorts before version b.
git_older() { [ "$1" != "$2" ] && [ "$(printf '%s\n%s\n' "$1" "$2" | sort -V | head -n 1)" = "$1" ]; }

# walk <copy> — prints ok, `missing <sha>` (full sha) or error.
walk() {
  local err sha
  if err=$(GIT_NO_LAZY_FETCH=1 git -C "$1" rev-list origin/main 2>&1 >/dev/null); then echo ok; return 0; fi
  if sha=$(gmc_sha "$err"); then echo "missing $sha"; else echo error; fi
}

# fetch_secs — the bound of one repair fetch: MC_GIT_REPAIR_FETCH_SECS
#   (row catalog/lanes.d/merge-conductor.knobs.d/MC_GIT_REPAIR_FETCH_SECS.json), else 60.
fetch_secs() {
  local v="${MC_GIT_REPAIR_FETCH_SECS:-}"
  case "$v" in ''|*[!0-9]*|0) v=60 ;; esac
  printf '%s' "$v"
}

# repair_loop <name> <copy> <sha> — fetch, walk again, next commit. rc 1 on a failure.
repair_loop() {
  local name="$1" c="$2" sha="$3" why w seen=" "
  while :; do
    case "$seen" in *" $sha "*) echo "$name failed commit=${sha:0:12} reason=the commit is still missing after its fetch"; return 1 ;; esac
    seen+="$sha "
    if why=$(gmc_fetch "$c" "$sha" "$(fetch_secs)"); then
      echo "$name repaired commit=${sha:0:12} reason=$why"
    else
      echo "$name failed commit=${sha:0:12} reason=$why"; return 1
    fi
    w=$(walk "$c")
    case "$w" in
      ok) return 0 ;;
      missing\ *) sha="${w#missing }" ;;
      *) echo "$name failed commit=- reason=the walk after the repair failed for another cause"; return 1 ;;
    esac
  done
}

# repair <name> <copy> <sha> — with the conductor credential for a github.com origin.
repair() {
  local name="$1" c="$2" sha="$3" url slug lib rc=0
  url=$(git -C "$c" config --get remote.origin.url 2>/dev/null)
  if [[ "$url" =~ github\.com[/:]([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+)$ ]]; then
    slug="${BASH_REMATCH[1]%.git}"
    lib="${GIT_COPY_CHECK_MC_LIB:-$DIR/bin/lib/merge-conductor-lib.sh}"
    # shellcheck source=/dev/null
    if ! declare -F mc_git_auth >/dev/null && ! . "$lib" >/dev/null 2>&1; then
      echo "$name failed commit=${sha:0:12} reason=the conductor lib could not be loaded"; return 1
    fi
    mc_git_auth "$slug" >/dev/null 2>&1 || { echo "$name failed commit=${sha:0:12} reason=mc_git_auth found no credential for $slug"; declare -F mc_git_auth_clear >/dev/null && mc_git_auth_clear; return 1; }
    if declare -F mc_git_locked >/dev/null; then
      mc_git_locked "$name" repair_loop "$name" "$c" "$sha" || rc=$?
      [ "$rc" = 99 ] && echo "$name failed commit=${sha:0:12} reason=the git lock for $name was busy"
    else
      repair_loop "$name" "$c" "$sha" || rc=$?
    fi
    mc_git_auth_clear >/dev/null 2>&1
    return "$rc"
  fi
  repair_loop "$name" "$c" "$sha"
}

RC=0
for g in "$REPOS"/*/.git; do
  [ -d "$g" ] || continue
  c="${g%/.git}"; name="${c##*/}"
  partial=n; gmc_partial "$c" && partial=y
  w=$(walk "$c")
  gl=none
  [ -s "$g/gc.log" ] && gl=$(gmc_redact "$(head -n 1 "$g/gc.log" | tr -d '\r')")
  risk=n
  if [ "$partial" = y ] && git_older "$GITV" 2.48 && [ -s "$g/gc.log" ] && gmc_sha "$(cat "$g/gc.log")" >/dev/null; then risk=y; fi
  shown="$w"; case "$w" in missing\ *) shown="missing $(cut -c1-12 <<<"${w#missing }")" ;; esac
  echo "$name partial=$partial git=$GITV walk=$shown risk=$risk gclog=$gl"
  [ "$w" = ok ] && [ "$risk" = n ] || RC=1
  if [ "$REPAIR" = 1 ]; then
    case "$w" in missing\ *) repair "$name" "$c" "${w#missing }" || true ;; esac
  fi
done
exit "$RC"
