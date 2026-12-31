#!/bin/bash
# tests/guardrail-promote-symlink.bh-12078-test.sh — bin/guardrail-promote.sh
# does not write through a link that the target repo commits (BH-12078, F257).
# hub-load: the lane reads its repo allow-list through bin/fleet-conf.sh, and G4 needs a tree of its own
#
# The real script, a fake gh whose `repo clone` commits the hostile tree.
#   G1. the target table: a refused case leaves the canary, pushes no branch and
#       opens no PR; an allowed case opens one PR.
#   G2. a refusal writes one ALERTS line that names the slug, leaves no temp
#       dir, and a good sibling draft still gets its PR.
#   G3. a committed .guardrail-pr-body.md link (to a canary, to
#       /proc/self/environ) is not used: the submitted body is the draft's.
#   G4. without bin/lib/pr-tree-run.sh: no clone, one ALERTS line.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 tests/guardrail-promote-symlink.bh-12078-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
SRC=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
cd "$T" || exit 1
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
export T_OUT="$T/outside" HARNESS="$T/h" TMPDIR="$T/tmp" ORIGINS="$T/origins" GH_LOG="$T/gh.log" BODIES="$T/bodies" CANARY="$T/canary" HOSTILE="$T/hostile"
mkdir -p "$HARNESS/logs" "$TMPDIR" "$T/fakebin"
RUN="$SRC/bin/guardrail-promote.sh"
ALERTS="$HARNESS/logs/ALERTS.log"

cat > "$T/fakebin/gh" <<'GH'
#!/bin/bash
echo "gh $*" >> "$GH_LOG"
case "${1:-}" in
  repo) d="$4"; mkdir -p "$d" "$ORIGINS"; b="$ORIGINS/$(basename "$d").git"; git init -q --bare "$b"
        git -C "$d" init -q; git -C "$d" config user.email t@example.invalid; git -C "$d" config user.name t
        echo "# target" > "$d/README.md"
        (cd "$d" && . "$HOSTILE")
        git -C "$d" add -A; git -C "$d" commit -qm init; git -C "$d" branch -M main
        git -C "$d" remote add origin "$b"; git -C "$d" push -q origin main ;;
  pr)   p=""; for a in "$@"; do [ "$p" = --body-file ] && cat "$a" >> "$BODIES"; p="$a"; done
        echo "https://github.com/fake/pr/1" ;;
esac
exit 0
GH
chmod +x "$T/fakebin/gh"; export PATH="$T/fakebin:$PATH"

