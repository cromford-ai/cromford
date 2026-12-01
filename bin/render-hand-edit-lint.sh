#!/bin/bash
# bin/render-hand-edit-lint.sh [--base <ref>] [root]
#
# The render-hand-edit delta lint (BH-11027): a PR never edits a rendered file
# by hand. When the diff changes a render but no file in its fragment dir, the
# PR is red, with one line naming the render and the dir to edit instead.
#
# WHY: on 2026-11-29/30 two PR pairs failed merge-queue batch after batch. One
# PR hand-edited a render (#10767 bin/pipeline-health.sh, #10776
# prompts/build-discipline.md) while its partner split that file into
# fragments. Each PR was green alone; every batch that held both was DRIFT red
# (~25 min each) and ejected the good PRs with it. This lint runs in the PR's
# own fast lint job (the rules pack), so the hand edit is red before it queues.
#
#   --base <ref>  judge the paths changed since the merge-base of <ref> and HEAD,
#                 working-tree edits included (default: origin/main).
#   root          the checkout to judge (default: the current directory).
#   rc 0 clean
#   rc 1 findings, one per stdout line:
#        `<render>: render-hand-edit: <render> changed but nothing in <dir>/ did; edit the fragment in <dir>/, then run <cmd>`
#        `<render>: render-stale: a fragment in <dir>/ changed but <render> is not a fresh render; run bin/render-split.sh --write <render>`
#   rc 2 bad args, not a git work tree, unresolvable base, unreadable registry
#
# THE RENDERS: the one render table, render_table_rows in
# bin/lib/render-table.sh (BH-11110): every row of catalog/splits.d/*.tsv, read
# by the root's own `bin/render-split.sh --rows` (the registry is the source of
# truth; a new split is covered with no edit here), plus rules/CLAUDE.md,
# .github/workflows/harness-ci.yml and docs/PR-OWNERSHIP.md with their own
# renderers.
#
# WHAT IS JUDGED. (1) The pairing, every render: a render that changed with
# none of its fragments is render-hand-edit. (2) Freshness, splits.d renders
# only (BH-11110): when a fragment in a splits.d row's dir changed, the root's
# `bin/render-split.sh --check <render>` must pass, else render-stale. The
# three fixed renders' freshness is their own renderer's --check, which the PR
# lint job already runs (config/harness-ci/120-lint/), so it is not run again
# here. Renames count on both sides.
set -uo pipefail

die2() { echo "render-hand-edit-lint: $*" >&2; exit 2; }

BASE=origin/main; ROOT_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) awk 'NR > 1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    --base) [ $# -ge 2 ] && [ -n "$2" ] || die2 "--base needs a ref"; BASE=$2; shift 2 ;;
    -*) die2 "unexpected argument $1" ;;
    *)
      [ -z "$ROOT_ARG" ] || die2 "unexpected argument $1"
      [ -d "$1" ] || die2 "root $1 is not a directory"
      ROOT_ARG=$1; shift ;;
  esac
done
ROOT=$(cd "${ROOT_ARG:-.}" && pwd) || die2 "cannot enter root ${ROOT_ARG:-.}"

TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT

git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die2 "$ROOT is not a git work tree"
ROOT=$(git -C "$ROOT" rev-parse --show-toplevel) || die2 "cannot find the top of $ROOT"
git -C "$ROOT" rev-parse --verify --quiet "$BASE^{commit}" >/dev/null || die2 "cannot resolve base $BASE"
FORK=$(git -C "$ROOT" merge-base "$BASE" HEAD 2>/dev/null)
[ -n "$FORK" ] || die2 "no merge-base between $BASE and HEAD (shallow clone?)"
git -C "$ROOT" -c core.quotepath=off diff --name-only --no-renames --no-ext-diff "$FORK" \
  > "$TMP/changed" || die2 "git diff --name-only against $FORK failed"

# The render table: <render> TAB <fragment dir>/ TAB <command>.
[ -f "$ROOT/bin/render-split.sh" ] || die2 "no bin/render-split.sh in $ROOT"
LIB="$(dirname "$0")/lib/render-table.sh"
[ -f "$LIB" ] || LIB="$ROOT/bin/lib/render-table.sh"
# shellcheck source=bin/lib/render-table.sh
. "$LIB" || die2 "cannot source $LIB"
render_table_rows "$ROOT" > "$TMP/renders" \
  || die2 "bin/render-split.sh --rows could not read catalog/splits.d/"

awk -F'\t' '
  NR == FNR { changed[$0] = 1; next }
  ($1 in changed) {
    hit = 0
    for (p in changed) if (index(p, $2) == 1) { hit = 1; break }
    if (!hit)
      printf "%s: render-hand-edit: %s changed but nothing in %s did; edit the fragment in %s, then run %s\n", $1, $1, $2, $2, $3
  }
' "$TMP/changed" "$TMP/renders" > "$TMP/out" || die2 "the judging awk failed"

# Freshness (BH-11110): each splits.d render whose fragment dir changed must
# equal a fresh render. One --check per render, so a finding names only the
# renders that drift (at most one per registry row).
awk -F'\t' '
  NR == FNR { changed[$0] = 1; next }
  index($3, "bin/render-split.sh ") == 1 {
    for (p in changed) if (index(p, $2) == 1) { printf "%s\t%s\n", $1, $2; break }
  }
' "$TMP/changed" "$TMP/renders" > "$TMP/fresh" || die2 "the freshness awk failed"
while IFS=$'\t' read -r render dir; do
  [ -n "$render" ] || continue
  bash "$ROOT/bin/render-split.sh" --root "$ROOT" --check "$render" >"$TMP/check.out" 2>&1 && continue
  printf '%s: render-stale: a fragment in %s changed but %s is not a fresh render; run bin/render-split.sh --write %s\n' \
    "$render" "$dir" "$render" "$render" >> "$TMP/out"
  sed -n '1,10p' "$TMP/check.out" >&2
done < "$TMP/fresh"

cat "$TMP/out"
if [ -s "$TMP/out" ]; then
  echo "render-hand-edit: $(grep -c . "$TMP/out") finding(s); a hand edit or a stale render is lost at the next render and clashes in a merge batch" >&2
  exit 1
fi
exit 0
