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
#   rc 2 bad args, not a git work tree, unresolvable base, unreadable registry
#
# THE RENDERS: every row of catalog/splits.d/*.tsv, read by the root's own
# `bin/render-split.sh --rows` (the registry is the source of truth; a new
# split is covered with no edit here), plus the three renders with their own
# renderer:
#   rules/CLAUDE.md                    rules/topics/        bin/render-rules.sh --write
#   .github/workflows/harness-ci.yml   config/harness-ci/   bin/render-ci-workflow.sh --write
#   docs/PR-OWNERSHIP.md               docs/PR-OWNERSHIP.d/ bin/render-doc-sections.sh --write
#
# ONLY THE PAIRING IS JUDGED: a render that changed with at least one of its
# fragments is clean here; whether its bytes equal a fresh render is each
# renderer's own --check (CI runs them). Renames count on both sides.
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
bash "$ROOT/bin/render-split.sh" --root "$ROOT" --rows > "$TMP/rows" \
  || die2 "bin/render-split.sh --rows could not read catalog/splits.d/"
{
  awk -F'\t' 'NF >= 2 { printf "%s\t%s\tbin/render-split.sh --write %s\n", $1, $2, $1 }' "$TMP/rows"
  printf '%s\t%s\t%s\n' \
    rules/CLAUDE.md rules/topics/ "bin/render-rules.sh --write" \
    .github/workflows/harness-ci.yml config/harness-ci/ "bin/render-ci-workflow.sh --write" \
    docs/PR-OWNERSHIP.md docs/PR-OWNERSHIP.d/ "bin/render-doc-sections.sh --write"
} > "$TMP/renders"

awk -F'\t' '
  NR == FNR { changed[$0] = 1; next }
  ($1 in changed) {
    hit = 0
    for (p in changed) if (index(p, $2) == 1) { hit = 1; break }
    if (!hit)
      printf "%s: render-hand-edit: %s changed but nothing in %s did; edit the fragment in %s, then run %s\n", $1, $1, $2, $2, $3
  }
' "$TMP/changed" "$TMP/renders" > "$TMP/out" || die2 "the judging awk failed"

cat "$TMP/out"
if [ -s "$TMP/out" ]; then
  echo "render-hand-edit: $(grep -c . "$TMP/out") finding(s); a hand edit of a render is lost at the next render and clashes in a merge batch" >&2
  exit 1
fi
exit 0
