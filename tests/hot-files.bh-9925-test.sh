#!/bin/bash
# tests/hot-files.bh-9925-test.sh — BH-9925 slice C0: bin/hot-files.sh --kinds
# names each file and each SQL function that more than 1 in 5 merged PRs of
# the window changed (or re-created), with the exclude list applied.
#
# Synthetic repos with a pinned clock (--now). No network, no write outside $T.
#   H1  project-3-shaped replay: 103 PRs in 14 days, 32 change prisma/schema.prisma
#       -> row `file prisma/schema.prisma 32 103`
#   H2  a file changed by 21 of 103 (20.4%) is reported
#   H3  exactly 20 of 100 (20.0%) is NOT reported (strict "more than")
#   H4  project-6 replay: top file 5 of 70 (7.1%) is not reported
#   H5  cromford replay: top file 22 of 276 (8.0%) is not reported
#   H6  package-lock.json and src/generated/client.ts in 40 of 103 are not
#       reported under the default exclude list; `excluded` counts them;
#       --exclude none reports them (control)
#   H7  public."MK_Erase_Company" re-created in 25 of 70 PRs (mixed case,
#       quotes, schema prefix) -> row `function mk_erase_company 25 70`
#   H8  near misses: a `--` comment line, a removed definition, DROP FUNCTION,
#       a function in a .ts file: never counted
#   H9  near misses for PR landings: a direct push and a `Merge branch 'main'`
#       go to other_commits; a 15-day-old PR and a PR on another branch are
#       not in pr_merges
#   H10 a window with no PR: rc 0, header + footer pr_merges=0, no row
#   H11 a merge PR whose branch touched a file 3 times counts it once
#   U   usage: a non-number --days and --share-pct 0 are rc 2; a shallow
#       clone that does not reach past the window is rc 3, one that does is
#       measured the same as the full repo; the old (BH-10004) output format
#       is unchanged
# Run: HARNESS_TEST_SANDBOX=1 bash tests/hot-files.bh-9925-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
HOT="$DIR/bin/hot-files.sh"
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
TAB=$'\t'
NOW=1796000000
DAY=86400
# The measurer reads its knobs from the env: start every run from none.
hf() { env -u HOT_FILES_DAYS -u HOT_FILES_SHARE_PCT -u HOT_FILES_EXCLUDE "$HOT" "$@"; }

R=""
newrepo() { R="$T/$1"; git init -q -b main "$R"; }
g() { git -C "$R" -c user.name=t -c user.email=t@t -c commit.gpgsign=false "$@"; }
# at <days-ago> <git args...> — run git with author and committer dates pinned.
at() { local d="@$((NOW - $1 * DAY)) +0000"; shift; GIT_AUTHOR_DATE="$d" GIT_COMMITTER_DATE="$d" g "$@" >/dev/null 2>&1; }
# pr <days-ago> <subject> <file>... — one squash-style commit appending a line
# to each file.
pr() {
  local ago="$1" subj="$2" f; shift 2
  for f in "$@"; do mkdir -p "$R/$(dirname "$f")"; echo "$subj" >> "$R/$f"; g add -- "$f"; done
  at "$ago" commit -q --allow-empty -m "$subj"
}
# put <path> <text> — write a whole file and stage it.
put() { mkdir -p "$R/$(dirname "$1")"; printf '%s\n' "$2" > "$R/$1"; g add -- "$1"; }
row() { grep -xF -- "$1" <<<"$2" >/dev/null; }
rows_of() { grep -v '^#' <<<"$1" | sed 1d; }
foot() { sed -n '/^# ref=/{s/.* '"$1"'=\([^ ]*\).*/\1/p;q}' <<<"$2"; }

[ -x "$HOT" ] || { bad "$HOT missing or not executable"; echo "hot-files.bh-9925: $PASS pass, $FAIL fail"; exit 1; }

# ── repo A: 103 PRs (H1, H2, H6) ────────────────────────────────────────────
newrepo a
pr 30 init README.md
for i in $(seq 1 103); do
  files=("src/f$i.ts")
  [ "$i" -le 32 ] && files+=(prisma/schema.prisma)
  [ "$i" -ge 50 ] && [ "$i" -le 70 ] && files+=(src/h2.ts)          # 21 PRs
  [ "$i" -ge 60 ] && [ "$i" -le 99 ] && files+=(package-lock.json src/generated/client.ts)  # 40 PRs
  pr $(( 13 - (i % 13) )) "TK-$i: change (#$i)" "${files[@]}"
