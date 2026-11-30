#!/bin/bash
# tests/estate-limits.bh-10657-test.sh — BH-10657, workstream A of the shell
# estate repair plan: three mechanical parts that make growth visible.
#
#   1. The rules-pack builtin rp_estate_limits (bin/lib/rules-pack-checks.sh)
#      reads catalog/estate-limits.json and judges only the lines that the
#      committed range <merge-base>..HEAD adds and removes.
#      E1   a new STAMP() in bin/ fails, with metric id, file:line and fix text
#      E1n  helper-def near misses pass
#      E1f  flock-unchecked: the bare form fails, a checked form passes
#      E1m  awk-money: the bin/agent-call.sh form fails, near misses pass
#      E2   +1 -1 passes, +2 -1 fails; E2b a removal outside paths cancels
#           nothing; E2c a working-tree-only add is not judged
#      E3   report metrics never fail: new files, long functions, long files
#      E4   ESTATE-ALLOW on the commit that adds the match passes and prints
#           the use; E4b other id, no reason, other commit, indented: fail
#      E5   a malformed file, an unknown mode or count, a bad regex, a base
#           that is not a commit: rc 2 with the reason
#      E5c  the real bin/rules-pack.sh: red on rc 2 and on a finding, green
#           on a clean diff (the production entry point)
#      E6   two passing branches merge green on a tree already full of matches
#   2. bin/lib/ti-node-reach.sh: a node test in a CI-run package reaches the
#      .js file it imports, directly or through one index file.
#      E7a-E7h  through the real `bin/test-impact.sh --root <fixture> orphans`
#   3. bin/lib/pr-files-line.sh pfl_line, and the PR body line in bin/lib/rb/pr.sh.
#      E8   2 added, 1 deleted: the exact line; E8b PR_BODY_FOR carries it;
#      E8c  a rename is one add and one delete; E8d no merge-base: rc 1
# Fixture repos only, fixed commit dates, no network. Run from anywhere:
#   HARNESS_TEST_SANDBOX=1 bash tests/estate-limits.bh-10657-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
. "$DIR/tests/lib/rb-all.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null 2>&1 || { echo "estate-limits.bh-10657: jq missing — skipping"; exit 0; }

# shellcheck source=../bin/lib/rules-pack-checks.sh
. "$DIR/bin/lib/rules-pack-checks.sh" || { echo "FAIL: cannot source bin/lib/rules-pack-checks.sh"; exit 1; }
# shellcheck source=../bin/lib/pr-files-line.sh
. "$DIR/bin/lib/pr-files-line.sh" 2>/dev/null || bad "cannot source bin/lib/pr-files-line.sh"
command -v rp_estate_limits >/dev/null 2>&1 || bad "rp_estate_limits is not defined in bin/lib/rules-pack-checks.sh"
command -v pfl_line >/dev/null 2>&1 || bad "pfl_line is not defined in bin/lib/pr-files-line.sh"
[ -r "$DIR/bin/lib/ti-node-reach.sh" ] || bad "bin/lib/ti-node-reach.sh is missing"

export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export GIT_AUTHOR_DATE="@1700000000 +0000" GIT_COMMITTER_DATE="@1700000000 +0000"
export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null
LIMITS="$DIR/catalog/estate-limits.json"
FIX_HELPER=$(jq -r '.[] | select(.id == "helper-def") | .fix' "$LIMITS")
[ -n "$FIX_HELPER" ] && ok || bad "catalog/estate-limits.json has no helper-def fix text"

