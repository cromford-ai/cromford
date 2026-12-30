#!/bin/bash
# bin/curl-bearer-argv-lint.sh [--base <ref>] [root]
# bin/curl-bearer-argv-lint.sh --all [root]
#
# The curl-bearer-argv delta lint (BH-9946): an added line in bin/ must not put
# `authorization: Bearer $VAR` on a command line.
#
# WHY: `ps -eo args` shows every process's argv to every user on the machine.
# bin/lib/jobs/req.sh sent `-H "authorization: Bearer $HARNESS_SECRET"` for
# every jobs worker call, and a pool machine showed the token in ps
# (2026-11-24). Give curl the header on a file descriptor from a here-string
# (`curl -H @/dev/fd/3 ... 3<<<"authorization: Bearer $S"`, the req.sh form),
# or write it with the printf builtin to a 0600 file and pass `curl -H @file`,
# or feed `curl -K -` a config on stdin. Each finding carries the text `secret`.
#
#   --base <ref>  judge the lines added since the merge-base of <ref> and HEAD,
#                 working-tree edits included (default: origin/main).
#   root          the checkout to scan (default: the current directory).
#   --all         the ceiling (BH-11972): count every site of the tree, not the
#                 delta, and compare each file with its row. See THE CEILING.
#   rc 0 clean
#   rc 1 findings, one per stdout line:
#        `<path>:<line>: curl-bearer-argv: secret: <why>`
#        (the count goes to stderr)
#   rc 2 bad args, not a git work tree, unresolvable base; with --all: a bad
#        row, no catalog, no files read, a tree or file it cannot read
#
# THE CEILING (--all): the git-tracked files under bin/, fly/ and config/, minus
#   this lint (every file there when root is no git tree), judged by the rule
#   below. catalog/curl-bearer-argv.d/*.tsv holds `<path> TAB <count>` rows; `#`
#   lines and empty lines are skipped. More sites than the row, or sites and no
#   row: rc 1, one line per file. Fewer: rc 0, so a change that removes sites
#   edits no row. Two rows for one path: the lower one binds. The last line is
#   `curl-bearer-argv: <n> site(s) in <m> file(s)`.
#
# SCAN SET of the delta: every file under bin/, minus this lint.
# A FINDING: an added line whose code part (a whole-line comment is skipped, a
#   trailing ` #...` comment is removed) matches, case-insensitively,
#     authorization:<space>*bearer<space>+["']*$
#   that is, a variable expanded straight after `Bearer `: an argument, or an
#   assignment that becomes one. A here-string goes to a file descriptor, not
#   argv: a match with `<<<` (plus spaces and quotes) directly before
#   `authorization:` is removed before the test. A here-string elsewhere on the
#   line does not excuse an argv header on that line.
# CLEAN: `3<<<"authorization: Bearer $S"` (a here-string redirect),
#   `printf 'authorization: Bearer %s\n' "$S" > "$hf"` (no `$` after
#   Bearer), an escaped `\$VAR` in a message, a redaction `Bearer <redacted>`,
#   another header name.
# DELTA ONLY (without --all): a line already on the fork is never judged. bin/ held 130 such
# lines in 73 files on 2026-11-24, most for vendor tokens.
# NO SILENCE MARKER: a header-file writer uses printf with %s and never matches.
#
# BLIND SPOTS (a line lint, by design):
#   - an indirect header (`-H "$hdr"` where hdr was built on an older line)
#   - `echo "authorization: Bearer $X" > "$hf"` is a false positive: use printf
#   - files outside the scan set; an untracked file (git diff does not list it)
set -uo pipefail

die2() { echo "curl-bearer-argv-lint: $*" >&2; exit 2; }

BASE=origin/main; BASE_SET=0; ALL=0; ROOT_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) awk 'NR > 1 { if ($0 !~ /^#/) exit; print }' "$0"; exit 0 ;;
    --base) [ $# -ge 2 ] && [ -n "$2" ] || die2 "--base needs a ref"; BASE=$2; BASE_SET=1; shift 2 ;;
    --all) ALL=1; shift ;;
    -*) die2 "unexpected argument $1" ;;
    *)
      [ -z "$ROOT_ARG" ] || die2 "unexpected argument $1"
      [ -d "$1" ] || die2 "root $1 is not a directory"
      ROOT_ARG=$1; shift ;;
  esac
done
[ "$ALL$BASE_SET" != 11 ] || die2 "--all takes no --base"
ROOT=$(cd "${ROOT_ARG:-.}" && pwd) || die2 "cannot enter root ${ROOT_ARG:-.}"

TMP=$(mktemp -d) || exit 2
trap 'rm -rf "$TMP"' EXIT

