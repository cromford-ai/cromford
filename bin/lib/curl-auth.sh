#!/bin/bash
# shellcheck shell=bash
# bin/lib/curl-auth.sh — give curl a secret on a file descriptor, never as an
# argument (BH-11971). Every user on a machine can read another process's
# arguments (`ps -eo args`, /proc/<pid>/cmdline).
#
# Sourced, never executed. Functions only.
#
#   curl_auth <token> <curl args...>       curl with `Authorization: Bearer <token>`
#   curl_secret_url <url> <curl args...>   curl for a URL that holds a secret
#
# stdin, stdout, the exit code and -w output are curl's own. An empty secret, or
# one with a CR or LF, returns 2 and makes no call. There is no argv form to
# fall back to: a script that cannot source this file must take its failure path.
#
# fd 9 is redirected for the one curl process only, so a lock that the caller
# holds on fd 9 stays held. Do not call these under `set -x`: the trace prints
# the secret.

_curl_auth_ok() { case "$1" in ''|*$'\n'*|*$'\r'*) return 1 ;; esac; }

curl_auth() {
  _curl_auth_ok "${1:-}" || return 2
  local t="$1"; shift
  curl -H @/dev/fd/9 "$@" 9<<<"Authorization: Bearer $t"
}

curl_secret_url() {
  _curl_auth_ok "${1:-}" || return 2
  local u="$1"; shift
  u=${u//\\/\\\\}; u=${u//\"/\\\"}
  curl -K /dev/fd/9 "$@" 9<<<"url = \"$u\""
}
