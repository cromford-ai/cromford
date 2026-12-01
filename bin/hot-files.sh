#!/bin/bash
# bin/hot-files.sh [-C dir] [--ref REF] [--days N] [--share-pct P] [--now EPOCH]
#   [--project NAME] [--exclude 'glob|glob'] [--kinds]
# Which files does more than 1 in 5 merged PRs change? (BH-10004)
# Which SQL functions does more than 1 in 5 merged PRs re-create? (BH-9925)
#
# A hot file is a file that more than SHARE_PCT percent of the PRs merged to
# REF in the last DAYS days changed (the fleet rule "Shared pages and lists",
# rules/topics/22-shared-files.md, and "Schema and hot files",
# rules/topics/19-schema-and-hot-files.md). Each hot file is a merge-queue
# conflict waiting to happen: split it into a folder with one file per entry,
# or generate it.
#
# Output, TSV on stdout. The default (path) format, BH-10004:
#   path<TAB>prs<TAB>share_pct          header
#   <path><TAB><n><TAB><pct>            prs desc, path asc; pct rounded down
#   # ref=<sha12> days=N share_pct=P since=<iso> until=<iso> pr_merges=N direct=N hot=N
# With --kinds (BH-9925, read by bin/hot-files-fleet.sh), files AND functions:
#   kind<TAB>name<TAB>changed_prs<TAB>pr_merges                     header
#   file|function<TAB><name><TAB><n><TAB><n>    changed desc, kind asc, name asc
#   # ref=<sha12> since=<iso> until=<iso> days=N share_pct=P pr_merges=N
#     other_commits=N files_total=N functions_total=N excluded=N  (one line)
# The LAST two tab fields are numbers, so a path that holds a tab stays whole.
#
# WHAT COUNTS. A PR is a commit on `git log --first-parent REF` with a
# committer date in [NOW - DAYS*86400, NOW] and a PR subject:
# "Merge pull request #N ..." (a merge commit) or a subject that ends "(#N)"
# (a squash merge). Its files are its diff against its FIRST parent, renames
# off; a file counts once per PR. Any other first-parent commit (a direct
# push, a sync merge) is counted in `direct=` / `other_commits=` and changes no
# row. A file is hot when prs * 100 > SHARE_PCT * pr_merges.
# A FUNCTION (--kinds only) is counted once per PR when an ADDED line of a
# `*.sql` file in that PR's first-parent diff reads
# `CREATE [OR REPLACE] FUNCTION [schema.]name` (any case, quotes allowed). The
# name is lowercased, its schema prefix and quotes taken off. A `--` comment
# line, a removed line, DROP FUNCTION and a non-.sql file never count.
# EXCLUDE drops a path from the files AND from the functions it holds, and
# counts it in `excluded=` (distinct paths). The list is globs split by `|`;
# `*` matches across `/`; a glob with no `/` also matches the basename; `none`
# is the empty list. An empty value is rc 2.
#
# KNOBS (catalog/lanes.d/_lib.hot-files.knobs.d/): HOT_FILES_DAYS (code
# fallback 14), HOT_FILES_SHARE_PCT (code fallback 20) and HOT_FILES_EXCLUDE
# (code fallback HOT_FILES_EXCLUDE_DEFAULT below). A flag wins over the env.
# With --project, the settings rows lib.hot-files[.<project>].* are
# applied first through lib_env_apply (bin/lib/lane-gate.sh) when that lib is
# beside this script. A value out of range is rc 2, never clamped.
#
# Reads the local git history only: no fetch, no gh, no write. Fetch first.
# rc: 0 the report printed (zero rows included), 1 not a git repo or REF does
# not resolve, 2 bad arguments or a bad knob value, 3 a shallow repository
# whose history does not reach back past the window.
set -uo pipefail
export LC_ALL=C

