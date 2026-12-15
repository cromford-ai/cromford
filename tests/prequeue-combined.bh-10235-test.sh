#!/bin/bash
# tests/prequeue-combined.bh-10235-test.sh — the combined pre-queue type check
# engine, bin/prequeue-combined.sh (BH-10235), on fixture git repos.
#
# The "type check" is a fixture script tc.sh committed on main: it resolves
# every `import ... from '@/<path>'` in src/*.ts and prints
# `src/<f>.ts(<l>,1): error TS2307: Cannot find module '@/<path>'`, exit 1 on
# any miss. The shape of the #1712 + #1706 report: a test that imports a path
# another PR moves.
#
#   A1  three compatible PRs: all enter, runs=1, result=green
#   A2  #11 adds a test importing @/checkout/checkout-manager, #12 moves it:
#       #11 enter, #12 hold with collider 11, 12.errors holds the TS2307 line
#   A3  three PRs, #13 collides with #11 only: collider 11, #12 enters
#   A4  #12 is red merged onto main alone: hold-alone, collider -
#   A5  main + prefix is red: base-red, every candidate enters
#   A5b a red that only the prefix brings: base-red (a QUEUED PR is never held)
#   A5c a candidate that collides with a QUEUED prefix PR: hold, collider = it
#   A6  #11 and #12 conflict: #12 hold-conflict, the reason names the path
#   A6b a merge that fails with no conflicted path: could-not-run, all enter
#   A7  probe cap 1 on a red set: incomplete, every candidate unchecked
#   A8  exit 0 with "error" in the output: green
#   A9  bad usage: rc 2, no out files
#   A10 the temp tree is removed on every path
#   A11 no LLM CLI on PATH: the run still succeeds
#   A12 setup runs once per lockfile set; a failed setup is could-not-run
#   A14 --setup-paths: a probe whose tracked files under those paths differ
#       from the last setup pays the setup again; paths that do not change
#       pay one setup
#   A13 runner remote: the command goes through the remote gate; rc 125 is
#       could-not-run; a missing check command (rc 127) is could-not-run
# Run: HARNESS_TEST_SANDBOX=1 bash tests/prequeue-combined.bh-10235-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
ENG="$DIR/bin/prequeue-combined.sh"
[ -f "$ENG" ] || { echo "FAIL: $ENG missing"; exit 1; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email t@example.com
git config --global user.name t
git config --global init.defaultBranch main
git config --global commit.gpgsign false
export TMPDIR="$T/tmp"; mkdir -p "$TMPDIR"

# repo <name> — a fresh fixture repo with tc.sh and a green main.
repo() {
  R="$T/$1"; git init -q "$R"; mkdir -p "$R/src/checkout"
  cat > "$R/tc.sh" <<'EOF'
#!/bin/bash
rc=0
for f in src/*.ts src/*/*.ts src/*/*/*.ts; do
  [ -f "$f" ] || continue
  grep -n "from '@/" "$f" | while IFS=: read -r l rest; do
    p=$(printf '%s' "$rest" | sed -n "s|.*from '@/\([^']*\)'.*|\1|p")
    [ -f "src/$p.ts" ] || echo "$f($l,1): error TS2307: Cannot find module '@/$p'"
  done
done > .tc.out
cat .tc.out
echo "checked"
[ -s .tc.out ] && rc=1
rm -f .tc.out
exit $rc
EOF
  echo "export class CheckoutManager {}" > "$R/src/checkout/checkout-manager.ts"
  echo "import { CheckoutManager } from '@/checkout/checkout-manager'" > "$R/src/app.ts"
  printf '.tc.out\nnode_modules\n' > "$R/.gitignore"
  git -C "$R" add -A; git -C "$R" commit -qm main
  MAIN=$(git -C "$R" rev-parse HEAD)
}
# pr <num> <shell commands run in the repo> — a branch off main; sets H<num>.
pr() {
  local n="$1"; shift
  git -C "$R" checkout -q -b "pr$n" "$MAIN"
  ( cd "$R" && eval "$*" ) || { bad "fixture pr $n"; return 1; }
  git -C "$R" add -A; git -C "$R" commit -qm "pr $n"
  printf -v "H$n" '%s' "$(git -C "$R" rev-parse HEAD)"
  git -C "$R" checkout -q main
}
# lists <prefix nums> -- <candidate nums>
lists() {
  : > "$T/prefix"; : > "$T/cands"; local f="$T/prefix" n v
  for n in "$@"; do
    [ "$n" = -- ] && { f="$T/cands"; continue; }
    v="H$n"; printf '%s %s\n' "$n" "${!v}" >> "$f"
  done
}
# run <extra args...> — the engine on $R; out in $T/out.
run() {
  rm -rf "$T/out"
  "$ENG" --run --repo "$R" --main "$MAIN" --prefix "$T/prefix" --candidates "$T/cands" --cmd "bash tc.sh" --out "$T/out" "$@" > "$T/eng.log" 2>&1
  RC=$?
}
v()   { awk -F'\t' -v n="$1" '$1==n {print $3 " " $4}' "$T/out/verdict.tsv" 2>/dev/null; }
sm()  { cat "$T/out/summary" 2>/dev/null; }
tmpclean() { [ -z "$(ls -A "$TMPDIR" 2>/dev/null)" ]; }

MOVE='mkdir -p src/pipeline/checkout && git mv src/checkout/checkout-manager.ts src/pipeline/checkout/checkout-manager.ts && sed -i "s|@/checkout/checkout-manager|@/pipeline/checkout/checkout-manager|" src/app.ts'
ADDTEST="echo \"import { CheckoutManager } from '@/checkout/checkout-manager'\" > src/checkout.test.ts"

# ── A1 three compatible PRs ─────────────────────────────────────────────────
repo a1
pr 11 'echo "export const a = 1" > src/a.ts'
pr 12 'echo "export const b = 1" > src/b.ts'
pr 13 'echo "export const c = 1" > src/c.ts'
lists -- 11 12 13; run
[ "$RC" = 0 ] && [ -f "$T/out/done" ] && ok || bad "A1: rc 0 and done (rc $RC; $(cat "$T/eng.log"))"
[ "$(v 11)" = "enter -" ] && [ "$(v 12)" = "enter -" ] && [ "$(v 13)" = "enter -" ] && ok || bad "A1: all enter ($(cat "$T/out/verdict.tsv" 2>/dev/null))"
case "$(sm)" in "result=green runs=1 secs="*" main=${MAIN:0:12} set=#11,#12,#13 prefix=-") ok ;; *) bad "A1: summary green runs=1 (got '$(sm)')" ;; esac
tmpclean && ok || bad "A10: temp tree removed after a green run ($(ls "$TMPDIR"))"

