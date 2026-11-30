# shellcheck shell=bash
# bin/lib/rules-by-files.sh — give a stage only the build rules its files need (BH-10696).
#
# prompts/build-discipline.md is the render of prompts/build-discipline.d/ (bin/render-split.sh,
# row in catalog/splits.d/bh-10696-prompts.tsv). Line 1 of each fragment is its header:
#   applies: always                     the section goes to every stage
#   applies: <glob> <glob> ...          the section goes to a stage that touches a matching file
# Glob grammar (anchored to the whole repo-relative path): `**/` is zero or more directories,
# `**` is anything, `*` is anything inside one path segment, `?` is one character in a segment.
#
#   rbf_header_ok <line>             rc 0 when <line> is a valid header
#   rbf_glob_re <glob>               prints the anchored ERE of <glob>
#   rbf_select <frag-dir> <files>    prints the included fragment paths in C order; rc 3 when
#                                    <files> is missing or has no non-blank line, rc 2 when the dir
#                                    has no NNNN-*.md fragment or a header is bad
#   rbf_apply <stage> <prompt-var> <files>
#       Knob RULES_BY_FILES (row lib.rules-by-files.rules_by_files, catalog/lanes.d/
#       _lib.rules-by-files.json; code fallback 1). Not 1: returns at once, the prompt keeps its
#       bytes, no log line. On: selects the sections, writes $BUILD/rules/build-discipline.<stage>.md
#       (line 1 names the full file, then the selected bodies) and points the prompt at it. Any
#       failure, or a selection that equals all sections, leaves the prompt untouched (all
#       sections). It never gives fewer than the `always` set. One line per call goes to
#       $BUILD/pipeline.log:
#       RULES_BY_FILES stage=<s> doc=build-discipline sections=<n>/<m> bytes=<inc>/<full>
#         files=<k> mode=<selected|all:<why>> left-out=<slug,...>
#       Always returns 0.
#
# Sourced only: no `set -e`, nothing runs at source time. Root: ${HARNESS:-${H:-}} (D43); an
# empty root gives all sections.

# rbf_header_ok <line>: the same grammar bin/render-split.sh checks for an md fragment.
rbf_header_ok() {
  [ "${1-}" = 'applies: always' ] && return 0
  case "${1-}" in *$'\r'*) return 1 ;; esac
  [[ "${1-}" =~ ^applies:\ [^\ ]+(\ [^\ ]+)*$ ]] || return 1
  case " ${1#applies: } " in *' always '*) return 1 ;; esac
  return 0
}

# rbf_glob_re <glob>: the glob as an anchored ERE.
rbf_glob_re() {
  local g="${1-}" out='^' c i=0 n
  n=${#g}
  while [ "$i" -lt "$n" ]; do
    c=${g:$i:1}
    case "$c" in
      '*')
        if [ "${g:$i:3}" = '**/' ]; then out+='(.*/)?'; i=$((i + 3)); continue; fi
        if [ "${g:$i:2}" = '**' ]; then out+='.*'; i=$((i + 2)); continue; fi
        out+='[^/]*' ;;
      '?') out+='[^/]' ;;
      '.'|'+'|'('|')'|'|'|'{'|'}'|'['|']'|'^'|'$'|'\') out+="\\$c" ;;
      *) out+="$c" ;;
    esac
    i=$((i + 1))
  done
  printf '%s$' "$out"
}

# rbf_select <frag-dir> <files-file>
rbf_select() {
  local dir="${1-}" list="${2-}" f l hdr g re hit
  local -a files=() frags=() res=() globs=()
  [ -f "$list" ] || return 3
  while IFS= read -r l || [ -n "$l" ]; do
    l=${l%$'\r'}
    [ -n "${l//[[:space:]]/}" ] && files+=("$l")
  done < "$list"
  [ "${#files[@]}" -gt 0 ] || return 3
  [ -d "$dir" ] || return 2
  for f in "$dir"/[0-9][0-9][0-9][0-9]-*.md; do [ -f "$f" ] && frags+=("$f"); done
  [ "${#frags[@]}" -gt 0 ] || return 2
  declare -A _rbf_re=()
  for f in "${frags[@]}"; do
    IFS= read -r hdr < "$f" || :
    rbf_header_ok "$hdr" || return 2
    if [ "$hdr" = 'applies: always' ]; then res+=("$f"); continue; fi
    hit=0
    read -r -a globs <<<"${hdr#applies: }"
    for g in "${globs[@]}"; do
      [ -n "${_rbf_re[$g]+x}" ] || _rbf_re[$g]=$(rbf_glob_re "$g")
      re=${_rbf_re[$g]}
      for l in "${files[@]}"; do
        if [[ "$l" =~ $re ]]; then hit=1; break; fi
      done
      [ "$hit" = 1 ] && break
    done
    [ "$hit" = 1 ] && res+=("$f")
  done
  printf '%s\n' "${res[@]}"
}

