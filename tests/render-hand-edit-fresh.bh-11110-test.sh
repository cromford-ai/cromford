#!/bin/bash
# tests/render-hand-edit-fresh.bh-11110-test.sh — the render-stale half of the
# render-hand-edit lint (BH-11110, the rest of BH-11027 item 1): a PR that
# changes a fragment of a catalog/splits.d render must also carry the fresh
# render, and the PR's own fast lint job (rules-pack row render-hand-edit) says
# so. Also the shared render table bin/lib/render-table.sh.
#
# The fixture is this checkout's HEAD with the lint's working files laid over
# it, so the real registry (catalog/splits.d/) and the real renders are judged.
#   T1  render_table_rows prints every render-split --rows row plus the three
#       fixed rows, each with its render command.
#   F1  a fragment of config/merge-conductor.d/ changed, no re-render: rc 1,
#       one line `bin/merge-conductor.sh: render-stale: ... config/merge-conductor.d/`.
#   F2  the same plus render-split --write: rc 0, empty stdout.
#   F3  a rules/topics/ edit plus render-rules --write: rc 0 (not a splits row).
#   F4  a change in bin/merge-conductor.d/ only (not a fragment dir): rc 0.
#   F5  two stale splits renders: rc 1, two lines, one per render.
#   F6  a split row added in this diff with a stale render: rc 1 naming it.
#   F7  a stale render left uncommitted in the working tree is judged too.
#   E1/E2 the production entry point: bin/rules-pack.sh --only
#       render-hand-edit on the F1 fixture is red, on the F2 fixture green.
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/render-hand-edit-fresh.bh-11110-test.sh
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
TAG="render-stale:"

# --- the fixture ----------------------------------------------------------
F="$T/fx"
mkdir -p "$F"
git -C "$DIR" archive HEAD | tar -x -C "$F" || { echo "FAIL: cannot archive HEAD"; exit 1; }
for p in bin/render-hand-edit-lint.sh bin/lib/render-table.sh bin/render-split.sh bin/rules-pack.sh catalog/rules-pack.tsv; do
  [ -f "$DIR/$p" ] && { mkdir -p "$(dirname "$F/$p")"; cp -p "$DIR/$p" "$F/$p"; }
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
# frag_edit <dir> — append a comment line to the last fragment of <dir>.
frag_edit() { printf '# bh-11110 fragment edit\n' >> "$F/$1/$(last_frag "$1")"; }
expect_stale() { # expect_stale <case> <render> <dir>/
  [ "$RC" -eq 1 ] && ok || bad "$1 rc $RC (want 1): $OUT $ERR"
  grep -q "^$2: $TAG .* $3 .*bin/render-split.sh --write $2\$" <<<"$OUT" && ok \
    || bad "$1 stdout [$OUT] names no '$2: $TAG ... $3 ... --write $2'"
}
expect_green() {
  [ "$RC" -eq 0 ] && ok || bad "$1 rc $RC (want 0): $OUT $ERR"
  [ -z "$OUT" ] && ok || bad "$1 stdout [$OUT] (want empty)"
}

# T1 — the shared render table.
[ -f "$F/bin/lib/render-table.sh" ] && ok || bad "T1 no bin/lib/render-table.sh"
run bash -c '. "$1/bin/lib/render-table.sh" && render_table_rows "$1"' _ "$F"
[ "$RC" -eq 0 ] && ok || bad "T1 render_table_rows rc $RC: $ERR"
WANT=$( { bash "$F/bin/render-split.sh" --root "$F" --rows \
            | awk -F'\t' '{ printf "%s\t%s\tbin/render-split.sh --write %s\n", $1, $2, $1 }'
          printf '%s\t%s\t%s\n' \
            rules/CLAUDE.md rules/topics/ "bin/render-rules.sh --write" \
            .github/workflows/harness-ci.yml config/harness-ci/ "bin/render-ci-workflow.sh --write" \
            docs/PR-OWNERSHIP.md docs/PR-OWNERSHIP.d/ "bin/render-doc-sections.sh --write"; } )
[ "$OUT" = "$WANT" ] && ok || bad "T1 table [$OUT] (want [$WANT])"
grep -qx "bin/merge-conductor.sh	config/merge-conductor.d/	bin/render-split.sh --write bin/merge-conductor.sh" <<<"$OUT" \
  && ok || bad "T1 table has no merge-conductor row"
mkdir -p "$T/noreg/bin"
run bash -c '. "$1/bin/lib/render-table.sh" && render_table_rows "$2"' _ "$F" "$T/noreg"
[ "$RC" -eq 2 ] && [ -z "$OUT" ] && ok || bad "T1 no registry rc $RC out [$OUT] (want 2, empty)"

# F1 — a conductor fragment changed, the render not re-rendered.
reset_fx; frag_edit config/merge-conductor.d; commit F1
lint; expect_stale F1 bin/merge-conductor.sh config/merge-conductor.d/
[ "$(grep -c . <<<"$OUT")" -eq 1 ] && ok || bad "F1 want 1 finding: [$OUT]"

