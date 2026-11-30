#!/bin/bash
# tests/render-hand-edit-guard.bh-11027-test.sh — the render-hand-edit delta
# lint (BH-11027): bin/render-hand-edit-lint.sh and its rules-pack row.
#
# The fixture is this checkout's HEAD with the guard's working files laid over
# it, so the real registry (catalog/splits.d/) and the real renders are judged.
#   H1  a diff that edits only bin/pipeline-health.sh: rc 1, one line naming
#       the render and config/pipeline-health.d/.
#   H2  a fragment edit plus the fresh render (render-split --write): rc 0.
#   H3  a non-render file only: rc 0.
#   H4  an uncommitted hand edit of the render is judged too: rc 1.
#   M1  a markdown render edited by hand (prompts/build-discipline.md when it is
#       a registry row, else rules/CLAUDE.md): rc 1 naming its fragment dir.
#   M2  a rules/topics/ edit plus the fresh render (render-rules --write): rc 0.
#   R1  .github/workflows/harness-ci.yml and docs/PR-OWNERSHIP.md by hand:
#       rc 1, two lines, naming config/harness-ci/ and docs/PR-OWNERSHIP.d/.
#   S1  render-split --rows prints every registry row as `render TAB dir/`.
#   B1  bad args: rc 2.
#   E1/E2 the production entry point: bin/rules-pack.sh --only
#       render-hand-edit on the fixture, red then green.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/render-hand-edit-guard.bh-11027-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/ratchet-delta.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "jq missing — skipping"; exit 0; }

[ -n "${T:-}" ] && [ -d "$T" ] || { echo "FAIL: no scratch dir"; exit 1; }
cd "$T" || exit 1
run() {
  "$@" >"$T/out" 2>"$T/err"; RC=$?
  OUT=$(cat "$T/out"); ERR=$(cat "$T/err")
}
TAG="render-hand-edit:"

# --- the fixture ----------------------------------------------------------
F="$T/fx"
mkdir -p "$F"
git -C "$DIR" archive HEAD | tar -x -C "$F" || { echo "FAIL: cannot archive HEAD"; exit 1; }
for p in bin/render-hand-edit-lint.sh bin/render-split.sh bin/rules-pack.sh catalog/rules-pack.tsv; do
  [ -f "$DIR/$p" ] && cp -p "$DIR/$p" "$F/$p"
done
rd_fixture_repo "$F" || { echo "FAIL: cannot build the fixture repo"; exit 1; }
rd_git "$F" config gc.auto 0; rd_git "$F" config maintenance.auto false
FB=$(rd_git "$F" rev-parse HEAD)
LINT="$F/bin/render-hand-edit-lint.sh"
reset_fx() { rd_git "$F" checkout -qf -B work "$FB"; rd_git "$F" clean -fdq; }
commit() { rd_git "$F" add -A && rd_git "$F" commit -qm "$1"; }
lint() { run bash "$LINT" --base "$FB" "$F"; }
# last_frag <dir> — the last fragment file of a fragment dir, C order.
last_frag() { (cd "$F" && LC_ALL=C ls "$1" | grep -E '^[0-9]' | tail -n1); }
expect_red() { # expect_red <case> <render> <dir>/
  [ "$RC" -eq 1 ] && ok || bad "$1 rc $RC (want 1): $OUT $ERR"
  grep -q "^$2: $TAG .* $3 " <<<"$OUT" && ok || bad "$1 stdout [$OUT] names no '$2: $TAG ... $3'"
}
expect_green() {
  [ "$RC" -eq 0 ] && ok || bad "$1 rc $RC (want 0): $OUT $ERR"
  [ -z "$OUT" ] && ok || bad "$1 stdout [$OUT] (want empty)"
}

# S1 — the registry reader the lint uses.
run bash "$F/bin/render-split.sh" --root "$F" --rows
[ "$RC" -eq 0 ] && ok || bad "S1 --rows rc $RC: $ERR"
grep -qx "bin/pipeline-health.sh	config/pipeline-health.d/" <<<"$OUT" && ok || bad "S1 --rows [$OUT] has no pipeline-health row"
run bash "$F/bin/render-split.sh" --root "$F" --rows bin/pipeline-health.sh
[ "$RC" -eq 2 ] && ok || bad "S1 --rows with a path rc $RC (want 2)"

# H1 — the ticket's fixture: bin/pipeline-health.sh edited by hand, no fragment.
reset_fx; printf '# a hand edit\n' >> "$F/bin/pipeline-health.sh"; commit H1
lint; expect_red H1 bin/pipeline-health.sh config/pipeline-health.d/
[ "$(grep -c . <<<"$OUT")" -eq 1 ] && ok || bad "H1 want 1 finding: [$OUT]"

