#!/bin/bash
# bin/test-proof.sh — BH-11926: prove that the tests of a change go from red to
# green, and scan the change for weakened tests and tests with no assertion.
#
#   bin/test-proof.sh --base <sha40> --head <sha40> [--try N] [--file-timeout S] [--repo DIR]
#
# WHO RUNS IT. The merge conductor queues it on the `checks` queue (BH-8961), so
# it runs in the test container of a pool box, never on the hub:
#   git worktree add -q --detach /tmp/tp <base> && bash /tmp/tp/bin/test-proof.sh --base <base> --head <head> ...
# The script, its exempt list and its rules come from the BASE tree, so a change
# cannot edit its own judge. A base with no such script answers rc 127, which
# the merge record reads as could-not-run. --try only makes the command new:
# `checks` dedupes on the command text.
#
# WHAT IT DOES
#   1. lists the changed files (git diff -M base head) and scans the diff
#      (bin/lib/test-weakened.sh)
#   2. every path a test, a document, or exempt (bin/size-scope.sh and
#      catalog/test-proof-exempt.txt): the proof is `n/a`, no test runs
#   3. makes one work tree per side, puts the changed tests and their support
#      files on the base tree, and runs each changed test on both sides: `bash`
#      for *-test.sh, `node --test` for *.test.js|mjs|cjs. A package with
#      dependencies gets one `npm ci --ignore-scripts`, used by both sides.
#   4. says for each test why its base run is, or is not, a red (table below)
#
# THE BASE RUN, first match wins:
#   exit 124 or 137, or no runner            could-not-run
#   exit 0                                   passes-on-base
#   a syntax error                           syntax-error   not a red
#   a missing file that the change adds      missing-file   not a red
#   the test names only product files that
#   the change adds                          missing-file   not a red
#   a FAIL line, or a node AssertionError    red
#   anything else                            no-assertion   not a red
# THE CHANGE
#   fail           a new test has no assertion; a changed test is red on the
#                  head; product files changed and no test did; no changed test
#                  is red on the base
#   could-not-run  a run that did not finish could still change the answer
#   proven         else
#
# OUTPUT. The last line is `MERGE_PROOF {json}` with the keys below. The output
# of the tests goes to files, so a test cannot print that line.
# Exit: 0 proven or n/a, 1 fail, 3 could-not-run, 2 usage (no MERGE_PROOF line).
set -uo pipefail
MERGE_PROOF_KEYS="base commit_reason files head noassert proof weakened why"
ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# shellcheck source=bin/lib/test-weakened.sh
. "$ROOT/bin/lib/test-weakened.sh" || { echo "test-proof: no $ROOT/bin/lib/test-weakened.sh" >&2; exit 2; }

BASE=""; HEAD=""; TRY=1; REPO=.
# The conductor sends the settings row merge_record.proof_file_timeout_s; 600 is its fallback.
FILE_TIMEOUT=600
MAX_LIST=40   # entries of one list in the line: `checks` keeps only a tail of the log
usage() { echo "test-proof: $1" >&2; echo "usage: test-proof.sh --base <sha40> --head <sha40> [--try N] [--file-timeout S] [--repo DIR]" >&2; exit 2; }
while [ $# -gt 0 ]; do
  [ $# -ge 2 ] || usage "no value for $1"
  case "$1" in
    --base) BASE="$2" ;; --head) HEAD="$2" ;; --try) TRY="$2" ;;
    --file-timeout) FILE_TIMEOUT="$2" ;; --repo) REPO="$2" ;;
    *) usage "unknown argument $1" ;;
  esac
  shift 2
done
[[ "$BASE" =~ ^[0-9a-f]{40}$ ]] || usage "--base is not a full sha"
[[ "$HEAD" =~ ^[0-9a-f]{40}$ ]] || usage "--head is not a full sha"
[[ "$TRY" =~ ^[0-9]+$ && "$FILE_TIMEOUT" =~ ^[1-9][0-9]*$ ]] || usage "--try and --file-timeout take a number"
REPO=$(cd "$REPO" 2>/dev/null && pwd) || usage "--repo is no directory"

