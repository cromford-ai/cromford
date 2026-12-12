#!/bin/bash
# bin/tracker-parity.sh — the tracker parity table (BH-7925): drive the 11
# contract verbs of bin/lib/tracker.sh against the offline Jira and Linear
# stubs and print verb x adapter x rc. No network: the stubs
# (tests/lib/tracker-parity-stub.bh-7925.sh, from this checkout) are first on
# PATH, and a request to any other host fails the run.
#
# OPERATOR-TOOL: a person, after a tracker adapter changes, to print or check the verb parity table and rewrite its block in docs/verification-map/tracker-jira.md (docs/connecting-a-board.md has only the --check guide).
#
#   bin/tracker-parity.sh [--adapters jira,linear] [--format md|tsv] [--scratch <dir>]
#       print the table. md: `| verb | jira | linear |`, one row per verb.
#       tsv: `verb<TAB>adapter<TAB>rc`, one line per cell.
#   bin/tracker-parity.sh --check [--table <tsv>] [--guide <md>] [--adapters …]
#       check every cell (the live table, or the TSV file). rc 0 passes. rc 3
#       (UNSUPPORTED) passes only when the guide (default
#       docs/connecting-a-board.md) has a list item `- … <Jira|Linear> has no
#       <verb>` for that adapter; else `UNEXPLAINED <verb> <adapter> rc=3`. Any
#       other rc is `NOT-DRIVEN <verb> <adapter> rc=<n>`. Exit 1 when a cell fails.
#   bin/tracker-parity.sh --doc <file>
#       compare the md table with the block between
#       <!-- tracker-parity:begin --> and <!-- tracker-parity:end --> in <file>.
#   bin/tracker-parity.sh --write-doc <file>
#       rewrite that block with the md table.
#
# The verbs, in this order: list, read, comment, transition, label_add,
# label_remove, link_pr, close_out, create (the new form, with --label,
# --parent and --blocked-by), search, waiting_on. Each runs in its own
# subshell against one adapter's stub state.
#
# --scratch <dir> keeps the stub state (writes, request logs, verb stderr) in
# <dir>, which must not exist yet. Without it the state is a temp dir that is
# removed on exit.
#
# Exit: 0 the table printed / check clean / doc the same; 1 a check cell
# failed, the doc differs, the markers are not one pair, a stub setup failed or
# a request left the stubs; 2 usage, a malformed TSV row, an unreadable guide,
# or no stub lib in this checkout.
set -uo pipefail

DIR=$(cd "$(dirname "$0")/.." && pwd)
STUB="$DIR/tests/lib/tracker-parity-stub.bh-7925.sh"
VERBS="list read comment transition label_add label_remove link_pr close_out create search waiting_on"
BEGIN_M='<!-- tracker-parity:begin -->'
END_M='<!-- tracker-parity:end -->'

die2() { printf 'tracker-parity: %s\n' "$1" >&2; exit 2; }

mode=table; adapters=jira,linear; format=md; table=""; guide="$DIR/docs/connecting-a-board.md"; doc=""; scratch=""
while [ $# -gt 0 ]; do
  case "$1" in
    --adapters|--format|--table|--guide|--scratch|--doc|--write-doc)
      [ $# -ge 2 ] || die2 "$1 needs a value" ;;
    --check) ;;
    *) die2 "unknown argument $1 (see the header of bin/tracker-parity.sh)" ;;
  esac
  case "$1" in
    --check) mode=check; shift; continue ;;
    --adapters) adapters="$2" ;;
    --format) format="$2" ;;
    --table) table="$2" ;;
    --guide) guide="$2" ;;
    --scratch) scratch="$2" ;;
    --doc) mode=doc; doc="$2" ;;
    --write-doc) mode=write-doc; doc="$2" ;;
  esac
  shift 2
done
case "$format" in md|tsv) ;; *) die2 "--format is md or tsv, not $format" ;; esac
AD=()
IFS=',' read -r -a AD <<<"$adapters"
[ "${#AD[@]}" -gt 0 ] || die2 "--adapters names no adapter"
for a in "${AD[@]}"; do
  case "$a" in jira|linear) ;; *) die2 "--adapters takes jira and linear, not $a" ;; esac
done
[ -r "$STUB" ] || die2 "no stub lib $STUB in this checkout"

