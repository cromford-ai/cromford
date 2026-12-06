#!/bin/bash
# tests/lib/staff-gh-search.bh-11450.sh — BH-11450: bin/staff.sh files its
# ticket through the filer seam (bin/lib/trk-file.sh trk_file_once). On
# GitHub that is one GET search/issues, a read of each title match (GET
# repos/<r>/issues/<n> and its comments, for the staff-fp marker), the POST,
# and a read-back of the created issue. Each staff suite's gh_rest stub calls
# staff_gh_route first: it answers those reads and records the POST payload.
# Every other call goes back to the suite's own stub, which keeps its own log
# lines and its own create answer.
#
#   staff_gh_route <open list file> <created html_url> <method> <path> [args…]
#     <open list file>  the suite's open staff issues, a JSON array of
#                       {number, html_url, body[, title, labels]}; missing = []
#     GET search/issues              {"items": <the list>}; a row with no title
#                                    answers the searched title (the staff
#                                    title is a pure function of the finding)
#     GET repos/R/issues/N/comments  []
#     GET repos/R/issues/N           row N of the list, else the last POSTed
#                                    payload as issue N when <created html_url>
#                                    ends in /N, else 404 (gh_rest rc 44)
#     POST repos/R/issues --input F  F is recorded; rc 1 (the suite answers)
#   rc 0 = answered: the body is on stdout, GH_REST_STATUS is set, and the
#   stub returns $STAFF_GH_RC. rc 1 = not a route here.
# Sourced by the STAFF_FIXTURE file of each staff suite; prints nothing and
# writes nothing at source time.
staff_gh_route() {
  local list="$1" url="$2" m="$3" p="$4" q="" a prev="" in="" n st row
  shift 4
  for a in "$@"; do
    case "$prev" in
      -f) case "$a" in q=*) q="${a#q=}" ;; esac ;;
      --input) in="$a" ;;
    esac
    prev="$a"
  done
  st="${FXT:?FXT is the suite fixture dir}/.staff-gh-created.json"
  STAFF_GH_RC=0
  case "$m $p" in
    "GET search/issues")
      q="${q#*in:title \"}"; q="${q%\"}"
      GH_REST_STATUS=200
      { cat "$list" 2>/dev/null || echo '[]'; } | jq -c --arg q "$q" '{items: [.[] | .title //= $q]}'
      return 0 ;;
    GET\ repos/*/issues/*/comments)
      GH_REST_STATUS=200; echo '[]'; return 0 ;;
    GET\ repos/*/issues/*)
      n="${p##*/}"
      case "$n" in ''|*[!0-9]*) return 1 ;; esac
      row=$({ cat "$list" 2>/dev/null || echo '[]'; } | jq -c --argjson n "$n" 'first(.[] | select(.number == $n)) // empty')
      if [ -z "$row" ] && [ -r "$st" ] && [ "${url##*/}" = "$n" ]; then
        row=$(jq -c --argjson n "$n" --arg u "$url" \
          '{number: $n, html_url: $u, title, body, state: "open", labels: [(.labels // [])[] | {name: .}]}' "$st")
      fi
      if [ -z "$row" ]; then GH_REST_STATUS=404; STAFF_GH_RC=44; return 0; fi
      GH_REST_STATUS=200; printf '%s\n' "$row"; return 0 ;;
    POST\ repos/*/issues)
      [ -n "$in" ] && cp "$in" "$st"
      return 1 ;;
  esac
  return 1
}
