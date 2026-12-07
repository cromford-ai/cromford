#!/bin/bash
# tests/lib/nightly-gh-fake.bh-11535.sh — the ONE fake gh for the nightly
# ticket suites (BH-11535). bin/nightly-ticket.sh runs it through NT_GH, and
# the tracker seam (bin/lib/gh-rest.sh) reaches it through the script's gh()
# shim. Executed, never sourced: no side effect until it is called.
#
# Every call writes one line `<GH_TOKEN>\t<argv>` to $FAKE_SINK, HARNESS to
# $FAKE_SINK.harness, and one normalized event to $FAKE_SINK.events
# (`search\t<phrase>`, `read\t<n>`, `create\t<title>`, `comment\t<n>`,
# `label\t<n>`, `list\t<page>`, `oldlist`), so a suite can count creates and
# comments whatever the call shape.
#
# The tracker: $FAKE_OPEN, a JSON array of issues {number, title, body, state
# (default open), labels, pull_request?}. A create appends its row to it, so a
# second run finds what the first one opened.
#
# `-i` (the REST seam) answers `HTTP/2.0 <st> X`, a blank line, the body; gh's
# rc is 1 on a status that is not 2xx. Routes:
#   GET search/issues -f q=...    rows whose title holds the quoted phrase (any
#                                 case, any state, pull requests too), as
#                                 {total_count, items}. FAKE_SEARCH_STATUS
#                                 answers that status; FAKE_SEARCH_FAIL_TITLE
#                                 fails only a search whose phrase holds it
#                                 (status FAKE_SEARCH_FAIL_STATUS, default 500).
#                                 A 403 or 429 says "API rate limit exceeded".
#                                 FAKE_INSERT_ON_SEARCH=<k>: before the k-th
#                                 search answers, the object $FAKE_INSERT_ROW is
#                                 appended to $FAKE_OPEN (a race).
#   GET repos/o/r/issues/<n>      that row; 404 when absent.
#   GET repos/o/r/issues/<n>/comments   [] (the thread read of tracker_read).
#   GET repos/o/r/issues ... page=<p>   (pp_find) page 1 = the open rows of
#                                 $FAKE_OPEN (a labels= filter is honoured),
#                                 page 2+ = $FAKE_OPEN2 or []; FAKE_GET_STATUS
#                                 answers that status instead.
#   POST repos/o/r/issues --input F     a new row numbered from $FAKE_FIRST
#                                 (default 200) up; FAKE_CREATE_STATUS refuses;
#                                 FAKE_DROP_LABELS=1 drops its labels;
#                                 FAKE_DROP_LABELS=nokey answers with no
#                                 labels key at all.
#   POST .../issues/<n>/comments  FAKE_COMMENT_STATUS refuses.
#   POST .../issues/<n>/labels    FAKE_LABEL_STATUS refuses.
# A body sent (-F body=@file or the --input JSON's .body) is copied to
# $FAKE_BODIES/<k>.md and its path to $FAKE_BODIES/<k>.path.
# Calls without -i (the old CLI shapes) are answered too, from the same
# tracker, so a stray old-shape call is in the sink, never silently missing:
# a GET applies its --jq to the open rows (+ $FAKE_OPEN2 on --paginate), a POST
# behaves as above and applies its --jq to the answer.
set -u
printf '%s\t%s\n' "${GH_TOKEN:-}" "$*" >> "${FAKE_SINK:-/dev/null}"
printf '%s\n' "${HARNESS:-unset}" >> "${FAKE_SINK:-/dev/null}.harness"
ev() { printf '%s\t%s\n' "$1" "${2:-}" >> "${FAKE_SINK:-/dev/null}.events"; }
OPEN="${FAKE_OPEN:?FAKE_OPEN is not set}"
[ -s "$OPEN" ] || printf '[]\n' > "$OPEN"

