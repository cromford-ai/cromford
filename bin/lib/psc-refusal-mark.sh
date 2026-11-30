#!/bin/bash
# shellcheck shell=bash
# bin/lib/psc-refusal-mark.sh — the machine marker of a pre-review self-check
# refusal (BH-5798, BH-8935). Sourced, never run; no side effect at source time.
#
# WHY A MARKER IN THE PR COMMENT. The self-check runs in the lead-review lane on
# the project boxes (bin/lib/lead-gates.d/75-self-check.sh, 78-body-lint.sh);
# the merge conductor runs on the hub. The one record both can read is the
# refusal comment that lgsc_hold (bin/lib/lead-gates-selfcheck.sh) posts on the
# PR. This file owns both sides of that record, so the writer and the reader
# cannot drift:
#
#   psc_refusal_mark <head> <body-cksum>
#       prints the line lgsc_hold appends to its comment:
#       <!-- pr-self-check-refused head=<40-hex lower> body-cksum=<n> -->
#       GitHub does not render it; the visible text does not change.
#
#   psc_refusal_open <comments-json> <head> <body-file|-> <newer-than|->
#       reads a JSON array of issue comments and judges the NEWEST comment that
#       refuses <head>: a comment carrying a marker for <head>, or a legacy
#       comment (posted before the marker, so no marker) that starts with the
#       refusal sentence and names the head's first 12 characters.
#       rc 0  open: prints `<created_at>\t<rule ids, comma-joined | ->`. The
#             body cksum of the marker equals `cksum < <body-file>` (a legacy
#             comment has no cksum and counts as the current body), and
#             <newer-than> (the created_at of a lead or human row on this head)
#             is `-` or not later than the comment.
#       rc 1  not open: no such comment, the body changed since, or a lead or
#             human row is newer than the comment.
#       rc 2  cannot tell: the JSON does not parse, a time does not parse, or a
#             marker carries a cksum and <body-file> is `-` or unreadable.
#   The cksum is `cksum` over `jq -r '.body // ""'` written to a file, on both
#   sides (lgsc_run writes LGSC_BODY that way; qc_decide does the same).

PSC_REFUSAL_LEAD='The pre-review self-check (`bin/pr-self-check.sh`, BH-5798) refused this PR body on head `'

psc_refusal_mark() {
  printf '<!-- pr-self-check-refused head=%s body-cksum=%s -->\n' "$(printf '%s' "${1:-}" | tr 'A-F' 'a-f')" "${2:-}"
}

psc_refusal_open() {
  local cj="${1:-}" head bf="${3:--}" newer="${4:--}" sel created ck cur ids tc tn
  head=$(printf '%s' "${2:-}" | tr 'A-F' 'a-f')
  [ -n "$head" ] && [ -r "$cj" ] || return 2
  jq -e 'type == "array"' "$cj" >/dev/null 2>&1 || return 2
  sel=$(jq -c --arg m "<!-- pr-self-check-refused head=$head " --arg lead "$PSC_REFUSAL_LEAD${head:0:12}\`" '
      [ .[] | select(type == "object")
            | (.body // "") as $b
            | select(($b | split("\n") | any(startswith($m)))
                     or (($b | contains("<!-- pr-self-check-refused ")) | not) and ($b | startswith($lead))) ]
      | sort_by(.created_at // "") | last // empty' "$cj" 2>/dev/null) || return 2
  [ -n "$sel" ] || return 1
  created=$(jq -r '.created_at // ""' <<<"$sel")
  ck=$(jq -r --arg m "<!-- pr-self-check-refused head=$head " '
      (.body // "") | split("\n") | map(select(startswith($m))) | last // ""
      | (capture("body-cksum=(?<c>[0-9]+)") | .c) // ""' <<<"$sel" 2>/dev/null)
  if [ -n "$ck" ]; then
    [ "$bf" != - ] && [ -r "$bf" ] || return 2
    cur=$(cksum < "$bf" | cut -d' ' -f1)
    [ "$cur" = "$ck" ] || return 1
  fi
  if [ "$newer" != - ]; then
    [ -n "$created" ] && [ -n "$newer" ] || return 2
    tc=$(date -u -d "$created" +%s 2>/dev/null) || return 2
    tn=$(date -u -d "$newer" +%s 2>/dev/null) || return 2
    [ "$tn" -gt "$tc" ] && return 1
  fi
  ids=$(jq -r '(.body // "") | split("\n")[] | select(startswith("- ")) | ltrimstr("- ") | select(contains(":")) | split(":")[0]' <<<"$sel" 2>/dev/null \
        | awk 'NF && !seen[$0]++' | paste -sd, -)
  printf '%s\t%s\n' "$created" "${ids:--}"
  return 0
}