done

echo "--- H1"
out=$(hf -C "$R" --ref main --now "$NOW" --kinds 2>"$T/a.err"); rc=$?
[ "$rc" = 0 ] && ok || bad "H1 rc $rc: $(head -2 "$T/a.err")"
[ "$(head -1 <<<"$out")" = "kind${TAB}name${TAB}changed_prs${TAB}pr_merges" ] && ok || bad "H1 header: '$(head -1 <<<"$out")'"
row "file${TAB}prisma/schema.prisma${TAB}32${TAB}103" "$out" && ok || bad "H1 no schema row 32 of 103: $(rows_of "$out" | head -5)"
[ "$(rows_of "$out" | head -1)" = "file${TAB}prisma/schema.prisma${TAB}32${TAB}103" ] && ok || bad "H1 schema row is not first (changed desc)"
[ "$(foot pr_merges "$out")" = 103 ] && [ "$(foot days "$out")" = 14 ] && [ "$(foot share_pct "$out")" = 20 ] && ok \
  || bad "H1 footer: $(grep '^#' <<<"$out")"
grep -qE '^# ref=[0-9a-f]{12} since=[0-9T:-]+Z until=[0-9T:-]+Z days=14 share_pct=20 pr_merges=103 other_commits=0 files_total=[0-9]+ functions_total=0 excluded=2$' <<<"$out" \
  && ok || bad "H1 footer shape: $(grep '^#' <<<"$out")"

echo "--- H2"
row "file${TAB}src/h2.ts${TAB}21${TAB}103" "$out" && ok || bad "H2 21 of 103 not reported"
[ "$(rows_of "$out" | wc -l | tr -d ' ')" = 2 ] && ok || bad "H2 want exactly 2 rows, got: $(rows_of "$out" | tr '\n' '|')"

echo "--- H6"
grep -q 'package-lock.json\|src/generated/client.ts' <<<"$(rows_of "$out")" && bad "H6 an excluded path is reported" || ok
[ "$(foot excluded "$out")" = 2 ] && ok || bad "H6 excluded=$(foot excluded "$out"), want 2"
ctl=$(hf -C "$R" --ref main --now "$NOW" --kinds --exclude none 2>/dev/null)
row "file${TAB}package-lock.json${TAB}40${TAB}103" "$ctl" && row "file${TAB}src/generated/client.ts${TAB}40${TAB}103" "$ctl" && ok \
  || bad "H6 control: --exclude none must report both: $(rows_of "$ctl" | tr '\n' '|')"
[ "$(foot excluded "$ctl")" = 0 ] && ok || bad "H6 control excluded=$(foot excluded "$ctl")"
# The knob env is the same list: HOT_FILES_EXCLUDE=none reports them too.
envx=$(env HOT_FILES_EXCLUDE=none "$HOT" -C "$R" --ref main --now "$NOW" --kinds 2>/dev/null)
grep -q "package-lock.json" <<<"$envx" && ok \
  || bad "H6 HOT_FILES_EXCLUDE=none is not read"
# A custom list: a glob with no / matches the basename anywhere.
cus=$(hf -C "$R" --ref main --now "$NOW" --kinds --exclude 'schema.prisma|*.json' 2>/dev/null)
grep -q 'schema.prisma\|package-lock' <<<"$(rows_of "$cus")" && bad "H6 custom basename globs not applied" || ok
row "file${TAB}src/generated/client.ts${TAB}40${TAB}103" "$cus" && ok || bad "H6 custom list must not drop src/generated/client.ts"

# ── repo B: 70 PRs (H4, H7, H8) ─────────────────────────────────────────────
newrepo b
pr 30 init README.md
for j in $(seq 1 20); do
  put "db/rm_$j.sql" "CREATE FUNCTION y_removed() RETURNS int AS \$\$ SELECT 1 \$\$ LANGUAGE sql;"
  put "db/ed_$j.sql" "$(printf 'CREATE FUNCTION y_edited() RETURNS int AS $$ SELECT 1 $$ LANGUAGE sql;\nSELECT 1;')"