[ "${1:-}" = api ] || exit 1
shift
M=GET; P=""; I=0; JQ=""; INPUT=""; BODY=""; Q=""; LABEL=""; PAGE=1; PAGINATE=0; FT=""; FLABELS=""
while [ $# -gt 0 ]; do
  case "$1" in
    -i) I=1 ;;
    -X) M="$2"; shift ;;
    --jq|-q) JQ="$2"; shift ;;
    --input) INPUT="$2"; shift ;;
    --paginate) PAGINATE=1 ;;
    -H) shift ;;
    -F) case "$2" in body=@*) BODY="${2#body=@}" ;; page=*) PAGE="${2#page=}" ;; esac; shift ;;
    -f) case "$2" in q=*) Q="${2#q=}" ;; labels=*) LABEL="${2#labels=}" ;; title=*) FT="${2#title=}" ;;
                     'labels[]='*) FLABELS="${2#labels[]=}" ;; esac; shift ;;
    *) P="$1" ;;
  esac
  shift
done

answer() { # answer <status> <json> — the -i envelope, or --jq on the body
  local st="$1" b="$2"
  if [ "$I" = 1 ]; then
    printf 'HTTP/2.0 %s X\r\n\r\n%s\n' "$st" "$b"
  elif [ "${st:0:1}" = 2 ]; then
    printf '%s\n' "$b" | jq -r "${JQ:-.}"
  fi
  [ "${st:0:1}" = 2 ] && exit 0
  exit 1
}
keep_body() { # keep_body <file> <path> [--json]
  local d="${FAKE_BODIES:-}" k
  [ -n "$d" ] || return 0
  mkdir -p "$d"
  k=$(( $(cat "$d/.k" 2>/dev/null || echo 0) + 1 )); echo "$k" > "$d/.k"
  if [ "${3:-}" = --json ]; then jq -r '.body // ""' "$1" > "$d/$k.md"; else cp "$1" "$d/$k.md"; fi
  printf '%s\n' "$2" > "$d/$k.path"
}
url() { printf 'https://github.com/%s/issues/%s' "$1" "$2"; }
SLUG=$(sed -n 's#^repos/\([^/]*/[^/?]*\).*#\1#p' <<<"$P")
REST="${P#repos/"$SLUG"/}"; REST="${REST%%\?*}"

if [ "$M" = POST ]; then
  case "$REST" in
    issues/[0-9]*/comments)
      n="${REST#issues/}"; n="${n%%/*}"
      [ -n "${FAKE_COMMENT_STATUS:-}" ] && answer "$FAKE_COMMENT_STATUS" '{"message":"fake comment refused"}'
      [ -n "$BODY" ] && keep_body "$BODY" "$P"
      [ -n "$INPUT" ] && keep_body "$INPUT" "$P" --json
      ev comment "$n"
      answer 201 '{"id":1}' ;;
    issues/[0-9]*/labels)
      n="${REST#issues/}"; n="${n%%/*}"
      [ -n "${FAKE_LABEL_STATUS:-}" ] && answer "$FAKE_LABEL_STATUS" '{"message":"fake label refused"}'
      ev label "$n"
      answer 200 '[{"name":"ai-build"}]' ;;
    issues)
      [ -n "${FAKE_CREATE_STATUS:-}" ] && answer "$FAKE_CREATE_STATUS" '{"message":"fake create refused"}'
      if [ -n "$INPUT" ]; then
        title=$(jq -r '.title // ""' "$INPUT"); labels=$(jq -c '[(.labels // [])[] | {name: .}]' "$INPUT")
        keep_body "$INPUT" "$P" --json; body=$(jq -r '.body // ""' "$INPUT")
      else
        title="$FT"; labels=$(jq -nc --arg l "$FLABELS" 'if $l == "" then [] else [{name: $l}] end')
        body=""; [ -n "$BODY" ] && { keep_body "$BODY" "$P"; body=$(cat "$BODY"); }
      fi
      [ "${FAKE_DROP_LABELS:-0}" = 1 ] && labels='[]'
      nf="${FAKE_N:-${FAKE_OPEN}.n}"
      num=$(( $(cat "$nf" 2>/dev/null || echo $(( ${FAKE_FIRST:-200} - 1 ))) + 1 )); echo "$num" > "$nf"
      row=$(jq -nc --argjson n "$num" --arg t "$title" --arg b "$body" --argjson l "$labels" --arg u "$(url "$SLUG" "$num")" \
        '{number: $n, title: $t, body: $b, state: "open", labels: $l, html_url: $u}')
      [ "${FAKE_DROP_LABELS:-0}" = nokey ] && row=$(jq -c 'del(.labels)' <<<"$row")
      jq -c --argjson r "$row" '. + [$r]' "$OPEN" > "$OPEN.tmp" && mv -f "$OPEN.tmp" "$OPEN"
      ev create "$title"
      answer 201 "$row" ;;
  esac
  answer 404 '{"message":"Not Found"}'
