#!/bin/bash
# bin/hot-files.sh [-C dir] [--ref REF] [--days N] [--share-pct P] [--now EPOCH]
#   [--project NAME]
# Which files does more than 1 in 5 merged PRs change? (BH-10004)
#
# A hot file is a file that more than SHARE_PCT percent of the PRs merged to
# REF in the last DAYS days changed (the fleet rule "Shared pages and lists",
# rules/topics/22-shared-files.md). Each hot file is a merge-queue conflict
# waiting to happen: split it into a folder with one file per entry, or
# generate it.
#
# Output, TSV on stdout:
#   path<TAB>prs<TAB>share_pct          header
#   <path><TAB><n><TAB><pct>            prs desc, path asc; pct rounded down
#   # ref=<sha12> days=N share_pct=P since=<iso> until=<iso> pr_merges=N direct=N hot=N
#
# WHAT COUNTS. A PR is a commit on `git log --first-parent REF` with a
# committer date in [NOW - DAYS*86400, NOW] and a PR subject:
# "Merge pull request #N ..." (a merge commit) or a subject that ends "(#N)"
# (a squash merge). Its files are its diff against its FIRST parent, renames
# off. Any other first-parent commit (a direct push) is counted in `direct=`
# and changes no row. A file is hot when prs * 100 > SHARE_PCT * pr_merges.
#
# KNOBS (catalog/lanes.d/_lib.hot-files.knobs.d/): HOT_FILES_DAYS (code
# fallback 14) and HOT_FILES_SHARE_PCT (code fallback 20). A flag wins over
# the env. With --project, the settings rows lib.hot-files[.<project>].* are
# applied first through lib_env_apply (bin/lib/lane-gate.sh) when that lib is
# beside this script. A value out of range is rc 2, never clamped.
#
# Reads the local git history only: no fetch, no gh, no write. Fetch first.
# rc: 0 the report printed (zero rows included), 1 not a git repo or REF does
# not resolve, 2 bad arguments or a bad knob value, 3 a shallow repository.
set -uo pipefail
export LC_ALL=C

HOT_FILES_DAYS_DEFAULT=14
HOT_FILES_SHARE_PCT_DEFAULT=20

usage() {
  echo "usage: hot-files.sh [-C dir] [--ref REF] [--days N] [--share-pct P] [--now EPOCH] [--project NAME]" >&2
  exit 2
}
GDIR=.; REF=origin/main; DAYS=""; PCT=""; NOW=""; PROJECT=""
while [ $# -gt 0 ]; do
  case "$1" in
    -C)          [ $# -ge 2 ] || usage; GDIR=$2; shift 2 ;;
    --ref)       [ $# -ge 2 ] || usage; REF=$2; shift 2 ;;
    --days)      [ $# -ge 2 ] || usage; DAYS=$2; shift 2 ;;
    --share-pct) [ $# -ge 2 ] || usage; PCT=$2; shift 2 ;;
    --now)       [ $# -ge 2 ] || usage; NOW=$2; shift 2 ;;
    --project)   [ $# -ge 2 ] || usage; PROJECT=$2; shift 2 ;;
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
[ -z "$NOW" ] || [[ "$NOW" =~ ^[0-9]+$ ]] || usage
[ -n "$NOW" ] || NOW=$(date -u +%s)
SINCE=$((NOW - DAYS * 86400))

hf_fail() { echo "hot-files: $1" >&2; exit "$2"; }
g() { git -C "$GDIR" -c core.quotePath=false "$@"; }
g rev-parse --git-dir >/dev/null 2>&1 || hf_fail "$GDIR is not a git repository" 1
[ "$(g rev-parse --is-shallow-repository)" = false ] \
  || hf_fail "$GDIR is a shallow clone; run git fetch --unshallow first" 3
TIP=$(g rev-parse --verify -q "$REF^{commit}") || hf_fail "ref $REF does not resolve" 1
SHA12=$(g rev-parse --short=12 "$TIP")

iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ; }

W=$(mktemp -d "${TMPDIR:-/tmp}/hot-files.XXXXXX") || exit 1
trap 'rm -rf "$W"' EXIT

# One pass over the first-parent history. A record starts with a line
# "@@<TAB><committer epoch><TAB><subject>" and its file names follow.
# --diff-merges=first-parent gives a merge commit its first-parent diff.
g log --first-parent --diff-merges=first-parent --no-renames --name-only \
    --format='@@%x09%ct%x09%s' --since="@$SINCE" --until="@$NOW" "$TIP" -- > "$W/log" 2>/dev/null \
  || hf_fail "git log over $REF failed" 1
awk -F'\t' -v since="$SINCE" -v now="$NOW" -v pct="$PCT" -v foot="$W/foot" '
    function flush() { if (inpr) for (f in cur) n[f]++; delete cur }
    $1 == "@@" {
      flush()
      inpr = 0
      if ($2 + 0 < since || $2 + 0 > now) next
      subj = $3
      if (subj ~ /^Merge pull request #[0-9]+( |$)/ || subj ~ /\(#[0-9]+\)$/) { inpr = 1; prs++ } else direct++
      next
    }
    NF && inpr { cur[$0] = 1 }
    END {
      flush()
      hot = 0
      for (f in n) if (n[f] * 100 > pct * prs) { printf "%s\t%d\t%d\n", f, n[f], int(n[f] * 100 / prs); hot++ }
      printf "pr_merges=%d direct=%d hot=%d\n", prs, direct, hot > foot
    }' "$W/log" > "$W/rows" || hf_fail "could not read the git log" 1

printf 'path\tprs\tshare_pct\n'
sort -t "$(printf '\t')" -k2,2nr -k1,1 "$W/rows"
printf '# ref=%s days=%d share_pct=%d since=%s until=%s %s\n' "$SHA12" "$DAYS" "$PCT" "$(iso "$SINCE")" "$(iso "$NOW")" "$(cat "$W/foot")"
exit 0
