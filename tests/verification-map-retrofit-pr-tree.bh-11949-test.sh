#!/bin/bash
# tests/verification-map-retrofit-pr-tree.bh-11949-test.sh — BH-11949. The
# verification-map README repair runs the harness's own build script on a PR's
# merged tree and never the tree's copy (F25, F39), and root neither reads nor
# writes through a symlink that the PR commits.
#
#   V1 the conflict path, through mc_resolve_conflicts and through the CLI
#   V2 the clean-merge path, through mc_rebase
#   V3 a symlink at any path the repair reads or writes: rc 3, the target is
#      unchanged and nothing of it reaches the README
#   V4 the scratch files are not in the PR's tree, where a name can be planted
#   V5 (sibling) the CLI runs no hook that the PR commits
#   V6 a box with no build script of its own declines; it never takes the PR's
#
# The payload leaves a file in a drop dir and exits 0, so on the old code it both
# ran and passed itself off as "in sync". Real git throughout; `gh` is a stub.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/verification-map-retrofit-pr-tree.bh-11949-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }

export HOME="$T/home" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$T/tmp" "$T/drop" "$T/fakebin"
git config --global user.email t@example.invalid; git config --global user.name t
git config --global init.defaultBranch main; git config --global commit.gpgsign false
export TMPDIR="$T/tmp" HARNESS="$T/h"
mkdir -p "$HARNESS"/{logs,state,locks,flags,tmp,builds,config,bin/lib}
cp "$DIR/config/generated-paths.conf" "$HARNESS/config/"
# The box's own install: the conductor takes the retrofit core from $HARNESS/bin.
scratch_install_closure bin/verification-map-retrofit.sh "$HARNESS" >/dev/null || exit 1
scratch_install_closure bin/verification-map-build.sh "$HARNESS" >/dev/null || exit 1
DROP="$T/drop"
drop_reset() { find "$DROP" -mindepth 1 -delete; }
dropped() { find "$DROP" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' '; }

RETRO="$DIR/bin/verification-map-retrofit.sh"
OWN="$DIR/bin/verification-map-build.sh"
# shellcheck source=/dev/null
. "$DIR/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1 || { echo "FAIL: cannot source the conductor lib"; exit 1; }
mc_init >/dev/null 2>&1
MCLOG="$HARNESS/logs/merge-conductor.log"
mc_git_auth_clear() { :; }
mc_pool_rebase_enabled() { return 1; }
mc_vmr_load || { echo "FAIL: cannot load the retrofit core"; exit 1; }

# The stub gh: PR 1 is ticket/bh-560 at the sha in $T/head; the ticket is unheld.
. "$DIR/tests/lib/hold-fixture.sh" || exit 1
hold_fixture_answer_lib "$T/holdfx" || exit 1
export HOLD_FX_ANSWER="$T/holdfx/hold-answer.sh" T_HEAD="$T/head"
cat > "$T/fakebin/gh" <<'GHEOF'
#!/bin/bash
. "$HOLD_FX_ANSWER" && hold_answer "$@" && exit 0
case "$*" in
  *repos/o/r/pulls/1*) printf 'HTTP/2.0 200 \r\n\r\n{"number":1,"head":{"ref":"ticket/bh-560","sha":"%s","repo":{"fork":false}}}\n' "$(cat "$T_HEAD")" ;;
  *) printf 'HTTP/2.0 201 \r\n\r\n{"id":1}\n' ;;
esac
GHEOF
chmod +x "$T/fakebin/gh"; export PATH="$T/fakebin:$PATH"

VM=docs/verification-map
ROW='| Gamma | [gamma.md](gamma.md) | `bin/gamma.sh` |'
c() { git -C "$1" add -A && git -C "$1" commit -qm "$2"; }
payload() { printf '#!/bin/bash\ntouch %q\nexit 0\n' "$DROP/$2" > "$1"; chmod +x "$1"; }