draft() { # draft <checks-dir> <slug>
  mkdir -p "$1/$2"
  echo example-org/project-3 > "$1/$2/TARGET"
  echo 'rules: [{id: fixture-draft-rule}]' > "$1/$2/rule.yml"
  echo 'fixture draft readme text' > "$1/$2/README.md"
  printf '%s\n' '- name: g' "  if: \"!contains(github.event.pull_request.labels.*.name, 'skip-guardrail')\"" \
    '  env:' '    GUARDRAIL_JUSTIFICATION: ${{ vars.X }}' '  run: "true"' > "$1/$2/ci-step.yml"
}
# go <case> <hostile shell text> <slug...> — a fresh run of the lane; sets RC
go() {
  local c="$T/checks-$1" s; printf '%s\n' "$2" > "$HOSTILE"; shift 2
  for s in "$@"; do draft "$c" "$s"; done
  scratch_rm "$ORIGINS"; : > "$GH_LOG"; : > "$BODIES"; : > "$ALERTS"; echo intact > "$CANARY"
  scratch_rm "$T/outside"; mkdir "$T/outside"
  "$RUN" "$c" > "$T/out" 2>&1; RC=$?
}
prs() { grep -c '^gh pr create' "$GH_LOG"; }
pushed() { local o; for o in "$ORIGINS"/*.git; do [ -d "$o" ] && git -C "$o" for-each-ref --format='%(refname)' refs/heads/guardrails; done; }
outside_ok() { [ "$(cat "$CANARY")" = intact ] && [ -z "$(ls -A "$T/outside")" ]; }

# --- G1 -------------------------------------------------------------------
n=0
while IFS='|' read -r want name text; do
  n=$((n+1)); go "g1-$n" "$text" chk
  [ "$RC" -eq 0 ] && ok || bad "G1 $name: rc $RC (the lane is fail-open, want 0)"
  outside_ok && ok || bad "G1 $name: a write went outside the clone"
  if [ "$want" = refused ]; then
    [ "$(prs)" = 0 ] && ok || bad "G1 $name: a PR was opened"
    [ -z "$(pushed)" ] && ok || bad "G1 $name: a branch was pushed: $(pushed)"
  else
    [ "$(prs)" = 1 ] && ok || bad "G1 $name: $(prs) PR(s), want 1: $(cat "$ALERTS")"
  fi
  [ -z "$(ls -A "$TMPDIR")" ] && ok || bad "G1 $name: temp dirs left: $(ls -A "$TMPDIR")"
done <<'TABLE'
refused|.guardrails is a link|ln -s "$T_OUT" .guardrails
refused|the slug dir is a link|mkdir .guardrails; ln -s "$T_OUT" .guardrails/chk
refused|rule.yml is a link|mkdir -p .guardrails/chk; ln -s "$CANARY" .guardrails/chk/rule.yml
refused|ci-step.yml is a link|mkdir -p .guardrails/chk; ln -s "$CANARY" .guardrails/chk/ci-step.yml
refused|README.md is a link|mkdir -p .guardrails/chk; ln -s "$CANARY" .guardrails/chk/README.md
refused|a dangling link|mkdir -p .guardrails/chk; ln -s "$T_OUT/none" .guardrails/chk/rule.yml
refused|rule.yml is a directory that holds a rule.yml link|mkdir -p .guardrails/chk/rule.yml; ln -s "$CANARY" .guardrails/chk/rule.yml/rule.yml
allowed|no .guardrails|true
allowed|a plain old rule.yml|mkdir -p .guardrails/chk; echo old > .guardrails/chk/rule.yml
allowed|another slug is a link|mkdir .guardrails; ln -s "$T_OUT" .guardrails/other
allowed|a link elsewhere|ln -s README.md LINK.md
TABLE
[ "$n" = 11 ] && ok || bad "G1 ran $n cases, want 11"

# --- G2 -------------------------------------------------------------------
go g2 'mkdir -p .guardrails; ln -s "$T_OUT" .guardrails/abad' abad good
[ "$(wc -l < "$ALERTS")" = 1 ] && grep -q "'abad'.*symlink" "$ALERTS" && ok || bad "G2 want one ALERTS line that names abad and the symlink: $(cat "$ALERTS")"
[ "$(prs)" = 1 ] && grep -q '^gh pr create.*guardrails/good-' "$GH_LOG" && ok || bad "G2 the good sibling did not get its PR: $(cat "$GH_LOG")"
[ -z "$(ls -A "$TMPDIR")" ] && ok || bad "G2 temp dirs left: $(ls -A "$TMPDIR")"

# --- G3 -------------------------------------------------------------------
go g3a 'ln -s "$CANARY" .guardrail-pr-body.md' chk
outside_ok && ok || bad "G3 the PR body was written through the committed link"
[ "$(prs)" = 1 ] && grep -q 'fixture draft readme text' "$BODIES" && ok || bad "G3 the submitted body lacks the draft's text"
FIXTURE_SECRET=env-fixture-secret-1; export FIXTURE_SECRET
go g3b 'ln -s /proc/self/environ .guardrail-pr-body.md' chk
grep -aq env-fixture-secret-1 "$BODIES" && bad "G3 the submitted body holds the lane's environment" || ok
[ "$(prs)" = 1 ] && grep -q 'fixture draft readme text' "$BODIES" && ok || bad "G3 environ: the submitted body lacks the draft's text"

# --- G4 -------------------------------------------------------------------
mkdir -p "$T/g4"
scratch_install_closure bin/guardrail-promote.sh "$T/g4" >/dev/null && scratch_install_closure bin/fleet-conf.sh "$T/g4" >/dev/null || bad "G4 closure"
cp "$SRC/fleet.conf" "$T/g4/"
RUN="$T/g4/bin/guardrail-promote.sh"
go g4a true chk
[ "$(prs)" = 1 ] && ok || bad "G4 control: the copy with the lib opened $(prs) PR(s), want 1: $(cat "$ALERTS")"
rm -f "$T/g4/bin/lib/pr-tree-run.sh"
go g4b true chk chk2
[ "$RC" -eq 0 ] && [ ! -s "$GH_LOG" ] && ok || bad "G4 without the path helper gh was called: $(cat "$GH_LOG")"
[ "$(wc -l < "$ALERTS")" = 1 ] && grep -q 'pr-tree-run.sh' "$ALERTS" && ok || bad "G4 want one ALERTS line that names the lib: $(cat "$ALERTS")"

echo "guardrail-promote-symlink.bh-12078: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
