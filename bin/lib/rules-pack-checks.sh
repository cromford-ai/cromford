#!/bin/bash
# bin/lib/rules-pack-checks.sh — the rules pack's built-in checks (BH-3510).
# Sourced, never executed. Functions only. No root default (BH-2613 rule 4):
# the tree and the base are arguments. bin/rules-pack.sh runs each one for a
# catalog row of kind `builtin`: rc 0 clean, 1 findings (one per stdout line,
# `<path>: <why>`), 125 could not run. rp_estate_limits also returns 2 (a bad
# limits file, a bad regex or no merge-base), which the pack reads as red.
#
# rp_grep_q <tree>
#   tests/*.sh lines that pipe a file-grep into `grep -q`, the shape that
#   flakes under pipefail (the regex is rollup-crash-loud-test.sh section 5).
#
# rp_index_on_create_table <tree> <base>
#   BH-6730 (iron law: indexes and retention). `+` lines of `git diff <base>`
#   over *.sql: every added CREATE TABLE (not TEMP/TEMPORARY/VIRTUAL) needs an
#   added CREATE [UNIQUE] INDEX ... ON <table> in the same diff, any .sql file,
#   or an added `-- no-index: <table> <reason>` line (a handful-of-rows table;
#   the reason is required). One finding per table without either.
#
# rp_model_id_delta <tree> <base>
#   `+` lines of `git diff <base>` over bin/ catalog/ worker/ (the price and
#   slug maps excluded, as alert-triage-runners R6 and triage-route-off-grok S7
#   exclude them) that carry a model id literal. Diffs the working tree, as
#   R6/S7 do. A worker whose schema is composed (BH-4987: worker/<w>/schema.d/
#   in the tree or at the base) is judged as ONE logical file per side instead:
#   its schema.d/ fragments in name order when it has them, else its schema.sql.
#   The model-id lines of the two sides are compared as a multiset, so a seed
#   row moved from schema.sql into a fragment, or between fragments, cancels
#   out, and a line that is new on the logical file is a finding on the
#   fragment that holds it, with or without a re-rendered schema.sql.
#
# rp_schema_fragment <tree> <base>
#   `+` lines of `git diff <base>` over worker/*/schema.d/*.sql that open a
#   CREATE [TEMP|TEMPORARY|VIRTUAL] TABLE in a fragment that exists at the base.
#   A new table goes in a NEW fragment (BH-5788): an append to an existing one
#   is the shared-EOF conflict schema.d/ exists to remove. A fragment that is
#   new against the base is never judged. `<path>:<line>: ...`, new-side line.
#
# rp_schema_fragment_name <tree> <base>
#   worker/*/schema.d/ files that are new against the base (added, renamed into
#   place, or untracked). The stamp form <yyyymmddhhmm>-<key>-<name>.sql is the
#   one to use: the stamp is a real UTC minute (year 2020-2099) and <key> a
#   lower-case ticket key (`bh-5788`, a child `bh-6005-4`). A picked NNNN
#   collides with the next build's pick (BH-5788); the key cannot, and the stamp
#   orders the composition. A new NNNN fragment is always a finding (BH-6192);
#   when the base already has that number, the finding names the base fragment.
#   Any other name is a finding.
#   A new stamp-form fragment must not USE a table or view that a fragment of
#   the same worker sorting AFTER it creates (BH-7229): the composed schema.sql
#   would run the use before the CREATE. A use is the name after FROM, JOIN, ON,
#   INTO, UPDATE, TABLE, REFERENCES or EXISTS, case-insensitive, `--` comments
#   and quote marks removed; a name the fragment creates itself is not a use.
#   The later fragments are the judged tree's plus the base's. A stamp that is
#   only older than the base's newest is clean: main moving is not a bug. The
#   finding says "at the base creates" (bin/prepush-gate.sh --restamp fixes it)
#   or "in this diff creates" (reorder the PR's own fragments). Existing NNNN
#   fragments are never judged. `<path>: ...`.
#
# rp_discipline_dupes <tree>
#   `- **D<n> ` rule openers in prompts/build-discipline.md whose number an
#   earlier opener already claimed. Gaps and order are not judged. A tree with
#   no such file is clean.
#
# rp_estate_limits <tree> <base>
#   BH-10657. The estate limits in <tree>/catalog/estate-limits.json, judged on
#   the COMMITTED range <merge-base of base and HEAD>..HEAD only: never the
#   working tree, never a tree total, so two PRs that each pass cannot make
#   main red together. One row per metric: id, mode (block|report), paths (git
#   globs), pattern (one-line ERE, bash =~), fix, and the optional count
#   (lines, the default; new-files; long-functions; long-files) and min_lines.
#   A block row: added matching lines minus removed matching lines over its
#   paths; above 0 is one stdout line per added match
#   `<path>:<line>: estate-limits: <id>: <text>` and a summary line with the
#   fix, rc 1. Escape: a line `ESTATE-ALLOW: <id> <reason>` (column 0, reason
#   required) in the message of a non-merge commit in the range whose own diff
#   adds a match of that metric; each use goes to stderr, and an allow on a
#   commit that adds no match is printed as unused and allows nothing.
#   Report rows go to stderr only (`estate-limits: report: <id> +<n>`, plus
#   one line per long function or long file) and never change rc. A long
#   function is an added opener line whose body, in the HEAD file, runs to the
#   first later `}` at the opener's indent; a long file is an added file.
#   No limits file in the tree: rc 0. A malformed file, an unknown mode or
#   count, a bad regex, no jq, or a base with no merge-base: rc 2, the reason
#   on stdout.
#
# rp_soak_static <tree> <base>
#   BH-12025. The static half of the new-test soak gate, before the PR: calls
#   soak_static_check (bin/lib/soak-static.sh) on each test file that
#   soak_select (bin/lib/soak-select.sh) picks from <base>...HEAD, the same
#   files the CI step bin/soak-gate.sh judges. It holds no pattern of its own
#   and runs no test. rc 1: one stdout line per finding,
#   `<path>:<line>: soak: static: <class>. <how to write the marker>`.
#   rc 125: no base, a base that does not resolve or has no merge-base with
#   HEAD, a lib that does not load, a file list git could not read, or (with
#   no finding) a file whose diff
#   could not be read, which goes to stderr. Never rc 2: the pack reads it as red.

