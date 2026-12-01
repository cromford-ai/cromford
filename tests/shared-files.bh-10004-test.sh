#!/bin/bash
# tests/shared-files.bh-10004-test.sh — BH-10004 slice 1: the "shared pages
# and lists" rule reaches the plan, execute and review prompt homes, and
# bin/hot-files.sh names the files that more than 1 in 5 merged PRs changed.
#
#   S1  sil_text decision table: preplan plan execute fix review lead-review
#       carry the title, the key sentence and the REVIEW line; qa prodqa
#       triage "" carry none. Line 1 is the stages line; no tab or CR
#   S2  the 4 prompt homes call bin/agent-call.sh with a member stage:
#       bin/run-preplan.sh (preplan), bin/lib/rb/plan.sh CC (plan, used by
#       bin/run-build.sh), bin/lib/rb/execute.sh (execute), bin/review-prs.sh
#       (review); rules/CLAUDE.md carries the key sentence and a Contents line
#   S3  rules/topics/22-shared-files.md stages (no preplan), heading, and
#       body == fragment body;
#       catalog/prompt-markers.json lists the heading; render-rules --check
#   H1  fixture repo, 10 PRs in 14 days: schema.prisma, docs/API.md and
#       docs/DATABASE.md (3 of 10 each) are hot; src/a.ts (2 of 10, exactly
#       1 in 5) is not; a direct push and a PR outside the window do not count;
#       a merge commit counts its first-parent diff
#   H2  --share-pct 10 and HOT_FILES_SHARE_PCT=10 add src/a.ts; --days 30
#       counts the old PR; a bad value is rc 2, never clamped
#   H3  a window with no PR: header + footer pr_merges=0, rc 0
#   H4  the knobs are catalog rows (one file each) with the code fallbacks
#   P1  two PRs that each add one entry file to the same folder merge with no
#       conflict; two PRs that each append a line to one shared page conflict
# Run: HARNESS_TEST_SANDBOX=1 bash tests/shared-files.bh-10004-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/bin/lib/stage-iron-laws.sh" || { echo "FAIL: bin/lib/stage-iron-laws.sh missing"; exit 1; }
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }

LAWS_DIR="$DIR/prompts/iron-laws.d"
FRAG="$LAWS_DIR/20261130-shared-files.md"
TOPIC="$DIR/rules/topics/22-shared-files.md"
HEAD_LINE='## Shared pages and lists (BH-10004)'
TITLE='SHARED PAGES AND LISTS (iron law, BH-10004'
KEY='A change adds a new file in a folder. It does not edit a shared page or a shared list.'
REVL='REVIEW, a `[NOTE]`: a diff that adds lines at the end of a shared page or list when its folder exists'
MEMBERS="preplan plan execute fix review lead-review"
HOT="$DIR/bin/hot-files.sh"

# ── S1 ─────────────────────────────────────────────────────────────────────
echo "--- S1"
[ -f "$FRAG" ] && ok || bad "S1 $FRAG missing"
[ "$(head -1 "$FRAG" 2>/dev/null)" = "stages: $MEMBERS" ] && ok || bad "S1 stages line: '$(head -1 "$FRAG" 2>/dev/null)'"
[ -z "$(sed -n 2p "$FRAG" 2>/dev/null)" ] && ok || bad "S1 fragment line 2 is not empty"
grep -q $'[\t\r]' "$FRAG" 2>/dev/null && bad "S1 the fragment has a tab or CR" || ok
for st in $MEMBERS; do
  got=$(sil_text "$st" "$LAWS_DIR")
  for c in "$TITLE" "$KEY" "$REVL"; do
    grep -qF -- "$c" <<<"$got" && ok || bad "S1 $st lacks '$c'"
  done
done
for st in qa prodqa triage ""; do
  got=$(sil_text "$st" "$LAWS_DIR")
  grep -qF -- "$TITLE" <<<"$got" && bad "S1 non-member '$st' carries the law" || ok
