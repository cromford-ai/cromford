#!/bin/bash
# bin/lead-carry-refusals.sh — BH-9438 item 7 (BH-10584). READ-ONLY.
#
# Counts the conductor's `LEAD_CARRY refused … reason=patch changed` lines and
# classifies each one against the project clone:
#   patch_same        bin/lib/patch-same.sh accepts the pair today (main-merge,
#                     patch-id, identical)
#   tree_merge        bin/lib/lead-carry-tree.sh: G's patch merged onto H's main
#                     base gives H's tree
#   tree_merge_regen  the same, plus only main-declared generated paths differ
#   other             none of these (a fix round, a hand-resolved conflict, ...)
#   unresolved        no clone for the slug, or a 12-char sha that does not
#                     resolve to one commit in it
#
# Usage:
#   bin/lead-carry-refusals.sh [--log <file>] [--fetch]
#     --log <file>  the conductor log (default: $HARNESS/logs/merge-conductor.log)
#     --fetch       fetch main and refs/pull/<num>/head into each clone first
# Env: HARNESS (default /root/harness), FLEET_CONF (default $HARNESS/fleet.conf),
#      REPOS_ROOT (default /root/repos).
# Output: one line,
#   refused=<n> unresolved=<n> patch_same=<n> tree_merge=<n> tree_merge_regen=<n> other=<n>
# Exit: 0, or 2 on a usage error or a log that cannot be read. Writes nothing.
set -uo pipefail
SELF=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
H="${HARNESS:-/root/harness}"
LOGF="$H/logs/merge-conductor.log"; FETCH=0
while [ $# -gt 0 ]; do
  case "$1" in
    --log) [ $# -ge 2 ] || { echo "usage: $0 [--log <file>] [--fetch]" >&2; exit 2; }; LOGF="$2"; shift 2 ;;
    --fetch) FETCH=1; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) echo "usage: $0 [--log <file>] [--fetch]" >&2; exit 2 ;;
  esac
done
[ -r "$LOGF" ] || { echo "lead-carry-refusals: cannot read $LOGF" >&2; exit 2; }
FC="${FLEET_CONF:-$H/fleet.conf}"
ROOT="${REPOS_ROOT:-/root/repos}"

# The readers: patch_same, lc_tree_same, and mc_regen_table (the conductor lib).
# shellcheck source=bin/lib/patch-same.sh
. "$SELF/lib/patch-same.sh" || { echo "lead-carry-refusals: cannot load patch-same.sh" >&2; exit 2; }
# shellcheck source=bin/lib/lead-carry-tree.sh
. "$SELF/lib/lead-carry-tree.sh" || { echo "lead-carry-refusals: cannot load lead-carry-tree.sh" >&2; exit 2; }
if ! command -v mc_regen_table >/dev/null 2>&1; then
  export HARNESS="$H"
  set +u   # the conductor lib reads optional env unguarded
  # shellcheck source=bin/lib/merge-conductor-lib.sh
  [ -r "$SELF/lib/merge-conductor-lib.sh" ] && . "$SELF/lib/merge-conductor-lib.sh" >/dev/null 2>&1
  set -u
fi

# _sha <repo> <prefix> — the one commit the prefix names, else rc 1.
_sha() {
  [[ "$2" =~ ^[0-9a-f]{7,40}$ ]] || return 1
  git -C "$1" rev-parse --verify --quiet "$2^{commit}" 2>/dev/null
}

refused=0 unres=0 ps=0 tm=0 tmr=0 other=0
declare -A FETCHED=()
while IFS=$'\t' read -r key from to; do
  refused=$((refused + 1))
  slug="${key%#*}" num="${key##*#}"
  project=$(awk -v r="$slug" '$1 !~ /^#/ && $2 == r {print $1; exit}' "$FC" 2>/dev/null)
  repo="$ROOT/$project"
  if [ -z "$project" ] || [ ! -d "$repo/.git" ]; then unres=$((unres + 1)); continue; fi
  if [ "$FETCH" = 1 ] && [ -z "${FETCHED[$repo|$num]:-}" ]; then
    git -C "$repo" fetch -q origin main "+refs/pull/$num/head:refs/remotes/origin/pr/$num" >/dev/null 2>&1 \
      || git -C "$repo" fetch -q origin main >/dev/null 2>&1 || true
    FETCHED[$repo|$num]=1
  fi
  g=$(_sha "$repo" "$from") && h=$(_sha "$repo" "$to") || { unres=$((unres + 1)); continue; }
  if patch_same "$repo" origin/main "$g" "$h" >/dev/null 2>&1; then ps=$((ps + 1)); continue; fi
  case "$(lc_tree_same "$repo" origin/main "$g" "$h" 2>/dev/null)" in
    tree-merge) tm=$((tm + 1)) ;;
    tree-merge-regen) tmr=$((tmr + 1)) ;;
    *) other=$((other + 1)) ;;
  esac
done < <(sed -nE 's/^(.* )?([^ #]+#[0-9]+) LEAD_CARRY refused from=([0-9a-f]+) to=([0-9a-f]+) .* reason=patch changed.*$/\2\t\3\t\4/p' "$LOGF")
printf 'refused=%s unresolved=%s patch_same=%s tree_merge=%s tree_merge_regen=%s other=%s\n' \
  "$refused" "$unres" "$ps" "$tm" "$tmr" "$other"
