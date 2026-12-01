#!/bin/bash
# tests/lib/gh-rest-stub.bh-10688.sh — ONE shared `gh` fake for every suite that
# would otherwise write its own `cat > "$T/fakebin/gh" <<EOF … case "$*" in …`.
# Sourced, never executed. It sits beside tests/lib/gh-rest-stub.sh and reuses
# that file's `-i` envelope (_ghs_send). gh_rest_stub and its _ghs_* helpers do
# not change.
#
# THE API (prefix ghfake_; ghf_ is taken by tests/lib/git-history-full.bh-9733.sh):
#
#   ghfake_install <path> [--log <file>] [--log-format <fmt>] [--then-rc <n>]
#                         [--api-only <rc>]
#       Writes an executable `gh` at <path> and an empty route table beside it,
#       in the hidden dir <dir>/.<name>.ghfake.d/ (a glob over <dir> does not
#       see it). A second install on the same path empties the table, as a
#       second `cat >` emptied the inline fake.
#       --log        every call appends `printf <fmt> "$*"` to <file> (default
#                    fmt '%s\n'), BEFORE route matching, so an unrouted call
#                    is in the log too.
#       --then-rc    the rc when a matched route ends with no --rc (the inline
#                    `exit 0` after `esac`). With no --then-rc the rc is the
#                    rc of the route's last action, as in bash.
#       --api-only   a call whose first arg is not `api` exits with this rc and
#                    prints nothing (the inline `[ "${1:-}" = api ] || exit 1`).
#
#   ghfake_route <path> [--padded] <case-pattern> [actions…]
#       One route on the whole argv. The pattern is a `case` pattern, matched
#       against "$*" (with --padded: " $* "), with case semantics: quotes,
#       `|` alternatives and globs work as in the inline fake. First match
#       wins, in call order.
#
#   ghfake_api <path> <METHOD|*> <path-glob> [actions…]
#       One route on `gh api` method and path. The endpoint is the first
#       non-flag arg after `api`, with the leading `/` and the `?query`
#       removed. The method is -X/--method, else POST when -f/-F/--field/
#       --raw-field/--input is given, else GET.
#
#   ACTIONS, run in order:
#       --out <text>    echo <text>          --outn <text>  echo -n <text>
#       --err <text>    echo <text> >&2      --errn <text>  echo -n <text> >&2
#       --printf <fmt> [--with <arg>]…       printf <fmt> <args…>
#       --errf <fmt> [--with <arg>]…         the same, on stderr
#                       An arg may also be --with-cat-or <file> <default>:
#                       the value of "$(cat <file> 2>/dev/null || echo
#                       <default>)", read at CALL time (trailing newlines
#                       stripped, as in the command substitution).
#       --restpr [--with <arg>]…             restpr <args…>, the REST answer
#                       helper (tests/lib/rest-emit.sh) the suite copied onto
#                       PATH. Its rc is the action's rc. Absent from PATH: rc
#                       127 and bash's "command not found", as inline.
#       --json <text>   the body, newline added
#       --cat <file>    cat <file> at CALL time; --cat-q <file> adds 2>/dev/null
#       --rc <n>        exit <n> now
#       --rc-file <file> <default>      exit "$(cat <file> 2>/dev/null || echo <default>)"
#       --status <n>    the HTTP status. With -i/--include in argv the route
#                       prints the envelope (status line, blank line) first.
#                       Without it, a status >= 400 prints `gh: HTTP <n> (stub)`
#                       on stderr and the rc is 1, as real `gh api` does.
#       --status-file <file> <default>  the status, read at CALL time
#       --log <file> <fmt>   printf <fmt> "$*" >> <file> (a per-route record)
#       --touch <file>  touch <file>         --truncate <file>  : > <file>
#       --true          a no-op with rc 0 (`true`, `:`)
#       --cat-or <file> <text>          cat <file> 2>/dev/null || echo <text>
#       --if <op> <file> <actions…> [--else <actions…>] --fi
#                       run the first actions when `[ <op> <file> ]` is true,
#                       the --else actions when it is false. <op> is one of
#                       -f -e -s -r -d. The rc is the test's rc until a run
#                       action sets it, so `[ -f F ] && exit 3` is
#                       `--if -f F --rc 3 --fi` (rc 1 when F is absent). No
#                       nesting, and no --status/--status-file inside: the
#                       fake exits 96 on either, on a bad op, and on an
#                       unpaired --if/--else/--fi, before any output.
#   A <file> argument expands $NAME and ${NAME} from the environment at CALL
#   time, so a quoted inline fake's "$HARNESS/gh-calls.txt" stays a call-time
#   read. No other argument is expanded.
#
#   ghfake_check <path>
#       Prints `FAIL: gh-fake: unrouted call: <line>` for each unrouted call
#       and returns 1; else returns 0. A suite whose code under test swallows
#       a failed `gh` calls it to fail by name.
#
# THE UNKNOWN-ROUTE RULE. A call that no route matches never answers empty:
# the fake prints `gh-fake: no route for: <METHOD> <path> (argv: <argv>)` (for
# a call that is not `gh api`: `gh-fake: no route for: <argv>`) on stderr,
# appends that line to the route dir's `unrouted` file, prints nothing on
# stdout and exits 97. A fake that wants a fall-through answer says so with an
# explicit last `ghfake_route <path> '*'`. Exit 98: the fake could not source
# this library.
#
# bin/gh-fake-codemod.py writes these calls in place of an inline fake.