rp_grep_q() {
  local hits p n=0
  hits=$(grep -ln 'grep [^|]*"\$[A-Z_]*" *| *grep -q' "$1"/tests/*.sh 2>/dev/null)
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    echo "${p#"$1"/}: pipes a file-grep into grep -q (flakes under pipefail; rollup-crash-loud section 5)"
    n=$((n+1))
  done <<< "$hits"
  [ "$n" -eq 0 ]
}

rp_model_id_delta() {
  local d l path="" n=0 w f t=""
  local -a ws=() ex=()
  # Bracketed so this file never matches its own pattern.
  local re='claude-[a-z]+-[0-9]|grok-[0-9]|gpt[-]|accounts/fireworks/model[s]'
  [ -n "${2:-}" ] || return 125
  # The composed workers: a schema.d/ in the tree or at the base.
  for f in "$1"/worker/*/schema.d; do
    [ -d "$f" ] || continue
    w=${f%/schema.d}; ws+=("${w##*/}")
  done
  while IFS= read -r w; do
    w=${w#worker/}
    git -C "$1" cat-file -e "$2:worker/$w/schema.d" 2>/dev/null || continue
    case " ${ws[*]} " in *" $w "*) ;; *) ws+=("$w") ;; esac
  done < <(git -C "$1" ls-tree -d --name-only "$2" worker/ 2>/dev/null)
  for w in "${ws[@]}"; do ex+=(":(exclude)worker/$w/schema.sql" ":(exclude)worker/$w/schema.d"); done
  d=$(git -C "$1" diff "$2" -- bin catalog worker \
        ':(exclude)catalog/model-prices.json' ':(exclude)catalog/model-slugs.json' "${ex[@]}") || return 125
  while IFS= read -r l; do
    case "$l" in
      '+++ b/'*) path=${l#+++ b/}; continue ;;
      '+++'*) continue ;;
      +*) [[ $l =~ $re ]] || continue
          echo "$path: adds a model id literal (R6/S7): ${l#+}"; n=$((n+1)) ;;
    esac
  done <<< "$d"
  [ "${#ws[@]}" -eq 0 ] || t=$(mktemp -d "${TMPDIR:-/tmp}/rules-pack.mid.XXXXXX") || return 125
  for w in "${ws[@]}"; do
    # The base side: the logical file's model-id lines.
    if git -C "$1" cat-file -e "$2:worker/$w/schema.d" 2>/dev/null; then
      while IFS= read -r f; do
        git -C "$1" show "$2:worker/$w/schema.d/$f" 2>/dev/null
      done < <(git -C "$1" ls-tree --name-only "$2:worker/$w/schema.d" 2>/dev/null | LC_ALL=C sort)
    else
      git -C "$1" show "$2:worker/$w/schema.sql" 2>/dev/null
    fi | { grep -E "$re" || true; } > "$t/base"
    # The tree side, `<path>\t<line>` in composition order.
    if [ -d "$1/worker/$w/schema.d" ]; then
      while IFS= read -r f; do
        awk -v p="worker/$w/schema.d/$f" -v re="$re" '$0 ~ re { print p "\t" $0 }' "$1/worker/$w/schema.d/$f"
      done < <(for f in "$1/worker/$w/schema.d"/*; do [ -f "$f" ] && printf '%s\n' "${f##*/}"; done | LC_ALL=C sort)
    elif [ -f "$1/worker/$w/schema.sql" ]; then
      awk -v p="worker/$w/schema.sql" -v re="$re" '$0 ~ re { print p "\t" $0 }' "$1/worker/$w/schema.sql"
    fi > "$t/tree"
    # Multiset: each base line cancels one equal tree line; what is left is new.
    while IFS= read -r l; do
      echo "$l"; n=$((n+1))
    done < <(awk -F'\t' -v b="$t/base" '
      FILENAME == b { have[$0]++; next }
      { l = substr($0, length($1) + 2)
        if (have[l] > 0) { have[l]--; next }
        print $1 ": adds a model id literal (R6/S7): " l }' "$t/base" "$t/tree")
  done
  [ -z "$t" ] || { rm -f "$t/base" "$t/tree"; rmdir "$t"; }
  [ "$n" -eq 0 ]
}