# ── A2 the #1712 + #1706 shape ──────────────────────────────────────────────
repo a2
pr 11 "$ADDTEST"
pr 12 "$MOVE"
lists -- 11 12; run
[ "$(v 11)" = "enter -" ] && ok || bad "A2: #11 enters (got '$(v 11)')"
[ "$(v 12)" = "hold 11" ] && ok || bad "A2: #12 hold, collider 11 (got '$(v 12)'; $(sm))"
grep -q "src/checkout.test.ts(1,1): error TS2307: Cannot find module '@/checkout/checkout-manager'" "$T/out/12.errors" 2>/dev/null \
  && ok || bad "A2: 12.errors holds the TS2307 line (got '$(cat "$T/out/12.errors" 2>/dev/null)')"
grep -q '^checked$' "$T/out/12.errors" 2>/dev/null && bad "A2: only error lines in 12.errors" || ok
case "$(sm)" in "result=held:1 "*) ok ;; *) bad "A2: result=held:1 (got '$(sm)')" ;; esac
tmpclean && ok || bad "A10: temp tree removed after a held run"

# ── A3 #13 collides with #11, not #12 ───────────────────────────────────────
repo a3
pr 11 "$ADDTEST"
pr 12 'echo "export const b = 1" > src/b.ts'
pr 13 "$MOVE"
lists -- 11 12 13; run
[ "$(v 11)" = "enter -" ] && [ "$(v 12)" = "enter -" ] && ok || bad "A3: #11 and #12 enter ($(cat "$T/out/verdict.tsv" 2>/dev/null))"
[ "$(v 13)" = "hold 11" ] && ok || bad "A3: #13 hold, collider 11 (got '$(v 13)')"