done
at 30 commit -q -m "base functions"
for i in $(seq 1 70); do
  [ "$i" -le 5 ] && mkdir -p "$R/test" && echo "$i" >> "$R/test/unit.test.ts" && g add test/unit.test.ts     # H4: 5 of 70
  if [ "$i" -le 25 ]; then   # H7: 25 PRs re-create the function, mixed spellings
    case $((i % 3)) in
      0) put "db/m$i.sql" "CREATE OR REPLACE FUNCTION public.\"MK_Erase_Company\"(c uuid) RETURNS void AS \$\$ BEGIN END \$\$ LANGUAGE plpgsql;" ;;
      1) put "db/m$i.sql" "  create or replace function mk_erase_company(c uuid) returns void as \$\$ begin end \$\$ language plpgsql;" ;;
      2) put "db/m$i.sql" "CREATE FUNCTION \"public\".mk_erase_company (c uuid) RETURNS void AS \$\$ BEGIN END \$\$ LANGUAGE plpgsql;" ;;
    esac
  fi
  # H8: 10 of 70 (14%) is not hot, though it is 10 of the 45 PRs that touch a
  # .sql file (22%): the share is of ALL merged PRs.
  [ "$i" -le 10 ] && put "db/h$i.sql" "CREATE OR REPLACE FUNCTION half_hot() RETURNS int AS \$\$ SELECT 1 \$\$ LANGUAGE sql;"
  # H3 for functions: 14 of 70 is exactly 20.0%, not "more than": never a row.
  [ "$i" -le 14 ] && put "db/e$i.sql" "CREATE OR REPLACE FUNCTION edge_fn() RETURNS int AS \$\$ SELECT 1 \$\$ LANGUAGE sql;"
  if [ "$i" -ge 30 ] && [ "$i" -le 49 ]; then  # H8: 20 PRs each, 20/70 = 28% if counted
    put "db/c$i.sql" "-- CREATE OR REPLACE FUNCTION x_comment() is the old one"
    printf -- '--CREATE FUNCTION x_comment2()\nDROP FUNCTION z_drop;\n' >> "$R/db/c$i.sql"; g add "db/c$i.sql"
    put "src/w$i.ts" "$(printf 'const s = `\nCREATE OR REPLACE FUNCTION w_ts() RETURNS void\n`;')"   # a .ts file: never counted
    g rm -q "db/rm_$((i - 29)).sql"
    put "db/ed_$((i - 29)).sql" "SELECT 2;"    # removes the y_edited line from a kept file
  fi
  put "src/f$i.ts" "$i"
  at $(( 13 - (i % 13) )) commit -q -m "TK-$i: change (#$((1000 + i)))"
done

echo "--- H4 / H7 / H8"
out=$(hf -C "$R" --ref main --now "$NOW" --kinds 2>"$T/b.err"); rc=$?
[ "$rc" = 0 ] && ok || bad "H7 rc $rc: $(head -2 "$T/b.err")"
[ "$(foot pr_merges "$out")" = 70 ] && ok || bad "H7 pr_merges=$(foot pr_merges "$out"), want 70"
grep -q 'test/unit.test.ts' <<<"$out" && bad "H4 5 of 70 reported" || ok
row "function${TAB}mk_erase_company${TAB}25${TAB}70" "$out" && ok || bad "H7 no function row 25 of 70: $(rows_of "$out" | tr '\n' '|')"
for n in x_comment x_comment2 y_removed y_edited z_drop w_ts half_hot edge_fn; do
  grep -q "^function${TAB}$n${TAB}" <<<"$out" && bad "H8 $n was counted" || ok