TMP=""
cleanup() { [ -n "$TMP" ] && rm -rf "$TMP"; }
trap cleanup EXIT
if [ -n "$scratch" ]; then
  [ -e "$scratch" ] && die2 "--scratch $scratch already exists"
  mkdir -p "$scratch" || die2 "--scratch $scratch could not be made"
  WORK="$scratch"
else
  TMP=$(mktemp -d "${TMPDIR:-/tmp}/tracker-parity.XXXXXX") || exit 1
  WORK="$TMP"
fi

# drive <adapter> — one TSV line per verb on stdout. rc 1 when the setup or
# the context fails, or a request left the stubs.
drive() {
  local a="$1" root="$WORK/$1"
  (
    # The box's env dir must never be read: the stub's env file is under
    # <root>/h/env, and a live credential would ride the stub's argv.
    unset HARNESS_ENV_DIR H
    # shellcheck source=tests/lib/tracker-parity-stub.bh-7925.sh
    . "$STUB" || exit 1
    "parity_setup_$a" "$root" >/dev/null 2>"$WORK/$a.setup.err" \
      || { printf 'tracker-parity: the %s stub setup failed: %s\n' "$a" "$(head -1 "$WORK/$a.setup.err")" >&2; exit 1; }
    # shellcheck source=bin/lib/tracker.sh
    . "$DIR/bin/lib/tracker.sh" || exit 1
    tracker_load "$a" || exit 1
    TRK_LOG="$root/trk.log"; TRK_ERR="$root/trk.err"; TRK_DRY=0; TRK_REQ_FILE=""
    "trk_${a}_context" "$PARITY_PROJECT" 2>>"$root/verbs.err" \
      || { printf 'tracker-parity: the %s context for %s did not load\n' "$a" "$PARITY_PROJECT" >&2; exit 1; }
    printf 'Parity check comment.\n' > "$root/body.md"
    printf 'Parity create probe\n' > "$root/title.txt"
    local v rc
    for v in $VERBS; do
      rc=0
      printf '== %s\n' "$v" >> "$root/verbs.err"
      case "$v" in
        list)         ( tracker_list ) ;;
        read)         ( tracker_read "$PARITY_T" ) ;;
        comment)      ( tracker_comment "$PARITY_T" "$root/body.md" ) ;;
        transition)   ( tracker_transition "$PARITY_T" "$PARITY_STATUS" ) ;;
        label_add)    ( tracker_label_add "$PARITY_T" "$PARITY_LABEL" ) ;;
        label_remove) ( tracker_label_remove "$PARITY_T" "$PARITY_LABEL" ) ;;
        link_pr)      ( tracker_link_pr "$PARITY_T" https://github.com/example-org/example-repo/pull/7925 ) ;;
        close_out)    ( tracker_close_out "$PARITY_T" "$root/body.md" ) ;;
        create)       ( tracker_create "$root/title.txt" "$root/body.md" --label ai-build --parent "$PARITY_PARENT" --blocked-by "$PARITY_BLOCKER" ) ;;
        search)       ( tracker_search "$PARITY_SEARCH" ) ;;
        waiting_on)   ( tracker_waiting_on "$PARITY_PROJECT" "$PARITY_T" ) ;;
      esac >> "$root/verbs.out" 2>> "$root/verbs.err" || rc=$?
      printf '%s\t%s\t%s\n' "$v" "$a" "$rc"
    done
    if grep -q '^OFFBASE' "$PARITY_OFFBASE" 2>/dev/null; then
      printf 'tracker-parity: a %s request left the stubs: %s\n' "$a" "$(grep -m1 '^OFFBASE' "$PARITY_OFFBASE")" >&2
      exit 1
    fi
  )
}

# live_tsv <out> — the whole table, adapters in --adapters order.
live_tsv() {
  local a
  : > "$1"
  for a in "${AD[@]}"; do drive "$a" >> "$1" || return 1; done
}

# md <tsv> — the markdown table: one column per adapter, in --adapters order.
md() {
  local v a line
  line="| verb |"; for a in "${AD[@]}"; do line="$line $a |"; done; printf '%s\n' "$line"
  line="|---|"; for a in "${AD[@]}"; do line="$line---|"; done; printf '%s\n' "$line"
  for v in $VERBS; do
    line="| $v |"
    for a in "${AD[@]}"; do
      line="$line $(awk -F'\t' -v v="$v" -v a="$a" '$1 == v && $2 == a { print $3; exit }' "$1") |"
    done
    printf '%s\n' "$line"
  done
}

