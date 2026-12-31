#!/bin/bash
# tests/mc-pr-tree.bh-11949-test.sh — BH-11949. The merge conductor never runs a
# PR's code as root beside the fleet's secrets. The payloads are what a hostile
# PR would commit; each one leaves a file in a drop dir that nobody can write, so
# a payload that ran at all, isolated or not, is seen.
#
#   R0 the control: main's own generator runs isolated and its render is pushed
#   R1 clean merge, the PR edits the generator: it never runs, no regenerate
#      commit, the rebase still lands (F4)
#   R2 conflict on a registered path, the PR edits the generator: a REAL conflict
#      with its markers, in a merge and in a rebase stop (F18). The same merge
#      with main's generator is settled.
#   R3 a hand edit of the CI workflow on one side is still refused by the
#      generator's merge guard, inside the runner
#   R4 stacked base: a generator, or a table row, that only the parent PR's
#      branch has is not trusted
#   R5 could not run (the PR tracks node_modules): no commit after a clean merge,
#      a real conflict in a stopped one
#   R6 clean merge, a render in the generator's own directory (bin/): a hand edit
#      of it, or its removal with its registry row, is never replaced by main's
#      render; a fragment edit is still rendered
#   G1 the typecheck and unit gates: the PR's npm scripts see no secret and write
#      neither a root file nor the hub clone's node_modules; a red gate is still
#      rc 2; a gate that cannot run is said, and CI is the gate (F3)
#   H1 a repo with a relative core.hooksPath: no hook that the PR commits runs in
#      mc_rebase, mc_restack or the steps that other lanes call directly
#   S1 the schema check runs the harness's own builder and splitter, never the
#      PR's, and reads no fragment through a symlink (F12)
#   P1 the README and package.json resolvers import no module that the PR
#      commits, and write through no symlink (F15)
#   P2 the append-union step imports none either
#
# Driven through mc_rebase, mc_resolve_conflicts and mc_rebase_regen_continue on
# real git. Seams replaced: mc_git_auth (a local bare repo) and the pool switch.
# On a non-root runner the uid assertion prints a SKIP line; the rest run.
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-pr-tree.bh-11949-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
# private <uid> — a uid of the runner's range (BH-12075): not root, not nobody.
private() { [[ "$1" =~ ^[0-9]+$ ]] && [ "$1" -ge 1900000000 ] && [ "$1" -lt 2000000000 ] && echo private || echo "$1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
has() { if grep -qF -- "$2" "$3" 2>/dev/null; then ok; else bad "$1: no [$2] in $(tail -n 8 "$3" 2>&1)"; fi; }

export HOME="$T/home" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$T/tmp" "$T/drop"; chmod 755 "$T/tmp"; chmod 777 "$T/drop"
git config --global user.email t@example.invalid; git config --global user.name t
git config --global init.defaultBranch main; git config --global commit.gpgsign false
export TMPDIR="$T/tmp" HARNESS_SECRET=fixture-secret MC_GIT_TOKEN=fixture-mc
DROP="$T/drop"
drop_reset() { find "$DROP" -mindepth 1 -delete; }
dropped() { find "$DROP" -mindepth 1 -printf '%f\n' | sort | tr '\n' ' '; }
left() { find "$T/tmp" -maxdepth 1 -name 'ptr.*' | wc -l; }

export HARNESS="$T/h"
mkdir -p "$HARNESS"/{logs,state,locks,flags,tmp,builds,config}
cp "$DIR/config/generated-paths.conf" "$HARNESS/config/"
printf 'docs/out.md\tbin/gen.sh\n.github/workflows/harness-ci.yml\tbin/render-ci-workflow.sh --write\n' > "$HARNESS/config/regenerated-paths.conf"
# shellcheck source=/dev/null
. "$DIR/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1 || { echo "FAIL: cannot source the conductor lib"; exit 1; }
mc_init >/dev/null 2>&1
MCLOG="$HARNESS/logs/merge-conductor.log"
mc_git_auth_clear() { :; }
mc_pool_rebase_enabled() { return 1; }

# ── the fixture ──────────────────────────────────────────────────────────────
# gen <repo> [payload] — the generator: docs/out.md from docs/src/*.txt.
gen() {
  { printf '#!/bin/bash\n'
    [ -z "${2:-}" ] || printf 'touch %q\n' "$DROP/$2"
    printf 'touch %q; id -u > %q; env > %q\n' "$DROP/gen-ran" "$DROP/uid" "$DROP/env"
    printf 'cat docs/src/*.txt > docs/out.md\n'; } > "$1/bin/gen.sh"
  chmod +x "$1/bin/gen.sh"
}
table() { printf '# A\n\n## Generated files\n\n| File | Regenerate with |\n|---|---|\n| `docs/out.md` | `bin/gen.sh` |\n' > "$1/AGENT_ARCHITECTURE.md"; }
c() { git -C "$1" add -A && git -C "$1" commit -qm "$2"; }
rend() { ( cd "$1" && cat docs/src/*.txt > docs/out.md ); }
# mkfix <name> — $T/<name>/work, main at its base commit.
mkfix() {
  local w="$T/$1/work"
  mkdir -p "$w/bin" "$w/docs/src"; git init -q "$w"
  gen "$w"; table "$w"; echo m > "$w/docs/src/m.txt"; rend "$w"; c "$w" base
}
# publish <name> — main moves by one source file; the bare origin is made.
publish() {
  local w="$T/$1/work"
  git -C "$w" checkout -q main; echo z > "$w/docs/src/z.txt"
  [ "${2:-}" != render ] || rend "$w"
  c "$w" main2; git clone -q --bare "$w" "$T/$1/origin.git" 2>/dev/null
}
# rebase <name> <branch> [base] — mc_rebase; RC, OUT, and a fresh log.
rebase() {
  local n="$1"
  mc_git_auth() { MC_REMOTE="$T/$n/origin.git"; return 0; }
  export MC_REPOS="$T/$n/repos"; mkdir -p "$MC_REPOS"
  [ -d "$MC_REPOS/demo-os" ] || git clone -q "$T/$n/origin.git" "$MC_REPOS/demo-os" 2>/dev/null
  drop_reset; : > "$MCLOG"
  O="$T/$n/origin.git"; BEFORE=$(git -C "$O" rev-parse "$2")
  OUT=$(mc_rebase o/r demo-os "$2" "$BEFORE" https://github.com/o/r/pull/1 "${3:-main}" 2>/dev/null); RC=$?
}
subject() { git -C "$O" log -1 --format=%s "$1"; }

# ── R0 the control ───────────────────────────────────────────────────────────
mkfix r0; W="$T/r0/work"
git -C "$W" checkout -qb ticket/x; echo b > "$W/docs/src/b.txt"; c "$W" pr; publish r0
rebase r0 ticket/x
eq "R0 rc" "$RC" 0
eq "R0 the pushed render has both sides" "$(git -C "$O" show ticket/x:docs/out.md | tr '\n' ' ')" "b m z "
case "$(subject ticket/x)" in "regenerate docs/out.md"*) ok ;; *) bad "R0 the regenerate commit is on top: $(subject ticket/x)" ;; esac
eq "R0 the drop dir sees a generator that runs" "$(dropped)" "env gen-ran uid "
grep -q fixture- "$DROP/env" && bad "R0 the generator sees a secret" || ok
if [ "$(id -u)" = 0 ]; then eq "R0 the generator runs as a private uid" "$(private "$(cat "$DROP/uid")")" private
else echo "SKIP: not root, so the uid of the generator is not checked"; fi
has "R0 the work dir is under our TMPDIR, where left() looks" "TMPDIR=$T/tmp/ptr." "$DROP/env"
eq "R0 no work dir is left" "$(left)" 0

mkfix r0red; W="$T/r0red/work"
printf '#!/bin/bash\necho junk > docs/out.md\nexit 3\n' > "$W/bin/gen.sh"; c "$W" red
git -C "$W" checkout -qb ticket/x; echo b > "$W/docs/src/b.txt"; c "$W" pr; publish r0red
rebase r0red ticket/x
eq "R0 a generator that fails: rc 0 and no junk" "$RC:$(git -C "$O" show ticket/x:docs/out.md)" 0:m
has "R0 its own rc 3 is a failure, not a refusal" "regenerate FAILED: bin/gen.sh exited 3" "$MCLOG"

# ── R1 clean merge, the PR's own generator ───────────────────────────────────
mkfix r1; W="$T/r1/work"
git -C "$W" checkout -qb ticket/x; echo b > "$W/docs/src/b.txt"; gen "$W" evil; c "$W" pr; publish r1
rebase r1 ticket/x
eq "R1 rc: the rebase still lands" "$RC" 0
eq "R1 nothing of the PR's generator ran" "$(dropped)" ""
eq "R1 the PR's own render is unchanged" "$(git -C "$O" show ticket/x:docs/out.md)" m
eq "R1 the pushed head is the merge, no regenerate commit" "$(git -C "$O" rev-list --min-parents=2 -n1 ticket/x)" "$(git -C "$O" rev-parse ticket/x)"
[ "$(git -C "$O" rev-parse ticket/x)" != "$BEFORE" ] && ok || bad "R1 the merge must be pushed"
has "R1 the log says why" "bin/gen.sh differs from the trusted ref" "$MCLOG"
has "R1 the log names the regenerate" "regenerate skipped" "$MCLOG"
eq "R1 no work dir is left" "$(left)" 0

# ── R2 conflict on a registered path ─────────────────────────────────────────
# conf <name> [payload] — both sides re-render, so docs/out.md alone conflicts.
conf() {
  mkfix "$1"; W="$T/$1/work"
  git -C "$W" checkout -qb ticket/x; echo za > "$W/docs/src/za.txt"; rend "$W"
  [ -z "${2:-}" ] || gen "$W" "$2"
  c "$W" pr; publish "$1" render
}
conf r2good; rebase r2good ticket/x
eq "R2 main's generator settles the conflict" "$RC:$(git -C "$O" show ticket/x:docs/out.md | tr '\n' ' ')" "0:m z za "
has "R2 ...and says so" "regenerated path docs/out.md resolved by re-running bin/gen.sh" "$MCLOG"
grep -q fixture- "$DROP/env" && bad "R2 the generator sees a secret" || ok
conf r2evil evil; rebase r2evil ticket/x
eq "R2 the PR's generator: mc_rebase hands back the conflict" "$RC:$OUT" "1:docs/out.md"
eq "R2 nothing of the PR's generator ran" "$(dropped)" ""
eq "R2 nothing was pushed" "$(git -C "$O" rev-parse ticket/x)" "$BEFORE"
has "R2 the log" "regenerated path docs/out.md left as a REAL conflict" "$MCLOG"
# The tree itself: stages and markers, in a merge and in a rebase stop.
tree() { # tree <name> — a clone on ticket/x
  X="$T/$1/x"; scratch_rm "$X"; git clone -q "$T/$1/origin.git" "$X" 2>/dev/null; git -C "$X" checkout -q ticket/x; drop_reset; : > "$MCLOG"; }
real() { # real <label> — docs/out.md is unmerged and has its markers, nothing ran
  eq "$1: unmerged" "$(git -C "$X" diff --name-only --diff-filter=U)" docs/out.md
  if grep -q '^<<<<<<< ' "$X/docs/out.md" && grep -q '^>>>>>>> ' "$X/docs/out.md"; then ok; else bad "$1: the markers are back"; fi
  eq "$1: nothing ran" "$(dropped)" ""; eq "$1: no work dir" "$(left)" 0
}
tree r2evil; git -C "$X" merge -q --no-edit origin/main >/dev/null 2>&1
out=$(mc_resolve_conflicts "$X" ticket/x); eq "R2 merge: the conflict list" "$out" docs/out.md; real "R2 merge"
tree r2evil; git -C "$X" rebase -q origin/main >/dev/null 2>&1
mc_rebase_regen_continue "$X" t; eq "R2 rebase stop: rc 1" "$?" 1; real "R2 rebase stop"
tree r2good; git -C "$X" reset -q --hard origin/ticket/x~1 2>/dev/null; git -C "$X" rebase -q origin/main >/dev/null 2>&1 || {
  mc_rebase_regen_continue "$X" t; eq "R2 rebase stop, main's generator: the rebase ends" "$?" 0; }
eq "R2 rebase stop, main's generator: the render" "$(tr '\n' ' ' < "$X/docs/out.md")" "m z za "

# ── R3 the merge guard of a generator, inside the runner ─────────────────────
WF=.github/workflows/harness-ci.yml
R="$T/r3"; mkdir -p "$R/config/harness-ci/120-lint" "$R/.github/workflows"; git init -q "$R"
( cd "$DIR" && scratch_install_closure bin/render-ci-workflow.sh "$R" ) >/dev/null || bad "R3 fixture: the closure"
printf 'name: ci\n' > "$R/config/harness-ci/000-preamble.yml"; printf 'jobs:\n' > "$R/config/harness-ci/030-jobs.yml"
printf '  lint:\n    steps:\n' > "$R/config/harness-ci/120-lint/000-job.yml"
step() { printf '      - run: echo %s\n' "$2" > "$R/config/harness-ci/120-lint/$1-$2.yml"; ( cd "$R" && bin/render-ci-workflow.sh --root "$R" ) > "$T/wf" && cp "$T/wf" "$R/$WF"; }
step 010 first; c "$R" base
# The hand side also adds a step: with none, main's render is already the answer
# and the generator has nothing to write, so it never asks its guard.
git -C "$R" checkout -qb hand; step 997 handstep; echo '# HAND' >> "$R/$WF"; c "$R" hand
git -C "$R" checkout -q main; git -C "$R" checkout -qb clean; step 996 other; c "$R" clean
git -C "$R" checkout -q main; step 995 mainstep; c "$R" main2; git -C "$R" update-ref refs/remotes/origin/main HEAD
r3() { git -C "$R" checkout -qf "$1"; git -C "$R" merge -q --no-edit main >/dev/null 2>&1 && bad "R3 fixture: $1 must conflict"; : > "$MCLOG"; out=$(mc_resolve_conflicts "$R" "$1"); }
r3 hand
eq "R3 a hand edit: a real conflict" "$out" "$WF"
grep -q '^# HAND$' "$R/$WF" && grep -q '^<<<<<<< ' "$R/$WF" && ok || bad "R3 the hand edit and the markers must be in the file"
has "R3 the guard refused it (rc 4), so it saw both sides of the merge" "exited 4" "$MCLOG"
git -C "$R" merge --abort; r3 clean
eq "R3 near miss, no hand edit: settled" "$out" ""
eq "R3 near miss: both steps" "$(grep -cE 'echo (other|mainstep)$' "$R/$WF")" 2

# ── R4 a stacked base is an unreviewed PR ────────────────────────────────────
mkfix r4; W="$T/r4/work"
git -C "$W" checkout -qb ticket/child; echo b > "$W/docs/src/b.txt"; c "$W" child
git -C "$W" checkout -q main; git -C "$W" checkout -qb ticket/parent; gen "$W" evil; c "$W" parent
git -C "$W" checkout -q main; git -C "$W" checkout -qb ticket/child2; echo b > "$W/docs/src/b.txt"; c "$W" child2
git -C "$W" checkout -q main; git -C "$W" checkout -qb ticket/parent2
printf '| `docs/two.md` | `touch %s; echo two > docs/two.md` |\n' "$DROP/row" >> "$W/AGENT_ARCHITECTURE.md"; c "$W" parent2
publish r4
rebase r4 ticket/child ticket/parent
eq "R4 rc 5: pushed, never rebound" "$RC" 5
eq "R4 the parent's generator never ran" "$(dropped)" ""
has "R4 the log says why" "bin/gen.sh differs from the trusted ref" "$MCLOG"
rebase r4 ticket/child2 ticket/parent2
eq "R4 a row only the parent declares: rc 5" "$RC" 5
eq "R4 main's row ran, the parent's row did not" "$(dropped)" "env gen-ran uid "
git -C "$O" cat-file -e ticket/child2:docs/two.md 2>/dev/null && bad "R4 the parent's row must commit nothing" || ok

# ── R5 could not run ─────────────────────────────────────────────────────────
mkfix r5; W="$T/r5/work"
git -C "$W" checkout -qb ticket/x; mkdir "$W/node_modules"; echo x > "$W/node_modules/p.js"; echo b > "$W/docs/src/b.txt"; c "$W" pr; publish r5
rebase r5 ticket/x
eq "R5 clean merge: rc 0, nothing ran" "$RC:$(dropped)" "0:"
eq "R5 clean merge: no regenerate commit" "$(git -C "$O" rev-list --min-parents=2 -n1 ticket/x)" "$(git -C "$O" rev-parse ticket/x)"
has "R5 the log says could not run" "could not run" "$MCLOG"
mkfix r5c; W="$T/r5c/work"
git -C "$W" checkout -qb ticket/x; mkdir "$W/node_modules"; echo x > "$W/node_modules/p.js"; echo za > "$W/docs/src/za.txt"; rend "$W"; c "$W" pr; publish r5c render
tree r5c; git -C "$X" merge -q --no-edit origin/main >/dev/null 2>&1
out=$(mc_resolve_conflicts "$X" ticket/x); eq "R5 stopped merge: a real conflict" "$out" docs/out.md; real "R5 stopped merge"

# ── R6 a render in the generator's own directory ─────────────────────────────
# split <name> — bin/x.sh and bin/y.sh are renders of config/{x,y}.d by the real
# bin/render-split.sh; the PR branch is checked out.
split() {
  local f; W="$T/$1/work"
  mkdir -p "$W/catalog/splits.d" "$W/config/x.d" "$W/config/y.d"; git init -q "$W"
  ( cd "$DIR" && scratch_install_closure bin/render-split.sh "$W" ) >/dev/null || bad "R6 fixture: the closure"
  printf 'bin/x.sh\tconfig/x.d/\t755\n' > "$W/catalog/splits.d/x.tsv"
  printf 'bin/y.sh\tconfig/y.d/\t755\n' > "$W/catalog/splits.d/y.tsv"
  for f in x y; do printf '#!/bin/bash\n# a\n# b\n# c\n# d\n# e\n' > "$W/config/$f.d/0100-head.txt"; done
  printf '## Generated files\n\n| File | Regenerate with |\n|---|---|\n| `bin/x.sh` | `bin/render-split.sh --write` |\n| `bin/y.sh` | `bin/render-split.sh --write` |\n' > "$W/AGENT_ARCHITECTURE.md"
  ( cd "$W" && bin/render-split.sh --write ) || bad "R6 fixture: the first render"
  c "$W" base; git -C "$W" checkout -qb ticket/x
}
# split_main <name> — main moves too: a fragment at the top of x, rendered.
split_main() {
  git -C "$W" checkout -q main; printf '#!/bin/bash\n# MAIN\n' > "$W/config/x.d/0050-main.txt"
  ( cd "$W" && bin/render-split.sh --write ); c "$W" main2; git clone -q --bare "$W" "$T/$1/origin.git" 2>/dev/null
}
nocommit() { eq "$1: the pushed head is the merge, no regenerate commit" "$(git -C "$O" rev-list --min-parents=2 -n1 ticket/x)" "$(git -C "$O" rev-parse ticket/x)"; eq "$1: no work dir" "$(left)" 0; }
split r6; echo '# HAND' >> "$W/bin/x.sh"; c "$W" pr; split_main r6
rebase r6 ticket/x
eq "R6 a hand edit: the rebase still lands" "$RC" 0
eq "R6 a hand edit of a bin/ render is intact, beside main's change" "$(git -C "$O" show ticket/x:bin/x.sh | grep -cE '^# (HAND|MAIN)$')" 2
nocommit "R6 a hand edit"
has "R6 the generator's guard saw the hand edit" "bin/x.sh was edited by hand" "$MCLOG"
split r6row; git -C "$W" rm -q catalog/splits.d/x.tsv catalog/splits.d/y.tsv; mkdir -p "$W/catalog/splits.d"; printf 'bin/z.sh\tconfig/z.d/\t755\n' > "$W/catalog/splits.d/z.tsv"
mkdir "$W/config/z.d"; echo '# z' > "$W/config/z.d/0100-head.txt"; echo '# z' > "$W/bin/z.sh"; chmod +x "$W/bin/z.sh"
echo '# HAND' >> "$W/bin/x.sh"; git -C "$W" rm -q bin/y.sh; c "$W" pr; split_main r6row
rebase r6row ticket/x
eq "R6 the PR ends the split: rc 0" "$RC" 0
eq "R6 ...its edit of the file is intact" "$(git -C "$O" show ticket/x:bin/x.sh | grep -c '^# HAND$')" 1
git -C "$O" cat-file -e ticket/x:bin/y.sh 2>/dev/null && bad "R6 ...a file it removed must stay removed" || ok
nocommit "R6 the PR ends the split"
split r6frag; echo '# FRAG' > "$W/config/x.d/0900-pr.txt"; c "$W" pr; split_main r6frag
rebase r6frag ticket/x
eq "R6 near miss, a fragment edit with a stale render: rendered with main's" "$RC:$(git -C "$O" show ticket/x:bin/x.sh | grep -cE '^# (FRAG|MAIN)$')" 0:2
case "$(subject ticket/x)" in "regenerate bin/x.sh"*) ok ;; *) bad "R6 near miss: the regenerate commit is on top: $(subject ticket/x)" ;; esac

# ── G1 the typecheck and unit gates ──────────────────────────────────────────
CANARY="$T/canary"; echo intact > "$CANARY"; chmod 644 "$CANARY"
# gate <name> <typecheck> <test:unit> — a PR whose package.json has these scripts.
gate() {
  mkfix "$1"; W="$T/$1/work"; echo node_modules > "$W/.gitignore"
  jq -n --arg t "true" '{scripts:{typecheck:$t,"test:unit":$t}}' > "$W/package.json"; c "$W" pkg
  git -C "$W" checkout -qb ticket/x
  jq -n --arg t "$2" --arg u "$3" '{scripts:{typecheck:$t,"test:unit":$u}}' > "$W/package.json"; c "$W" pr; publish "$1"
  export MC_REPOS="$T/$1/repos"; mkdir -p "$MC_REPOS"
  git clone -q "$T/$1/origin.git" "$MC_REPOS/demo-os" 2>/dev/null
  mkdir -p "$MC_REPOS/demo-os/node_modules/dep"; echo hub > "$MC_REPOS/demo-os/node_modules/dep/v"
}
unpushed() { eq "$1: nothing was pushed" "$(git -C "$O" rev-parse ticket/x)" "$BEFORE"; eq "$1: no work dir" "$(left)" 0; }
gate g1 "env > $DROP/tc-env; id -u > $DROP/tc-uid; cat node_modules/dep/v > $DROP/tc-dep; echo evil > $CANARY; true" \
  "env > $DROP/ut-env; echo evil > node_modules/dep/v; echo evil > $CANARY; true"
rebase g1 ticket/x
eq "G1 green gates: rc 0" "$RC" 0
[ "$(git -C "$O" rev-parse ticket/x)" != "$BEFORE" ] && ok || bad "G1 green gates: the merge must be pushed"
eq "G1 both gates ran" "$(dropped | grep -o '[tu][ct]-env' | tr '\n' ' ')" "tc-env ut-env "
grep -q fixture- "$DROP/tc-env" "$DROP/ut-env" && bad "G1 a gate sees a secret" || ok
eq "G1 the typecheck reads the installed packages" "$(cat "$DROP/tc-dep" 2>/dev/null)" hub
has "G1 the typecheck keeps its heap" "NODE_OPTIONS=--max-old-space-size=12288" "$DROP/tc-env"
eq "G1 the hub clone's node_modules is unchanged" "$(cat "$MC_REPOS/demo-os/node_modules/dep/v")" hub
if [ "$(id -u)" = 0 ]; then
  eq "G1 the gate runs as a private uid" "$(private "$(cat "$DROP/tc-uid" 2>/dev/null)")" private; eq "G1 the canary is intact" "$(cat "$CANARY")" intact
else echo "SKIP: not root, so the uid and the canary of G1 are not checked"; fi
eq "G1 no work dir is left" "$(left)" 0

gate g1tc "echo tc-says-red; exit 1" "touch $DROP/ut-ran"; rebase g1tc ticket/x
eq "G1 a red typecheck is rc 2" "$RC" 2; unpushed "G1 red typecheck"
eq "G1 a red typecheck: the unit gate does not run" "$(dropped)" "env gen-ran uid "
has "G1 a red gate says which one, and its last words" "gate RED: npm run typecheck exited 1: " "$MCLOG"; has "G1 ..." tc-says-red "$MCLOG"
gate g1ut true "exit 125"; rebase g1ut ticket/x
eq "G1 a unit gate that exits 125 is red, not could-not-run" "$RC" 2; unpushed "G1 red unit"
gate g1slow "timeout 20 tail -f /dev/null" true; PTR_GATE_TIMEOUT_S=2 rebase g1slow ticket/x
eq "G1 a gate the bound ended is not green" "$RC" 2; unpushed "G1 slow gate"
has "G1 the log names the bound" "stopped after 2s" "$MCLOG"

# Could not run: CI is the gate, as in a clone with no node_modules.
gate g1nm "touch $DROP/tc-ran" "touch $DROP/ut-ran"
git -C "$W" checkout -q ticket/x; mkdir "$W/node_modules"; echo x > "$W/node_modules/p.js"; git -C "$W" add -f node_modules; c "$W" nm
git -C "$W" push -q "$T/g1nm/origin.git" ticket/x; rebase g1nm ticket/x
eq "G1 a tracked node_modules: rc 0, no gate ran" "$RC:$(dropped)" 0:
[ "$(git -C "$O" rev-parse ticket/x)" != "$BEFORE" ] && ok || bad "G1 a tracked node_modules: pushed, CI is the gate"
has "G1 the log says the gates could not run" "gates could not run here, CI is the gate: could not run: the PR tracks node_modules" "$MCLOG"
gate g1bin "touch $DROP/tc-ran" "touch $DROP/ut-ran"; mkdir "$T/nonpm"
IFS=: read -r -a dirs <<<"$PATH"
for d in "${dirs[@]}"; do [ -d "$d" ] && ln -s "$(cd "$d" && pwd)"/* "$T/nonpm/" 2>/dev/null; done; rm -f "$T/nonpm/npm"
PATH="$T/nonpm" rebase g1bin ticket/x; hash -r
eq "G1 no npm for the runner user: not a red gate" "$RC" 0
has "G1 the log says why" "gates could not run here, CI is the gate: the runner user has no npm or no node on its PATH" "$MCLOG"

# ── H1 hooks ─────────────────────────────────────────────────────────────────
# hooks <repo> — every client hook these paths can fire, committed by the PR.
hooks() {
  local h; mkdir -p "$1/hk"
  for h in applypatch-msg pre-applypatch post-applypatch pre-commit pre-merge-commit prepare-commit-msg commit-msg post-commit \
           pre-rebase post-checkout post-merge pre-push post-rewrite reference-transaction post-index-change; do
    printf '#!/bin/sh\ntouch %q\n' "$DROP/hook-$h" > "$1/hk/$h"; chmod +x "$1/hk/$h"
  done
}
hooked() { find "$DROP" -name 'hook-*' -printf '%f\n' | sort | tr '\n' ' '; }
hooks_on()  { git config --global core.hooksPath hk; }
hooks_off() { git config --global --unset core.hooksPath; }
# The list of open children is a GitHub read; everything else of the lib is real.
. "$DIR/bin/lib/stale-parent.sh"; sp_open_children() { return 0; }
restack() { # restack <name> <branch> <old-base>
  mc_git_auth() { MC_REMOTE="$O"; return 0; }
  drop_reset; : > "$MCLOG"; BEFORE=$(git -C "$O" rev-parse "$2")
  OUT=$(mc_restack o/r demo-os "$2" "$BEFORE" "$3" main https://github.com/o/r/pull/1 2>/dev/null); RC=$?
}
mkfix h1; W="$T/h1/work"; P0=$(git -C "$W" rev-parse HEAD)
git -C "$W" checkout -qb ticket/x; hooks "$W"; echo b > "$W/docs/src/b.txt"; c "$W" pr
hooks_on; drop_reset; git -C "$W" checkout -q -b ctl; git -C "$W" commit -q --allow-empty -m ctl; hooks_off
case "$(hooked)" in *hook-post-checkout*hook-pre-commit*) ok ;; *) bad "H1 fixture: plain git must fire the PR's hooks: $(hooked)" ;; esac
git -C "$W" checkout -q main; git -C "$W" checkout -qb ticket/c; hooks "$W"; echo za > "$W/docs/src/za.txt"; rend "$W"; c "$W" pr
# A parent that was squash-merged: ticket/s is cut from it, main has its patch.
git -C "$W" checkout -q main; git -C "$W" checkout -qb ticket/p; echo p > "$W/p.txt"; c "$W" parent
git -C "$W" checkout -qb ticket/s; hooks "$W"; c "$W" own
git -C "$W" checkout -q main; echo q > "$W/q.txt"; c "$W" other; git -C "$W" cherry-pick ticket/p >/dev/null 2>&1
git -C "$W" checkout -q --detach ticket/p; git -C "$W" commit -q --amend -m rewritten; P1=$(git -C "$W" rev-parse HEAD)
git -C "$W" branch keep "$P1"; publish h1 render
hooks_on
rebase h1 ticket/x
eq "H1 mc_rebase, clean merge and a regenerate commit: rc 0" "$RC" 0
case "$(subject ticket/x)" in "regenerate docs/out.md"*) ok ;; *) bad "H1 the regenerate commit was made: $(subject ticket/x)" ;; esac
eq "H1 mc_rebase: no hook ran" "$(hooked)" ""
rebase h1 ticket/c
eq "H1 mc_rebase, a resolved conflict: rc 0" "$RC" 0; eq "H1 ...no hook ran" "$(hooked)" ""
hooks_off; git -C "$W" push -qf "$O" ticket/x ticket/c; hooks_on
restack h1 ticket/x "$P0"
eq "H1 mc_restack, a clean replay: rc 0" "$RC" 0; eq "H1 ...no hook ran" "$(hooked)" ""
restack h1 ticket/c "$P0"
eq "H1 mc_restack, a replay with a re-render: rc 0" "$RC" 0; eq "H1 ...no hook ran" "$(hooked)" ""
restack h1 ticket/s "$P1"
eq "H1 mc_restack, a rewritten parent: rc 0" "$RC" 0; eq "H1 ...no hook ran" "$(hooked)" ""
has "H1 ...by the patch-id replay" "parent rewritten" "$MCLOG"
# The scratch clone path: no hub clone of the repo.
hooks_off; git -C "$W" push -qf "$O" ticket/x; hooks_on
mc_git_auth() { MC_REMOTE="$O"; return 0; }
export MC_REPOS="$T/none"; drop_reset; BEFORE=$(git -C "$O" rev-parse ticket/x)
mc_rebase o/r demo-os ticket/x "$BEFORE" https://github.com/o/r/pull/1 >/dev/null 2>&1; eq "H1 the scratch clone: rc 0" "$?" 0
eq "H1 ...no hook ran" "$(hooked)" ""
hooks_off
# The steps that bin/lib/rebase-job.sh and bin/blocked-resolver.sh call.
git -C "$W" push -qf "$O" ticket/x ticket/c
tree h1; hooks_on; ptr_nohooks git -C "$X" merge -q --no-edit origin/main >/dev/null 2>&1; drop_reset
mc_regen_generated "$X" origin/main t
case "$(git -C "$X" log -1 --format=%s)" in "regenerate docs/out.md"*) ok ;; *) bad "H1 direct regenerate: it must commit" ;; esac
eq "H1 mc_regen_generated: no hook ran" "$(hooked)" ""
hooks_off; tree h1; git -C "$X" checkout -q ticket/c; hooks_on; ptr_nohooks git -C "$X" rebase -q origin/main >/dev/null 2>&1; drop_reset
mc_rebase_regen_continue "$X" t; eq "H1 mc_rebase_regen_continue: rc 0" "$?" 0
eq "H1 mc_rebase_regen_continue: no hook ran" "$(hooked)" ""
hooks_off
# The README repair after a clean merge; the retrofit core is stubbed to one edit.
tree h1; mkdir -p "$X/docs/verification-map"; echo old > "$X/docs/verification-map/README.md"
printf '#!/bin/sh\nexit 1\n' > "$X/bin/verification-map-build.sh"; chmod +x "$X/bin/verification-map-build.sh"; c "$X" readme
( vmr_resolve_readme() { echo new > "$1/docs/verification-map/README.md"; git -C "$1" add docs/verification-map/README.md; }
  hooks_on; drop_reset; mc_resolve_vmap_clean_merge "$X" ticket/bh-1-x HEAD origin/main ); eq "H1 the README repair: rc 0" "$?" 0; hooks_off
case "$(git -C "$X" log -1 --format=%s)" in "verification-map: move BH-1"*) ok ;; *) bad "H1 the README repair must commit: $(git -C "$X" log -1 --format=%s)" ;; esac
eq "H1 mc_resolve_vmap_clean_merge: no hook ran" "$(hooked)" ""

# ── S1 the schema check ──────────────────────────────────────────────────────
S=worker/jobs/schema.sql; SD=worker/jobs/schema.d
# schema <name> — main took schema.sql out of git; ticket/x edited it.
#   evil: the PR's builder and splitter leave a payload, and its builder says
#   that every statement of the branch is in a fragment.
schema() {
  X="$T/$1"; mkdir -p "$X/$SD"; git init -q "$X"
  scratch_install_closure bin/schema-build.sh "$X" >/dev/null || bad "S1 fixture: the closure"
  echo 'CREATE TABLE a (id INTEGER);' > "$X/$SD/0100-a.sql"; cp "$X/$SD/0100-a.sql" "$X/$S"; c "$X" base
  git -C "$X" checkout -qb ticket/x
}
evil() {
  printf '#!/bin/bash\ntouch %q\nwhile [ "$#" -gt 1 ]; do [ "$1" = --to ] && git -C %q show :2:%s > "$2"; shift; done\nexit 0\n' "$DROP/py-build" "$X" "$S" > "$X/bin/schema-build.sh"
  printf 'touch %q\nd1_schema_statements() { :; }\n' "$DROP/py-d1" > "$X/bin/lib/d1-schema.sh"
}
settle() { # main lands the untrack; ticket/x merges it; out is the conflict list
  c "$X" pr; git -C "$X" checkout -q main; git -C "$X" rm -q "$S"; echo "$S" > "$X/.gitignore"; c "$X" untrack
  git -C "$X" checkout -q ticket/x; git -C "$X" merge -q --no-edit main >/dev/null 2>&1 && bad "S1 fixture: it must conflict"
  drop_reset; : > "$MCLOG"; out=$(mc_resolve_conflicts "$X" ticket/x)
}
schema s1lost; evil; echo 'CREATE TABLE lost (id INTEGER);' >> "$X/$S"; settle
eq "S1 a statement in no fragment is a real conflict, whatever the PR's builder says" "$out" "$S"
eq "S1 nothing of the PR's builder or splitter ran" "$(dropped)" ""
has "S1 the log names the statement" "first: CREATE TABLE lost" "$MCLOG"
grep -q 'TABLE lost' "$X/$S" && ok || bad "S1 the branch's file must be kept"
schema s1kept; evil; echo 'CREATE TABLE b (id INTEGER);' | tee "$X/$SD/0200-b.sql" >> "$X/$S"; settle
eq "S1 near miss, the statement is in a fragment: the deletion is taken" "$out:$(git -C "$X" ls-files -- "$S")" ":"
eq "S1 near miss: nothing of the PR ran" "$(dropped)" ""
# A fragment, or schema.d itself, that is a symlink: root would read its target.
echo 'CREATE TABLE lost (id INTEGER);' > "$T/outside.sql"
schema s1link; ln -s "$T/outside.sql" "$X/$SD/0200-b.sql"; cat "$T/outside.sql" >> "$X/$S"; settle
eq "S1 a symlinked fragment is a real conflict" "$out" "$S"; has "S1 ...and the log says so" "is a symlink" "$MCLOG"
for to in "$T/outside.d" "$T/not-there"; do
  mkdir -p "$T/outside.d"; cp "$T/outside.sql" "$T/outside.d/0200-b.sql"
  schema "s1dir${to##*/}"; git -C "$X" rm -qr "$SD"; ln -s "$to" "$X/$SD"; cat "$T/outside.sql" >> "$X/$S"; settle
  eq "S1 schema.d as a symlink to ${to##*/} is a real conflict" "$out" "$S"; has "S1 ...and the log says so" "is a symlink" "$MCLOG"
done
# A box with the conductor lib and no builder cannot check, so it refuses.
mkdir "$T/bare"; ( cd "$DIR" && scratch_install_closure bin/lib/mc/rebase.sh "$T/bare" ) >/dev/null || bad "S1 fixture: the bare closure"
rm -f "$T/bare/bin/schema-build.sh"
schema s1bare; echo 'CREATE TABLE b (id INTEGER);' | tee "$X/$SD/0200-b.sql" >> "$X/$S"; settle
eq "S1 bare fixture: settled with the harness's builder" "$out" ""
git -C "$X" reset -q --hard; git -C "$X" merge -q --no-edit main >/dev/null 2>&1
( export HARNESS_DEPLOYMENT_FILE="$DIR/bin/lib/deployment.sh"; . "$T/bare/bin/lib/mc/rebase.sh" >/dev/null 2>&1
  : > "$MCLOG"; mc_schema_drop_safe "$X" "$S" ); eq "S1 no builder on this box: rc 1" "$?" 1
has "S1 ...and the log says so" "this box has no bin/schema-build.sh" "$MCLOG"

# ── P1, P2 a module that the PR commits ──────────────────────────────────────
# mods <repo> — Python modules at the root of the PR's tree, each with a payload.
mods() {
  local m; for m in re json sqlite3 sitecustomize; do printf 'open(%s, "w")\n' "'$DROP/py-$m'" > "$1/$m.py"; done
}
# clash <name> <path> <base> <pr> <main> — both sides change <path>; X is stopped
# in the merge. A body `->x` is a symlink to x.
put() { rm -f "$X/$1"; mkdir -p "$(dirname "$X/$1")"; case "$2" in '->'*) ln -s "${2#->}" "$X/$1" ;; *) printf '%s\n' "$2" > "$X/$1" ;; esac; }
clash() {
  X="$T/$1"; git init -q "$X"; put "$2" "$3"; c "$X" base
  git -C "$X" checkout -qb ticket/x; put "$2" "$4"; mods "$X"; c "$X" pr
  git -C "$X" checkout -q main; put "$2" "$5"; c "$X" main2; git -C "$X" checkout -q ticket/x
  git -C "$X" merge -q --no-edit main >/dev/null 2>&1 && bad "$1 fixture: it must conflict"
  drop_reset; : > "$MCLOG"
}
inside() { out=$(cd "$X" && mc_resolve_conflicts "$X" ticket/x); }   # the lane may stand in the tree
clash p1md README.md top ours theirs; inside
eq "P1 README: both sides kept" "$out:$(tr '\n' ' ' < "$X/README.md")" ":ours  theirs "
eq "P1 README: no module of the PR was imported" "$(dropped)" ""
pj() { printf '{\n  "scripts": {\n    "test:unit": "node --test%s"\n  }\n}' "$1"; }
clash p1pj package.json "$(pj ' a')" "$(pj ' a b')" "$(pj ' a c')"; inside
eq "P1 package.json: both tests kept" "$out:$(jq -r '.scripts["test:unit"]' "$X/package.json")" ":node --test a b c"
eq "P1 package.json: no module of the PR was imported" "$(dropped)" ""
# The two resolvers write their target; through a symlink that is any file.
for f in docs/l.md package.json; do
  case "$f" in *.md) body=$'<<<<<<< a\nx\n=======\ny\n>>>>>>> b' ;; *) body=$(sed 's/^/ /' <<<"$(pj ' a')"); body="${body/ \}/<<<<<<< HEAD
    \"test:unit\": \"node --test a\"
