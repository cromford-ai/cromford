#!/bin/bash
# bin/render-rules.sh [--root <dir>] [--stage <name>] [--write|--check]
#
# Print the fleet rules file that rules/topics/ describes. EDIT rules/topics/,
# NEVER rules/CLAUDE.md: the committed file is an artifact, and the next
# --write overwrites anything typed into it by hand.
#
#   rules/topics/00-intro.md   the preamble, verbatim (first file in C order)
#   rules/topics/NN-<topic>.md one `## ` topic each, verbatim
#
# FRONT MATTER (BH-9048, docs/STAGE-RULES.md): a topic MAY start with
#
#   stages: <word>[, <word>...]     line 1: the stages it applies to, or `all`
#                                   line 2: empty
#
# Both lines are stripped before anything below, so they never reach a render.
# A word is [a-z][a-z-]*; words separate by spaces, commas or both; `all`
# stands alone. A topic with no such line counts as `all`.
#
# THE OUTPUT:
#
#   <the first topic file, verbatim>
#
#   ## Contents
#
#   - [<heading text>](#<anchor>)     one per `## ` line of the remaining topics,
#   ...                               in file order
#
#   <each remaining topic, verbatim, separated by one blank line>
#
# The anchor is the heading text lowercased with every character outside
# [a-z0-9 -] stripped and spaces turned into `-`, which is what GitHub
# generates for the same heading. Trailing blank lines are trimmed off every
# fragment, so "separated by one blank line" holds whatever an editor left
# behind and `--write` twice is a no-op.
#
# STAGE RENDERS: the stage set is the sorted union of the words the topics
# declare (`all` is not a stage). A stage render is the output above over the
# preamble plus the topics whose list names the stage as a whole word or is
# `all` (`review` does not match `lead-review`). rules/stages/<stage>.md holds
# it; those files are git-ignored (rules/stages/.gitignore).
#
# MODES: default prints rules/CLAUDE.md to stdout and writes nothing. --write
# renders everything to temp files first, then moves them onto rules/CLAUDE.md
# and every rules/stages/<stage>.md of the set (a stage file with the same
# bytes is not rewritten), and deletes any other rules/stages/*.md, silently.
# --check compares rules/CLAUDE.md and every stage file that is PRESENT, and
# prints `DRIFT <path>`, `ORPHAN <path>` (a stage file outside the set) or
# `TRACKED <path>` (a stage file in git). --stage <name> limits each mode to
# that one stage file; a name outside the set is exit 2.
#
# EXIT CODES, from the contract this sources (bin/lib/render-fragments.sh):
#   0  rendered, or --check found no drift
#   1  --check found drift: `DRIFT <path>` plus the first 25 diff lines, or an
#      ORPHAN or TRACKED stage file
#   2  cannot render — missing or empty rules/topics/, bad root, bad arguments,
#      unknown stage — and --check maps ANY render failure to 2, never to 0: a
#      renderer that did not run never reports "no drift"
#   3  a topic was refused, with file and line on stderr: a CR byte, a topic
#      after the first whose first line is not a `## ` heading, a `## `
#      heading text that a second topic repeats, or bad front matter (an empty
#      list, `all` with another word, a bad word, a non-empty line 2). A table
#      of contents that lies about the document is worse than no table of
#      contents.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
# shellcheck source=lib/render-fragments.sh
. "$HERE/lib/render-fragments.sh"

ROOT="$(cd "$HERE/.." && pwd)"
MODE=print
STAGE=""
usage() { echo "usage: render-rules.sh [--root <dir>] [--stage <name>] [--write|--check]" >&2; exit 2; }
setmode() { [ "$MODE" = print ] || usage; MODE="$1"; }
while [ $# -gt 0 ]; do
  case "$1" in
    --root)    ROOT="${2:-}"; [ -n "$ROOT" ] || usage; shift 2 ;;
    --stage)   STAGE="${2:-}"; [ -n "$STAGE" ] || usage; shift 2 ;;
    --write)   setmode write; shift ;;
    --check)   setmode check; shift ;;
    -h|--help) sed -n '2,64p' "$0"; exit 0 ;;
    *)         echo "render-rules.sh: unknown argument $1" >&2; usage ;;
  esac