# _rbf_log <line>: one line in $BUILD/pipeline.log (no BUILD: nothing).
_rbf_log() {
  [ -n "${BUILD:-}" ] || return 0
  local s
  s=$(STAMP 2>/dev/null) || s=$(date -u '+%Y-%m-%d %H:%M:%SZ')
  printf '%s [%s/%s] %s\n' "$s" "${PROJECT:-?}" "${KEY:-?}" "$1" >> "$BUILD/pipeline.log" 2>/dev/null || :
}

rbf_apply() {
  local stage="${1-}" var="${2-}" list="${3-}" root dir full out sel rc=0 why= f k=0 m=0 n=0
  local inc=0 tot=0 sz slug left= prompt p
  local -a all=() always=() pick=()
  [ -n "$stage" ] && [[ "$var" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || return 0
  command -v lib_env_apply >/dev/null 2>&1 && { lib_env_apply rules-by-files || :; }
  # Knob: settings row lib.rules-by-files.rules_by_files; fallback 1 (on).
  case "${RULES_BY_FILES:-}" in ""|1) ;; *) return 0 ;; esac
  root="${HARNESS:-${H:-}}"
  dir="$root/prompts/build-discipline.d"; full="$root/prompts/build-discipline.md"
  if [ -f "$list" ]; then
    while IFS= read -r p || [ -n "$p" ]; do p=${p%$'\r'}; [ -n "${p//[[:space:]]/}" ] && k=$((k + 1)); done < "$list"
  fi
  if [ -n "$root" ] && [ -d "$dir" ]; then
    for f in "$dir"/[0-9][0-9][0-9][0-9]-*.md; do
      [ -f "$f" ] || continue
      all+=("$f")
      IFS= read -r p < "$f" || :
      [ "$p" = 'applies: always' ] && always+=("$f")
      sz=$(tail -n +2 -- "$f" | wc -c); tot=$((tot + sz))
    done
  fi
  m=${#all[@]}
  if [ -z "$root" ] || [ "$m" -eq 0 ]; then
    why=no-fragments
  else
    sel=$(rbf_select "$dir" "$list") || rc=$?
    if [ "$rc" -eq 3 ]; then why=no-files
    elif [ "$rc" -ne 0 ]; then why="selector-rc$rc"
    else
      while IFS= read -r f; do [ -n "$f" ] && pick+=("$f"); done <<<"$sel"
      for f in "${always[@]}"; do
        grep -qxF -- "$f" <<<"$sel" || { why=missing-always; break; }
      done
      if [ -z "$why" ]; then
        for f in "${pick[@]}"; do
          [ -f "$f" ] && [[ " ${all[*]} " == *" $f "* ]] || { why=selector-bad-path; break; }
        done
      fi
      [ -n "$why" ] || [ "${#pick[@]}" -lt "$m" ] || why=all-match
    fi
  fi
  prompt=${!var-}
  if [ -z "$why" ]; then
    case "$prompt" in
      *"$full"*|*/root/harness/prompts/build-discipline.md*) ;;
      *) why=not-named ;;
    esac
  fi
  if [ -z "$why" ]; then
    out="$BUILD/rules/build-discipline.$stage.md"
    n=${#pick[@]}
    if [ -n "${BUILD:-}" ] && mkdir -p "$BUILD/rules" 2>/dev/null && (
         printf 'Rules selected for %s by the files it changes (%s of %s sections). The full list, with every rule number, is %s; read it for any rule not here.\n' \
           "$stage" "$n" "$m" "$full"
         for f in "${pick[@]}"; do tail -n +2 -- "$f" || exit 1; done
       ) > "$out.tmp" 2>/dev/null && mv -f -- "$out.tmp" "$out" 2>/dev/null; then
      for f in "${pick[@]}"; do sz=$(tail -n +2 -- "$f" | wc -c); inc=$((inc + sz)); done
      for f in "${all[@]}"; do
        grep -qxF -- "$f" <<<"$sel" && continue
        slug=${f##*/}; slug=${slug#[0-9][0-9][0-9][0-9]-}; slug=${slug%.md}
        left="${left:+$left,}$slug"
      done
      prompt=${prompt//"$full"/"$out"}
      prompt=${prompt//\/root\/harness\/prompts\/build-discipline.md/"$out"}
      printf -v "$var" '%s' "$prompt"
      _rbf_log "RULES_BY_FILES stage=$stage doc=build-discipline sections=$n/$m bytes=$inc/$tot files=$k mode=selected left-out=$left"
      return 0
    fi
    rm -f -- "$out.tmp" 2>/dev/null
    why=write-failed
  fi
  _rbf_log "RULES_BY_FILES stage=$stage doc=build-discipline sections=$m/$m bytes=$tot/$tot files=$k mode=all:$why left-out="
  return 0
}