done
[ "$(foot functions_total "$out")" = 3 ] && ok || bad "H8 functions_total=$(foot functions_total "$out"), want 3 (mk_erase_company, half_hot, edge_fn)"
fctl=$(hf -C "$R" --ref main --now "$NOW" --kinds --share-pct 19 2>/dev/null)
row "function${TAB}edge_fn${TAB}14${TAB}70" "$fctl" && ok || bad "H3 control: --share-pct 19 must report edge_fn 14 of 70: $(rows_of "$fctl" | tr '\n' '|')"
[ "$(rows_of "$out" | wc -l | tr -d ' ')" = 1 ] && ok || bad "H7 want exactly 1 row: $(rows_of "$out" | tr '\n' '|')"
# Without --kinds no function row (the BH-10004 path report is files only).
old=$(hf -C "$R" --ref main --now "$NOW" 2>/dev/null)
grep -q mk_erase_company <<<"$old" && bad "U the path format must not print a function" || ok

# ── repo C: 100 PRs (H3, H9, H11) ───────────────────────────────────────────
newrepo c
pr 30 init README.md
pr 15 "old PR, 15 days (#1)" src/edge.ts src/edge2.ts src/edge3.ts
for i in $(seq 1 99); do
  files=("src/f$i.ts")
  [ "$i" -le 20 ] && files+=(src/edge.ts)       # 20 of 100 with the merge PR below
  pr $(( 12 - (i % 12) )) "C-$i: change (#$((i + 1)))" "${files[@]}"
done
pr 3 "direct push with no PR" src/edge.ts src/edge2.ts src/edge3.ts src/edge4.ts
at 3 checkout -q -b side
for k in 1 2 3; do pr 3 "branch work $k" src/side.ts; done
at 3 checkout -q main
pr 3 "main work" src/main.ts
at 2 merge -q --no-ff -m "Merge branch 'main' of x into main" side   # a sync merge: other_commits
# The one merge PR: its branch touches src/multi.ts three times.
at 2 checkout -q -b pr-merge main~2
for k in 1 2 3; do pr 2 "pr branch $k" src/multi.ts src/edge3.ts; done
at 2 checkout -q main
at 1 merge -q --no-ff -m "Merge pull request #500 from o/pr-merge" pr-merge
# A PR landing on another branch never counts.
at 1 checkout -q -b release
pr 1 "release only (#900)" src/edge.ts src/edge2.ts
at 1 checkout -q main

echo "--- H3 / H9 / H11"
out=$(hf -C "$R" --ref main --now "$NOW" --kinds 2>"$T/c.err"); rc=$?
[ "$rc" = 0 ] && ok || bad "H3 rc $rc: $(head -2 "$T/c.err")"
[ "$(foot pr_merges "$out")" = 100 ] && ok || bad "H9 pr_merges=$(foot pr_merges "$out"), want 100 (99 squash + 1 merge PR)"
[ "$(foot other_commits "$out")" = 3 ] && ok || bad "H9 other_commits=$(foot other_commits "$out"), want 3 (direct push, main work, sync merge)"
grep -q "src/edge.ts${TAB}" <<<"$out" && bad "H3 20 of 100 reported" || ok
ctl=$(hf -C "$R" --ref main --now "$NOW" --kinds --days 16 2>/dev/null)
[ "$(foot pr_merges "$ctl")" = 101 ] && row "file${TAB}src/edge.ts${TAB}21${TAB}101" "$ctl" && ok \
  || bad "H9 control: --days 16 must count the 15-day PR: $(grep -E '^#|edge.ts' <<<"$ctl" | tr '\n' '|')"
sp=$(hf -C "$R" --ref main --now "$NOW" --kinds --share-pct 0 2>/dev/null; echo "rc=$?")
grep -q 'rc=2' <<<"$sp" && ok || bad "U --share-pct 0 not rc 2"
# A 3-day window holds fewer PRs, so 1 PR is more than 1%.
low=$(hf -C "$R" --ref main --now "$NOW" --kinds --share-pct 1 --days 3 2>/dev/null)
grep -qE "^file${TAB}src/multi.ts${TAB}1${TAB}[0-9]+\$" <<<"$low" && ok || bad "H11 src/multi.ts (3 branch commits, 1 merge PR) want 1: $(grep multi <<<"$low")"
grep -q 'src/side.ts' <<<"$low" && bad "H9 the sync merge's file counted" || ok
grep -qE "^file${TAB}src/edge3.ts${TAB}1${TAB}[0-9]+\$" <<<"$low" && ok || bad "H11 edge3 (3 branch commits, 1 PR) want 1: $(grep edge3 <<<"$low")"
grep -q 'src/edge4.ts' <<<"$low" && bad "H9 the direct push's file counted" || ok
grep -q 'src/main.ts' <<<"$low" && bad "H9 a non-PR first-parent commit's file counted" || ok