# ── A4 #12 red on main alone ────────────────────────────────────────────────
repo a4
pr 11 'echo "export const a = 1" > src/a.ts'
pr 12 "echo \"import { X } from '@/nowhere'\" > src/bad.ts"
pr 13 'echo "export const c = 1" > src/c.ts'
lists -- 11 12 13; run
[ "$(v 12)" = "hold-alone -" ] && ok || bad "A4: #12 hold-alone (got '$(v 12)'; $(sm))"
[ "$(v 11)" = "enter -" ] && [ "$(v 13)" = "enter -" ] && ok || bad "A4: #11 and #13 enter ($(cat "$T/out/verdict.tsv" 2>/dev/null))"
grep -q "error TS2307: Cannot find module '@/nowhere'" "$T/out/12.errors" 2>/dev/null && ok || bad "A4: 12.errors names @/nowhere"

# ── A5 main + prefix red ────────────────────────────────────────────────────
repo a5
echo "import { X } from '@/gone'" > "$R/src/broken.ts"; git -C "$R" add -A; git -C "$R" commit -qm red; MAIN=$(git -C "$R" rev-parse HEAD)
pr 11 'echo "export const a = 1" > src/a.ts'
pr 12 'echo "export const b = 1" > src/b.ts'
lists -- 11 12; run
case "$(sm)" in "result=base-red runs=2 "*) ok ;; *) bad "A5: base-red after 2 runs (got '$(sm)')" ;; esac
[ "$(v 11)" = "enter -" ] && [ "$(v 12)" = "enter -" ] && ok || bad "A5: every candidate enters ($(cat "$T/out/verdict.tsv" 2>/dev/null))"
[ -e "$T/out/11.errors" ] || [ -e "$T/out/12.errors" ] && bad "A5: no error file on base-red" || ok

# A5b: the red is only in the QUEUED prefix PR #10.
repo a5b
pr 10 "echo \"import { X } from '@/gone'\" > src/broken.ts"
pr 11 'echo "export const a = 1" > src/a.ts'
lists 10 -- 11; run
case "$(sm)" in "result=base-red "*"prefix=#10") ok ;; *) bad "A5b: base-red with prefix #10 (got '$(sm)')" ;; esac
[ "$(v 11)" = "enter -" ] && ok || bad "A5b: #11 enters (got '$(v 11)')"
grep -q '^10	' "$T/out/verdict.tsv" && bad "A5b: a prefix PR gets no verdict row" || ok

# A5c: #12 collides with the QUEUED #10.
repo a5c
pr 10 "$ADDTEST"
pr 11 'echo "export const a = 1" > src/a.ts'
pr 12 "$MOVE"
lists 10 -- 11 12; run
[ "$(v 11)" = "enter -" ] && [ "$(v 12)" = "hold 10" ] && ok || bad "A5c: #11 enter, #12 hold collider 10 ($(cat "$T/out/verdict.tsv" 2>/dev/null); $(sm))"

# ── A6 a merge conflict ─────────────────────────────────────────────────────
repo a6
pr 11 'echo "export const a = 1" > src/shared.ts'
pr 12 'echo "export const a = 2" > src/shared.ts'
pr 13 'echo "export const c = 1" > src/c.ts'
lists -- 11 12 13; run
[ "$(v 12)" = "hold-conflict 11" ] && ok || bad "A6: #12 hold-conflict, collider 11 (got '$(v 12)')"
grep -q 'merge conflict in: src/shared.ts' "$T/out/12.errors" 2>/dev/null && ok || bad "A6: the reason names src/shared.ts (got '$(cat "$T/out/12.errors" 2>/dev/null)')"
[ "$(v 11)" = "enter -" ] && [ "$(v 13)" = "enter -" ] && ok || bad "A6: #11 and #13 enter ($(cat "$T/out/verdict.tsv" 2>/dev/null))"
case "$(sm)" in "result=held:1 runs=1 "*) ok ;; *) bad "A6: held:1 with one check (a conflict is not a probe) (got '$(sm)')" ;; esac

