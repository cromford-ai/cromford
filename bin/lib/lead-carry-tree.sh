# shellcheck shell=bash
# bin/lib/lead-carry-tree.sh — BH-9438 item 7 (BH-10584). Sourced by
# bin/lib/lead-carry.sh and bin/lead-carry-refusals.sh, never run.
#
# THE CASE. A lead verdict stands on head G. The conductor "rebase" is a
# `git merge origin/main`, and mc_regen_generated (bin/lib/mc/rebase.sh) then
# adds one NON-merge commit `regenerate <paths> after rebase onto <ref>` when a
# declared generated file differs. patch_same's main-merge rung needs every new
# commit to be a clean merge, so the regenerate commit fails it, and patch-id
# fails because the merge moved the base. The carry was refused with
# `patch changed`, and a head whose PR lines did not change paid a re-review.
#
# THE RULE (content, not commit shape). lc_tree_same <git-dir> <main-ref> <G> <H>:
#   mg = merge-base(main, G), mh = merge-base(main, H); mg != mh and mg is an
#   ancestor of mh (main only moved forward). T = G's patch merged onto mh
#   (`git merge-tree --write-tree --merge-base=mg mh G`, exit 0 only: a
#   conflict is never a pass).
#   - T equals H's tree                      -> prints tree-merge, rc 0
#   - T and H differ only in paths that mh's own generated-files table
#     declares (mc_regen_table, read from main's side so a PR cannot declare
#     its own path), and MC_LEAD_CARRY_REGEN != 0 -> prints tree-merge-regen, rc 0
#   - anything else, or any git failure       -> rc 1
#
# Knobs (rows in catalog/lanes.d/merge-conductor.knobs.d/):
#   MC_LEAD_CARRY_TREE   (MC_LEAD_CARRY_TREE.json; code fallback 1) — 0: lead_carry
#                        does not ask this rule (read in lead_carry and lc_tree_same).
#   MC_LEAD_CARRY_REGEN  (MC_LEAD_CARRY_REGEN.json; code fallback 1) — 0: only
#                        tree-merge carries, never tree-merge-regen.

# _lc_tree_declared <path> <table paths> — rc 0 when <path> is a declared path
#   or glob, or lies under a declared directory.
_lc_tree_declared() {
  local p="$1" d
  while IFS= read -r d; do
    d="${d%/}"
    [ -n "$d" ] || continue
    [ "$p" = "$d" ] && return 0
    case "$p" in "$d"/*) return 0 ;; esac
    # The table holds a path or a glob (mc_regen_table).
    # shellcheck disable=SC2053
    [[ $p == $d ]] && return 0
  done <<<"$2"
  return 1
}

lc_tree_same() {
  local g="$1" main="$2" gs="$3" hs="$4" mg mh t ht diff p table rc=0
  [ "${MC_LEAD_CARRY_TREE:-1}" != 0 ] || return 1
  [ -n "$g" ] && [ -n "$main" ] && [ -n "$gs" ] && [ -n "$hs" ] || return 1
  mg=$(git -C "$g" merge-base "$main" "$gs" 2>/dev/null) && [[ "$mg" =~ ^[0-9a-f]{40}$ ]] || return 1
  mh=$(git -C "$g" merge-base "$main" "$hs" 2>/dev/null) && [[ "$mh" =~ ^[0-9a-f]{40}$ ]] || return 1
  # The same base is the byte rungs' case (patch_same), not this one.
  [ "$mg" != "$mh" ] || return 1
  git -C "$g" merge-base --is-ancestor "$mg" "$mh" 2>/dev/null || return 1
  t=$(git -C "$g" merge-tree --write-tree --merge-base="$mg" "$mh" "$gs" 2>/dev/null) || rc=$?
  [ "$rc" = 0 ] || return 1
  t=${t%%$'\n'*}
  [[ "$t" =~ ^[0-9a-f]{40}$ ]] || return 1
  ht=$(git -C "$g" rev-parse --verify --quiet "$hs^{tree}" 2>/dev/null) || return 1
  if [ "$t" = "$ht" ]; then printf 'tree-merge'; return 0; fi
  [ "${MC_LEAD_CARRY_REGEN:-1}" != 0 ] || return 1
  command -v mc_regen_table >/dev/null 2>&1 || return 1
  diff=$(git -C "$g" diff-tree -r --no-renames --name-only "$t" "$ht" 2>/dev/null) || return 1
  [ -n "$diff" ] || return 1
  table=$(mc_regen_table "$g" "$mh" | cut -f1)
  [ -n "$table" ] || return 1
  # A declared path is a file or a directory (mc_regen_generated stages it with
  # `git add -A -- <path>`), so a path under a declared directory counts too.
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    _lc_tree_declared "$p" "$table" || return 1
  done <<<"$diff"
  printf 'tree-merge-regen'
  return 0
}