# ── repo D: 276 PRs (H5) ────────────────────────────────────────────────────
newrepo d
pr 30 init README.md
for i in $(seq 1 276); do
  if [ "$i" -le 22 ]; then pr $(( 13 - (i % 13) )) "BH-$i (#$i)" bin/blocked-resolver.sh "x/$i"
  else pr $(( 13 - (i % 13) )) "BH-$i (#$i)" "x/$i"; fi
done
echo "--- H5"
out=$(hf -C "$R" --ref main --now "$NOW" --kinds 2>/dev/null)
[ "$(foot pr_merges "$out")" = 276 ] && ok || bad "H5 pr_merges=$(foot pr_merges "$out")"
[ -z "$(rows_of "$out")" ] && ok || bad "H5 22 of 276 reported: $(rows_of "$out")"
row "file${TAB}bin/blocked-resolver.sh${TAB}22${TAB}276" "$(hf -C "$R" --ref main --now "$NOW" --kinds --share-pct 7 2>/dev/null)" && ok \
  || bad "H5 control: --share-pct 7 must report 22 of 276"

echo "--- H10"
out=$(hf -C "$R" --ref main --now $((NOW + 100 * DAY)) --kinds 2>/dev/null); rc=$?
[ "$rc" = 0 ] && ok || bad "H10 rc $rc"
[ "$(grep -vc '^#' <<<"$out")" = 1 ] && [ "$(foot pr_merges "$out")" = 0 ] && ok || bad "H10 output: $out"

echo "--- U"
hf -C "$R" --ref main --now "$NOW" --kinds --days x >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok || bad "U --days x rc $rc, want 2"
hf -C "$R" --ref main --now "$NOW" --kinds --exclude '' >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok || bad "U --exclude '' rc $rc, want 2 (none is the explicit empty list)"
git clone -q --depth 5 "file://$T/d" "$T/shallow" >/dev/null 2>&1
hf -C "$T/shallow" --ref origin/main --now "$NOW" --kinds >/dev/null 2>&1; rc=$?
[ "$rc" = 3 ] && ok || bad "U shallow rc $rc, want 3"
# A shallow clone whose history reaches past the window is measured, and
# counts the same as the full repo (the box checkouts are shallow).
git clone -q --no-local --shallow-since="$(date -u -d "@$((NOW - 20 * DAY))" +%Y-%m-%dT%H:%M:%SZ)" "file://$T/c" "$T/shallow-deep" >/dev/null 2>&1
[ "$(git -C "$T/shallow-deep" rev-parse --is-shallow-repository)" = true ] && ok || bad "U fixture: shallow-deep is not shallow"
deep=$(hf -C "$T/shallow-deep" --ref origin/main --now "$NOW" --kinds 2>"$T/deep.err"); rc=$?
[ "$rc" = 0 ] && ok || bad "U a shallow clone that covers the window rc $rc: $(head -1 "$T/deep.err")"
full=$(hf -C "$T/c" --ref main --now "$NOW" --kinds 2>/dev/null)
[ -n "$deep" ] && [ "$(sed 's/ref=[0-9a-f]* //' <<<"$deep")" = "$(sed 's/ref=[0-9a-f]* //' <<<"$full")" ] && ok \
  || bad "U the deep shallow clone counts differently: $(grep '^#' <<<"$deep") vs $(grep '^#' <<<"$full")"
old=$(hf -C "$R" --ref main --now "$NOW" --share-pct 7 2>/dev/null)
[ "$(head -1 <<<"$old")" = "path${TAB}prs${TAB}share_pct" ] && row "bin/blocked-resolver.sh${TAB}22${TAB}7" "$old" && ok \
  || bad "U the BH-10004 path format changed: $(head -3 <<<"$old")"

echo "hot-files.bh-9925: $PASS pass, $FAIL fail"
[ "$FAIL" = 0 ]
