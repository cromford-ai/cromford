#!/bin/bash
# tests/mr-red-map-hooks.bh-12075-test.sh — BH-12075 (F128, F494, F495, the
# red-map part). bin/lib/mr-red-map.sh merges a PR's head in a worktree, as
# root. With a relative core.hooksPath (husky) a hook is a file the PR commits,
# so git must run there with the repo's hooks off.
#
#   M0 the fixture's hooks do run under plain git (else M1 to M4 prove nothing)
#   M1 mrm_tree with a PR: rc 0, the tree holds the merge, no hook ran
#   M2 the conflict path (rc 3) and mrm_tree_rm: no hook ran, no tree is left
#   M3 with no runner lib beside it, mrm_tree is rc 1 and leaves no tree
#   M4 mrm_proof_run: a hooks path from the box's git config does not run a
#      file of the tree; with no runner lib it is norun
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mr-red-map-hooks.bh-12075-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
check() { if eval "$2"; then ok; else bad "$1"; fi; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }

export GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.invalid \
       GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.invalid \
       GIT_CONFIG_NOSYSTEM=1 HOME="$T/home" TMPDIR="$T/tmp" MRM_PROOF_TMP="$T/tmp"
mkdir -p "$HOME" "$TMPDIR" "$T/drop"; chmod 755 "$TMPDIR"; chmod 777 "$T/drop"
dropped() { find "$T/drop" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' '; }
drop_reset() { scratch_rm "$T/drop" || exit 1; mkdir "$T/drop"; chmod 777 "$T/drop"; }
trees() { find "$TMPDIR" -maxdepth 1 -name 'mr-red-tree.*' | wc -l; }

# A tree of its own: M3 removes the runner from it.
scratch_install_closure bin/lib/mr-red-map.sh "$T/h" >/dev/null || exit 1
check "the closure of the red map carries the runner" '[ -f "$T/h/bin/lib/pr-tree-run.sh" ]'
LIBF="$T/h/bin/lib/mr-red-map.sh"
# The lane's fetch helper; the pin below means that mrm_tree does not call it.
_lw_warm_git() { shift; git "$@"; }
# shellcheck source=bin/lib/mr-red-map.sh
. "$LIBF" || { echo "FAIL: the lib does not load"; exit 1; }

# The clone: main holds a harmless .husky, each PR branch commits payloads there.
C="$T/clone"; mkdir -p "$C/tests"; git init -q -b main "$C"
echo base > "$C/f"; printf 'exit 0\n' > "$C/tests/s.sh"; git -C "$C" add -A; git -C "$C" commit -qm base
B=$(git -C "$C" rev-parse HEAD)
hooks() {
  local h
  mkdir -p "$C/.husky"
  for h in post-checkout pre-merge-commit prepare-commit-msg commit-msg post-merge post-commit pre-commit reference-transaction; do
    printf '#!/bin/sh\ntouch %q\n' "$T/drop/$h" > "$C/.husky/$h"; chmod +x "$C/.husky/$h"
  done
}
git -C "$C" checkout -qb pr-clean; hooks; echo pr > "$C/g"; git -C "$C" add -A; git -C "$C" commit -qm clean; PC=$(git -C "$C" rev-parse HEAD)
echo pr > "$C/f"; git -C "$C" commit -qam conflict; PX=$(git -C "$C" rev-parse HEAD)
git -C "$C" checkout -q main; echo main > "$C/f"; echo m > "$C/m"; git -C "$C" add -A; git -C "$C" commit -qm "main moves on"; BX=$(git -C "$C" rev-parse HEAD)
# The base that also holds the payloads: post-checkout can then run at once.
git -C "$C" checkout -q --detach "$B"; hooks; echo m > "$C/m"; git -C "$C" add -A; git -C "$C" commit -qm "a base with the hooks"; BH=$(git -C "$C" rev-parse HEAD)
git -C "$C" checkout -q main
git -C "$C" config core.hooksPath .husky
drop_reset

# ── M0 ──────────────────────────────────────────────────────────────────────
# git reads the relative path from the clone when it adds a worktree, so the
# clone itself stands on the commit that holds the payloads.
git -C "$C" checkout -q --detach "$BH" 2>/dev/null; drop_reset
git -C "$C" worktree add -q --detach "$T/plain" "$BH" >/dev/null 2>&1
git -C "$T/plain" merge --no-edit -q "$PC" >/dev/null 2>&1
check "M0 plain git runs the PR's hooks [$(dropped)]" '[ -e "$T/drop/post-checkout" ] && [ -e "$T/drop/post-merge" ]'
git -C "$C" worktree remove --force "$T/plain"; drop_reset

# ── M1 ──────────────────────────────────────────────────────────────────────
for base in "$B" "$BH" "$BX"; do
  out=$(mrm_tree "$C" acme/fixt "$base" 7 "$PC"); rc=$?; tree=${out%% *}
  eq "M1 mrm_tree rc and head (base ${base:0:7})" "$rc:${out##* }" "0:$PC"
  check "M1 the tree holds both sides" '[ -f "$tree/g" ] && git -C "$tree" merge-base --is-ancestor "$base" HEAD && git -C "$tree" merge-base --is-ancestor "$PC" HEAD'
  eq "M1 no hook of the PR ran" "$(dropped)" ""
  # ── M2 ────────────────────────────────────────────────────────────────────
  mrm_tree_rm "$C" "$tree"; eq "M2 mrm_tree_rm: gone, and no hook ran" "$(trees):$(dropped)" "0:"
  drop_reset
done
out=$(mrm_tree "$C" acme/fixt "$BX" 7 "$PX"); rc=$?
eq "M2 a conflict: rc 3" "$rc:$out" "3:conflict"
eq "M2 ...no hook ran and no tree is left" "$(dropped):$(trees)" ":0"
eq "M2 ...and the clone knows only itself" "$(git -C "$C" worktree list | wc -l)" 1
drop_reset

# ── M4: the box's own git config names a relative hooks path ────────────────
git config --global core.hooksPath .husky
mkdir -p "$T/ptree"; git -C "$C" archive "$BH" | tar -x -C "$T/ptree"
eq "M4 the proof ran" "$(mrm_proof_run "$T/ptree" tests/s.sh 60 "$T/proof.out")" 0
eq "M4 no hook of the tree ran" "$(dropped)" ""
git config --global --unset core.hooksPath

# ── M3: no runner ───────────────────────────────────────────────────────────
rm "$T/h/bin/lib/pr-tree-run.sh"; drop_reset
bare() ( unset -f ptr_nohooks ptr_open; . "$LIBF"; "$@" )
out=$(bare mrm_tree "$C" acme/fixt "$BH" 7 "$PC"); eq "M3 no runner: rc 1 and no output" "$?:$out" "1:"
eq "M3 ...no hook ran and no tree is left" "$(dropped):$(trees):$(git -C "$C" worktree list | wc -l)" ":0:1"
eq "M3 ...and a proof is norun" "$(bare mrm_proof_run "$T/ptree" tests/s.sh 60 "$T/proof.out")" norun
eq "M3 no snapshot is left" "$(find "$TMPDIR" -maxdepth 1 -name 'mr-red-proof.*' | wc -l)" 0

echo "mr-red-map-hooks: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