# repo <tag> [base-setup-fn] — a scratch repo with the real limits file and a
# base commit, on branch br. Sets R and BASE.
repo() {
  R="$T/$1"; scratch_rm "$R"; mkdir -p "$R/catalog" "$R/bin"
  cp "$LIMITS" "$R/catalog/estate-limits.json"
  printf '#!/bin/bash\necho keep\n' > "$R/bin/keep.sh"
  [ -n "${2:-}" ] && ( cd "$R" && "$2" )
  git init -q -b main "$R"; git -C "$R" add -A; git -C "$R" commit -qm base
  BASE=$(git -C "$R" rev-parse HEAD)
  git -C "$R" checkout -qb br
}
commit() { git -C "$R" add -A; git -C "$R" commit -qm "$1"; }
lim() { OUT=$(rp_estate_limits "$R" "$BASE" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err"); }
say_case() { printf '%s rc=%s out=[%s] err=[%s]' "$1" "$RC" "$OUT" "$ERR"; }

# ── E1 a new STAMP() in a new bin/ file ─────────────────────────────────────
repo e1; printf '#!/bin/bash\nSTAMP() { date; }\n' > "$R/bin/tool.sh"; commit "add tool"
lim
[ "$RC" = 1 ] && ok || bad "$(say_case E1)"
grep -qF 'bin/tool.sh:2: estate-limits: helper-def: STAMP() { date; }' <<<"$OUT" && ok || bad "E1 the finding names file:line and the metric: $(say_case E1)"
grep -qF "estate-limits: helper-def: +1 (added 1, removed 0). Fix: $FIX_HELPER" <<<"$OUT" && ok || bad "E1 the summary carries the fix text: $(say_case E1)"

# ── E1n helper-def near misses ──────────────────────────────────────────────
repo e1n
printf '%s\n' '#!/bin/bash' 'die2() { :; }' '_log() { :; }' 'dialog() { :; }' '# log() is in lib' \
  'STAMP=$(date)' 'log "x"' 'say_hi() { :; }' 'my_log() { :; }' > "$R/bin/near.sh"
commit near
lim
[ "$RC" = 0 ] && [ -z "$OUT" ] && ok || bad "E1n near misses must pass: $(say_case E1n)"
# The forms that ARE definitions, one file each so each is proven alone.
for form in '  log() {' 'function say {' 'function die() {' 'die () {'; do
  repo e1p; printf '#!/bin/bash\n%s\n' "$form" > "$R/bin/def.sh"; commit def
  lim
  [ "$RC" = 1 ] && grep -qF 'helper-def' <<<"$OUT" && ok || bad "E1p [$form] must fail: $(say_case E1p)"
done

# ── E1f flock-unchecked ─────────────────────────────────────────────────────
for form in '( flock 9 2>/dev/null' '  ( flock -n 7 2>/dev/null' '( flock -w 5 7 2>/dev/null'; do
  repo e1f; printf '#!/bin/bash\n%s\n' "$form" > "$R/bin/lk.sh"; commit lk
  lim
  [ "$RC" = 1 ] && grep -qF 'bin/lk.sh:2: estate-limits: flock-unchecked:' <<<"$OUT" && ok || bad "E1f [$form] must fail: $(say_case E1f)"
done
repo e1fn
printf '%s\n' '#!/bin/bash' '( flock -n 6 2>/dev/null || exit 0' '( flock -n 7 ) 7>"$f" 2>/dev/null || return 1' 'flock 9 2>/dev/null' > "$R/bin/lk.sh"
commit lk
lim
[ "$RC" = 0 ] && ok || bad "E1f checked forms must pass: $(say_case E1fn)"

# ── E1m awk-money ───────────────────────────────────────────────────────────
repo e1m
# shellcheck disable=SC2016  # the awk text is the fixture, not an expansion
printf '%s\n' '#!/bin/bash' "    awk -v c=\"\$cap\" -v f=\"\$fl\" 'BEGIN{b=c/1e6*15 + (c*0.15)/1e6*75; if (b<f) b=f; printf \"%.2f\", b}'" > "$R/bin/m.sh"
commit m
lim
[ "$RC" = 1 ] && grep -qF 'bin/m.sh:2: estate-limits: awk-money:' <<<"$OUT" && ok || bad "E1m the agent-call form must fail: $(say_case E1m)"
repo e1m2; printf '%s\n' '#!/bin/bash' "awk 'BEGIN{print n/1000000*3}'" > "$R/bin/m.sh"; commit m
lim
[ "$RC" = 1 ] && ok || bad "E1m the 1000000 form must fail: $(say_case E1m2)"
repo e1mn; printf '%s\n' '#!/bin/bash' "awk '{print \$1/1e6}'" 'x=$((n/1000000*3))' > "$R/bin/m.sh"; commit m
lim
[ "$RC" = 0 ] && ok || bad "E1m near misses must pass: $(say_case E1mn)"

# ── E2 the net count ────────────────────────────────────────────────────────
base_log_a() { printf '#!/bin/bash\nlog() { echo "$*"; }\n' > bin/a.sh; }
repo e2 base_log_a
git -C "$R" rm -q bin/a.sh; printf '#!/bin/bash\nlog() { echo "$*"; }\n' > "$R/bin/b.sh"; commit move
lim
[ "$RC" = 0 ] && ok || bad "E2 +1 -1 must pass: $(say_case E2)"
repo e2x base_log_a
git -C "$R" rm -q bin/a.sh
printf '#!/bin/bash\nlog() { :; }\n' > "$R/bin/b.sh"; printf '#!/bin/bash\nlog() { :; }\n' > "$R/bin/c.sh"; commit two
lim
[ "$RC" = 1 ] && grep -qF 'helper-def: +1 (added 2, removed 1)' <<<"$OUT" && ok || bad "E2 +2 -1 must fail: $(say_case E2x)"
base_log_docs() { mkdir -p docs; printf '#!/bin/bash\nlog() { :; }\n' > docs/x.sh; }
repo e2b base_log_docs
git -C "$R" rm -q docs/x.sh; printf '#!/bin/bash\nlog() { :; }\n' > "$R/bin/b.sh"; commit move
lim
[ "$RC" = 1 ] && ok || bad "E2b a removal outside paths must not cancel: $(say_case E2b)"
repo e2c; printf '#!/bin/bash\necho c\n' > "$R/bin/c.sh"; commit c
printf '#!/bin/bash\nlog() { :; }\n' > "$R/bin/c.sh"; git -C "$R" add -A
lim
[ "$RC" = 0 ] && ok || bad "E2c a working-tree-only add must not be judged: $(say_case E2c)"

# ── E3 report metrics ───────────────────────────────────────────────────────
repo e3; printf '#!/bin/bash\necho plain\n' > "$R/bin/plain.sh"; commit plain
lim
[ "$RC" = 0 ] && grep -qxF 'estate-limits: report: new-bin-shell +1' <<<"$ERR" \
  && grep -qxF 'estate-limits: report: new-test-shell +0' <<<"$ERR" && ok || bad "E3 report: $(say_case E3)"
repo e3b
mkdir -p "$R/tests"
{ echo '#!/bin/bash'; echo 'f200() {'; for i in $(seq 1 198); do echo "  echo $i"; done; echo '}'
  echo 'g199() {'; for i in $(seq 1 197); do echo "  echo $i"; done; echo '}'
  echo 'one() { :; }'; } > "$R/bin/big.sh"
{ echo '#!/bin/bash'; for i in $(seq 1 999); do echo "echo $i"; done; } > "$R/tests/huge-test.sh"
{ echo '#!/bin/bash'; for i in $(seq 1 998); do echo "echo $i"; done; } > "$R/tests/short-test.sh"
commit big
lim
[ "$RC" = 0 ] && ok || bad "E3b reports never fail: $(say_case E3b)"
grep -qxF 'estate-limits: report: long-function +1' <<<"$ERR" && grep -qF 'bin/big.sh:2: f200 200 lines' <<<"$ERR" \
  && ! grep -qF 'g199' <<<"$ERR" && ! grep -qF ': one ' <<<"$ERR" && ok || bad "E3b long functions: $(say_case E3b)"
grep -qxF 'estate-limits: report: long-file +1' <<<"$ERR" && grep -qF 'tests/huge-test.sh:1: huge-test.sh 1000 lines' <<<"$ERR" \
  && ! grep -qF 'short-test.sh' <<<"$ERR" && ok || bad "E3b long files: $(say_case E3b)"
grep -qxF 'estate-limits: report: new-test-shell +2' <<<"$ERR" && ok || bad "E3b new test files: $(say_case E3b)"

# ── E4 ESTATE-ALLOW ─────────────────────────────────────────────────────────
repo e4; printf '#!/bin/bash\nSTAMP() { date; }\n' > "$R/bin/tool.sh"
commit "$(printf 'add tool\n\nESTATE-ALLOW: helper-def shared lib not reachable here')"
SHA12=$(git -C "$R" rev-parse HEAD | cut -c1-12)
lim
[ "$RC" = 0 ] && grep -qxF "estate-limits: allow: helper-def $SHA12: shared lib not reachable here" <<<"$ERR" \
  && ok || bad "E4 the allow passes and prints its use: $(say_case E4)"
for msg in 'ESTATE-ALLOW: awk-money x' 'ESTATE-ALLOW: helper-def' 'ESTATE-ALLOW: helper-def   ' \
           '  ESTATE-ALLOW: helper-def indented' 'see ESTATE-ALLOW: helper-def mid-line'; do
  repo e4b; printf '#!/bin/bash\nSTAMP() { date; }\n' > "$R/bin/tool.sh"
  commit "$(printf 'add tool\n\n%s' "$msg")"
  lim
  [ "$RC" = 1 ] && ok || bad "E4b [$msg] must not allow: $(say_case E4b)"
done
repo e4c; printf '#!/bin/bash\nSTAMP() { date; }\n' > "$R/bin/tool.sh"; commit "add tool"
printf '#!/bin/bash\necho other\n' > "$R/bin/other.sh"
commit "$(printf 'other\n\nESTATE-ALLOW: helper-def wrong commit')"
SHA12=$(git -C "$R" rev-parse HEAD | cut -c1-12)
lim
[ "$RC" = 1 ] && grep -qxF "estate-limits: allow unused: helper-def $SHA12" <<<"$ERR" \
  && ok || bad "E4b an allow on a commit that adds no match allows nothing: $(say_case E4c)"

# ── E5 exit 2 ───────────────────────────────────────────────────────────────
repo e5; printf '[{' > "$R/catalog/estate-limits.json"; commit broken
lim
[ "$RC" = 2 ] && grep -qF 'estate-limits: catalog/estate-limits.json:' <<<"$OUT" && grep -qi 'parse error' <<<"$OUT" \
  && ok || bad "E5 invalid JSON: $(say_case E5)"
e5_file() { # e5_file <tag> <json> <expected text>
  repo "$1"; printf '%s\n' "$2" > "$R/catalog/estate-limits.json"; commit bad
  lim
  [ "$RC" = 2 ] && grep -qF "$3" <<<"$OUT" && ok || bad "E5 [$1] want rc 2 and [$3]: $(say_case "$1")"
}
e5_file e5m '[{"id":"x","mode":"warn","pattern":"a","paths":["bin/**/*.sh"],"fix":"f"}]' 'warn'
e5_file e5c '[{"id":"x","mode":"report","count":"lines-ish","pattern":"a","paths":["bin/**/*.sh"]}]' 'lines-ish'
e5_file e5o '{"id":"x"}' 'not a JSON array'
e5_file e5d '[{"id":"x","mode":"block","pattern":"a","paths":["bin/**/*.sh"],"fix":"f"},{"id":"x","mode":"block","pattern":"b","paths":["bin/**/*.sh"],"fix":"f"}]' 'duplicate id'
e5_file e5f '[{"id":"x","mode":"block","pattern":"a","paths":["bin/**/*.sh"]}]' 'fix'
e5_file e5p '[{"id":"x","mode":"block","pattern":"a","paths":[],"fix":"f"}]' 'paths'
e5_file e5r '[{"id":"x","mode":"block","pattern":"a(","paths":["bin/**/*.sh"],"fix":"f"}]' 'not a valid extended regex'
e5_file e5l '[{"id":"x","mode":"report","count":"long-files","paths":["bin/**/*.sh"]}]' 'min_lines'
repo e5b; printf '#!/bin/bash\necho b\n' > "$R/bin/b.sh"; commit b
OUT=$(rp_estate_limits "$R" deadbeef 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
[ "$RC" = 2 ] && grep -qF 'deadbeef' <<<"$OUT" && ok || bad "E5 a base that is not a commit: $(say_case E5b)"
git -C "$R" checkout -q --orphan lone; git -C "$R" commit -qm lone
LONE=$(git -C "$R" rev-parse HEAD); git -C "$R" checkout -q br
OUT=$(rp_estate_limits "$R" "$LONE" 2>"$T/err"); RC=$?; ERR=$(cat "$T/err")
[ "$RC" = 2 ] && grep -qF 'merge-base' <<<"$OUT" && ok || bad "E5 no merge-base: $(say_case E5mb)"
repo e5n; rm "$R/catalog/estate-limits.json"; commit nofile
lim
[ "$RC" = 0 ] && ok || bad "E5 a tree with no limits file is clean: $(say_case E5n)"

# ── E5c the real rules pack ─────────────────────────────────────────────────
N=$(grep -c $'^estate-limits\tdelta\tbuiltin\trp_estate_limits\tjq\t' "$DIR/catalog/rules-pack.tsv")
[ "$N" = 1 ] && ok || bad "E5c catalog/rules-pack.tsv must carry one estate-limits delta builtin row (got $N)"
mkdir -p "$T/nolg"
pack() { env HARNESS="$T/nolg" bash "$DIR/bin/rules-pack.sh" --tree "$R" --base "$BASE" --runner local \
    --out "$T/$1" --only estate-limits >"$T/pack.out" 2>"$T/pack.err"; RC=$?; }
pack_state() { jq -r '.state' "$T/$1/summary.json" 2>/dev/null; }
repo e5c1; printf '[{' > "$R/catalog/estate-limits.json"; commit broken
pack o5c1
[ "$RC" = 1 ] && [ "$(pack_state o5c1)" = red ] && grep -qF 'estate-limits: estate-limits: catalog/estate-limits.json:' "$T/pack.out" \
  && ok || bad "E5c a broken limits file is red in the pack: rc $RC state $(pack_state o5c1) out [$(cat "$T/pack.out")] err [$(tail -3 "$T/pack.err")]"
repo e5c2; printf '#!/bin/bash\nSTAMP() { date; }\n' > "$R/bin/tool.sh"; commit tool
pack o5c2
[ "$RC" = 1 ] && grep -qF 'estate-limits: bin/tool.sh:2: estate-limits: helper-def: STAMP() { date; }' "$T/pack.out" \
  && ok || bad "E5c a helper-def is red in the pack: rc $RC out [$(cat "$T/pack.out")] err [$(tail -3 "$T/pack.err")]"
repo e5c3; printf '#!/bin/bash\necho fine\n' > "$R/bin/fine.sh"; commit fine
pack o5c3
[ "$RC" = 0 ] && [ ! -s "$T/pack.out" ] && [ "$(pack_state o5c3)" = clean ] \
  && ok || bad "E5c a clean diff is green in the pack: rc $RC out [$(cat "$T/pack.out")] err [$(tail -3 "$T/pack.err")]"

# ── E6 two passing branches merge green ─────────────────────────────────────
# The base already holds every block pattern: a tree total would be over any
# ceiling, and the check must still pass a diff that adds none.
base_full() {
  printf '%s\n' '#!/bin/bash' 'STAMP() { date; }' 'log() { :; }' '( flock 9 2>/dev/null' \
    "awk 'BEGIN{print n/1000000*3}'" > bin/old.sh
}
repo e6 base_full
git -C "$R" checkout -qb a "$BASE"; printf '#!/bin/bash\necho a\n' > "$R/bin/a.sh"; commit a
lim; [ "$RC" = 0 ] && ok || bad "E6 branch a alone: $(say_case E6a)"
git -C "$R" checkout -qb b "$BASE"; printf '#!/bin/bash\necho b\n' > "$R/bin/b.sh"; commit b
lim; [ "$RC" = 0 ] && ok || bad "E6 branch b alone: $(say_case E6b)"
git -C "$R" checkout -q a; git -C "$R" merge -q --no-ff -m merge b
lim; [ "$RC" = 0 ] && ok || bad "E6 the merge of a and b: $(say_case E6m)"

# ── E7 a node test counts for the orphan check ──────────────────────────────
# node_fixture <tag> — a repo root with one CI-run package (console-ui) and a
# bin/lonely.sh no suite names. Sets F.
node_fixture() {
  F="$T/n-$1"; scratch_rm "$F"
  mkdir -p "$F/bin" "$F/tests" "$F/console-ui/src/sub" "$F/console-ui/test" "$F/worker" "$F/.github/workflows"
  printf '#!/bin/bash\necho lonely\n' > "$F/bin/lonely.sh"
  printf '#!/bin/bash\necho suite\n' > "$F/tests/a-test.sh"
  printf 'export const x = 1;\n' > "$F/console-ui/src/x.js"
  printf 'export const y = 1;\n' > "$F/worker/y.js"
  printf '{"name":"fixture","scripts":{"test":"node --test test/*.test.js"}}\n' > "$F/console-ui/package.json"
  printf '%s\n' 'jobs:' '  spa:' '    steps:' '      - name: console-ui unit tests' \
    '        working-directory: console-ui' '        run: npm test' > "$F/.github/workflows/harness-ci.yml"
}
orphans() { ORPH=$(HARNESS_TEST_SANDBOX=1 bash "$DIR/bin/test-impact.sh" --root "$F" orphans 2>"$T/orph.err"); ORC=$?; }
listed()  { grep -qxF "$1" <<<"$ORPH"; }
o_case() { printf '%s rc=%s orphans=[%s] err=[%s]' "$1" "$ORC" "$(tr '\n' ' ' <<<"$ORPH")" "$(head -3 "$T/orph.err")"; }

node_fixture e7a; printf "import { x } from '../src/x.js';\n" > "$F/console-ui/test/x.test.js"
orphans
[ "$ORC" = 0 ] && ! listed console-ui/src/x.js && listed bin/lonely.sh && ok || bad "E7a a direct import reaches x.js: $(o_case E7a)"
node_fixture e7a2; printf "const m = await import('../src/x.js');\n" > "$F/console-ui/test/x.test.js"
orphans
! listed console-ui/src/x.js && ok || bad "E7a a dynamic import reaches x.js: $(o_case E7a2)"
node_fixture e7b; printf "import assert from 'node:assert';\n" > "$F/console-ui/test/x.test.js"
orphans
listed console-ui/src/x.js && listed bin/lonely.sh && ok || bad "E7b no import: x.js is an orphan: $(o_case E7b)"
node_fixture e7c
printf "import { x } from '../src/index.js';\n" > "$F/console-ui/test/x.test.js"
printf "export { x } from './x.js';\n" > "$F/console-ui/src/index.js"
orphans
! listed console-ui/src/x.js && ! listed console-ui/src/index.js && ok || bad "E7c one hop through index.js: $(o_case E7c)"
node_fixture e7d
printf "import { x } from '../src/index.js';\n" > "$F/console-ui/test/x.test.js"
printf "export * from './sub/index.js';\n" > "$F/console-ui/src/index.js"
printf "export * from '../x.js';\n" > "$F/console-ui/src/sub/index.js"
orphans
listed console-ui/src/x.js && ! listed console-ui/src/sub/index.js && ok || bad "E7d two hops do not reach x.js: $(o_case E7d)"
node_fixture e7e; printf "import { x } from '../src/x.js';\n" > "$F/console-ui/test/x.test.js"
printf '%s\n' 'jobs:' '  spa:' '    steps:' '      - run: npm test' > "$F/.github/workflows/harness-ci.yml"
orphans
listed console-ui/src/x.js && ok || bad "E7e a package CI does not run reaches nothing: $(o_case E7e)"
node_fixture e7g; printf "import { x } from '../src/x.js';\n" > "$F/console-ui/test/x.bh-9-test.js"
orphans
listed console-ui/src/x.js && ok || bad "E7g a test the glob does not match reaches nothing: $(o_case E7g)"
node_fixture e7h; printf "import { y } from '../../worker/y.js';\n" > "$F/console-ui/test/x.test.js"
orphans
listed worker/y.js && ok || bad "E7h a target outside the package is not reached: $(o_case E7h)"
node_fixture e7i; printf "import { x } from '../src/x.js';\n" > "$F/console-ui/test/x.test.js"
printf '{"name":"fixture","scripts":{"test":"vitest run"}}\n' > "$F/console-ui/package.json"
orphans
listed console-ui/src/x.js && ok || bad "E7i a test command that is not node --test reaches nothing: $(o_case E7i)"

# ── E8 the files line ───────────────────────────────────────────────────────
base_old() { printf '#!/bin/bash\necho old\n' > bin/old.sh; }
repo e8 base_old
git -C "$R" rm -q bin/old.sh; mkdir -p "$R/tests"
printf '#!/bin/bash\necho new\n' > "$R/bin/new.sh"; printf '#!/bin/bash\necho t\n' > "$R/tests/new-test.sh"; commit e8
LINE=$(cd "$R" && pfl_line "$BASE"); LRC=$?
case "$LINE" in "Files: +2 added, -1 deleted"*) ok ;; *) bad "E8 the line starts with the counts: rc $LRC [$LINE]" ;; esac
[ "$LINE" = 'Files: +2 added, -1 deleted (bin shell +1/-1, suites +1/-0)' ] && ok || bad "E8 the exact line: rc $LRC [$LINE]"
repo e8c; git -C "$R" mv bin/keep.sh bin/moved.sh; mkdir -p "$R/docs"; printf 'n\n' > "$R/docs/n.md"; commit mv
LINE=$(cd "$R" && pfl_line main)
[ "$LINE" = 'Files: +2 added, -1 deleted (bin shell +1/-1, suites +0/-0)' ] && ok || bad "E8c a rename is one add and one delete: [$LINE]"
git -C "$R" checkout -q --orphan lone; git -C "$R" commit -qm lone
LINE=$(cd "$R" && pfl_line main); LRC=$?
[ "$LRC" = 1 ] && [ -z "$LINE" ] && ok || bad "E8d no merge-base: rc $LRC [$LINE]"

# E8b the production block in bin/lib/rb/pr.sh and PR_BODY_FOR.
RB_ALL=$(rb_all "$DIR" "$T/run-build.all.sh")
awk '/^# >>> files line/{f=1;next} /^# <<< files line/{exit} f' "$RB_ALL" > "$T/files-line.sh"
awk '/^PR_BODY_FOR\(\) \{/{f=1} f{print} f&&/^\}$/{exit}' "$RB_ALL" > "$T/body-fn.sh"
[ -s "$T/files-line.sh" ] && ok || bad "E8b no '# >>> files line' block in bin/lib/rb/pr.sh"
[ -s "$T/body-fn.sh" ] && ok || bad "E8b could not lift PR_BODY_FOR"
repo e8b base_old; git -C "$R" rm -q bin/old.sh; printf '#!/bin/bash\necho new\n' > "$R/bin/new.sh"; commit e8b
FS=$(cd "$R" && unset FILES_SECTION && HARNESS="$DIR" BASE=main bash -c '. "$1"; printf "%s" "${FILES_SECTION-UNSET}"' _ "$T/files-line.sh")
[ "$FS" = $'\nFiles: +1 added, -1 deleted (bin shell +1/-1, suites +0/-0)' ] && ok || bad "E8b the pr.sh block sets FILES_SECTION: [$FS]"
mkdir -p "$T/nolib"
FS=$(cd "$R" && HARNESS="$T/nolib" BASE=main bash -c '. "$1"; printf "%s" "${FILES_SECTION-UNSET}"' _ "$T/files-line.sh")
[ -z "$FS" ] && ok || bad "E8b no lib leaves FILES_SECTION empty: [$FS]"
body() { # body [FILES_SECTION value] — PR_BODY_FOR with fixture inputs, under set -u
  ( set -u
    HOTFIX_PREFIX="" KEY=BH-1 PR_SUBJECT=subj CLOSES_LINE="Closes #1" STACK_SECTION="" WHAT_LIST=w WHY_EXCERPT=y
    VERIFY_LINE=v SPEC_LINE=s ASSUMPTIONS_SECTION="" BUILD="$T/build" PLAN_MODEL=p EXECUTE_MODEL=e REVIEW_MODEL=r
    MERGE_NOTE=m MIG_SECTION="" COST_LINE="" CTX_SIG=c CTX_COMMIT=c CTX_SYNC=y CTX_FRESH=y
    [ "$#" -gt 0 ] && FILES_SECTION="$1"
    . "$T/body-fn.sh"; cd "$R" && PR_BODY_FOR evidence )
}
B1=$(body $'\nFiles: +1 added, -1 deleted (bin shell +1/-1, suites +0/-0)'); B1RC=$?
[ "$B1RC" = 0 ] && [ "$(grep -c '^Files: +1 added, -1 deleted' <<<"$B1")" = 1 ] && ok || bad "E8b the body carries the line once: rc $B1RC [$B1]"
B0=$(body); B0RC=$?
[ "$B0RC" = 0 ] && ! grep -q '^Files:' <<<"$B0" && [ -n "$B0" ] && ok || bad "E8b no FILES_SECTION, no line: rc $B0RC [$B0]"

echo "estate-limits.bh-10657: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