done

# ── S2 the prompt homes ────────────────────────────────────────────────────
echo "--- S2"
grep -qE 'bin/agent-call\.sh" preplan ' "$DIR/bin/run-preplan.sh" && ok || bad "S2 bin/run-preplan.sh does not call agent-call.sh preplan"
grep -qE 'bin/agent-call\.sh" review ' "$DIR/bin/review-prs.sh" && ok || bad "S2 bin/review-prs.sh does not call agent-call.sh review"
grep -qE '^CC\(\) \{' "$DIR/bin/lib/rb/plan.sh" && grep -q 'agent-call.sh' "$DIR/bin/lib/rb/plan.sh" && ok || bad "S2 bin/lib/rb/plan.sh CC does not reach agent-call.sh"
grep -qE '^CC execute ' "$DIR/bin/lib/rb/execute.sh" && ok || bad "S2 bin/lib/rb/execute.sh does not run CC execute"
grep -qF -- "$KEY" "$DIR/rules/CLAUDE.md" && ok || bad "S2 rules/CLAUDE.md lacks the key sentence"
grep -qF -- '[Shared pages and lists (BH-10004)]' "$DIR/rules/CLAUDE.md" && ok || bad "S2 rules/CLAUDE.md Contents has no Shared pages line"

# ── S3 the topic ───────────────────────────────────────────────────────────
echo "--- S3"
if [ -f "$TOPIC" ]; then
  # The topic leaves preplan out: a topic stage is a stage-render stage
  # (bin/lib/stage-rules.sh), and preplan is not one (stage-rules R7). The
  # preplan prompt gets the law from the S1 fragment.
  [ "$(head -1 "$TOPIC")" = "stages: plan execute fix review lead-review" ] && ok || bad "S3 topic stages line: '$(head -1 "$TOPIC")'"
  [ "$(sed -n 3p "$TOPIC")" = "$HEAD_LINE" ] && [ -z "$(sed -n 4p "$TOPIC")" ] && ok || bad "S3 topic heading: '$(sed -n 3p "$TOPIC")'"
  cmp -s <(tail -n +5 "$TOPIC") <(tail -n +3 "$FRAG" 2>/dev/null) && ok || bad "S3 topic body differs from the fragment body"
else
  bad "S3 $TOPIC missing"
fi
jq -e --arg h "$HEAD_LINE" '.rules | index($h) != null' "$DIR/catalog/prompt-markers.json" >/dev/null && ok || bad "S3 catalog/prompt-markers.json does not list '$HEAD_LINE'"
out=$(HARNESS_TEST_SANDBOX=1 "$DIR/bin/render-rules.sh" --root "$DIR" --check 2>&1); rc=$?
[ "$rc" = 0 ] && ok || bad "S3 render-rules --check rc $rc: $(head -3 <<<"$out")"