# The `-i` envelope and its helpers. Sourcing defines functions only.
# shellcheck source=gh-rest-stub.sh
# No external command runs at source time: the lane under test may call gh
# with a PATH that holds only its fake bin dir.
_ghfake_lib="${BASH_SOURCE[0]}"
case "$_ghfake_lib" in */*) ;; *) _ghfake_lib="./$_ghfake_lib" ;; esac
. "${_ghfake_lib%/*}/gh-rest-stub.sh" || return 1

# _ghfake_abs <path> — the absolute path, with no external command.
_ghfake_abs() {
  local p="$1" dir=. base="$1"
  case "$p" in */*) dir="${p%/*}"; base="${p##*/}"; [ -n "$dir" ] || dir=/ ;; esac
  dir=$(cd "$dir" 2>/dev/null && pwd) || return 1
  printf '%s/%s' "${dir%/}" "$base"
}
_ghfake_dir() { local a="$1"; printf '%s/.%s.ghfake.d' "${a%/*}" "${a##*/}"; }

# _ghfake_x <text> — expand $NAME / ${NAME} from the environment (file args).
_ghfake_x() {
  local s="$1" out="" n
  while [[ $s =~ ^([^\$]*)\$(\{([A-Za-z_][A-Za-z0-9_]*)\}|([A-Za-z_][A-Za-z0-9_]*))(.*)$ ]]; do
    n="${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
    out+="${BASH_REMATCH[1]}${!n:-}"
    s="${BASH_REMATCH[5]}"
  done
  printf '%s' "$out$s"
}

# _ghfake_put <file> <field>… — one NUL-separated record.
_ghfake_put() {
  local f="$1"; shift
  printf '%s\0' "$@" > "$f"
}

