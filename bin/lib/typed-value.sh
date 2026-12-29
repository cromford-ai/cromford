#!/bin/bash
# bin/lib/typed-value.sh — typed checks for a value that came from outside: a
# settings row, a PR field, an API answer (BH-11961). Sourced, never executed.
# Functions only, no fork, bash 3.2 safe (each regex sits in a variable).
# bin/lib/lane-gate.sh sources it, so every lane that sources the gate has it.
#
# WHY. Bash runs code in an arithmetic context: $(( X * 2 )) with X set to
# `a[$(cmd)]` runs cmd, and so do [ -v ], printf -v and ${!X}. A line-based
# grep passes "1<newline>$(cmd)". So each type matches the WHOLE value, and a
# value with a newline or another control character fails for every type.
#
# tv_is <type> <value> [allowed...]   rc 0 when <value> is a <type>, else 1
#   int    -?(0|[1-9] and up to 14 more digits). `08` fails: bash reads octal.
#   float  an int with an optional .1 to 9 digits
#   enum   equal to one of [allowed...]; with no list, always 1
#   slug   letters, digits, `.`, `_`, `-`; starts with a letter or a digit; at
#          most 128 characters; no `..`
#   path   letters, digits and ._/@+- ; no `..` segment, no leading `-`
#   sha40  40 lower-case hex digits
#   url    https, a host, an optional port and a plain path; no user, no query,
#          at most 300 characters
#   An unknown type is rc 1.
# tv_or <type> <value> <default> [allowed...]    print the value or the default
# tv_env <type> <NAME> <default> [allowed...]    check the variable NAME in place
#   An unset or empty variable takes the default with no message. A bad value
#   takes the default and writes one stderr line with the name and the type,
#   NEVER the value. A NAME that is not a shell name is rc 2 and sets nothing.
#   The default is the caller's own constant and is not checked.

tv_is() {
  local LC_ALL=C   # ranges and [:cntrl:] are ASCII, whatever the caller's locale
  local t="${1:-}" v="${2-}" re="" w
  [[ $v == *[[:cntrl:]]* ]] && return 1
  case "$t" in
    int)   re='^-?(0|[1-9][0-9]{0,14})$' ;;
    float) re='^-?(0|[1-9][0-9]{0,14})(\.[0-9]{1,9})?$' ;;
    enum)
      [ "$#" -gt 2 ] || return 1
      shift 2
      for w in "$@"; do [ "$v" = "$w" ] && return 0; done
      return 1 ;;
    slug)
      re='^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$'
      case "$v" in *..*) return 1 ;; esac ;;
    path)
      re='^[A-Za-z0-9._/@+-]+$'
      case "$v" in -*) return 1 ;; esac
      case "/$v/" in */../*) return 1 ;; esac ;;
    sha40) re='^[0-9a-f]{40}$' ;;
    url)
      re='^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._~/-]*)?$'
      [ "${#v}" -le 300 ] || return 1 ;;
    *) return 1 ;;
  esac
  [[ $v =~ $re ]]
}

tv_or() {
  local t="${1:-}" v="${2-}" d="${3-}"
  if [ "$#" -gt 3 ]; then shift 3; else set --; fi
  if tv_is "$t" "$v" "$@"; then printf '%s' "$v"; else printf '%s' "$d"; fi
}

# _tv_name <NAME> — a shell name. ${!NAME} and printf -v both evaluate an array
# subscript, so nothing else may reach them. The locals of tv_env start with
# `_tv_`, so such a name is refused too: it would set the local, not the caller's.
_tv_name() {
  local LC_ALL=C re='^[A-Za-z_][A-Za-z0-9_]*$'
  case "$1" in _tv_*) return 1 ;; esac
  [[ $1 =~ $re ]]
}

tv_env() {
  local _tv_t="${1:-}" _tv_n="${2-}" _tv_d="${3-}"
  _tv_name "$_tv_n" || { echo "typed-value: tv_env: not a variable name" >&2; return 2; }
  if [ "$#" -gt 3 ]; then shift 3; else set --; fi
  if [ -n "${!_tv_n:-}" ]; then
    tv_is "$_tv_t" "${!_tv_n}" "$@" && return 0
    echo "typed-value: $_tv_n is not a valid $_tv_t, the default is used" >&2
  fi
  printf -v "$_tv_n" '%s' "$_tv_d"
}