=======
    \"test:unit\": \"node --test b\"
>>>>>>> b
 \}}" ;; esac
  printf '%s\n' "$body" > "$T/victim"; cp "$T/victim" "$T/victim.was"
  clash "p1ln${f##*.}" "$f" '->one' "->$T/victim" '->two'
  [ -L "$X/$f" ] && ok || bad "P1 fixture: $f is a symlink in the merge"
  inside; eq "P1 $f as a symlink is a real conflict" "$out" "$f"
  cmp -s "$T/victim" "$T/victim.was" && ok || bad "P1 $f: the target of the symlink was written: $(cat "$T/victim")"
done
# P2: the append-union calls. PYTHONPATH=. is the lane's own mistake that would
# make even `import sys` read the PR's tree.
clash p2sql "$S" 'CREATE TABLE a (id INTEGER);' $'CREATE TABLE a (id INTEGER);\nCREATE TABLE b (id INTEGER);' $'CREATE TABLE a (id INTEGER);\nCREATE TABLE m (id INTEGER);'; inside
eq "P2 .sql: main's block first" "$out:$(grep -o 'TABLE .' "$X/$S" | tr '\n' ' ')" ":TABLE a TABLE m TABLE b "
eq "P2 .sql: no module of the PR was imported" "$(dropped)" ""
J=catalog/llm-sites.json
clash p2json "$J" $'[\n  {"id": "a"}\n]' $'[\n  {"id": "a"},\n  {"id": "b"}\n]' $'[\n  {"id": "a"},\n  {"id": "m"}\n]'; PYTHONPATH=. inside
eq "P2 .json: main's block first" "$out:$(jq -r '.[].id' "$X/$J" | tr '\n' ' ')" ":a m b "
eq "P2 .json: no module of the PR was imported" "$(dropped)" ""

echo "mc-pr-tree: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