# ── H fixture ──────────────────────────────────────────────────────────────
NOW=1796000000          # pinned clock
DAY=86400
R="$T/repo"
git init -q -b main "$R" || bad "H setup: git init"
g() { git -C "$R" -c user.name=t -c user.email=t@t "$@"; }
# commit_at <days-ago> <subject> <file>... — one commit on the current branch
# that appends a line to each file.
commit_at() {
  local ago="$1" subj="$2" f d; shift 2
  for f in "$@"; do mkdir -p "$R/$(dirname "$f")"; echo "$subj" >> "$R/$f"; g add -- "$f"; done
  d="@$((NOW - ago * DAY)) +0000"
  GIT_AUTHOR_DATE="$d" GIT_COMMITTER_DATE="$d" g commit -q -m "$subj"
}
commit_at 40 "init" README.md
commit_at 20 "old change (#1)" src/a.ts                     # outside 14 days
commit_at 13 "TK-1: one (#2)" prisma/schema.prisma docs/API.md
commit_at 12 "TK-2: two (#3)" prisma/schema.prisma docs/DATABASE.md
commit_at 11 "TK-3: three (#4)" docs/API.md docs/DATABASE.md src/a.ts
commit_at 10 "TK-4: four (#5)" src/b.ts
commit_at 9  "TK-5: five (#6)" src/c.ts
commit_at 8  "direct push, no PR" prisma/schema.prisma docs/API.md
commit_at 7  "TK-6: six (#7)" src/d.ts
commit_at 6  "TK-7: seven (#8)" src/a.ts
commit_at 5  "TK-8: eight (#9)" src/e.ts
# PR #10 lands as a merge commit: its branch changes docs/API.md and
# docs/DATABASE.md; first-parent diff is what counts.
g checkout -q -b feat
commit_at 4 "branch work" docs/API.md docs/DATABASE.md
g checkout -q main
commit_at 4 "TK-9: nine (#11)" src/f.ts
d="@$((NOW - 3 * DAY)) +0000"
GIT_AUTHOR_DATE="$d" GIT_COMMITTER_DATE="$d" g merge -q --no-ff -m "Merge pull request #10 from o/feat" feat || bad "H setup: merge"
commit_at 2 "TK-10: ten (#12)" prisma/schema.prisma

# In the 14-day window: PRs #2..#12 = 11 (#1 is 20 days old).
# schema.prisma: #2 #3 #12 = 3 (direct push not counted); API.md: #2 #4 #10 = 3;
# DATABASE.md: #3 #4 #10 = 3; src/a.ts: #4 #8 = 2.
# 3/11 = 27% > 20% hot; 2/11 = 18% not hot.
WANT_PRS=11

hot_rows() { grep -v '^#' | sed 1d | cut -f1 | LC_ALL=C sort | tr '\n' ' '; }

echo "--- H1"
if [ -x "$HOT" ]; then
  out=$(env -u HOT_FILES_DAYS -u HOT_FILES_SHARE_PCT "$HOT" -C "$R" --ref main --now "$NOW" 2>"$T/h1.err"); rc=$?
  [ "$rc" = 0 ] && ok || bad "H1 rc $rc: $(head -2 "$T/h1.err")"
  [ "$(head -1 <<<"$out")" = $'path\tprs\tshare_pct' ] && ok || bad "H1 header: '$(head -1 <<<"$out")'"
  rows=$(hot_rows <<<"$out")
  [ "$rows" = "docs/API.md docs/DATABASE.md prisma/schema.prisma " ] && ok || bad "H1 hot rows: '$rows'"
  grep -q "pr_merges=$WANT_PRS " <<<"$out" && ok || bad "H1 footer pr_merges: $(grep '^#' <<<"$out")"
  grep -q ' direct=1 ' <<<"$out" && ok || bad "H1 footer direct=1: $(grep '^#' <<<"$out")"
  grep -q ' days=14 ' <<<"$out" && grep -q ' share_pct=20 ' <<<"$out" && ok || bad "H1 footer defaults: $(grep '^#' <<<"$out")"
  grep -qxF $'prisma/schema.prisma\t3\t27' <<<"$out" && ok || bad "H1 schema row: $(grep schema <<<"$out")"
else
  bad "H1 $HOT missing or not executable"
fi