# F2 — the same, plus the fresh render.
reset_fx; frag_edit config/merge-conductor.d
run bash "$F/bin/render-split.sh" --root "$F" --write bin/merge-conductor.sh
[ "$RC" -eq 0 ] && ok || bad "F2 render-split --write rc $RC: $ERR"
commit F2
[ -n "$(rd_git "$F" diff --name-only "$FB" -- bin/merge-conductor.sh)" ] && ok || bad "F2 the render did not change"
lint; expect_green F2

# F3 — a rules topic plus its own renderer: not a splits row, so no render-split check.
reset_fx; frag_edit rules/topics
run bash "$F/bin/render-rules.sh" --root "$F" --write
[ "$RC" -eq 0 ] && ok || bad "F3 render-rules --write rc $RC: $ERR"
commit F3
lint; expect_green F3

# F4 — the conductor's libs dir is a look-alike of the render, not its fragment dir.
reset_fx
mkdir -p "$F/bin/merge-conductor.d"
printf '#!/bin/bash\n# bh-11110 lib\n' > "$F/bin/merge-conductor.d/bh-11110-fixture.sh"
commit F4
lint; expect_green F4

# F5 — two stale splits renders: one line each.
reset_fx; frag_edit config/merge-conductor.d; frag_edit config/pipeline-health.d; commit F5
lint
expect_stale F5 bin/merge-conductor.sh config/merge-conductor.d/
expect_stale F5 bin/pipeline-health.sh config/pipeline-health.d/
[ "$(grep -c . <<<"$OUT")" -eq 2 ] && ok || bad "F5 want 2 findings: [$OUT]"

# F6 — a split row added in this diff, its render stale.
reset_fx
mkdir -p "$F/config/bh11110-foo.d"
printf '#!/bin/bash\n' > "$F/config/bh11110-foo.d/0100-head.txt"
printf 'echo foo\n' > "$F/config/bh11110-foo.d/0200-body.txt"
printf 'bin/bh11110-foo.sh\tconfig/bh11110-foo.d/\t755\n' > "$F/catalog/splits.d/bh-11110-foo.tsv"
run bash "$F/bin/render-split.sh" --root "$F" --write bin/bh11110-foo.sh
[ "$RC" -eq 0 ] && ok || bad "F6 render-split --write rc $RC: $ERR"
printf 'echo bar\n' >> "$F/config/bh11110-foo.d/0200-body.txt"
commit F6
lint; expect_stale F6 bin/bh11110-foo.sh config/bh11110-foo.d/

# F7 — the working tree is judged too (a fragment edit not yet committed).
reset_fx; frag_edit config/pipeline-health.d
lint; expect_stale F7 bin/pipeline-health.sh config/pipeline-health.d/

# --- E1/E2 the production entry point -------------------------------------
mkdir -p "$T/nolg"
reset_fx; frag_edit config/merge-conductor.d; commit E1
run env HARNESS="$T/nolg" HARNESS_TEST_SANDBOX=1 bash "$F/bin/rules-pack.sh" --tree "$F" --base "$FB" \
  --only render-hand-edit --runner local --out "$T/o1"
[ "$RC" -eq 1 ] && ok || bad "E1 rules-pack rc $RC (want 1): $OUT $ERR"
case "$OUT" in "render-hand-edit: bin/merge-conductor.sh: $TAG "*config/merge-conductor.d/*) ok ;;
  *) bad "E1 stdout [$OUT] (want render-hand-edit: bin/merge-conductor.sh: $TAG ... config/merge-conductor.d/)" ;; esac
[ "$(jq -r '.components[0].id + " " + .components[0].state' "$T/o1/summary.json" 2>/dev/null)" = "render-hand-edit red" ] && ok \
  || bad "E1 summary.json components[0] $(jq -c '.components[0]' "$T/o1/summary.json" 2>/dev/null) (want render-hand-edit red)"

reset_fx; frag_edit config/merge-conductor.d
run bash "$F/bin/render-split.sh" --root "$F" --write bin/merge-conductor.sh
[ "$RC" -eq 0 ] && ok || bad "E2 render-split --write rc $RC: $ERR"
commit E2
run env HARNESS="$T/nolg" HARNESS_TEST_SANDBOX=1 bash "$F/bin/rules-pack.sh" --tree "$F" --base "$FB" \
  --only render-hand-edit --runner local --out "$T/o2"
[ "$RC" -eq 0 ] && ok || bad "E2 rules-pack rc $RC (want 0): $OUT $ERR"
[ -z "$OUT" ] && ok || bad "E2 stdout [$OUT] (want empty)"
[ "$(jq -r '.components[0].id + " " + .components[0].state' "$T/o2/summary.json" 2>/dev/null)" = "render-hand-edit green" ] && ok \
  || bad "E2 summary.json components[0] $(jq -c '.components[0]' "$T/o2/summary.json" 2>/dev/null) (want render-hand-edit green)"

echo "render-hand-edit-fresh: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