done

cd "$ROOT" 2>/dev/null || { echo "render-rules.sh: cannot enter root $ROOT" >&2; exit 2; }
WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/topics" "$WORK/stages"
TMP="$WORK/full"

# The heading text a `## ` line carries, turned into the anchor GitHub would mint.
anchor() {
  printf '%s' "$1" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cd 'a-z0-9 -' | tr ' ' '-'
}

# Everything but the trailing blank lines, with a final newline guaranteed.
trim_tail() {
  awk '{ l[NR] = $0 } END { n = NR; while (n > 0 && l[n] ~ /^[[:space:]]*$/) n--; for (i = 1; i <= n; i++) print l[i] }'
}

# files[i] = the topic path, body[i] = its text past the front matter,
# off[i] = how many front-matter lines were stripped, stg[i] = ` w1 w2 ` or `all`.
declare -a files=() body=() off=() stg=() STAGES=()
heads=""

# parse_stages <file> <value after `stages:`> — prints ` w1 w2 ` or `all`.
parse_stages() {
  local f="$1" v="${2//,/ }" w
  local -a ws=()
  read -ra ws <<< "$v" || :
  [ "${#ws[@]}" -gt 0 ] || { rf_fail "$f:1: empty stages: list"; return 3; }
  for w in "${ws[@]}"; do
    if [ "$w" = all ]; then
      [ "${#ws[@]}" -eq 1 ] || { rf_fail "$f:1: 'all' must stand alone in a stages: line"; return 3; }
      printf 'all'; return 0
    fi
    [[ "$w" =~ ^[a-z][a-z-]*$ ]] || { rf_fail "$f:1: bad stage word '$w' (want [a-z][a-z-]*)"; return 3; }
  done
  printf ' %s ' "${ws[*]}"
}

# member <i> <stage> — topic i goes into the render of <stage> ('' = the full one).
member() {
  [ -z "$2" ] || [ "${stg[$1]}" = all ] || [[ "${stg[$1]}" == *" $2 "* ]]
}

# Reads and checks every topic. Callers guard with `|| rc=$?`, which turns
# errexit off in here, so every step that can fail says so explicitly.
parse() {
  local frags f line l2 i dup dupfirst dupsecond s
  frags=$(rf_fragments rules/topics '*.md') || return $?
  while IFS= read -r f; do [ -n "$f" ] || continue; files+=("$f"); done <<< "$frags"

  for i in "${!files[@]}"; do
    f="${files[$i]}"; body[i]="$WORK/topics/$i"; off[i]=0; stg[i]=all
    IFS= read -r line < "$f" || line=""
    case "$line" in
      stages:*)
        l2=$(sed -n 2p -- "$f") || l2=x
        [ -z "$l2" ] || { rf_fail "$f:2: a stages: line must be followed by an empty line"; return 3; }
        stg[i]=$(parse_stages "$f" "${line#stages:}") || return $?
        off[i]=2
        tail -n +3 -- "$f" > "${body[$i]}" || return 2
        ;;
      *) cat -- "$f" > "${body[$i]}" || return 2 ;;
    esac
  done

  for i in "${!files[@]}"; do
    [ "$i" -gt 0 ] || continue
    IFS= read -r line < "${body[$i]}" || line=""
    case "$line" in
      '## '*) ;;
      *) rf_fail "${files[$i]}:$(( off[i] + 1 )): a topic after the first must begin with a '## ' heading" || return $? ;;
    esac
  done

  # <index> TAB <file> TAB <heading text>, in render order. A `## ` line in the
  # preamble is part of the preamble's own text and is deliberately not collected.
  heads=$(for i in "${!files[@]}"; do
            [ "$i" -gt 0 ] || continue
            grep -a '^## ' -- "${body[$i]}" | awk -v i="$i" -v f="${files[$i]}" '{ print i "\t" f "\t" substr($0, 4) }' || :
          done)
  dup=$(cut -f3 <<< "$heads" | sort | uniq -d)
  dup=${dup%%$'\n'*}
  if [ -n "$dup" ]; then
    dupfirst=$(awk -F'\t' -v d="$dup" '$3 == d { print $2; exit }' <<< "$heads")
    dupsecond=$(awk -F'\t' -v d="$dup" '$3 == d { c++; if (c == 2) { print $2; exit } }' <<< "$heads")
    rf_fail "$dupsecond: duplicate heading '## $dup' (also in $dupfirst)" || return $?
  fi

  # The stage set: every declared word, sorted and unique.
  s=$(for i in "${!stg[@]}"; do [ "${stg[$i]}" = all ] || printf '%s\n' ${stg[$i]}; done | LC_ALL=C sort -u)
  while IFS= read -r line; do [ -n "$line" ] && STAGES+=("$line"); done <<< "$s"
  return 0
}