# The rule, one text for both modes: site(<line>) is 1 for a bearer on argv.
RULE='
  function code(s) { if (s ~ /^[ \t]*#/) return ""; sub(/(^|[ \t])#.*$/, "", s); return s }
  function site(s,  l) {
    l = tolower(code(s))
    # A here-string redirect feeds a file descriptor, not argv.
    gsub(/<<<[ \t]*["\047]*authorization:[ \t]*bearer[ \t]+["\047]*\$/, "", l)
    return l ~ /authorization:[ \t]*bearer[ \t]+["\047]*\$/
  }'

# ceiling — the --all mode. Prints the answer and returns the rc.
ceiling() {
  local cat_dir=catalog/curl-bearer-argv.d f n=0 rows=()
  if git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    ROOT=$(git -C "$ROOT" rev-parse --show-toplevel) || die2 "cannot find the top of $ROOT"
    cd "$ROOT" || die2 "cannot enter $ROOT"
    git ls-files -z -- bin fly config > "$TMP/list" || die2 "git ls-files failed in $ROOT"
  else
    [ ! -e "$ROOT/.git" ] || die2 "git cannot read the tree $ROOT"
    cd "$ROOT" || die2 "cannot enter $ROOT"
    for f in bin fly config; do
      [ ! -d "$f" ] || find "$f" -type f -print0 >> "$TMP/list" || die2 "cannot list $ROOT/$f"
    done
    [ -e "$TMP/list" ] || : > "$TMP/list"
  fi
  for f in "$cat_dir"/*.tsv; do [ ! -f "$f" ] || rows+=("$f"); done
  [ ${#rows[@]} -gt 0 ] || die2 "no catalog: $ROOT/$cat_dir holds no .tsv file"
  awk -F'\t' '
    /^#/ || /^$/ { next }
    NF != 2 || $1 !~ /^(bin|fly|config)\/./ || $2 !~ /^(0|[1-9][0-9]*)$/ || length($2) > 6 {
      printf "%s:%d: bad row, want <path under bin/, fly/ or config/> TAB <count>\n", FILENAME, FNR; next }
    !($1 in max) || $2 + 0 < max[$1] { max[$1] = $2 + 0 }
    END { for (p in max) printf "%d\t%s\n", max[p], p > OUT }
  ' OUT="$TMP/max" "${rows[@]}" > "$TMP/bad" || die2 "cannot read $ROOT/$cat_dir"
  [ ! -s "$TMP/bad" ] || die2 "$(cat "$TMP/bad")"
  [ -e "$TMP/max" ] || : > "$TMP/max"

  # A tracked file that is gone from the work tree, or is a link, has no lines.
  while IFS= read -r -d '' f; do
    [ "$f" != bin/curl-bearer-argv-lint.sh ] && [ -f "$f" ] && [ ! -L "$f" ] || continue
    case "$f" in *[$'\t\n']*) die2 "a path with a tab or a line break: $(printf '%q' "$f")" ;; esac
    [ -r "$f" ] || die2 "cannot read $f"
    n=$((n+1)); printf './%s\0' "$f"   # ./ : awk reads a bare a=b as an assignment
  done < "$TMP/list" > "$TMP/files"
  [ "$n" -gt 0 ] || die2 "no files read under bin/, fly/ and config/ of $ROOT"
  LC_ALL=C xargs -0 awk "$RULE"' site($0) { printf "%s\t%d\n", substr(FILENAME, 3), FNR }' \
    < "$TMP/files" > "$TMP/sites" || die2 "the judging awk failed"

  awk -F'\t' '
    FILENAME == MAX { max[$2] = $1; next }
    !($1 in n) { order[++m] = $1 }
    { n[$1]++; total++; at[$1] = at[$1] (n[$1] > 1 ? "," : "") $2 }
    END {
      for (i = 1; i <= m; i++) {
        p = order[i]
        if (!(p in max)) why = "no row"
        else if (n[p] > max[p] + 0) why = "the row allows " max[p]
        else continue
        printf "%s: curl-bearer-argv: secret: %d site(s), %s (lines %s)\n", p, n[p], why, at[p]; red = 1
      }
      printf "curl-bearer-argv: %d site(s) in %d file(s)\n", total, m
      exit red ? 9 : 0
    }
  ' MAX="$TMP/max" "$TMP/max" "$TMP/sites" > "$TMP/out"
  case $? in 0) f=0 ;; 9) f=1 ;; *) die2 "the count failed" ;; esac
  cat "$TMP/out"
  return "$f"
}
if [ "$ALL" = 1 ]; then ceiling; exit; fi

git -C "$ROOT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || die2 "$ROOT is not a git work tree"
ROOT=$(git -C "$ROOT" rev-parse --show-toplevel) || die2 "cannot find the top of $ROOT"
git -C "$ROOT" rev-parse --verify --quiet "$BASE^{commit}" >/dev/null || die2 "cannot resolve base $BASE"
FORK=$(git -C "$ROOT" merge-base "$BASE" HEAD 2>/dev/null)
[ -n "$FORK" ] || die2 "no merge-base between $BASE and HEAD (shallow clone?)"
git -C "$ROOT" -c core.quotepath=off diff -U0 --no-color --no-ext-diff -M --src-prefix=a/ --dst-prefix=b/ \
  --diff-filter=AMR "$FORK" -- ':(glob)bin/**' ':(exclude)bin/curl-bearer-argv-lint.sh' \
  > "$TMP/diff" || die2 "git diff -U0 against $FORK failed"

# One finding per added line that matches. A `+++ b/<path>` is a header only
# between `diff --git` and the first `@@`; inside a hunk it is an added line.
awk "$RULE"'
  /^diff --git / { hdr = 1; f = ""; next }
  hdr && /^\+\+\+ b\// { f = substr($0, 7); next }
  /^@@ / { hdr = 0; split($3, a, ","); n = substr(a[1], 2) + 0; next }
  !hdr && /^\+/ {
    if (f != "" && site(substr($0, 2)))
      printf "%s:%d: curl-bearer-argv: secret: a bearer token on argv is visible in ps; pass -H @/dev/fd/3 with 3<<<\"authorization: Bearer $S\", or -H @file from a 0600 file written with printf (or curl -K -)\n", f, n
    n++; next
  }
' "$TMP/diff" > "$TMP/out" || die2 "the judging awk failed"

cat "$TMP/out"
if [ -s "$TMP/out" ]; then
  echo "curl-bearer-argv: $(grep -c . "$TMP/out") finding(s); a bearer token on a command line is readable by every user through ps" >&2
  exit 1
fi
exit 0