ghfake_install() {
  local p="${1:?ghfake_install: path}"; shift
  local log="" fmt='%s\n' thenrc="" apionly=""
  while [ $# -gt 0 ]; do
    case "$1" in
      --log) log="$2"; shift 2 ;;
      --log-format) fmt="$2"; shift 2 ;;
      --then-rc) thenrc="$2"; shift 2 ;;
      --api-only) apionly="$2"; shift 2 ;;
      *) echo "ghfake_install: unknown option: $1" >&2; return 2 ;;
    esac
  done
  local abs d lib
  abs=$(_ghfake_abs "$p") || { echo "ghfake_install: no dir for $p" >&2; return 2; }
  d=$(_ghfake_dir "$abs")
  lib=$(_ghfake_abs "$_ghfake_lib") || return 2
  rm -rf "$d" && mkdir -p "$d" || return 2
  _ghfake_put "$d/conf" log "$log" fmt "$fmt" then "$thenrc" apionly "$apionly"
  printf '#!/bin/bash\n. %q || exit 98\nghfake_dispatch %q "$@"\n' "$lib" "$d" > "$abs" || return 2
  chmod +x "$abs"
}

_ghfake_add() {
  local p="$1"; shift
  local d f n=0
  d=$(_ghfake_dir "$(_ghfake_abs "$p")")
  [ -d "$d" ] || { echo "ghfake: no fake installed at $p (call ghfake_install first)" >&2; return 2; }
  for f in "$d"/r[0-9]*; do [ -f "$f" ] && n=$((n + 1)); done
  _ghfake_put "$d/r$(printf '%05d' $((n + 1)))" "$@"
}