# markers <file> — rc 0 when the file has exactly one begin and one end line,
# begin first.
markers() {
  local nb ne lb le
  nb=$(grep -cxF -- "$BEGIN_M" "$1"); ne=$(grep -cxF -- "$END_M" "$1")
  [ "$nb" = 1 ] && [ "$ne" = 1 ] || { printf 'tracker-parity: %s must hold one %s and one %s line (has %s and %s)\n' "$1" "$BEGIN_M" "$END_M" "$nb" "$ne" >&2; return 1; }
  lb=$(grep -nxF -- "$BEGIN_M" "$1" | cut -d: -f1); le=$(grep -nxF -- "$END_M" "$1" | cut -d: -f1)
  [ "$lb" -lt "$le" ] || { printf 'tracker-parity: %s has the end marker before the begin marker\n' "$1" >&2; return 1; }
}

case "$mode" in
  table)
    live_tsv "$WORK/table.tsv" || exit 1
    if [ "$format" = tsv ]; then cat "$WORK/table.tsv"; else md "$WORK/table.tsv"; fi
    exit 0 ;;

  check)
    if [ -n "$table" ]; then
      [ -r "$table" ] || die2 "--table $table is not readable"
      cp "$table" "$WORK/table.tsv" || exit 1
    else
      live_tsv "$WORK/table.tsv" || exit 1
    fi
    [ -r "$guide" ] || die2 "--guide $guide is not readable"
    fails=0; cells=0; n=0
    while IFS= read -r row || [ -n "$row" ]; do
      n=$((n+1))
      [ -n "$row" ] || continue
      IFS=$'\t' read -r -a f <<<"$row"
      if [ "${#f[@]}" != 3 ] || ! [[ "${f[2]}" =~ ^[0-9]+$ ]] || ! [[ " $VERBS " == *" ${f[0]} "* ]]; then
        die2 "--table line $n is not verb<TAB>adapter<TAB>rc: $row"
      fi
      v="${f[0]}"; a="${f[1]}"; rc="${f[2]}"
      case "$a" in jira) name=Jira ;; linear) name=Linear ;; *) die2 "--table line $n names adapter $a, not jira or linear" ;; esac
      cells=$((cells+1))
      [ "$rc" = 0 ] && continue
      if [ "$rc" = 3 ]; then
        grep -qE -- "^- .*\\b$name has no $v\\b" "$guide" && continue
        printf 'UNEXPLAINED %s %s rc=3 (no "- … %s has no %s" line in %s)\n' "$v" "$a" "$name" "$v" "$guide"
      else
        printf 'NOT-DRIVEN %s %s rc=%s\n' "$v" "$a" "$rc"
      fi
      fails=$((fails+1))
    done < "$WORK/table.tsv"
    printf 'tracker-parity: %s cells, %s failing\n' "$cells" "$fails"
    [ "$fails" = 0 ] || exit 1
    exit 0 ;;

  doc|write-doc)
    [ -r "$doc" ] || die2 "$doc is not readable"
    markers "$doc" || exit 1
    live_tsv "$WORK/table.tsv" || exit 1
    md "$WORK/table.tsv" > "$WORK/table.md"
    if [ "$mode" = doc ]; then
      awk -v b="$BEGIN_M" -v e="$END_M" '$0 == e { p = 0 } p { print } $0 == b { p = 1 }' "$doc" > "$WORK/have.md"
      if ! cmp -s "$WORK/have.md" "$WORK/table.md"; then
        printf 'tracker-parity: the parity table in %s differs from the script output (run --write-doc):\n' "$doc" >&2
        diff "$WORK/have.md" "$WORK/table.md" >&2
        exit 1
      fi
      printf 'tracker-parity: the parity table in %s is the script output\n' "$doc"
      exit 0
    fi
    awk -v b="$BEGIN_M" -v e="$END_M" -v t="$WORK/table.md" '
      $0 == b { print; while ((getline l < t) > 0) print l; skip = 1; next }
      $0 == e { skip = 0 }
      !skip { print }' "$doc" > "$WORK/new.md" || exit 1
    cat "$WORK/new.md" > "$doc" || exit 1
    printf 'tracker-parity: wrote the parity table into %s\n' "$doc"
    exit 0 ;;
esac