# H2 — the same edit made in the last fragment, then the fresh render.
reset_fx
FR=$(last_frag config/pipeline-health.d)
printf '# a fragment edit\n' >> "$F/config/pipeline-health.d/$FR"
run bash "$F/bin/render-split.sh" --root "$F" --write bin/pipeline-health.sh
[ "$RC" -eq 0 ] && ok || bad "H2 render-split --write rc $RC: $ERR"
commit H2
[ -n "$(rd_git "$F" diff --name-only "$FB" -- bin/pipeline-health.sh)" ] && ok || bad "H2 the render did not change"
lint; expect_green H2
run bash "$F/bin/render-split.sh" --root "$F" --check bin/pipeline-health.sh
[ "$RC" -eq 0 ] && ok || bad "H2 render-split --check rc $RC: $OUT"

# H3 — a non-render file.
reset_fx; printf 'more\n' >> "$F/README"; commit H3
lint; expect_green H3

# H4 — the working tree is judged too (an edit not yet committed).
reset_fx; printf '# a hand edit\n' >> "$F/bin/pipeline-health.sh"
lint; expect_red H4 bin/pipeline-health.sh config/pipeline-health.d/

# M1 — a markdown render by hand.
MD=rules/CLAUDE.md; MDD=rules/topics/
row=$(bash "$F/bin/render-split.sh" --root "$F" --rows | grep '^prompts/build-discipline\.md	' || :)
[ -z "$row" ] || { MD=prompts/build-discipline.md; MDD=$(cut -f2 <<<"$row"); }
reset_fx; printf '\nA hand edit.\n' >> "$F/$MD"; commit M1
lint; expect_red "M1 ($MD)" "$MD" "$MDD"

# M2 — a topic edit plus the fresh rules render.
reset_fx
FR=$(last_frag rules/topics)
printf -- '- A topic edit.\n' >> "$F/rules/topics/$FR"
run bash "$F/bin/render-rules.sh" --root "$F" --write
[ "$RC" -eq 0 ] && ok || bad "M2 render-rules --write rc $RC: $ERR"
commit M2
[ -n "$(rd_git "$F" diff --name-only "$FB" -- rules/CLAUDE.md)" ] && ok || bad "M2 rules/CLAUDE.md did not change"
lint; expect_green M2

# R1 — the CI workflow and the ownership doc by hand.
reset_fx
printf '# a hand edit\n' >> "$F/.github/workflows/harness-ci.yml"
printf '\nA hand edit.\n' >> "$F/docs/PR-OWNERSHIP.md"
commit R1
lint
expect_red R1 .github/workflows/harness-ci.yml config/harness-ci/
expect_red R1 docs/PR-OWNERSHIP.md docs/PR-OWNERSHIP.d/
[ "$(grep -c . <<<"$OUT")" -eq 2 ] && ok || bad "R1 want 2 findings: [$OUT]"

# B1 — bad args.
run bash "$LINT" --base nosuchref "$F"
[ "$RC" -eq 2 ] && ok || bad "B1 --base nosuchref rc $RC (want 2)"
run bash "$LINT" --bogus
[ "$RC" -eq 2 ] && ok || bad "B1 --bogus rc $RC (want 2)"

# --- E1/E2 the production entry point -------------------------------------
mkdir -p "$T/nolg"
reset_fx; printf '# a hand edit\n' >> "$F/bin/pipeline-health.sh"; commit E1
run env HARNESS="$T/nolg" HARNESS_TEST_SANDBOX=1 bash "$F/bin/rules-pack.sh" --tree "$F" --base "$FB" \
  --only render-hand-edit --runner local --out "$T/o1"
[ "$RC" -eq 1 ] && ok || bad "E1 rules-pack rc $RC (want 1): $OUT $ERR"
case "$OUT" in "render-hand-edit: bin/pipeline-health.sh: $TAG "*config/pipeline-health.d/*) ok ;;
  *) bad "E1 stdout [$OUT] (want render-hand-edit: bin/pipeline-health.sh: $TAG ... config/pipeline-health.d/)" ;; esac
[ "$(jq -r '.components[0].id + " " + .components[0].state' "$T/o1/summary.json" 2>/dev/null)" = "render-hand-edit red" ] && ok \
  || bad "E1 summary.json components[0] $(jq -c '.components[0]' "$T/o1/summary.json" 2>/dev/null) (want render-hand-edit red)"

reset_fx; printf 'more\n' >> "$F/README"; commit E2
run env HARNESS="$T/nolg" HARNESS_TEST_SANDBOX=1 bash "$F/bin/rules-pack.sh" --tree "$F" --base "$FB" \
  --only render-hand-edit --runner local --out "$T/o2"
[ "$RC" -eq 0 ] && ok || bad "E2 rules-pack rc $RC (want 0): $OUT $ERR"
[ -z "$OUT" ] && ok || bad "E2 stdout [$OUT] (want empty)"
[ "$(jq -r '.components[0].id + " " + .components[0].state' "$T/o2/summary.json" 2>/dev/null)" = "render-hand-edit green" ] && ok \
  || bad "E2 summary.json components[0] $(jq -c '.components[0]' "$T/o2/summary.json" 2>/dev/null) (want render-hand-edit green)"

echo "render-hand-edit-guard: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