W=$(mktemp -d "${TMPDIR:-/tmp}/test-proof.XXXXXX") || exit 2
cleanup() {
  git -C "$REPO" worktree remove --force "$W/base" >/dev/null 2>&1
  git -C "$REPO" worktree remove --force "$W/head" >/dev/null 2>&1
  rm -rf "${W:?}"
}
trap cleanup EXIT
: > "$W/files"; : > "$W/weakened"; : > "$W/noassert"; REASON=false

# say_proof <proof> <why> — the MERGE_PROOF line, then exit.
say_proof() {
  local line rc
  line=$(jq -ncS --arg h "$HEAD" --arg b "$BASE" --arg p "$1" --arg w "$2" --argjson r "$REASON" --argjson m "$MAX_LIST" \
    --rawfile f "$W/files" --rawfile k "$W/weakened" --rawfile n "$W/noassert" '
    def lines: split("\n") | map(select(. != ""));
    def cap: if length > $m then .[0:$m] + ["+\(length - $m) more"] else . end;
    {head:$h, base:$b, proof:$p, why:($w[0:600]), commit_reason:$r,
     files:($f | lines | .[0:$m] | map(split("\t") | {path:.[0], base:.[1], head:.[2]})),
     weakened:($k | lines | map(split("\t") | .[0] + " " + .[1]) | cap), noassert:($n | lines | cap)}')
  [ "$(jq -r 'keys | join(" ")' <<<"$line" 2>/dev/null)" = "$MERGE_PROOF_KEYS" ] || { echo "test-proof: the result line could not be built" >&2; exit 3; }
  case "$1" in proven|n/a) rc=0 ;; fail) rc=1 ;; *) rc=3 ;; esac
  printf 'MERGE_PROOF %s\n' "$line"
  exit "$rc"
}

# exempt_product <paths-file> — the paths that are a behavior change.
exempt_product() {
  local p g gs=()
  mapfile -t gs < <(grep -vE '^[[:space:]]*(#|$)' "$ROOT/catalog/test-proof-exempt.txt" 2>/dev/null)
  while IFS= read -r p; do
    tw_is_test "$p" && continue
    for g in "${gs[@]}"; do
      # shellcheck disable=SC2053 # $g is a glob on purpose
      [[ "$p" == $g ]] && continue 2
    done
    printf '%s\n' "$p"
  done < <("$ROOT/bin/size-scope.sh" --filter < "$1")
}

# runner_of <path> <tree> — prints `bash` or `node`, or nothing.
runner_of() {
  local d="$2/$1"
  case "$1" in
    *-test.sh) echo bash ;;
    *.test.js|*.test.mjs|*.test.cjs)
      command -v node >/dev/null 2>&1 || return 0
      while [ "$d" != "$2" ] && [ ! -f "$d/package.json" ]; do d=${d%/*}; done
      # A package with its own test runner is not one that `node --test` can run.
      jq -e '(.scripts.test // "") | test("vitest|jest|playwright")' "$d/package.json" >/dev/null 2>&1 || echo node ;;
  esac
  return 0
}

pkg_dir() { # <path> <tree> — the nearest directory with a package.json, relative; `.` = the root
  local d; d=$(dirname "$1")
  while [ "$d" != . ] && [ ! -f "$2/$d/package.json" ]; do d=$(dirname "$d"); done
  printf '%s' "$d"
}

# install_deps <pkg-dir> — one npm ci for a package with dependencies, in the
# head tree, linked into the base tree. rc 1 = it failed.
install_deps() {
  local d="$1" h="$W/head/$1" mark
  mark="$W/npm.$(printf '%s' "$d" | tr '/' '_')"
  [ -e "$mark.ok" ] && return 0
  [ -e "$mark.bad" ] && return 1
  jq -e '((.dependencies // {}) + (.devDependencies // {})) | length > 0' "$h/package.json" >/dev/null 2>&1 || { : > "$mark.ok"; return 0; }
  if [ ! -e "$h/node_modules" ]; then
    (cd "$h" && timeout -k 10 "$FILE_TIMEOUT" npm ci --ignore-scripts --no-audit --no-fund) > "$mark.log" 2>&1 \
      || { : > "$mark.bad"; echo "test-proof: npm ci failed in $d: $(tail -n 1 "$mark.log")"; return 1; }
  fi
  [ -e "$W/base/$d/node_modules" ] || { mkdir -p "$W/base/$d" && ln -s "$h/node_modules" "$W/base/$d/node_modules"; }
  : > "$mark.ok"
}

# run_one <side> <path> <runner> <out> — prints the exit code of the test.
run_one() {
  local t="$W/$1" d rc=0
  if [ "$3" = bash ]; then
    (cd "$t" && HARNESS_TEST_SANDBOX=1 timeout -k 10 "$FILE_TIMEOUT" bash "$2") > "$4" 2>&1 < /dev/null || rc=$?
  else
    d=$(pkg_dir "$2" "$t")
    (cd "$t/$d" && env -u NODE_TEST_CONTEXT timeout -k 10 "$FILE_TIMEOUT" node --test "$t/$2") > "$4" 2>&1 < /dev/null || rc=$?
  fi
  echo "$rc"
}

# names_only_added <path> — rc 0 when the code of the test names a product file
# that the change adds, and no product file that the base has.
names_only_added() {
  sed -E 's@^[[:space:]]*(#|//|\*).*@@' "$W/head/$1" 2>/dev/null \
    | grep -oE '[A-Za-z0-9_.-]*/[A-Za-z0-9_./-]+' | sed -E 's@^(\.{0,2}/)+@@; s@(^|/)\.\./@\1@g' | sort -u > "$W/tokens"
  awk 'NR == FNR { if ($0 != "") tok[++n] = $0; next }
    { for (i = 1; i <= n; i++) { t = tok[i]; l = length($0) - length(t)
        if ($0 == t || (l > 0 && substr($0, l) == "/" t)) { if (FILENAME ~ /added$/) a = 1; else b = 1 } } }
    END { exit !(a && !b) }' "$W/tokens" "$W/product.added" "$W/product.base"
}

