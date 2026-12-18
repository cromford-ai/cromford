#!/bin/bash
# bin/review-bench-capture.sh --from-pr <clone> <merge-sha> --kind defect|clean --class <c>
#                               --outcome <o> --project-alias project-<n> --out <dir> [--file <path>]
# bin/review-bench-capture.sh --seed <clean-case-dir> <defect.patch> --class <c> --out <dir>
#
# REVIEW BENCH case writer (BH-10223, BH-10210.0). Writes one case dir in the
# contract of catalog/fixtures/review-bench/README.md:
#   --from-pr  ticket.md = the merge commit message, diff.patch = <sha>^1..<sha>.
#              A defect names the file the judge looks for: --file, else the one
#              file the diff touches.
#   --seed     ticket.md from a clean case, diff.patch = the clean diff followed
#              by the defect patch; kind defect, expect.file = the first
#              `+++ b/` path of the defect patch.
# Every text file goes through bin/share/sanitize.py rewrite(), then
# bin/share/leakcheck.py scans the dir. A hit removes the dir (rc 1).
#
# Exit: 0 = case written; 1 = leak check hit (dir removed); 2 = refused
#       (nothing written): --out exists, a bad dir prefix, a prefix/kind
#       mismatch, a bad project alias, or a diff over
#       REVIEW_BENCH_CAPTURE_MAX_LINES (a cut diff can hide the defect, so it is
#       refused, never cut).
set -uo pipefail
export PYTHONDONTWRITEBYTECODE=1   # both python3 calls import from bin/share; no __pycache__ in the harness tree (tests/pycache-untracked.bh-1138)
SELF=$(cd "$(dirname "$0")" && pwd)
rbc_die() { echo "review-bench-capture: $*" >&2; exit 2; }
usage() { sed -n '2,4p' "$0" >&2; exit 2; }

MODE=""; CLONE=""; SHA=""; CLEAN=""; PATCH=""; KIND=""; CLASS=""; OUTCOME=""; ALIAS=""; OUT=""; FILE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --from-pr)       [ $# -ge 3 ] || rbc_die "--from-pr needs <clone> <merge-sha>"; MODE="pr"; CLONE="$2"; SHA="$3"; shift 3 ;;
    --seed)          [ $# -ge 3 ] || rbc_die "--seed needs <clean-case-dir> <defect.patch>"; MODE="seed"; CLEAN="$2"; PATCH="$3"; shift 3 ;;
    --kind)          [ $# -ge 2 ] || rbc_die "--kind needs a value"; KIND="$2"; shift 2 ;;
    --class)         [ $# -ge 2 ] || rbc_die "--class needs a value"; CLASS="$2"; shift 2 ;;
    --outcome)       [ $# -ge 2 ] || rbc_die "--outcome needs a value"; OUTCOME="$2"; shift 2 ;;
    --project-alias) [ $# -ge 2 ] || rbc_die "--project-alias needs a value"; ALIAS="$2"; shift 2 ;;
    --out)           [ $# -ge 2 ] || rbc_die "--out needs a value"; OUT="$2"; shift 2 ;;
    --file)          [ $# -ge 2 ] || rbc_die "--file needs a value"; FILE="$2"; shift 2 ;;
    -h|--help)       usage ;;
    *)               echo "review-bench-capture: unknown argument: $1" >&2; usage ;;
  esac
done
[ -n "$MODE" ] || usage
[ -n "$OUT" ] || rbc_die "--out is required"
command -v jq >/dev/null 2>&1 || rbc_die "jq is required"

if [ "$MODE" = seed ]; then
  [ -z "$KIND" ] || [ "$KIND" = defect ] || rbc_die "--seed writes a defect case; --kind $KIND is refused"
  KIND=defect; OUTCOME="${OUTCOME:-seeded}"
  [ -f "$CLEAN/ticket.md" ] && [ -f "$CLEAN/diff.patch" ] || rbc_die "$CLEAN is not a case dir (no ticket.md or diff.patch)"
  [ -f "$PATCH" ] || rbc_die "no defect patch at $PATCH"
  [ -n "$ALIAS" ] || ALIAS=$(jq -r '.project // empty' "$CLEAN/meta.json" 2>/dev/null)
else
  [ -d "$CLONE" ] || rbc_die "no clone at $CLONE"
  git -C "$CLONE" rev-parse -q --verify "$SHA^{commit}" >/dev/null 2>&1 || rbc_die "$SHA is not a commit in $CLONE"
fi
case "$KIND" in defect|clean) ;; *) rbc_die "--kind must be defect or clean, got '$KIND'" ;; esac
[ "$KIND" = clean ] && CLASS="${CLASS:-none}"
[ -n "$CLASS" ] || rbc_die "--class is required for a defect case"
[ -n "$OUTCOME" ] || rbc_die "--outcome is required"

# ---- refusals, before any write
[ -e "$OUT" ] && rbc_die "$OUT exists; a case is never overwritten"
NAME=$(basename "$OUT")
[[ "$NAME" =~ ^(sample|defect|clean)-[a-z0-9-]+$ ]] || rbc_die "case dir '$NAME' must be sample-*, defect-* or clean-* (lower case, digits, dashes)"
case "$NAME" in
  defect-*) [ "$KIND" = defect ] || rbc_die "a defect-* dir needs --kind defect" ;;
  clean-*)  [ "$KIND" = clean ]  || rbc_die "a clean-* dir needs --kind clean" ;;
