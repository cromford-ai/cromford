#!/bin/bash
# tests/lib/gh-record-stub.bh-10467.sh — BH-10467: a recording stand-in for the
# REAL `gh`, installed BEHIND the real gh PATH shim (bin/gh-ledger/gh). Copy it
# to <dir>/gh and put <dir> after the shim's dir on PATH. Not sourced.
#
# FIXTURES. $GH_STUB_DIR/fx/<key>/p<N>.json is page N of endpoint <key>, where
# <key> is the endpoint path with every `/` turned into `_` and any `?query`
# removed. A page with no file in an existing <key> dir answers `[]` (GitHub's
# answer past the last page). p<N>.status holds another HTTP status for that
# page (404, 500). An endpoint with no <key> dir answers exit 99 and records
# the line with status 99: a test that reaches an endpoint it did not seed is a
# failing test, never a network call.
#
# THE RECORD. One line per request in $GH_STUB_DIR/real-calls.txt:
# `<status> <argv>`. A 304 is recorded as 304 (the shim's conditional request,
# not charged). The shim's own `api rate_limit` format probe is not recorded.
# A cache replay never reaches this file, so it records nothing.
#
# THE ANSWER. Under GH_DEBUG=api (the shim's trace mode) it prints the gh 2.101
# trace shape on stderr with an `< Etag:` line, so the shim can store the
# answer. -q/--jq runs the program over the body as `gh api -q` does (raw
# strings). --paginate reads every page in one call and records one line per
# page, as gh does.
S="${GH_STUB_DIR:?GH_STUB_DIR unset}"
ep=""; page=1; q=""; inm=""; inc=0; pag=0; prev=""
for a in "$@"; do
  case "$prev" in
    -H|--header) case "$a" in If-None-Match:*) inm="${a#If-None-Match: }" ;; esac; prev=""; continue ;;
    -F|-f|--field|--raw-field) case "$a" in page=*) page="${a#page=}" ;; esac; prev=""; continue ;;
    -q|--jq) q="$a"; prev=""; continue ;;
    -X|--method|-t|--template) prev=""; continue ;;
  esac
  case "$a" in
    -H|--header|-F|-f|--field|--raw-field|-q|--jq|-X|--method|-t|--template) prev="$a" ;;
    -i|--include) inc=1 ;;
    --paginate) pag=1 ;;
    -*|api) ;;
    *) [ -z "$ep" ] && ep="$a" ;;
  esac
done
trace() { # trace <status> <etag>
  [ "${GH_DEBUG:-}" = api ] || return 0
  {
    printf '* Request at 2026-11-28 01:00:00.100000 +0000 UTC m=+0.020000000\n* Request to https://api.github.com/%s\n> GET /%s HTTP/1.1\n> Host: api.github.com\n' "$ep" "$ep"
    [ -n "$inm" ] && printf '> If-None-Match: %s\n' "$inm"
    printf '\n< HTTP/2.0 %s %s\n' "$1" "$( [ "$1" = 200 ] && echo OK || { [ "$1" = 304 ] && echo 'Not Modified'; } || echo 'Not Found')"
    [ -n "$2" ] && printf '< Etag: %s\n' "$2"
    printf '< X-Ratelimit-Limit: 6600\n< X-Ratelimit-Remaining: 6000\n< X-Ratelimit-Reset: 1795000000\n< X-Ratelimit-Resource: core\n< X-Ratelimit-Used: 600\n\n* Request took 20ms\n'
  } >&2
}
if [ "$*" = "api rate_limit" ]; then
  ep=rate_limit; trace 200 ""
  printf '{"resources":{"core":{"remaining":6000,"limit":6600,"reset":1795000000}}}\n'; exit 0
fi
key="${ep%%\?*}"; key="${key#/}"; key="${key//\//_}"
d="$S/fx/$key"
[ -n "$key" ] && [ -d "$d" ] || { printf '99 %s\n' "$*" >> "$S/real-calls.txt"; echo "gh-record-stub: no fixture for '$ep'" >&2; exit 99; }

body_of() { if [ -f "$d/p$1.json" ]; then cat "$d/p$1.json"; else printf '[]'; fi; }
status_of() { if [ -f "$d/p$1.status" ]; then cat "$d/p$1.status"; else printf '200'; fi; }
emit() { # emit <body> — the body, or the -q program over it
  if [ -n "$q" ]; then printf '%s' "$1" | jq -r "$q" || { echo "gh: jq failed" >&2; return 1; }
  else printf '%s\n' "$1"; fi
}

if [ "$pag" = 1 ]; then
  p=1
  while :; do
    st=$(status_of "$p"); printf '%s %s [page %s]\n' "$st" "$*" "$p" >> "$S/real-calls.txt"
    [ "$st" = 200 ] || { printf 'gh: fixture (HTTP %s)\n' "$st" >&2; exit 1; }
    b=$(body_of "$p"); emit "$b" || exit 1
    [ "$(printf '%s' "$b" | jq 'length')" -ge 100 ] || exit 0
    p=$((p + 1))
  done
fi

st=$(status_of "$page"); b=$(body_of "$page")
etag="\"$(printf '%s' "$b" | sha1sum | cut -c1-16)\""
if [ "$st" = 200 ] && [ -n "$inm" ] && [ "$inm" = "$etag" ]; then st=304; fi
printf '%s %s\n' "$st" "$*" >> "$S/real-calls.txt"
case "$st" in
  200) trace 200 "$etag"
       [ "$inc" = 1 ] && printf 'HTTP/2.0 200 OK\r\nEtag: %s\r\n\r\n' "$etag"
       emit "$b"; exit $? ;;
  304) trace 304 "$etag"; printf 'gh: HTTP 304\n' >&2; exit 1 ;;
  *)   trace "$st" ""; printf '{"message":"Not Found"}'; printf 'gh: Not Found (HTTP %s)\n' "$st" >&2; exit 1 ;;
esac