# base_word <path> <rc> <out> — the word of the table in the header.
base_word() {
  local path="$1" rc="$2" out="$3" a miss
  case "$rc" in 124|137) echo could-not-run; return ;; 0) echo passes-on-base; return ;; esac
  if grep -qE 'syntax error near|unexpected EOF|syntax error: unexpected|SyntaxError' "$out" && ! grep -qE '^[[:space:]]*FAIL|FAIL:|ERR_ASSERTION' "$out"; then
    echo syntax-error; return
  fi
  miss=$(grep -E 'No such file or directory|Cannot find (module|package)|ERR_MODULE_NOT_FOUND|command not found' "$out")
  if [ -n "$miss" ]; then
    while IFS= read -r a; do
      [ -n "$a" ] && [[ "$miss" == *"$a"* ]] && { echo missing-file; return; }
    done < "$W/added"
  fi
  names_only_added "$path" && { echo missing-file; return; }
  # A node run prints `not ok` for a test that never started, so node needs the AssertionError.
  [[ "$path" == *.sh ]] && grep -qE '^[[:space:]]*(FAIL|not ok)|FAIL:|FAIL=[1-9]' "$out" && { echo red; return; }
  grep -qE 'ERR_ASSERTION|AssertionError' "$out" && { echo red; return; }
  echo no-assertion
}

# prove_file <path> — both runs at the same time (two trees), one line in files.
prove_file() {
  local p="$1" r o brc hrc b h bp
  r=$(runner_of "$p" "$W/head"); o="$W/out.$(printf '%s' "$p" | tr '/' '_')"
  if [ -z "$r" ] || { [ "$r" = node ] && ! install_deps "$(pkg_dir "$p" "$W/head")"; }; then
    printf '%s\tcould-not-run\tcould-not-run\n' "$p" >> "$W/files"; echo "test-proof: $p: no runner here"; return
  fi
  run_one base "$p" "$r" "$o.base" > "$o.base.rc" &
  bp=$!
  run_one head "$p" "$r" "$o.head" > "$o.head.rc"; wait "$bp"
  brc=$(cat "$o.base.rc"); hrc=$(cat "$o.head.rc")
  b=$(base_word "$p" "$brc" "$o.base")
  case "$hrc" in 0) h=pass ;; 124|137) h=could-not-run ;; *) h=red ;; esac
  printf '%s\t%s\t%s\n' "$p" "$b" "$h" >> "$W/files"
  echo "test-proof: $p: base $b (rc $brc), head $h (rc $hrc)"
  [ "$h" = pass ] || tail -n 5 "$o.head" | cut -c1-300 | sed 's/^/    /'
}