HOT_FILES_DAYS_DEFAULT=14
HOT_FILES_SHARE_PCT_DEFAULT=20
# Lock files and generated paths (BH-9925): changed by every dependency bump or
# regenerate, never a file a person edits, so never a hot file to split.
HOT_FILES_EXCLUDE_DEFAULT='package-lock.json|yarn.lock|pnpm-lock.yaml|bun.lockb|Cargo.lock|poetry.lock|composer.lock|Gemfile.lock|go.sum|requirements.lock|*.generated.*|*/generated/*|*.min.js|*.min.css|*.map|*.snap|*/__snapshots__/*|dist/*|build/*|.next/*'

usage() {
  echo "usage: hot-files.sh [-C dir] [--ref REF] [--days N] [--share-pct P] [--now EPOCH] [--project NAME] [--exclude 'glob|glob'] [--kinds]" >&2
  exit 2
}
GDIR=.; REF=origin/main; DAYS=""; PCT=""; NOW=""; PROJECT=""; EXCL=""; EXCL_SET=0; KINDS=0
while [ $# -gt 0 ]; do
  case "$1" in
    -C)          [ $# -ge 2 ] || usage; GDIR=$2; shift 2 ;;
    --ref)       [ $# -ge 2 ] || usage; REF=$2; shift 2 ;;
    --days)      [ $# -ge 2 ] || usage; DAYS=$2; shift 2 ;;
    --share-pct) [ $# -ge 2 ] || usage; PCT=$2; shift 2 ;;
    --now)       [ $# -ge 2 ] || usage; NOW=$2; shift 2 ;;
    --project)   [ $# -ge 2 ] || usage; PROJECT=$2; shift 2 ;;
    --exclude)   [ $# -ge 2 ] || usage; EXCL=$2; EXCL_SET=1; shift 2 ;;
    --kinds)     KINDS=1; shift ;;
    *)           usage ;;
  esac
done

