#!/bin/bash
# shellcheck shell=bash
# bin/lib/envbundle-allow.sh — the project names that may go to a builder
# (BH-11972, F112). A builder runs repository code, so <project>.env is filtered
# on the hub, after the extract: a cached extract (BH-9889) is filtered too.
#
# Sourced, never executed. Functions only.
#
#   envbundle_name_ok <name>
#     rc 0 when the name may ship. The refusals win over the allow-list.
#   envbundle_allow <in> <out>
#     Writes the statements of <in> that may ship to <out>, one NAME=word per
#     line. One stderr line gives the dropped names, never a value; no drop, no
#     line. rc 1 = <in> was not read to its end or <out> was not written: do not
#     ship <out>.
#
# A statement ships only when its value is ONE shell word that runs nothing: bare,
# or one closed quoted string. The machine sources the file as root, so a second
# word would be a command, or would carry a refused name past the list. An open
# quote or a continued line drops every line up to its end.

envbundle_name_ok() {
  case "${1:-}" in
    MIGRATION_*|DATA_LANE_*|DEPLOY_HOOK*|*DATABASE_URL) return 1 ;;
    *_API_BASE|*_APP_BASE|*_INTERNAL_API_TOKEN|INTERNAL_API_TOKEN|BASE_BRANCH|REPO_SLUG|QA_*|VERCEL_AUTOMATION_BYPASS_SECRET) return 0 ;;
  esac
  return 1
}

# _eba_scan <text>: moves the quote state $_eba_q (of envbundle_allow) over one
# line. '' = none, ' or " = that quote is open, $ = $'...' is open, c = the line
# ends in a backslash.
_eba_scan() {
  local s=$1 pre ch prev=' '
  while [ -n "$s" ]; do
    case "$_eba_q" in
      "'") case "$s" in *"'"*) s=${s#*"'"}; _eba_q=''; prev=x ;; *) return 0 ;; esac ;;
      '"'|'$')
        if [ "$_eba_q" = '"' ]; then pre=${s%%[\"\\]*}; else pre=${s%%[\'\\]*}; fi
        [ "$pre" != "$s" ] || return 0
        s=${s:${#pre}}
        if [ "${s:0:1}" = "\\" ]; then s=${s:2}; else s=${s:1}; _eba_q=''; prev=x; fi ;;
      *)
        pre=${s%%[\'\"\\#]*}
        [ "$pre" != "$s" ] || return 0
        [ -z "$pre" ] || prev=${pre: -1}
        s=${s:${#pre}}; ch=${s:0:1}; s=${s:1}
        case "$ch" in
          "'") if [ "$prev" = '$' ]; then _eba_q='$'; else _eba_q="'"; fi ;;
          '"') _eba_q='"' ;;
          '#') case "$prev" in [[:space:]]|[\;\&\|\(\)]) return 0 ;; esac; prev='#' ;;
          *)   [ -n "$s" ] || { _eba_q=c; return 0; }; s=${s:1}; prev=x ;;
        esac ;;
    esac
  done
}

# _eba_word <value>: sets _eba_w to the one word of the value, rc 1 when it is
# anything else. A comment after the word is cut.
_eba_word() {
  local tail='([[:space:]]*|[[:space:]]+#.*)$' re
  case "$1" in
    *'$('*|*'`'*) return 1 ;;
    '"'*) re='^("[^"\\]*(\\.[^"\\]*)*")' ;;
    "'"*) re="^('[^']*')" ;;
    *)    re='^([^][:space:];&|()<>"'"'"'[]*)' ;;
  esac
  [[ "$1" =~ $re$tail ]] || return 1
  _eba_w=${BASH_REMATCH[1]}
  [[ "$_eba_w" != *\\ ]]
}

envbundle_allow() {
  local LC_ALL=C in="${1:-}" out="${2:-}" line name rc=0 _eba_q='' _eba_w
  local -a dropped=()
  [ -n "$out" ] && [ -f "$in" ] && [ -r "$in" ] || return 1
  {
    while IFS= read -r line || [ -n "$line" ]; do
      line=${line%$'\r'}
      if [ -n "$_eba_q" ]; then
        [ "$_eba_q" != c ] || _eba_q=''
        _eba_scan "$line"; continue
      fi
      line=${line#"${line%%[![:space:]]*}"}
      case "$line" in ''|'#'*) continue ;; esac
      _eba_scan "$line"
      name=''
      if [[ "$line" =~ ^(export[[:space:]]+)?([A-Za-z_][A-Za-z0-9_]*)= ]]; then
        name=${BASH_REMATCH[2]}
        if [ -z "$_eba_q" ] && envbundle_name_ok "$name" && _eba_word "${line:${#BASH_REMATCH[0]}}"; then
          printf '%s=%s\n' "$name" "$_eba_w" || rc=1
          continue
        fi
      fi
      # The body of a key that nobody quoted can read as a name: print env names only.
      [[ "$name" =~ ^[A-Z][A-Z0-9_]{0,63}$ ]] || name='(unnamed)'
      dropped+=("$name")
    done
  } < "$in" > "$out" || rc=1
  [ "$rc" = 0 ] || return 1
  [ "${#dropped[@]}" = 0 ] || echo "envbundle-allow: dropped, not on the builder allow-list: $(printf '%s\n' "${dropped[@]}" | sort -u | paste -sd' ' -)" >&2
  return 0
}