# ── A6b a merge that fails with no conflicted path ──────────────────────────
# #12 has no common history with main, so `git merge` refuses with no
# conflicted path. That is could-not-run (every candidate enters), never a
# hold-conflict.
repo a6b
pr 11 'echo "export const a = 1" > src/a.ts'
git -C "$R" checkout -q --orphan pr12 && git -C "$R" rm -rqf . && echo "x" > "$R/only.txt" \
  && git -C "$R" add -A && git -C "$R" commit -qm "pr 12 orphan" && H12=$(git -C "$R" rev-parse HEAD) && git -C "$R" checkout -q -f main \
  || bad "fixture pr 12 orphan"
lists -- 11 12; run
case "$(sm)" in "result=could-not-run "*"why=merge-error") ok ;; *) bad "A6b: could-not-run why=merge-error (got '$(sm)')" ;; esac
[ "$(v 11)" = "enter -" ] && [ "$(v 12)" = "enter -" ] && ok || bad "A6b: every candidate enters, no hold-conflict ($(cat "$T/out/verdict.tsv" 2>/dev/null))"

# ── A7 the probe cap ────────────────────────────────────────────────────────
repo a7
pr 11 "$ADDTEST"
pr 12 "$MOVE"
lists -- 11 12; run --max-probes 1
case "$(sm)" in "result=incomplete runs=1 "*) ok ;; *) bad "A7: incomplete after 1 run (got '$(sm)')" ;; esac
[ "$(v 11)" = "unchecked -" ] && [ "$(v 12)" = "unchecked -" ] && ok || bad "A7: both unchecked ($(cat "$T/out/verdict.tsv" 2>/dev/null))"

# ── A8 the exit code is the verdict ─────────────────────────────────────────
repo a8
pr 11 'echo "export const a = 1" > src/a.ts'
lists -- 11
rm -rf "$T/out"
"$ENG" --run --repo "$R" --main "$MAIN" --prefix "$T/prefix" --candidates "$T/cands" --out "$T/out" \
  --cmd "echo 'src/x.ts(1,1): error TS2307: not really'; echo warning TS6133; exit 0" > "$T/eng.log" 2>&1
case "$(sm)" in "result=green runs=1 "*) ok ;; *) bad "A8: exit 0 with an error line is green (got '$(sm)')" ;; esac
[ "$(v 11)" = "enter -" ] && ok || bad "A8: #11 enters"

# ── A9 bad usage ────────────────────────────────────────────────────────────
rm -rf "$T/out"
"$ENG" --run --repo "$R" --main "$MAIN" --prefix "$T/prefix" --out "$T/out" --cmd true > "$T/eng.log" 2>&1; RC=$?
[ "$RC" = 2 ] && [ ! -e "$T/out" ] && ok || bad "A9: no --candidates is rc 2 with no out (rc $RC)"
"$ENG" --run --repo "$R" --main "$MAIN" --prefix "$T/prefix" --candidates "$T/cands" --out "$T/out" --cmd true --runner cloud > "$T/eng.log" 2>&1; RC=$?
[ "$RC" = 2 ] && [ ! -e "$T/out" ] && ok || bad "A9: an unknown runner is rc 2 (rc $RC)"
"$ENG" --bogus > "$T/eng.log" 2>&1; RC=$?
[ "$RC" = 2 ] && ok || bad "A9: an unknown flag is rc 2 (rc $RC)"
tmpclean && ok || bad "A10: temp tree removed after bad usage"

# ── A11 no LLM CLI on PATH ──────────────────────────────────────────────────
mkdir -p "$T/minbin"
for b in bash git sha256sum cut sed grep awk tr head tail mktemp rm mkdir cat dirname printf sleep ls; do
  p=$(command -v "$b" 2>/dev/null) && [ -n "$p" ] && [ "${p#/}" != "$p" ] && ln -sf "$p" "$T/minbin/$b"
done
repo a11
pr 11 'echo "export const a = 1" > src/a.ts'
lists -- 11; rm -rf "$T/out"
PATH="$T/minbin" "$ENG" --run --repo "$R" --main "$MAIN" --prefix "$T/prefix" --candidates "$T/cands" --cmd "bash tc.sh" --out "$T/out" > "$T/eng.log" 2>&1; RC=$?
for b in claude anthropic codex openai llm; do [ -e "$T/minbin/$b" ] && bad "A11: $b is on the minimal PATH"; done
[ "$RC" = 0 ] && case "$(sm)" in "result=green runs=1 "*) true ;; *) false ;; esac && ok || bad "A11: green with no LLM CLI on PATH (rc $RC; $(sm); $(cat "$T/eng.log"))"

