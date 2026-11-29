#!/bin/bash
# bin/lib/fly-pool-build-guard.sh — merge guard seam for bin/fly-pool-build.sh
# --write (BH-7454). Sourced, never executed. --write calls fpb_merge_guard
# after the fragments validate and before it replaces bin/fly-pool.sh; a nonzero
# rc stops the write with that rc.
# owner: BH-7454.2 (issue #7543, merge guard), built by BH-8741.
#
# fpb_merge_guard [root] -> rc 0 (write) or rc 1 (refused, one stderr line that
#   starts `fly-pool-build: merge guard:`). root defaults to fpb_root.
#
# ACTIVE ONLY when bin/fly-pool.sh is unmerged in root's index. Then a
# regenerate over the merged fragments is right only when NEITHER side edited
# the render by hand: each side's stage blob must be byte for byte the render
# of that side's own fragments.
#   ours   = stage 2 vs the fragments at HEAD
#   theirs = stage 3 vs the fragments at the first of MERGE_HEAD,
#            CHERRY_PICK_HEAD, REBASE_HEAD that resolves to a commit
# Refused (rc 1): a missing stage 2 or 3 (modify/delete), no theirs commit, a
# side with no config/fly-pool.d/ (it predates the split), a side whose
# fragment set is malformed, or a side whose render differs (a hand edit).
# A refusal never writes, so the caller (mc_resolve_by_regen) restores the
# markers and the hand edit is kept.
#
# rc 0 with no check: root is not a git work tree, root is not its own
# top level (a tree inside an outer repo), or bin/fly-pool.sh is not unmerged.
#
# The sides are read from git objects only (ls-tree + cat-file into a temp
# dir) and joined by fpb_render, so no code of either side runs.
# Needs fpb_root and fpb_render (source bin/fly-pool-build.sh first).

fpb_mg_refuse() { echo "fly-pool-build: merge guard: $*" >&2; return 1; }

# fpb_mg_side_render <root> <commit> <out-dir> -> rc 0 and <out-dir>/render
#   holds the render of <commit>'s config/fly-pool.d/; rc 1 (reason on stderr).
fpb_mg_side_render() {
  local root="$1" c="$2" d="$3" type sha name
  [ "$(git -C "$root" cat-file -t "$c:config/fly-pool.d" 2>/dev/null)" = tree ] \
    || { fpb_mg_refuse "${c:0:12} has no config/fly-pool.d/ (it predates the split)"; return 1; }
  mkdir -p "$d/config/fly-pool.d" || return 1
  while IFS=$' \t' read -r _ type sha name; do
    [ -n "$name" ] || continue
    case "$type" in
      blob) git -C "$root" cat-file blob "$sha" > "$d/config/fly-pool.d/$name" \
              || { fpb_mg_refuse "cannot read ${c:0:12}:config/fly-pool.d/$name"; return 1; } ;;
      *) mkdir -p "$d/config/fly-pool.d/$name" || return 1 ;;
    esac
  done < <(git -C "$root" ls-tree "$c:config/fly-pool.d" 2>/dev/null)
  fpb_render "$d/render" "$d" 2>/dev/null \
    || { fpb_mg_refuse "${c:0:12}: config/fly-pool.d/ is not a valid fragment set"; return 1; }
}

fpb_merge_guard() {
  local root=${1:-$(fpb_root)} top real u ref theirs="" ours tmp rc=0 side c stage
  top=$(git -C "$root" rev-parse --show-toplevel 2>/dev/null) || return 0
  real=$(cd "$root" 2>/dev/null && pwd -P) || return 0
  [ "$top" = "$real" ] || return 0
  u=$(git -C "$root" ls-files -u -- bin/fly-pool.sh 2>/dev/null) \
    || { fpb_mg_refuse "cannot read the index of $root"; return 1; }
  [ -n "$u" ] || return 0
  awk '$3 == 2 { f = 1 } END { exit !f }' <<<"$u" && awk '$3 == 3 { f = 1 } END { exit !f }' <<<"$u" \
    || { fpb_mg_refuse "bin/fly-pool.sh has no stage 2 or no stage 3 (modify/delete); nothing to render over"; return 1; }
  for ref in MERGE_HEAD CHERRY_PICK_HEAD REBASE_HEAD; do
    theirs=$(git -C "$root" rev-parse -q --verify "$ref^{commit}" 2>/dev/null) && break
    theirs=""
  done
  [ -n "$theirs" ] || { fpb_mg_refuse "no MERGE_HEAD, CHERRY_PICK_HEAD or REBASE_HEAD resolves; cannot tell whose side stage 3 is"; return 1; }
  ours=$(git -C "$root" rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null) \
    || { fpb_mg_refuse "HEAD does not resolve"; return 1; }
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fpb-guard.XXXXXX") || { fpb_mg_refuse "mktemp failed"; return 1; }
  for side in ours theirs; do
    if [ "$side" = ours ]; then c=$ours; stage=2; else c=$theirs; stage=3; fi
    fpb_mg_side_render "$root" "$c" "$tmp/$side" || { rc=1; break; }
    git -C "$root" cat-file blob ":$stage:bin/fly-pool.sh" > "$tmp/$side/stage" 2>/dev/null \
      || { fpb_mg_refuse "cannot read stage $stage of bin/fly-pool.sh"; rc=1; break; }
    if ! cmp -s "$tmp/$side/render" "$tmp/$side/stage"; then
      fpb_mg_refuse "$side (${c:0:12}) hand-edited bin/fly-pool.sh: it is not the render of its own config/fly-pool.d/; run bin/fly-pool-build.sh --absorb on that side"
      rc=1; break
    fi
  done
  rm -rf "$tmp"
  return "$rc"
}