ghfake_route() {
  local p="${1:?ghfake_route: path}"; shift
  local kind=case
  [ "${1:-}" = --padded ] && { kind=padded; shift; }
  [ $# -ge 1 ] || { echo "ghfake_route: pattern missing" >&2; return 2; }
  _ghfake_add "$p" "$kind" "$@"
}

ghfake_api() {
  local p="${1:?ghfake_api: path}"; shift
  [ $# -ge 2 ] || { echo "ghfake_api: METHOD and path-glob missing" >&2; return 2; }
  _ghfake_add "$p" api "$@"
}

ghfake_check() {
  local d; d=$(_ghfake_dir "$(_ghfake_abs "$1")")
  [ -s "$d/unrouted" ] || return 0
  local l
  while IFS= read -r l; do printf 'FAIL: gh-fake: unrouted call: %s\n' "$l"; done < "$d/unrouted"
  return 1
}

# _ghfake_match <pattern> <subject> — case semantics, the pattern as written.
_ghfake_match() {
  local __s="$2"
  eval "case \"\$__s\" in $1) return 0 ;; esac"
  return 1
}

# _ghfake_run <action>… — runs one matched route and exits the fake.
# Reads _gf_inc, _gf_argv and _gf_then from ghfake_dispatch.
_ghfake_run() {
  local -a A=("$@")
  local i=0 n=${#A[@]} st="" last=0 sent=0 fmt
  local inif=0 skip=0 hit=0
  local -a W
  # The status first: the envelope must come before any body byte. The same
  # pass checks the --if blocks, so a bad route prints nothing.
  while [ "$i" -lt "$n" ]; do
    case "${A[i]}" in
      --status|--status-file)
        [ "$inif" = 1 ] && { echo "gh-fake: --status inside --if" >&2; exit 96; }
        if [ "${A[i]}" = --status ]; then st="${A[i+1]}"; i=$((i + 2))
        else st=$(cat "$(_ghfake_x "${A[i+1]}")" 2>/dev/null || echo "${A[i+2]}"); i=$((i + 3)); fi ;;
      --if)
        [ "$inif" = 1 ] && { echo "gh-fake: nested --if" >&2; exit 96; }
        case "${A[i+1]:-}" in -f|-e|-s|-r|-d) ;; *) echo "gh-fake: bad test op: ${A[i+1]:-}" >&2; exit 96 ;; esac
        inif=1; i=$((i + 3)) ;;
      --else) [ "$inif" = 1 ] || { echo "gh-fake: --else with no --if" >&2; exit 96; }; i=$((i + 1)) ;;
      --fi) [ "$inif" = 1 ] || { echo "gh-fake: --fi with no --if" >&2; exit 96; }; inif=0; i=$((i + 1)) ;;
      --rc-file|--log|--cat-or|--with-cat-or) i=$((i + 3)) ;;
      --true|--restpr) i=$((i + 1)) ;;
      *) i=$((i + 2)) ;;
    esac
  done
  [ "$inif" = 1 ] && { echo "gh-fake: --if with no --fi" >&2; exit 96; }
  if [ -n "$st" ] && [ "$_gf_inc" = 1 ]; then _ghs_send "$st" ""; sent=1; fi
  i=0
  while [ "$i" -lt "$n" ]; do
    # In the branch of an --if that does not run: step over each action.
    if [ "$skip" = 1 ]; then
      case "${A[i]}" in
        --else|--fi) ;;
        --printf|--errf)
          i=$((i + 2))
          while [ "$i" -lt "$n" ]; do
            case "${A[i]}" in --with) i=$((i + 2)) ;; --with-cat-or) i=$((i + 3)) ;; *) break ;; esac
          done
          continue ;;
        --rc-file|--log|--cat-or) i=$((i + 3)); continue ;;
        --true|--restpr) i=$((i + 1)); continue ;;
        *) i=$((i + 2)); continue ;;
      esac
    fi
    case "${A[i]}" in
      --if)
        test "${A[i+1]}" "$(_ghfake_x "${A[i+2]}")"; hit=$?; last=$hit
        [ "$hit" = 0 ] && skip=0 || skip=1
        i=$((i + 3)) ;;
      --else) [ "$hit" = 0 ] && skip=1 || skip=0; i=$((i + 1)) ;;
      --fi) skip=0; i=$((i + 1)) ;;
      --cat-or)
        cat "$(_ghfake_x "${A[i+1]}")" 2>/dev/null || printf '%s\n' "${A[i+2]}"
        last=$?; i=$((i + 3)) ;;
      --out|--json) printf '%s\n' "${A[i+1]}"; last=$?; i=$((i + 2)) ;;
      --outn) printf '%s' "${A[i+1]}"; last=$?; i=$((i + 2)) ;;
      --err) printf '%s\n' "${A[i+1]}" >&2; last=$?; i=$((i + 2)) ;;
      --errn) printf '%s' "${A[i+1]}" >&2; last=$?; i=$((i + 2)) ;;
      --printf|--errf)
        local to="${A[i]}"
        fmt="${A[i+1]}"; i=$((i + 2)); W=()
        while [ "$i" -lt "$n" ]; do
          case "${A[i]}" in
            --with) W+=("${A[i+1]}"); i=$((i + 2)) ;;
            --with-cat-or)
              W+=("$(cat "$(_ghfake_x "${A[i+1]}")" 2>/dev/null || printf '%s\n' "${A[i+2]}")"); i=$((i + 3)) ;;
            *) break ;;
          esac
        done
        if [ "$to" = --errf ]; then printf -- "$fmt" "${W[@]}" >&2; else printf -- "$fmt" "${W[@]}"; fi
        last=$? ;;
      --restpr)
        i=$((i + 1)); W=()
        while [ "$i" -lt "$n" ] && [ "${A[i]}" = --with ]; do W+=("${A[i+1]}"); i=$((i + 2)); done
        restpr "${W[@]}"; last=$? ;;
      --cat) cat "$(_ghfake_x "${A[i+1]}")"; last=$?; i=$((i + 2)) ;;
      --cat-q) cat "$(_ghfake_x "${A[i+1]}")" 2>/dev/null; last=$?; i=$((i + 2)) ;;
      --rc) exit "${A[i+1]}" ;;
      --rc-file) exit "$(cat "$(_ghfake_x "${A[i+1]}")" 2>/dev/null || echo "${A[i+2]}")" ;;
      --status|--status-file) [ "${A[i]}" = --status ] && i=$((i + 2)) || i=$((i + 3)) ;;
      --log) printf -- "${A[i+2]}" "$_gf_argv" >> "$(_ghfake_x "${A[i+1]}")"; last=$?; i=$((i + 3)) ;;
      --touch) touch "$(_ghfake_x "${A[i+1]}")"; last=$?; i=$((i + 2)) ;;
      --truncate) : > "$(_ghfake_x "${A[i+1]}")"; last=$?; i=$((i + 2)) ;;
      --true) last=0; i=$((i + 1)) ;;
      *) echo "gh-fake: unknown action: ${A[i]}" >&2; exit 96 ;;
    esac
  done
  if [ -n "$st" ] && [ "$sent" = 0 ] && [ "$st" -ge 400 ] 2>/dev/null; then
    echo "gh: HTTP $st (stub)" >&2
    exit 1
  fi
  [ -n "$_gf_then" ] && exit "$_gf_then"
  exit "$last"
}