# compose <stage or ''> <out file>
compose() {
  local i f text
  {
    trim_tail < "${body[0]}"
    printf '\n## Contents\n\n'
    while IFS=$'\t' read -r i f text; do
      [ -n "$text" ] || continue
      member "$i" "$1" || continue
      printf -- '- [%s](#%s)\n' "$text" "$(anchor "$text")"
    done <<< "$heads"
    for i in "${!files[@]}"; do
      [ "$i" -gt 0 ] || continue
      member "$i" "$1" || continue
      printf '\n'
      trim_tail < "${body[$i]}"
    done
  } | trim_tail > "$2" || { echo "render-rules.sh: render failed" >&2; return 2; }
}

in_set() { local s; for s in "${STAGES[@]}"; do [ "$s" = "$1" ] && return 0; done; return 1; }

# Renders the full file and every stage file it is asked for into $WORK.
render() {
  local s
  parse || return $?
  if [ -n "$STAGE" ] && ! in_set "$STAGE"; then
    echo "render-rules.sh: unknown stage $STAGE (declared: ${STAGES[*]:-none})" >&2
    return 2
  fi
  compose "" "$TMP" || return $?
  for s in "${STAGES[@]}"; do
    [ -z "$STAGE" ] || [ "$s" = "$STAGE" ] || continue
    compose "$s" "$WORK/stages/$s.md" || return $?
  done
}

# A stage file with the same bytes is left alone, so `--write` twice is a no-op.
write_stage() {
  local dst="rules/stages/$1.md" src="$WORK/stages/$1.md"
  if [ -f "$dst" ] && cmp -s -- "$dst" "$src"; then return 0; fi
  rf_write_atomic "$dst" "$src"
}

rc=0
render || rc=$?

case "$MODE" in
  print)
    [ "$rc" -eq 0 ] || exit "$rc"
    if [ -n "$STAGE" ]; then cat "$WORK/stages/$STAGE.md"; else cat "$TMP"; fi
    ;;
  write)
    [ "$rc" -eq 0 ] || exit "$rc"
    if [ -n "$STAGE" ]; then write_stage "$STAGE"; exit 0; fi
    rf_write_atomic rules/CLAUDE.md "$TMP"
    for s in "${STAGES[@]}"; do write_stage "$s"; done
    for g in rules/stages/*.md; do
      [ -f "$g" ] || continue
      s=$(basename -- "$g" .md); in_set "$s" || rm -f -- "rules/stages/$s.md"
    done
    ;;
  check)
    [ "$rc" -eq 0 ] || exit 2
    if [ -n "$STAGE" ]; then
      rf_check "rules/stages/$STAGE.md" "$WORK/stages/$STAGE.md" || exit $?
      exit 0
    fi
    worst=0
    keep() { [ "$1" -le "$worst" ] || worst=$1; }
    rf_check rules/CLAUDE.md "$TMP" || keep $?
    for s in "${STAGES[@]}"; do
      [ -f "rules/stages/$s.md" ] || continue
      rf_check "rules/stages/$s.md" "$WORK/stages/$s.md" || keep $?
    done
    for g in rules/stages/*.md; do
      [ -f "$g" ] || continue
      s=$(basename -- "$g" .md); in_set "$s" && continue
      printf 'ORPHAN %s\n' "$g"; keep 1
    done
    if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
      while IFS= read -r g; do
        [ -n "$g" ] || continue
        printf 'TRACKED %s (stage renders are git-ignored)\n' "$g"; keep 1
      done <<< "$(git ls-files -- 'rules/stages/*.md' 2>/dev/null || :)"
    fi
    exit "$worst"
    ;;
esac