fi

case "$P" in
  search/issues)
    k=$(( $(cat "$OPEN.searches" 2>/dev/null || echo 0) + 1 )); echo "$k" > "$OPEN.searches"
    phrase=$(sed -n 's/.*"\(.*\)".*/\1/p' <<<"$Q")
    SLUG=$(sed -n 's/.*repo:\([^ ]*\).*/\1/p' <<<"$Q") # the search path has no repos/<slug>
    ev search "$phrase"
    if [ -n "${FAKE_INSERT_ON_SEARCH:-}" ] && [ "$k" = "$FAKE_INSERT_ON_SEARCH" ] && [ -n "${FAKE_INSERT_ROW:-}" ]; then
      jq -c --argjson r "$FAKE_INSERT_ROW" '. + [$r]' "$OPEN" > "$OPEN.tmp" && mv -f "$OPEN.tmp" "$OPEN"
    fi
    fail_search() { # 403 and 429 say what GitHub says on a rate limit
      case "$1" in 403|429) answer "$1" '{"message":"API rate limit exceeded for installation"}' ;; esac
      answer "$1" '{"message":"fake search failed"}'
    }
    [ -n "${FAKE_SEARCH_STATUS:-}" ] && fail_search "$FAKE_SEARCH_STATUS"
    if [ -n "${FAKE_SEARCH_FAIL_TITLE:-}" ]; then
      case "$phrase" in *"$FAKE_SEARCH_FAIL_TITLE"*) fail_search "${FAKE_SEARCH_FAIL_STATUS:-500}" ;; esac
    fi
    answer 200 "$(jq -c --arg q "$phrase" --arg s "$SLUG" '[.[] | select((.title // "") | ascii_downcase | contains($q | ascii_downcase))
      | . + {state: (.state // "open"), html_url: (.html_url // ("https://github.com/" + $s + "/issues/" + (.number | tostring)))}]
      | {total_count: length, items: .}' "$OPEN")" ;;
esac

case "$REST" in
  issues/[0-9]*/comments)
    answer 200 '[]' ;;
  issues/[0-9]*)
    n="${REST#issues/}"
    ev read "$n"
    r=$(jq -c --argjson n "$n" 'first(.[] | select(.number == $n)) | . + {state: (.state // "open")}' "$OPEN")
    [ -n "$r" ] || answer 404 '{"message":"Not Found"}'
    answer 200 "$r" ;;
  issues)
    if [ "$I" = 1 ]; then
      ev list "$PAGE"
      [ -n "${FAKE_GET_STATUS:-}" ] && answer "$FAKE_GET_STATUS" '{"message":"fake list failed"}'
      if [ "$PAGE" = 1 ]; then
        answer 200 "$(jq -c --arg l "$LABEL" '[.[] | select((.state // "open") == "open")
          | select($l == "" or ([(.labels // [])[] | if type == "object" then .name else . end] | index($l) != null))]' "$OPEN")"
      fi
      if [ -n "${FAKE_OPEN2:-}" ]; then answer 200 "$(jq -c . "$FAKE_OPEN2")"; fi
      answer 200 '[]'
    fi
    ev oldlist
    jq -r "[.[] | select((.state // \"open\") == \"open\")] | ${JQ:-.}" "$OPEN"
    if [ -n "${FAKE_OPEN2:-}" ] && [ "$PAGINATE" = 1 ]; then jq -r "${JQ:-.}" "$FAKE_OPEN2"; fi
    exit 0 ;;
esac
answer 404 '{"message":"Not Found"}'