echo "--- H2"
if [ -x "$HOT" ]; then
  rows=$("$HOT" -C "$R" --ref main --now "$NOW" --share-pct 10 2>/dev/null | hot_rows)
  [ "$rows" = "docs/API.md docs/DATABASE.md prisma/schema.prisma src/a.ts " ] && ok || bad "H2 --share-pct 10 rows: '$rows'"
  rows=$(HOT_FILES_SHARE_PCT=10 "$HOT" -C "$R" --ref main --now "$NOW" 2>/dev/null | hot_rows)
  [ "$rows" = "docs/API.md docs/DATABASE.md prisma/schema.prisma src/a.ts " ] && ok || bad "H2 HOT_FILES_SHARE_PCT=10 rows: '$rows'"
  out=$("$HOT" -C "$R" --ref main --now "$NOW" --days 30 2>/dev/null)
  grep -q 'pr_merges=12 ' <<<"$out" && ok || bad "H2 --days 30 must count #1: $(grep '^#' <<<"$out")"
  for a in "--days 0" "--days x" "--share-pct 0" "--share-pct 101"; do
    # shellcheck disable=SC2086
    "$HOT" -C "$R" --ref main --now "$NOW" $a >/dev/null 2>&1; rc=$?
    [ "$rc" = 2 ] && ok || bad "H2 '$a' rc $rc, want 2"
  done
  HOT_FILES_DAYS=abc "$HOT" -C "$R" --ref main --now "$NOW" >/dev/null 2>&1; rc=$?
  [ "$rc" = 2 ] && ok || bad "H2 HOT_FILES_DAYS=abc rc $rc, want 2"
  "$HOT" -C "$T/nope" --ref main >/dev/null 2>&1; rc=$?
  [ "$rc" = 1 ] && ok || bad "H2 not a repo rc $rc, want 1"
fi

echo "--- H3"
if [ -x "$HOT" ]; then
  out=$("$HOT" -C "$R" --ref main --now $((NOW + 100 * DAY)) 2>/dev/null); rc=$?
  [ "$rc" = 0 ] && ok || bad "H3 rc $rc"
  [ "$(grep -vc '^#' <<<"$out")" = 1 ] && grep -q 'pr_merges=0 ' <<<"$out" && ok || bad "H3 empty window output: $out"
fi

echo "--- H4"
for k in HOT_FILES_DAYS:14 HOT_FILES_SHARE_PCT:20; do
  f="$DIR/catalog/lanes.d/_lib.hot-files.knobs.d/${k%%:*}.json"
  [ "$(jq -r '.default' "$f" 2>/dev/null)" = "${k#*:}" ] && [ "$(jq -r '.read_in' "$f" 2>/dev/null)" = bin/hot-files.sh ] && ok || bad "H4 $f: default ${k#*:}, read_in bin/hot-files.sh"
  grep -q "^${k%%:*}_DEFAULT=${k#*:}\$" "$HOT" 2>/dev/null && ok || bad "H4 the code fallback ${k%%:*}_DEFAULT=${k#*:} is not in bin/hot-files.sh"
done
jq -e '.libs[0].id == "hot-files" and .libs[0].file == "bin/hot-files.sh"' "$DIR/catalog/lanes.d/_lib.hot-files.json" >/dev/null 2>&1 && ok || bad "H4 catalog/lanes.d/_lib.hot-files.json has no hot-files lib"

# ── P1 a PR pair that adds entry files merges clean ────────────────────────
echo "--- P1"
P="$T/pair"
git init -q -b main "$P"
gp() { git -C "$P" -c user.name=t -c user.email=t@t "$@"; }
mkdir -p "$P/docs/api"; printf '# API\n\n- a\n' > "$P/docs/API.md"; echo a > "$P/docs/api/a.md"
gp add -A && gp commit -q -m base
gp checkout -q -b pr1 main; echo b > "$P/docs/api/b.md"; gp add -A; gp commit -q -m "add b"
gp checkout -q -b pr2 main; echo c > "$P/docs/api/c.md"; gp add -A; gp commit -q -m "add c"
gp merge-tree --write-tree pr1 pr2 >/dev/null 2>&1 && ok || bad "P1 two entry files in one folder conflict"
gp checkout -q -b pr3 main; echo '- b' >> "$P/docs/API.md"; gp commit -qam "append b"
gp checkout -q -b pr4 main; echo '- c' >> "$P/docs/API.md"; gp commit -qam "append c"
gp merge-tree --write-tree pr3 pr4 >/dev/null 2>&1 && bad "P1 control: two appends to one page must conflict" || ok

echo "shared-files: $PASS pass, $FAIL fail"
[ "$FAIL" = 0 ]