# mkfix <name> [union] [hooks] — $T/<name>/work. The base has the hand-edited
# README and main's build script; main then moves to the generated layout; the PR
# appends one row and replaces the build script with a payload.
mkfix() {
  local n="$1" w="$T/$1/work" h; shift
  mkdir -p "$w/bin" "$w/$VM"; git init -q "$w"
  printf '# Map\n\n| feature | entry | primary lane |\n|---|---|---|\n| Alpha | [alpha.md](alpha.md) | `bin/alpha.sh` |\n' > "$w/$VM/README.md"
  cp "$OWN" "$w/bin/"
  case " $* " in *" union "*) printf '%s/README.md merge=union\n' "$VM" > "$w/.gitattributes" ;; esac
  c "$w" base
  git -C "$w" checkout -qb ticket/bh-560
  printf '%s\n' "$ROW" >> "$w/$VM/README.md"
  payload "$w/bin/verification-map-build.sh" pr-builder
  case " $* " in *" hooks "*)
    mkdir "$w/.husky"
    for h in post-checkout pre-merge-commit pre-commit post-commit post-merge pre-push; do payload "$w/.husky/$h" "hook-$h"; done ;;
  esac
  c "$w" pr
  git -C "$w" checkout -q main
  mkdir -p "$w/$VM/index" "$w/$VM/entries"
  printf '# Map\n\nIntro.\n' > "$w/$VM/index/head.md"
  printf '## Driving conventions\n\n- Drive it.\n' > "$w/$VM/index/tail.md"
  printf '| Alpha | [alpha.md](alpha.md) | `bin/alpha.sh` |\n' > "$w/$VM/entries/BH-1.md"
  "$OWN" --repo "$w" >/dev/null || return 1
  c "$w" main2
  git clone -q --bare "$w" "$T/$n/origin.git" 2>/dev/null
}
# merging <name> — on the PR's branch with main's merge stopped on the README.
merging() {
  W="$T/$1/work"
  git -C "$W" checkout -q ticket/bh-560
  git -C "$W" merge -q --no-edit main >/dev/null 2>&1 && return 1
  [ "$(git -C "$W" diff --name-only --diff-filter=U)" = "$VM/README.md" ]
}
# repaired <label> <tree> — the README is what the harness's own script builds.
repaired() {
  if "$OWN" --check-committed --repo "$2" >/dev/null 2>&1; then ok; else bad "$1 the README is not what main's builder renders"; fi
  eq "$1 the row is in the entry file" "$(cat "$2/$VM/entries/BH-560.md" 2>&1)" "$ROW"
  eq "$1 one header and two rows" "$(grep -c '^| ' "$2/$VM/README.md")" 3
}

# ── V1 the conflict path ─────────────────────────────────────────────────────
mkfix v1 || bad "V1 fixture"
merging v1 || bad "V1 the fixture must conflict on the README only"
drop_reset
OUT=$(mc_resolve_conflicts "$W" ticket/bh-560); RC=$?
eq "V1 rc" "$RC:$OUT" "0:"
eq "V1 the PR's build script never ran" "$(dropped)" ""
repaired V1 "$W"
eq "V1 both paths are staged" "$(git -C "$W" diff --cached --name-only -- "$VM/README.md" "$VM/entries/BH-560.md" | wc -l)" 2

# The operator CLI on the same PR. cli <name> — RC, OUT and a clone of the result.
cli() {
  local w="$T/$1/work"
  git -C "$w" checkout -q main
  git -C "$w" remote add origin https://github.com/o/r.git
  git -C "$w" config "url.$T/$1/origin.git.insteadOf" https://github.com/o/r.git
  git -C "$w" rev-parse ticket/bh-560 > "$T_HEAD"
  drop_reset
  OUT=$("$RETRO" "$w" 1 2>&1); RC=$?
  git clone -q -b ticket/bh-560 "$T/$1/origin.git" "$T/$1/pushed" 2>/dev/null
}
mkfix v1cli || bad "V1 cli fixture"; cli v1cli
eq "V1 cli rc ($OUT)" "$RC" 0
eq "V1 cli: the PR's build script never ran" "$(dropped)" ""
repaired "V1 cli" "$T/v1cli/pushed"
# Its own "nothing to retrofit" question: a second run is a no-op, not a repair.
git -C "$T/v1cli/work" branch -qf ticket/bh-560 "$(git -C "$T/v1cli/pushed" rev-parse HEAD)"
git -C "$T/v1cli/work" rev-parse ticket/bh-560 > "$T_HEAD"; drop_reset
OUT=$("$RETRO" "$T/v1cli/work" 1 2>&1); RC=$?
eq "V1 cli again: nothing to do ($OUT)" "$RC" 5
eq "V1 cli again: the PR's build script never ran" "$(dropped)" ""

# ── V2 the clean-merge path, through mc_rebase ───────────────────────────────
mkfix v2 union || bad "V2 fixture"
mc_git_auth() { MC_REMOTE="$T/v2/origin.git"; return 0; }
export MC_REPOS="$T/v2/repos"; mkdir -p "$MC_REPOS"
git clone -q "$T/v2/origin.git" "$MC_REPOS/demo-os" 2>/dev/null
drop_reset; : > "$MCLOG"
OUT=$(mc_rebase o/r demo-os ticket/bh-560 "$(git -C "$T/v2/origin.git" rev-parse ticket/bh-560)" https://github.com/o/r/pull/1 main 2>/dev/null); RC=$?
eq "V2 rc" "$RC" 0
eq "V2 the PR's build script never ran" "$(dropped)" ""
git clone -q -b ticket/bh-560 "$T/v2/origin.git" "$T/v2/pushed" 2>/dev/null
repaired V2 "$T/v2/pushed"
if grep -q 'repaired after a CLEAN union merge' "$MCLOG"; then ok; else bad "V2 the log does not name the repair: $(tail -n 3 "$MCLOG")"; fi

# ── V3 symlinks ──────────────────────────────────────────────────────────────
# Each path in turn is moved out of the tree and linked back, so all that differs
# from V1 is the link. An entry file that is not there yet gets a dangling link.
sum() { find "$T/out" -type f -exec md5sum {} + | sort; find "$T/out" | sort; }
for p in index index/head.md index/tail.md entries README.md entries/BH-560.md; do
  n="v3-${p//\//-}"
  mkfix "$n" && merging "$n" || { bad "V3 $p fixture"; continue; }
  mkdir "$T/out"
  if [ -e "$W/$VM/$p" ]; then mv "$W/$VM/$p" "$T/out/target"; fi
  ln -s "$T/out/target" "$W/$VM/$p"
  SUM=$(sum); README=$(md5sum < "$W/$VM/README.md")
  drop_reset
  OUT=$(vmr_resolve_readme "$W" "$(git -C "$W" merge-base HEAD MERGE_HEAD)" "$(git -C "$W" rev-parse HEAD)" BH-560 MERGE_HEAD 2>&1); RC=$?
  eq "V3 $p rc" "$RC" 3
  eq "V3 $p: nothing outside the tree changed" "$(sum)" "$SUM"
  eq "V3 $p: the README is as it was" "$(md5sum < "$W/$VM/README.md")" "$README"
  eq "V3 $p: nothing of the PR ran" "$(dropped)" ""
  if grep -q "$VM/$p.*symlink" <<<"$OUT"; then ok; else bad "V3 $p: the reason does not name the path: $OUT"; fi
  # Rendered through the link the bytes do match, so only the path check says no.
  case "$p" in index*)
    "$OWN" --repo "$W" >/dev/null 2>&1
    if "$OWN" --check-committed --repo "$W" >/dev/null 2>&1; then ok; else bad "V3 $p: the README must match its sources here"; fi
    if vmr_check_in_sync "$W" 2>/dev/null; then bad "V3 $p: a tree with a symlink is never in sync"; else ok; fi ;;
  esac
  rm -rf "$T/out"