if [ -n "$PROJECT" ]; then
  [[ "$PROJECT" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || usage
  LG="$(dirname "${BASH_SOURCE[0]}")/lib/lane-gate.sh"
  if [ -r "$LG" ]; then
    # shellcheck source=/dev/null
    . "$LG" 2>/dev/null && command -v lib_env_apply >/dev/null 2>&1 && lib_env_apply hot-files "$PROJECT" >/dev/null 2>&1
  fi
fi
[ -n "$DAYS" ] || DAYS=${HOT_FILES_DAYS:-$HOT_FILES_DAYS_DEFAULT}
[ -n "$PCT" ] || PCT=${HOT_FILES_SHARE_PCT:-$HOT_FILES_SHARE_PCT_DEFAULT}
{ [[ "$DAYS" =~ ^[0-9]+$ ]] && [ "$((10#$DAYS))" -ge 1 ] && [ "$((10#$DAYS))" -le 365 ]; } \
  || { echo "hot-files: HOT_FILES_DAYS / --days must be a whole number in 1..365: '$DAYS'" >&2; exit 2; }
{ [[ "$PCT" =~ ^[0-9]+$ ]] && [ "$((10#$PCT))" -ge 1 ] && [ "$((10#$PCT))" -le 100 ]; } \
  || { echo "hot-files: HOT_FILES_SHARE_PCT / --share-pct must be a whole number in 1..100: '$PCT'" >&2; exit 2; }
DAYS=$((10#$DAYS)); PCT=$((10#$PCT))
if [ "$EXCL_SET" = 0 ]; then EXCL=${HOT_FILES_EXCLUDE-$HOT_FILES_EXCLUDE_DEFAULT}; fi
case "$EXCL" in
  ''|*$'\t'*|*$'\n'*|'|'*|*'|'|*'||'*)
    echo "hot-files: HOT_FILES_EXCLUDE / --exclude must be globs split by | (or none): '$EXCL'" >&2; exit 2 ;;
esac
[ "$EXCL" = none ] && EXCL=""
[ -z "$NOW" ] || [[ "$NOW" =~ ^[0-9]+$ ]] || usage
[ -n "$NOW" ] || NOW=$(date -u +%s)
SINCE=$((NOW - DAYS * 86400))

hf_fail() { echo "hot-files: $1" >&2; exit "$2"; }
g() { git -C "$GDIR" -c core.quotePath=false "$@"; }
g rev-parse --git-dir >/dev/null 2>&1 || hf_fail "$GDIR is not a git repository" 1
TIP=$(g rev-parse --verify -q "$REF^{commit}") || hf_fail "ref $REF does not resolve" 1
# A shallow clone is measured only when its first-parent history reaches past
# the window (BH-9925: the box checkouts are shallow). The oldest commit it
# holds has no parent, so its diff is the whole tree: it must sit before SINCE.
if [ "$(g rev-parse --is-shallow-repository)" != false ]; then
  OLDEST=$(g log --first-parent --format=%ct "$TIP" 2>/dev/null | tail -1)
  { [[ "$OLDEST" =~ ^[0-9]+$ ]] && [ "$OLDEST" -lt "$SINCE" ]; } \
    || hf_fail "$GDIR is a shallow clone that does not reach back $DAYS days; run git fetch --unshallow first" 3
fi
SHA12=$(g rev-parse --short=12 "$TIP")

iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; }

W=$(mktemp -d "${TMPDIR:-/tmp}/hot-files.XXXXXX") || exit 1
trap 'rm -rf "$W"' EXIT

# The exclude globs as one awk program fragment: g2re turns a glob into an
# anchored regex, and a glob with no / is tried on the basename too.
AWK_LIB='
  function g2re(gl,   i, c, r) {
    r = "^"
    for (i = 1; i <= length(gl); i++) {
      c = substr(gl, i, 1)
      if (c == "*") r = r ".*"
      else if (c == "?") r = r "."
      else if (index("\\.[]()^$+{}|", c)) r = r "\\" c
      else r = r c
    }
    return r "$"
  }
  function xinit(   n, i, parts) {
    nx = 0
    if (excl == "") return
    n = split(excl, parts, "|")
    for (i = 1; i <= n; i++) { nx++; xre[nx] = g2re(parts[i]); xbase[nx] = (index(parts[i], "/") == 0) }
  }
  function excluded(p,   i, b) {
    b = p; sub(/.*\//, "", b)
    for (i = 1; i <= nx; i++) if (p ~ xre[i] || (xbase[i] && b ~ xre[i])) return 1
    return 0
  }
  function header(   ) {
    flush()
    inpr = 0
    if ($2 + 0 < since || $2 + 0 > now) return
    subj = $3
    if (subj ~ /^Merge pull request #[0-9]+( |$)/ || subj ~ /\(#[0-9]+\)$/) { inpr = 1; prs++ } else direct++
  }
'

# One pass over the first-parent history. A record starts with a line
# "@@<TAB><committer epoch><TAB><subject>" and its file names follow.
# --diff-merges=first-parent gives a merge commit its first-parent diff.
g log --first-parent --diff-merges=first-parent --no-renames --name-only \
    --format='@@%x09%ct%x09%s' --since="@$SINCE" --until="@$NOW" "$TIP" -- > "$W/log" 2>/dev/null \
  || hf_fail "git log over $REF failed" 1
awk -F'\t' -v since="$SINCE" -v now="$NOW" -v pct="$PCT" -v foot="$W/foot" -v excl="$EXCL" "$AWK_LIB"'
    function flush() { if (inpr) for (f in cur) n[f]++; delete cur }
    BEGIN { xinit() }
    $1 == "@@" { header(); next }
    NF && inpr {
      if (excluded($0)) { if (!($0 in xs)) { xs[$0] = 1; nxs++ } next }
      cur[$0] = 1
    }
    END {
      flush()
      hot = 0; total = 0
      for (f in n) {
        total++
        if (n[f] * 100 > pct * prs) { printf "%s\t%d\t%d\n", f, n[f], int(n[f] * 100 / prs); hot++ }
      }
      printf "pr_merges=%d direct=%d hot=%d\n", prs, direct, hot > foot
      printf "pr_merges=%d other_commits=%d files_total=%d excluded=%d\n", prs, direct, total, nxs + 0 > (foot ".k")
    }' "$W/log" > "$W/rows" || hf_fail "could not read the git log" 1

if [ "$KINDS" = 0 ]; then
  printf 'path\tprs\tshare_pct\n'
  sort -t "$(printf '\t')" -k2,2nr -k1,1 "$W/rows"
  printf '# ref=%s days=%d share_pct=%d since=%s until=%s %s\n' "$SHA12" "$DAYS" "$PCT" "$(iso "$SINCE")" "$(iso "$NOW")" "$(cat "$W/foot")"
  exit 0
fi

# --kinds: the functions. One more pass, patches of *.sql files only. A record
# starts "@@HF@@<TAB><epoch><TAB><subject>" (a diff line never starts with @@HF@@).
g log --first-parent --diff-merges=first-parent --no-renames --no-color --no-ext-diff --no-textconv -p \
    --format='@@HF@@%x09%ct%x09%s' --since="@$SINCE" --until="@$NOW" "$TIP" -- '*.sql' > "$W/plog" 2>/dev/null \
  || hf_fail "git log -p over $REF failed" 1
# This log holds only the commits that touched a .sql file, so the threshold
# uses the PR count of the first pass, never its own.
PRS=$(sed -n 's/^pr_merges=\([0-9]*\) .*/\1/p' "$W/foot.k")
awk -F'\t' -v since="$SINCE" -v now="$NOW" -v pct="$PCT" -v excl="$EXCL" -v foot="$W/ffoot" -v allprs="$PRS" "$AWK_LIB"'
    function flush() { if (inpr) for (f in cur) n[f]++; delete cur }
    BEGIN { xinit() }
    $1 == "@@HF@@" { header(); file = ""; hdr = 0; next }
    !inpr { next }
    /^diff --git / { hdr = 1; file = ""; next }
    hdr && /^\+\+\+ / { file = substr($0, 5); sub(/^"?b\//, "", file); sub(/"$/, "", file); if (file == "/dev/null") file = ""; next }
    hdr && /^@@ / { hdr = 0; next }
    hdr { next }
    # The match is anchored at the line start, so a `--` comment line and a
    # DROP FUNCTION line never match.
    /^\+/ {
      if (file == "" || excluded(file)) next
      t = tolower(substr($0, 2))
      sub(/^[ \t]+/, "", t)
      if (!match(t, /^create[ \t]+(or[ \t]+replace[ \t]+)?function[ \t]+/)) next
      t = substr(t, RLENGTH + 1)
      sub(/[ \t(].*$/, "", t)
      gsub(/"/, "", t)
      sub(/^.*\./, "", t)
      if (t ~ /^[a-z_][a-z0-9_$]*$/) cur[t] = 1
    }
    END {
      flush()
      total = 0
      for (f in n) { total++; if (n[f] * 100 > pct * allprs) printf "function\t%s\t%d\t%d\n", f, n[f], allprs }
      printf "%d\n", total > foot
    }' "$W/plog" > "$W/frows" || hf_fail "could not read the git log -p" 1

kv() { sed -n 's/.* '"$1"'=\([0-9]*\).*/\1/p' "$W/foot.k"; }
printf 'kind\tname\tchanged_prs\tpr_merges\n'
{ awk -F'\t' -v prs="$PRS" 'BEGIN{OFS="\t"} { name = $1; for (i = 2; i <= NF - 2; i++) name = name "\t" $i; print "file", name, $(NF-1), prs }' "$W/rows"
  cat "$W/frows"; } | awk -F'\t' 'BEGIN{OFS="\t"} { print $(NF-1), $0 }' \
  | sort -t "$(printf '\t')" -k1,1nr -k2,2 -k3 | cut -f2-
printf '# ref=%s since=%s until=%s days=%d share_pct=%d pr_merges=%d other_commits=%d files_total=%d functions_total=%d excluded=%d\n' \
  "$SHA12" "$(iso "$SINCE")" "$(iso "$NOW")" "$DAYS" "$PCT" "$PRS" "$(kv other_commits)" "$(kv files_total)" "$(cat "$W/ffoot")" "$(kv excluded)"
exit 0
