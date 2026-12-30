#!/bin/bash
# tests/lib/nightly-gh-patch.bh-11924.sh — BH-11924: the nightly fake gh
# (tests/lib/nightly-gh-fake.bh-11535.sh) plus the two routes it does not have.
# Executed as gh, never sourced. Every other call goes to that fake unchanged.
#   PATCH repos/o/r/issues/<n> -f state=<s>   moves the row in $FAKE_OPEN or
#       $FAKE_OPEN2, sets closed_at to $FAKE_ISO, event `patch\t<n>\t<s>`.
#       FAKE_PATCH_STATUS refuses; FAKE_PATCH_STUCK=1 answers 200 and moves nothing.
#   GET  repos/o/r/issues/<n>/comments        the rows of $FAKE_COMMENTS/<n>.json
#       (`since` is honoured); FAKE_COMMENTS_STATUS refuses.
#   POST repos/o/r/issues/<n>/comments        is kept there as a Bot comment too, with an id
#       as GitHub sends one (tracker_read refuses a comment without it, BH-8922).
set -u
BASE="$(dirname "$0")/nightly-gh-fake.bh-11535.sh"
CD="${FAKE_COMMENTS:?FAKE_COMMENTS is not set}"; ISO="${FAKE_ISO:-2026-12-27T03:00:00Z}"
M=GET; P=""; S=""; BODY=""; SINCE=""; prev=""
for a in "$@"; do
  case "$prev" in -X) M="$a" ;; esac
  case "$a" in
    repos/*) P="$a" ;; state=*) S="${a#state=}" ;; body=@*) BODY="${a#body=@}" ;; since=*) SINCE="${a#since=}" ;;
  esac
  prev="$a"
done
case "$P" in *[?\&]since=*) SINCE="${P#*since=}"; SINCE="${SINCE%%&*}" ;; esac
R="${P%%\?*}"; N=$(sed -n 's#^repos/[^/]*/[^/]*/issues/\([0-9]*\).*#\1#p' <<<"$R")
log() { printf '%s\t%s\n' "${GH_TOKEN:-}" "$*" >> "$FAKE_SINK"; }
case "$M $R" in
  "PATCH repos/"*"/issues/$N")
    log "$@"
    [ -z "${FAKE_PATCH_STATUS:-}" ] || { printf 'HTTP/2.0 %s X\r\n\r\n{"message":"fake patch refused"}\n' "$FAKE_PATCH_STATUS"; exit 1; }
    for f in "$FAKE_OPEN" "${FAKE_OPEN2:-}"; do
      [ -n "$f" ] && jq -e --argjson n "$N" 'any(.[]; .number == $n)' "$f" >/dev/null 2>&1 || continue
      if [ "${FAKE_PATCH_STUCK:-0}" != 1 ]; then
        jq -c --argjson n "$N" --arg s "$S" --arg t "$ISO" \
          'map(if .number == $n then . + {state: $s, closed_at: (if $s == "closed" then $t else null end)} else . end)' "$f" > "$f.p" && mv -f "$f.p" "$f"
        printf 'patch\t%s\t%s\n' "$N" "$S" >> "$FAKE_SINK.events"
      fi
      printf 'HTTP/2.0 200 X\r\n\r\n%s\n' "$(jq -c --argjson n "$N" 'first(.[] | select(.number == $n)) | . + {state: (.state // "open")}' "$f")"; exit 0
    done
    printf 'HTTP/2.0 404 X\r\n\r\n{}\n'; exit 1 ;;
  "GET repos/"*"/issues/$N/comments")
    log "$@"
    [ -z "${FAKE_COMMENTS_STATUS:-}" ] || { printf 'HTTP/2.0 %s X\r\n\r\n{"message":"fake comments refused"}\n' "$FAKE_COMMENTS_STATUS"; exit 1; }
    printf 'HTTP/2.0 200 X\r\n\r\n%s\n' "$(jq -c --arg s "$SINCE" '[.[] | select(.created_at >= $s)]' "$CD/$N.json" 2>/dev/null || echo '[]')"; exit 0 ;;
  "POST repos/"*"/issues/$N/comments")
    if [ -z "${FAKE_COMMENT_STATUS:-}" ] && [ -r "$BODY" ]; then
      mkdir -p "$CD"; [ -s "$CD/$N.json" ] || echo '[]' > "$CD/$N.json"
      jq -c --rawfile b "$BODY" --arg t "$ISO" '. + [{id: (length + 1), user: {login: "cromford[bot]", type: "Bot"}, body: $b, created_at: $t, updated_at: $t}]' "$CD/$N.json" > "$CD/$N.p" && mv -f "$CD/$N.p" "$CD/$N.json"
    fi ;;
esac
exec bash "$BASE" "$@"