make_trees() {
  local s p
  for s in base head; do
    git -C "$REPO" worktree add -q --detach "$W/$s" "$([ "$s" = base ] && echo "$BASE" || echo "$HEAD")" >/dev/null 2>"$W/err" || return 1
  done
  # The changed tests, helpers and fixtures of the head, on the base tree.
  while IFS= read -r p; do
    [ -e "$W/head/$p" ] || continue
    mkdir -p "$W/base/$(dirname "$p")" && cp -P --preserve=mode "$W/head/$p" "$W/base/$p" || return 1
  done < <(while IFS= read -r p; do tw_is_test "$p" && printf '%s\n' "$p"; done < "$W/changed")
  # The git-ignored catalogs that a suite of this repo imports.
  for s in base head; do
    [ -x "$W/$s/bin/compose-test-catalogs.sh" ] && (cd "$W/$s" && bin/compose-test-catalogs.sh) > "$W/compose.$s" 2>&1
  done
  return 0
}

G=(git -C "$REPO" -c core.quotePath=false)
for s in "$BASE" "$HEAD"; do
  "${G[@]}" cat-file -e "$s^{commit}" 2>/dev/null || say_proof could-not-run "commit ${s:0:12} is not in this clone"
done
"${G[@]}" diff -M --name-status "$BASE" "$HEAD" > "$W/status" && "${G[@]}" diff -M "$BASE" "$HEAD" > "$W/diff" \
  || say_proof could-not-run "git diff failed"
awk -F'\t' '{print $2; if (NF > 2) print $3}' "$W/status" > "$W/changed"
awk -F'\t' '$1 == "A" {print $2} $1 ~ /^[RC]/ {print $3}' "$W/status" > "$W/added"
tw_scan < "$W/diff" > "$W/weakened"
"${G[@]}" log --format=%B "$BASE..$HEAD" | grep -E '^TEST-CHANGE:[[:space:]]*[^[:space:]]' >/dev/null && REASON=true

# New tests with no assertion.
while IFS= read -r p; do
  tw_is_runnable "$p" || continue
  "${G[@]}" show "$HEAD:$p" > "$W/new.${p##*/}" 2>/dev/null
  tw_has_assertion "$W/new.${p##*/}" || printf '%s\n' "$p" >> "$W/noassert"
done < <(awk -F'\t' '$1 == "A" {print $2}' "$W/status")
[ -s "$W/noassert" ] && say_proof fail "a new test has no assertion: $(paste -sd, "$W/noassert")"

exempt_product "$W/changed" > "$W/product"
[ -s "$W/product" ] || say_proof n/a "every path is exempt (documents, tests or catalog/test-proof-exempt.txt)"
awk -F'\t' '$1 !~ /^D/ {print $NF}' "$W/status" | while IFS= read -r p; do tw_is_runnable "$p" && printf '%s\n' "$p"; done > "$W/tests"
[ -s "$W/tests" ] || say_proof fail "product files changed and no changed test: $(head -n 3 "$W/product" | paste -sd, -)"
exempt_product "$W/added" > "$W/product.added"
"${G[@]}" ls-tree -r --name-only "$BASE" > "$W/base.all"
while IFS= read -r p; do case "/$p" in */tests/*|*/test/*|*/fixtures/*) ;; *) printf '%s\n' "$p" ;; esac; done < "$W/base.all" > "$W/product.base"
make_trees || say_proof could-not-run "the work trees could not be made: $(head -n 1 "$W/err")"
while IFS= read -r p; do prove_file "$p"; done < "$W/tests"

pick() { awk -F'\t' -v c="$1" -v w="$2" '$c == w {print $1}' "$W/files" | paste -sd, -; }
R=$(pick 3 red); [ -n "$R" ] && say_proof fail "red on the head: $R"
R=$(pick 2 red); C=$(pick 2 could-not-run)
if [ -z "$R" ] && [ -z "$C" ]; then
  say_proof fail "no changed test fails on the base for an assertion: $(awk -F'\t' '{print $1 " (" $2 ")"}' "$W/files" | paste -sd, -)"
fi
H=$(pick 3 could-not-run); [ -n "$H" ] && say_proof could-not-run "no result on the head: $H"
[ -n "$R" ] || say_proof could-not-run "no result on the base: $C"
say_proof proven "red on the base and green on the head: $R"