rp_schema_fragment() {
  local l path="" ln=0 n=0 skip=1 re
  re='^[[:space:]]*create[[:space:]]+((temp|temporary|virtual)[[:space:]]+)?table([[:space:]]|$)'
  [ -n "${2:-}" ] || return 125
  git -C "$1" rev-parse -q --verify "$2^{commit}" >/dev/null 2>&1 || return 125
  while IFS= read -r l; do
    case "$l" in
      '+++ b/'*) path=${l#+++ b/}
                 # A fragment the base does not have is new: any table may open there.
                 if git -C "$1" cat-file -e "$2:$path" 2>/dev/null; then skip=0; else skip=1; fi ;;
      '+++'*) skip=1 ;;
      '@@ '*) ln=${l#*+}; ln=${ln%% *}; ln=${ln%%,*} ;;
      +*) [ "$skip" = 0 ] || continue
          l=${l#+}
          if [[ ${l,,} =~ $re ]]; then
            echo "$path:$ln: schema-fragment: a new table goes in a new schema.d fragment"; n=$((n+1))
          fi
          ln=$((ln+1)) ;;
    esac
  done < <(git -C "$1" diff --no-renames --no-color -U0 "$2" -- 'worker/*/schema.d/*.sql' 2>/dev/null)
  [ "$n" -eq 0 ]
}