# ── A12 setup per lockfile set ──────────────────────────────────────────────
repo a12
echo v1 > "$R/pnpm-lock.yaml"; git -C "$R" add -A; git -C "$R" commit -qm lock; MAIN=$(git -C "$R" rev-parse HEAD)
pr 11 "$ADDTEST"
pr 12 "$MOVE"
lists -- 11 12; : > "$T/setups"
run --setup "echo s >> '$T/setups'"
[ "$(v 12)" = "hold 11" ] && ok || bad "A12: the hold still found with a setup ($(sm))"
[ "$(wc -l < "$T/setups")" = 1 ] && ok || bad "A12: one setup for one lockfile set over $(sm) (got $(wc -l < "$T/setups"))"
run --setup "exit 3"
case "$(sm)" in "result=could-not-run "*"why=setup-rc-3") ok ;; *) bad "A12: a failed setup is could-not-run (got '$(sm)')" ;; esac
[ "$(v 11)" = "enter -" ] && [ "$(v 12)" = "enter -" ] && ok || bad "A12: could-not-run lets every candidate enter"
tmpclean && ok || bad "A10: temp tree removed after could-not-run"

# ── A14 --setup-paths ───────────────────────────────────────────────────────
repo a14
echo v1 > "$R/pnpm-lock.yaml"; git -C "$R" add -A; git -C "$R" commit -qm lock; MAIN=$(git -C "$R" rev-parse HEAD)
pr 11 "$ADDTEST"
pr 12 "$MOVE"
lists -- 11 12; : > "$T/setups"
run --setup "echo s >> '$T/setups'" --setup-paths "*lock* src"
[ "$(v 12)" = "hold 11" ] && ok || bad "A14: the hold still found ($(sm))"
[ "$(wc -l < "$T/setups")" -ge 2 ] && ok || bad "A14: a probe with other files under src pays the setup again (got $(wc -l < "$T/setups") setups over $(sm))"
: > "$T/setups"
run --setup "echo s >> '$T/setups'" --setup-paths "*lock* no-such-dir"
[ "$(wc -l < "$T/setups")" = 1 ] && ok || bad "A14: paths that do not change between probes pay one setup (got $(wc -l < "$T/setups"))"

# ── A13 the remote runner ───────────────────────────────────────────────────
cat > "$T/rgate" <<EOF
#!/bin/bash
echo "\$*" >> "$T/rgate.argv"
[ -e "$T/rgate.down" ] && exit 125
d="\$1"; shift; [ "\$1" = -- ] && shift
cd "\$d" && "\$@"
EOF
chmod +x "$T/rgate"; : > "$T/rgate.argv"
PQC_REMOTE_GATE="$T/rgate" run --runner remote --setup true
[ "$(v 12)" = "hold 11" ] && ok || bad "A13: remote runner finds the hold ($(sm); $(cat "$T/eng.log"))"
grep -q -- "-- bash -c true && bash tc.sh" "$T/rgate.argv" && ok || bad "A13: setup && cmd through the remote gate (argv $(head -1 "$T/rgate.argv"))"
touch "$T/rgate.down"
PQC_REMOTE_GATE="$T/rgate" run --runner remote
case "$(sm)" in "result=could-not-run "*"why=remote") ok ;; *) bad "A13: rc 125 is could-not-run (got '$(sm)')" ;; esac
rm -rf "$T/out"
"$ENG" --run --repo "$R" --main "$MAIN" --prefix "$T/prefix" --candidates "$T/cands" --out "$T/out" --cmd "no-such-typecheck-cmd" > "$T/eng.log" 2>&1
case "$(sm)" in "result=could-not-run "*"why=check-rc-127") ok ;; *) bad "A13: a missing command is could-not-run, never base-red (got '$(sm)')" ;; esac

echo "prequeue-combined.bh-10235: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