# ghfake_dispatch <route-dir> <argv…> — the body of every installed fake.
ghfake_dispatch() {
  local d="$1"; shift
  local _gf_argv="$*" _gf_then="" _gf_inc=0 log="" fmt='%s\n' apionly="" k v
  if [ -f "$d/conf" ]; then
    while IFS= read -r -d '' k && IFS= read -r -d '' v; do
      case "$k" in
        log) log="$v" ;; fmt) fmt="$v" ;; then) _gf_then="$v" ;; apionly) apionly="$v" ;;
      esac
    done < "$d/conf"
  fi
  [ -n "$log" ] && printf -- "$fmt" "$_gf_argv" >> "$(_ghfake_x "$log")"
  if [ -n "$apionly" ] && [ "${1:-}" != api ]; then exit "$apionly"; fi

  local isapi=0 method="" ep="" body=0 a
  local -a rest=("$@")
  for a in "$@"; do case "$a" in -i|--include) _gf_inc=1 ;; esac; done
  if [ "${1:-}" = api ]; then
    isapi=1
    local j=1 m=${#rest[@]}
    while [ "$j" -lt "$m" ]; do
      a="${rest[j]}"
      case "$a" in
        -X|--method) method="${rest[j+1]:-}"; j=$((j + 2)) ;;
        --method=*) method="${a#--method=}"; j=$((j + 1)) ;;
        -f|-F|--field|--raw-field|--input) body=1; j=$((j + 2)) ;;
        --field=*|--raw-field=*|--input=*) body=1; j=$((j + 1)) ;;
        -H|--header|-q|--jq|-t|--template|--hostname|--cache|-p|--preview) j=$((j + 2)) ;;
        -*) j=$((j + 1)) ;;
        *) [ -z "$ep" ] && ep="$a"; j=$((j + 1)) ;;
      esac
    done
    ep="${ep#/}"; ep="${ep%%\?*}"
    [ -n "$method" ] || { [ "$body" = 1 ] && method=POST || method=GET; }
  fi

  local f
  local -a R
  for f in "$d"/r[0-9]*; do
    [ -f "$f" ] || continue
    mapfile -d '' -t R < "$f"
    case "${R[0]}" in
      case)   _ghfake_match "${R[1]}" "$_gf_argv" && _ghfake_run "${R[@]:2}" ;;
      padded) _ghfake_match "${R[1]}" " $_gf_argv " && _ghfake_run "${R[@]:2}" ;;
      api)
        [ "$isapi" = 1 ] || continue
        [ "${R[1]}" = '*' ] || [ "${R[1]}" = "$method" ] || continue
        # shellcheck disable=SC2053  # the route's path is a glob on purpose
        [[ $ep == ${R[2]} ]] && _ghfake_run "${R[@]:3}" ;;
    esac
  done
  local msg
  if [ "$isapi" = 1 ]; then msg="gh-fake: no route for: $method $ep (argv: $_gf_argv)"
  else msg="gh-fake: no route for: $_gf_argv"; fi
  printf '%s\n' "$msg" >&2
  printf '%s\n' "$msg" >> "$d/unrouted"
  exit 97
}