rp_index_on_create_table() {
  local l path="" ln=0 n=0 t k
  local ct_re='^[[:space:]]*create[[:space:]]+table[[:space:]]+(if[[:space:]]+not[[:space:]]+exists[[:space:]]+)?["`[]?([a-z_][a-z0-9_.]*)'
  local ix_re='create[[:space:]]+(unique[[:space:]]+)?index[[:space:]]+(if[[:space:]]+not[[:space:]]+exists[[:space:]]+)?[^[:space:]]+[[:space:]]+on[[:space:]]+["`[]?([a-z_][a-z0-9_.]*)'
  local ex_re='^[[:space:]]*--[[:space:]]*no-index:[[:space:]]*([a-z_][a-z0-9_.]*)[[:space:]]+[^[:space:]]'
  local -A at=() ok=()
  local -a order=()
  [ -n "${2:-}" ] || return 125
  git -C "$1" rev-parse -q --verify "$2^{commit}" >/dev/null 2>&1 || return 125
  while IFS= read -r l; do
    case "$l" in
      '+++ b/'*) path=${l#+++ b/} ;;
      '+++'*) path="" ;;
      '@@ '*) ln=${l#*+}; ln=${ln%% *}; ln=${ln%%,*} ;;
      +*) l=${l#+}; l=${l,,}
          if [[ $l =~ $ct_re ]]; then
            t=${BASH_REMATCH[2]##*.}
            [ -n "${at[$t]:-}" ] || order+=("$t")
            at[$t]="$path:$ln"
          fi
          [[ $l =~ $ix_re ]] && ok[${BASH_REMATCH[3]##*.}]=1
          [[ $l =~ $ex_re ]] && ok[${BASH_REMATCH[1]##*.}]=1
          ln=$((ln+1)) ;;
    esac
  done < <(git -C "$1" diff --no-renames --no-color -U0 "$2" -- '*.sql' 2>/dev/null)
  for k in "${order[@]}"; do
    [ -n "${ok[$k]:-}" ] && continue
    echo "${at[$k]}: index-on-create-table: table $k has no CREATE INDEX in this diff (iron law, BH-6730: every new table ships with the indexes its queries need; a handful-of-rows table carries -- no-index: $k <reason>)"
    n=$((n+1))
  done
  [ "$n" -eq 0 ]
}

# _rp_sql_norm — stdin SQL, lower case, `--` comments and quote marks removed.
_rp_sql_norm() { sed -e 's/--.*$//' -e 's/["`[]//g' -e 's/]//g' | tr '[:upper:]' '[:lower:]'; }

# _rp_sql_creates — the tables and views a normalized fragment creates, one per line.
_rp_sql_creates() {
  grep -oE 'create[[:space:]]+((temp|temporary|virtual)[[:space:]]+)?(table|view)[[:space:]]+(if[[:space:]]+not[[:space:]]+exists[[:space:]]+)?[a-z_][a-z0-9_.]*' \
    | sed -E 's/.*[[:space:]]//; s/.*\.//' | LC_ALL=C sort -u
}

rp_schema_fragment_name() {
  local f b n=0 re top txt mine after l lp at lt t
  re='^(20[2-9][0-9])(0[1-9]|1[0-2])(0[1-9]|[12][0-9]|3[01])([01][0-9]|2[0-3])[0-5][0-9]-[a-z]+-[0-9]+-[a-z0-9][a-z0-9_-]*\.sql$'
  [ -n "${2:-}" ] || return 125
  git -C "$1" rev-parse -q --verify "$2^{commit}" >/dev/null 2>&1 || return 125
  while IFS= read -r f; do
    [ -n "$f" ] || continue
    b=${f##*/}
    if [[ $b =~ ^[0-9]{4}-[a-z0-9][a-z0-9_-]*\.sql$ ]]; then
      # A new NNNN fragment is always a finding (BH-6192): a free number is
      # still a picked number. A reused base number names the base fragment.
      top=$(git -C "$1" ls-tree --name-only "$2" -- "${f%/*}/" 2>/dev/null | grep -F -- "/${b:0:4}-" | LC_ALL=C sort | head -n 1)
      if [ -n "$top" ]; then
        echo "$f: schema-fragment-name: number ${b:0:4} is already taken at the base by $top; name a new fragment <yyyymmddhhmm>-<ticket-key>-<name>.sql (the UTC minute you create it, then the key)"
      else
        echo "$f: schema-fragment-name: a new fragment is named <yyyymmddhhmm>-<ticket-key>-<name>.sql (the UTC minute you create it, then the key), never a picked number"
      fi
      n=$((n+1)); continue
    fi
    if ! [[ $b =~ $re ]]; then
      echo "$f: schema-fragment-name: a new fragment is named <yyyymmddhhmm>-<ticket-key>-<name>.sql (the UTC minute you create it, then the key), never a picked number"
      n=$((n+1)); continue
    fi
    # BH-7229: order is judged by dependency, not by stamp age. A stamp that
    # went stale only because main moved is clean; a use of a table that a
    # later-sorting fragment of the same worker creates is the real bug.
    [ -f "$1/$f" ] && [ -r "$1/$f" ] || continue
    txt=$(_rp_sql_norm < "$1/$f")
    mine=$(_rp_sql_creates <<<"$txt")
    after=""
    while IFS= read -r l; do
      [ -n "$l" ] || continue
      if [ -z "$after" ]; then [ "$l" = "$b" ] && after=1; continue; fi
      lp="${f%/*}/$l"; at=""
      git -C "$1" cat-file -e "$2:$lp" 2>/dev/null && at=1
      if [ -f "$1/$lp" ] && [ -r "$1/$lp" ]; then lt=$(_rp_sql_norm < "$1/$lp")
      elif [ -n "$at" ]; then lt=$(git -C "$1" show "$2:$lp" 2>/dev/null | _rp_sql_norm)
      else continue; fi
      while IFS= read -r t; do
        [ -n "$t" ] || continue
        grep -qxF -- "$t" <<<"$mine" && continue
        grep -qzE "(^|[^a-z0-9_])(from|join|on|into|update|table|references|exists)[[:space:]]+$t([^a-z0-9_]|\$)" <<<"$txt" || continue
        if [ -n "$at" ]; then
          echo "$f: schema-fragment-name: uses table $t, which $lp at the base creates and which sorts after this fragment; take a stamp later than ${l:0:12} (bin/prepush-gate.sh --restamp)"
        else
          echo "$f: schema-fragment-name: uses table $t, which $lp in this diff creates and which sorts after this fragment; give $lp an earlier stamp than this fragment"
        fi
        n=$((n+1)); break
      done < <(_rp_sql_creates <<<"$lt")
    done < <({ git -C "$1" ls-tree --name-only "$2" -- "${f%/*}/" 2>/dev/null | sed 's|.*/||'
               find "$1/${f%/*}" -maxdepth 1 -name '*.sql' 2>/dev/null | sed 's|.*/||'; } | grep '\.sql$' | LC_ALL=C sort -u)
  done < <({ git -C "$1" diff --no-renames --name-only --diff-filter=A "$2" -- 'worker/*/schema.d/*' 2>/dev/null
             git -C "$1" ls-files --others --exclude-standard -- 'worker/*/schema.d/*' 2>/dev/null; } | LC_ALL=C sort -u)
  [ "$n" -eq 0 ]
}

rp_discipline_dupes() {
  local f="$1/prompts/build-discipline.md"
  [ -f "$f" ] || return 0
  awk '
    match($0, /^- \*\*D[0-9]+ /) {
      d = substr($0, 6, RLENGTH - 6) + 0
      if (d in first) { print "prompts/build-discipline.md:" NR ": duplicate D" d " (first at line " first[d] ")"; n++ }
      else first[d] = NR
    }
    END { exit n > 0 }' "$f"
}

# _rp_el_lines — a -U0 diff on stdin as `+<TAB><path><TAB><new line><TAB><text>`
# and `-<TAB><path><TAB>0<TAB><text>`. The `---`/`+++` headers are read only
# before a file's first hunk, so a removed line that starts with `--` is a line.
_rp_el_lines() {
  awk '
    /^diff --git / { hdr = 1; next }
    hdr && /^\+\+\+ / { p = substr($0, 5); sub(/^b\//, "", p); next }
    /^@@ / { hdr = 0; s = $3; sub(/^\+/, "", s); split(s, a, ","); ln = a[1] + 0; next }
    hdr { next }
    /^\+/ { printf "+\t%s\t%d\t%s\n", p, ln, substr($0, 2); ln++; next }
    /^-/ { printf "-\t%s\t0\t%s\n", p, substr($0, 2); next }'
}

# _rp_el_validate <file> — one reason per line for every defect of the limits file.
_rp_el_validate() {
  jq -r '
    def bad($i; $m): "row \($i + 1): \($m)";
    if type != "array" then "the file is not a JSON array"
    else
      ( to_entries[] | .key as $i | .value as $r |
        if ($r | type) != "object" then bad($i; "is not an object")
        else
          ($r.count // "lines") as $c |
          ( if ($r.id | type) != "string" then bad($i; "id is missing or not a string")
            elif ($r.id | test("^[a-z0-9-]+$") | not) then bad($i; "id \($r.id | tojson) is not [a-z0-9-]+")
            else empty end ),
          ( if ($r.mode | IN("block", "report") | not) then bad($i; "unknown mode \($r.mode | tojson) (block or report)")
            else empty end ),
          ( if ($c | IN("lines", "new-files", "long-functions", "long-files") | not)
            then bad($i; "unknown count \($c | tojson) (lines, new-files, long-functions or long-files)")
            elif $r.mode == "block" and $c != "lines" then bad($i; "a block row counts lines, not \($c)")
            else empty end ),
          ( if ($r.paths | type) != "array" or ($r.paths | length) == 0
               or any($r.paths[]; type != "string" or . == "")
            then bad($i; "paths must be a non-empty array of globs") else empty end ),
          ( if ($c == "lines" or $c == "long-functions") and (($r.pattern | type) != "string" or $r.pattern == "")
            then bad($i; "pattern is missing")
            elif ($r.pattern | type) == "string" and ($r.pattern | test("[\n\r\u001e\u001f]"))
            then bad($i; "pattern is not one line") else empty end ),
          ( if $r.mode == "block" and (($r.fix | type) != "string" or $r.fix == "")
            then bad($i; "a block row needs a fix sentence") else empty end ),
          ( if ($c == "long-functions" or $c == "long-files")
               and (($r.min_lines | type) != "number" or $r.min_lines < 1 or ($r.min_lines | floor) != $r.min_lines)
            then bad($i; "min_lines must be an integer of 1 or more") else empty end )
        end ),
      ( [ .[] | objects | .id | strings ] | group_by(.) | map(select(length > 1) | .[0])[]
        | "duplicate id \(tojson)" )
    end' "$1"
}

# _rp_el_long_fns <tree> <path> <min> <line...> — the added openers in the HEAD
# file whose body is <min> lines or more: `<path>:<line>: <name> <len> lines`.
_rp_el_long_fns() {
  local tree="$1" p="$2" min="$3"; shift 3
  git -C "$tree" show "HEAD:$p" 2>/dev/null | awk -v p="$p" -v min="$min" -v want=" $* " '
    {
      for (k in open) if (substr($0, 1, length(ind[k])) == ind[k] && substr($0, length(ind[k]) + 1, 1) == "}") {
        if (NR - k + 1 >= min) print p ":" k ": " nm[k] " " (NR - k + 1) " lines"
        delete open[k]
      }
    }
    index(want, " " NR " ") {
      s = $0; sub(/^[ \t]*/, "", s); sub(/^function[ \t]+/, "", s); sub(/[ \t({].*/, "", s)
      if ($0 ~ /\}[ \t]*$/) { if (1 >= min) print p ":" NR ": " s " 1 lines"; next }
      match($0, /^[ \t]*/); ind[NR] = substr($0, 1, RLENGTH); nm[NR] = s; open[NR] = 1
    }'
}

rp_estate_limits() {
  local tree="$1" base="${2:-}" rel=catalog/estate-limits.json
  local f="$1/catalog/estate-limits.json" err rows mb row l c p ln text n i rc=0
  local id mode count minl pat fix pstr sign rest added removed net msg ml aid why
  local are='^ESTATE-ALLOW:[[:space:]]+([a-z0-9-]+)[[:space:]]+([^[:space:]].*)$'
  local -a ids=() modes=() counts=() mins=() pats=() fixes=() pstrs=() ps=() parts=() hits=() opens=()
  local -A blk=() allowed=() fnl=()
  if [ ! -f "$f" ]; then echo "estate-limits: $tree has no $rel; nothing to judge" >&2; return 0; fi
  command -v jq >/dev/null 2>&1 || { echo "estate-limits: $rel: jq is not installed, so the limits cannot be read"; return 2; }
  if ! err=$(jq empty "$f" 2>&1); then
    echo "estate-limits: $rel: $(printf '%s' "$err" | tr '\n' ' ')"; return 2
  fi
  if ! err=$(_rp_el_validate "$f" 2>&1); then
    echo "estate-limits: $rel: could not validate: $(printf '%s' "$err" | tr '\n' ' ')"; return 2
  fi
  if [ -n "$err" ]; then
    while IFS= read -r l; do echo "estate-limits: $rel: $l"; done <<<"$err"
    return 2
  fi
  rows=$(jq -r '.[] | [.id, .mode, (.count // "lines"), ((.min_lines // 0) | tostring), (.pattern // ""),
                       (.fix // ""), (.paths | join("\u001e"))] | join("\u001f")' "$f") || {
    echo "estate-limits: $rel: could not read the rows"; return 2; }
  while IFS=$'\x1f' read -r id mode count minl pat fix pstr; do
    if [ -n "$pat" ]; then
      [[ "" =~ $pat ]]
      if [ $? -eq 2 ]; then echo "estate-limits: $rel: $id: pattern is not a valid extended regex: $pat"; return 2; fi
    fi
    ids+=("$id"); modes+=("$mode"); counts+=("$count"); mins+=("$minl"); pats+=("$pat"); fixes+=("$fix"); pstrs+=("$pstr")
    [ "$mode" = block ] && blk[$id]=$(( ${#ids[@]} - 1 ))
  done <<<"$rows"

  [ -n "$base" ] || { echo "estate-limits: no base given, so the merge-base cannot be computed"; return 2; }
  git -C "$tree" rev-parse -q --verify "$base^{commit}" >/dev/null 2>&1 \
    || { echo "estate-limits: base $base does not resolve to a commit in $tree"; return 2; }
  mb=$(git -C "$tree" merge-base "$base" HEAD 2>/dev/null) \
    || { echo "estate-limits: no merge-base of $base and HEAD in $tree"; return 2; }

  # _rp_el_ps <i> — the pathspecs of row i, into ps.
  _rp_el_ps() { ps=(); IFS=$'\x1e' read -ra parts <<<"${pstrs[$1]}"; for p in "${parts[@]}"; do ps+=(":(glob)$p"); done; }
  # _rp_el_diff <i> <git args...> — the -U0 lines of row i's paths.
  _rp_el_diff() { local j="$1"; shift; _rp_el_ps "$j"
    git -C "$tree" -c core.quotePath=false "$@" --no-renames --no-color --no-ext-diff -U0 -- "${ps[@]}" | _rp_el_lines; }

  # The allows: one pass over the non-merge commits of the range.
  while IFS= read -r c; do
    [ -n "$c" ] || continue
    msg=$(git -C "$tree" log -1 --format=%B "$c" 2>/dev/null)
    while IFS= read -r ml; do
      [[ $ml =~ $are ]] || continue
      aid=${BASH_REMATCH[1]}; why=${BASH_REMATCH[2]}; n=0
      if [ -n "${blk[$aid]:-}" ]; then
        i=${blk[$aid]}
        while IFS= read -r l; do
          [ "${l:0:1}" = + ] || continue
          text=${l#*$'\t'}; text=${text#*$'\t'}; text=${text#*$'\t'}
          [[ $text =~ ${pats[$i]} ]] && { n=1; break; }
        done < <(_rp_el_diff "$i" show --format= "$c")
      fi
      if [ "$n" = 1 ]; then allowed[$aid]=1; echo "estate-limits: allow: $aid ${c:0:12}: $why" >&2
      else echo "estate-limits: allow unused: $aid ${c:0:12}" >&2; fi
    done <<<"$msg"
  done < <(git -C "$tree" rev-list --no-merges "$mb..HEAD" 2>/dev/null)

  for i in "${!ids[@]}"; do
    id=${ids[$i]}; pat=${pats[$i]}
    case "${modes[$i]}:${counts[$i]}" in
      block:lines)
        added=0; removed=0; hits=()
        while IFS= read -r l; do
          sign=${l:0:1}; rest=${l:2}; p=${rest%%$'\t'*}; rest=${rest#*$'\t'}; ln=${rest%%$'\t'*}; text=${rest#*$'\t'}
          [[ $text =~ $pat ]] || continue
          if [ "$sign" = + ]; then
            added=$((added + 1)); text=${text#"${text%%[![:space:]]*}"}
            hits+=("$p:$ln: estate-limits: $id: ${text:0:200}")
          else removed=$((removed + 1)); fi
        done < <(_rp_el_diff "$i" diff "$mb" HEAD)
        net=$((added - removed))
        if [ "$net" -gt 0 ] && [ -n "${allowed[$id]:-}" ]; then
          echo "estate-limits: $id: +$net (added $added, removed $removed), allowed by ESTATE-ALLOW" >&2
        elif [ "$net" -gt 0 ]; then
          printf '%s\n' "${hits[@]}"
          echo "estate-limits: $id: +$net (added $added, removed $removed). Fix: ${fixes[$i]}"
          rc=1
        fi ;;
      report:lines)
        n=0
        while IFS= read -r l; do
          text=${l#*$'\t'}; text=${text#*$'\t'}; text=${text#*$'\t'}
          [[ $text =~ $pat ]] || continue
          [ "${l:0:1}" = + ] && n=$((n + 1)) || n=$((n - 1))
        done < <(_rp_el_diff "$i" diff "$mb" HEAD)
        echo "estate-limits: report: $id +$n" >&2 ;;
      report:new-files|report:long-files)
        _rp_el_ps "$i"; n=0; hits=()
        while IFS= read -r p; do
          [ -n "$p" ] || continue
          if [ "${counts[$i]}" = new-files ]; then n=$((n + 1)); continue; fi
          ln=$(git -C "$tree" show "HEAD:$p" 2>/dev/null | wc -l)
          [ "$ln" -ge "${mins[$i]}" ] && { n=$((n + 1)); hits+=("$p:1: ${p##*/} $ln lines"); }
        done < <(git -C "$tree" -c core.quotePath=false diff --no-renames --name-only --diff-filter=A "$mb" HEAD -- "${ps[@]}")
        echo "estate-limits: report: $id +$n" >&2
        [ "${#hits[@]}" -gt 0 ] && printf '%s\n' "${hits[@]}" >&2 ;;
      report:long-functions)
        fnl=(); hits=()
        while IFS= read -r l; do
          [ "${l:0:1}" = + ] || continue
          rest=${l:2}; p=${rest%%$'\t'*}; rest=${rest#*$'\t'}; ln=${rest%%$'\t'*}; text=${rest#*$'\t'}
          [[ $text =~ $pat ]] && fnl[$p]+=" $ln"
        done < <(_rp_el_diff "$i" diff "$mb" HEAD)
        for p in "${!fnl[@]}"; do
          read -ra opens <<<"${fnl[$p]}"
          while IFS= read -r l; do hits+=("$l"); done < <(_rp_el_long_fns "$tree" "$p" "${mins[$i]}" "${opens[@]}")
        done
        echo "estate-limits: report: $id +${#hits[@]}" >&2
        [ "${#hits[@]}" -gt 0 ] && printf '%s\n' "${hits[@]}" | LC_ALL=C sort >&2 ;;
    esac
  done
  unset -f _rp_el_ps _rp_el_diff
  return "$rc"
}

rp_soak_static() {
  local tree="$1" base="${2:-}" here
  here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || return 125
  [ -n "$base" ] || return 125
  git -C "$tree" rev-parse -q --verify "$base^{commit}" >/dev/null 2>&1 || return 125
  git -C "$tree" merge-base "$base" HEAD >/dev/null 2>&1 || return 125
  # shellcheck source=bin/lib/soak-static.sh
  . "$here/soak-static.sh" || return 125
  # shellcheck source=bin/lib/soak-select.sh
  . "$here/soak-select.sh" || return 125
  ( cd "$tree" || exit 125
    found=0 unread=0
    sel=$(soak_select "$base") || { echo "soak-static: git could not read the diff of $base...HEAD" >&2; exit 125; }
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      out=$(soak_static_check "$f" "$base"); rc=$?
      case "$rc" in
        0) ;;
        1) c='#'; case "$f" in *.js|*.ts) c='//' ;; esac
           found=1
           while IFS= read -r l; do
             l=${l#soak: static: }
             echo "${l#* }: soak: static: ${l%% *}. Fix the line, or if it must stay, end it with \"$c soak-ok: <reason>\". \"$c determinism: ok <reason>\" does not count for this check; one line can carry both markers."
           done <<<"$out" ;;
        *) unread=1; printf '%s\n' "$out" >&2 ;;
      esac
    done <<<"$sel"
    [ "$found" = 0 ] || exit 1
    [ "$unread" = 0 ] || exit 125
    exit 0 )
}