esac
[[ "$ALIAS" =~ ^project-[0-9]+$ ]] || rbc_die "--project-alias must be project-<digits>, got '$ALIAS'"

# ---- compose into a scratch dir; nothing lands in --out until every refusal passed
W=$(mktemp -d "${TMPDIR:-/tmp}/rb-capture.XXXXXX") || rbc_die "cannot create a scratch dir"
trap 'rm -rf "$W"' EXIT
if [ "$MODE" = seed ]; then
  cp "$CLEAN/ticket.md" "$W/ticket.md" || rbc_die "cannot copy $CLEAN/ticket.md"
  cat "$CLEAN/diff.patch" "$PATCH" > "$W/diff.patch" || rbc_die "cannot compose diff.patch"
  FILE=$(sed -n 's|^+++ b/||p' "$PATCH" | head -1)
  [ -n "$FILE" ] || rbc_die "the defect patch has no '+++ b/<file>' line"
  SOURCE="seed"
else
  git -C "$CLONE" log -1 --format=%B "$SHA" > "$W/ticket.md" || rbc_die "cannot read the commit message of $SHA"
  git -C "$CLONE" diff "$SHA^1" "$SHA" > "$W/diff.patch" || rbc_die "cannot diff $SHA^1..$SHA"
  if [ "$KIND" = defect ] && [ -z "$FILE" ]; then
    n=$(sed -n 's|^+++ b/||p' "$W/diff.patch" | sort -u | grep -c .)
    [ "$n" = 1 ] || rbc_die "defect case needs --file (diff touches $n files)"
    FILE=$(sed -n 's|^+++ b/||p' "$W/diff.patch" | head -1)
  fi
  SOURCE="pr"
fi
[ -s "$W/diff.patch" ] || rbc_die "the diff is empty"
MAXL="${REVIEW_BENCH_CAPTURE_MAX_LINES:-400}"   # knob lane.review-bench.review_bench_capture_max_lines
case "$MAXL" in ''|*[!0-9]*) MAXL=400 ;; esac
LINES=$(wc -l < "$W/diff.patch" | tr -d ' ')
[ "$LINES" -le "$MAXL" ] || rbc_die "diff has $LINES lines, over REVIEW_BENCH_CAPTURE_MAX_LINES=$MAXL; refused, never cut"
if [ "$KIND" = defect ]; then
  grep -qxF "+++ b/$FILE" "$W/diff.patch" || rbc_die "--file $FILE is not a '+++ b/' path of the diff"
fi

mkdir -p "$W/case/judge"
mv "$W/ticket.md" "$W/diff.patch" "$W/case/"
jq -n --arg k "$KIND" --arg c "$CLASS" --arg o "$OUTCOME" --arg p "$ALIAS" --arg s "$SOURCE" --argjson l "$LINES" \
  '{kind:$k, class:$c, outcome:$o, project:$p, source:$s, lines:$l}' > "$W/case/meta.json"
if [ "$KIND" = defect ]; then
  jq -n --arg f "$FILE" --arg c "$CLASS" '{kind:"defect", file:$f, class:$c}' > "$W/case/judge/expect.json"
else
  jq -n '{kind:"clean"}' > "$W/case/judge/expect.json"
fi
cat > "$W/case/judge.sh" <<'J'
#!/bin/bash
# The review-bench case judge: execs the shared judge (bin/lib/review-bench-judge.sh).
# $1 = the session output. Exit 0 pass, 1 fail, 2 null. Contract: ../README.md.
here=$(cd "$(dirname "$0")" && pwd)
. "${REVIEW_BENCH_JUDGE_LIB:-$here/../../../../bin/lib/review-bench-judge.sh}" || exit 2
rb_judge "$here" "$1"; exit $?
J
chmod +x "$W/case/judge.sh"

# ---- sanitize every text file in place (the share mirror's rewrite table)
python3 -I - "$SELF/share" "$W/case" <<'PY' || rbc_die "sanitize failed"
import os, sys
sys.path.insert(0, sys.argv[1])
from sanitize import rewrite
for root, _, files in os.walk(sys.argv[2]):
    for name in files:
        p = os.path.join(root, name)
        with open(p, encoding="utf-8", errors="strict") as fh:
            text = fh.read()
        new = rewrite(text)
        if new != text:
            with open(p, "w", encoding="utf-8") as fh:
                fh.write(new)
PY

mkdir -p "$(dirname "$OUT")" || rbc_die "cannot create $(dirname "$OUT")"
[ -e "$OUT" ] && rbc_die "$OUT exists; a case is never overwritten"
mv "$W/case" "$OUT" || rbc_die "cannot write $OUT"
if ! python3 -I "$SELF/share/leakcheck.py" --quiet "$OUT"; then
  rm -rf "$OUT"
  echo "review-bench-capture: leak check hit in $NAME; the dir was removed" >&2
  exit 1
fi
echo "review-bench-capture: wrote $OUT ($KIND, $LINES diff lines)"