done
# The same, committed: a file of the hub that the PR names as the map's intro
# must not reach a README that the lane then pushes.
mkfix v3leak union || bad "V3 leak fixture"
W="$T/v3leak/work"; echo fixture-secret > "$T/secret"
git -C "$W" checkout -q main; ln -sf "$T/secret" "$W/$VM/index/head.md"; c "$W" 'the stacked parent links a hub file'
PRE=$(git -C "$W" rev-parse ticket/bh-560)
git -C "$W" checkout -q ticket/bh-560
git -C "$W" merge -q --no-edit main >/dev/null 2>&1 || bad "V3 leak: the merge must be clean"
AT=$(git -C "$W" rev-parse HEAD); : > "$MCLOG"
mc_resolve_vmap_clean_merge "$W" ticket/bh-560 "$PRE" main; RC=$?
eq "V3 leak: declined" "$RC" 1
eq "V3 leak: no commit" "$(git -C "$W" rev-parse HEAD)" "$AT"
if grep -q fixture-secret "$W/$VM/README.md"; then bad "V3 leak: the hub's file is in the README"; else ok; fi
if grep -q 'declined (rc 3.*symlink' "$MCLOG"; then ok; else bad "V3 leak: the log has no reason: $(tail -n 3 "$MCLOG")"; fi

# ── V4 scratch files ─────────────────────────────────────────────────────────
# The old names held only the pid, so a PR could commit a link at each of them.
mkfix v4 && merging v4 || bad "V4 fixture"
mkdir "$T/planted"
for f in ".git-vmr-theirs-readme.$$" ".git-vmr-readme-keep.$$" "$VM/README.md.vmr.$$"; do ln -s "$T/planted/${f##*/}" "$W/$f"; done
OUT=$(mc_resolve_conflicts "$W" ticket/bh-560); RC=$?
eq "V4 rc" "$RC" 0
eq "V4 nothing was written through a planted link" "$(find "$T/planted" -mindepth 1)" ""
eq "V4 no scratch is left" "$(find "$T/tmp" -maxdepth 1 -name 'vmr.*')" ""

# ── V5 hooks ─────────────────────────────────────────────────────────────────
mkfix v5 hooks || bad "V5 fixture"
git -C "$T/v5/work" config core.hooksPath .husky
cli v5
eq "V5 rc ($OUT)" "$RC" 0
eq "V5 no hook of the PR ran" "$(dropped)" ""
repaired V5 "$T/v5/pushed"

# ── V6 no build script on this box ───────────────────────────────────────────
mkfix v6 && merging v6 || bad "V6 fixture"
scratch_install_closure bin/verification-map-retrofit.sh "$T/bare" >/dev/null || bad "V6 install"
rm -f "$T/bare/bin/verification-map-build.sh"
drop_reset; BEFORE=$(md5sum < "$W/$VM/README.md")
OUT=$(bash -c '. "$1" && vmr_resolve_readme "$2" "$3" HEAD BH-560 MERGE_HEAD' _ "$T/bare/bin/verification-map-retrofit.sh" "$W" "$(git -C "$W" merge-base HEAD MERGE_HEAD)" 2>&1); RC=$?
eq "V6 declined" "$RC" 1
eq "V6 the PR's build script never ran" "$(dropped)" ""
eq "V6 the README is as it was" "$(md5sum < "$W/$VM/README.md")" "$BEFORE"
if grep -q 'this box has no' <<<"$OUT"; then ok; else bad "V6 no reason: $OUT"; fi

echo "verification-map-retrofit-pr-tree: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
