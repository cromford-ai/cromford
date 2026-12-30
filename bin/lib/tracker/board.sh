#!/bin/bash
# bin/lib/tracker/board.sh — the in-app product board adapter of the tracker
# contract (bin/lib/tracker.sh, BH-4075). Functions trk_board_*, context
# TRK_BOARD_BASE / TRK_BOARD_TOKEN / TRK_BOARD_TOKEN_VAR. The routes are the
# ones docs/BOARD-API-CONTRACT.md documents, under the project's own base.
# TRK_BOARD_MAX_TIME (optional, BH-10072) is curl's --max-time in seconds for
# every call; unset, empty or not a positive integer means 30. It is context,
# not a knob: the caller passes its own knob through it (bin/lib/flow-agent/
# collect.sh passes the settings row flow_agent.board_timeout_s).
#
# Sourced, never executed: no `set -e`, no `exit`, nothing at source time.
#
# THE TOKEN never reaches a log, a file, a body or an argument: curl reads it on
# stdin as a config line (`-K -`), and the logged command names its variable
# instead. That is the only form (BH-11972). An empty token, or one with a CR or
# LF, makes no call: rc 2.
#
# THE HOST is resolved once per call. The call is refused (rc 7, nothing sent)
# when any address is loopback, private, link-local, shared (100.64/10) or an
# IPv4-mapped form of one, and curl is pinned to the checked addresses. A name
# with no address is refused too, except under HARNESS_TEST_SANDBOX=1. The pin
# does not cover an HTTPS proxy.
#
# TRK_ERR gets one line for a failed call, and never curl's own text:
# `board-call-failed rc=<n>`, then ` http=<ddd>` when the board answered with an
# HTTP error. bin/lib/pool-ticket-live.sh reads the 404.
#
# What the board contract has no route for answers 3 (UNSUPPORTED) and sends
# nothing: label_add and label_remove. link_pr is a comment with the link.

# _trk_board_ip4_ok <a.b.c.d> — rc 0 for a strict dotted quad outside the refused
# ranges. A part with a leading zero is refused: some parsers read it as octal.
_trk_board_ip4_ok() {
  local p='(0|[1-9][0-9]{0,2})' a b c d
  [[ "$1" =~ ^$p\.$p\.$p\.$p$ ]] || return 1
  a=${BASH_REMATCH[1]} b=${BASH_REMATCH[2]} c=${BASH_REMATCH[3]} d=${BASH_REMATCH[4]}
  [ "$a" -le 255 ] && [ "$b" -le 255 ] && [ "$c" -le 255 ] && [ "$d" -le 255 ] || return 1
  case "$a" in
    0|10|127) return 1 ;;
    100) [ "$b" -lt 64 ] || [ "$b" -gt 127 ] || return 1 ;;
    169) [ "$b" != 254 ] || return 1 ;;
    172) [ "$b" -lt 16 ] || [ "$b" -gt 31 ] || return 1 ;;
    192) [ "$b" != 168 ] || return 1 ;;
  esac
}

# _trk_board_ip_ok <address> — rc 0 for an address a board call may use. An
# address this cannot read is refused.
_trk_board_ip_ok() {
  local a="$1" t left right i n=0 g='[0-9A-Fa-f]{1,4}' l=() r=() v=()
  [[ "$a" == *:* ]] || { _trk_board_ip4_ok "$a"; return; }
  t=${a##*:}
  if [[ "$t" == *.* ]]; then   # a dotted quad at the end is the last two groups
    [[ "$t" =~ ^(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})\.(0|[1-9][0-9]{0,2})$ ]] || return 1
    for i in 1 2 3 4; do [ "${BASH_REMATCH[i]}" -le 255 ] || return 1; done
    printf -v t '%x:%x' $((BASH_REMATCH[1] * 256 + BASH_REMATCH[2])) $((BASH_REMATCH[3] * 256 + BASH_REMATCH[4]))
    a="${a%:*}:$t"
  fi
  left=${a%%::*}; right=""
  [[ "$a" == *::* ]] && right=${a#*::}
  [[ -z "$left" || "$left" =~ ^$g(:$g)*$ ]] && [[ -z "$right" || "$right" =~ ^$g(:$g)*$ ]] || return 1
  IFS=: read -ra l <<<"$left"; IFS=: read -ra r <<<"$right"
  n=$(( ${#l[@]} + ${#r[@]} ))
  if [[ "$a" == *::* ]]; then [ "$n" -le 7 ] || return 1; else [ "$n" = 8 ] || return 1; fi
  v=(${l[@]+"${l[@]}"})
  for ((i = n; i < 8; i++)); do v+=(0); done
  v+=(${r[@]+"${r[@]}"})
  for i in "${!v[@]}"; do v[i]=$((16#${v[i]})); done
  (( (v[0] & 0xfe00) != 0xfc00 && (v[0] & 0xffc0) != 0xfe80 )) || return 1
  # ::/96 (with :: and ::1) and ::ffff:0:0/96 hold an IPv4 address.
  if (( (v[0] | v[1] | v[2] | v[3] | v[4]) == 0 && (v[5] == 0 || v[5] == 0xffff) )); then
    _trk_board_ip4_ok "$((v[6] >> 8)).$((v[6] & 255)).$((v[7] >> 8)).$((v[7] & 255))" || return 1
  fi
}

# _trk_board_pin <url> <seconds> — the host check. rc 7 = refuse the call. rc 0
# prints curl's --resolve value for the checked addresses, or nothing when the
# URL holds the address itself (or, in the test sandbox only, has none).
_trk_board_pin() {
  local LC_ALL=C url="$1" scheme host port addrs a _ list=""
  [[ "$url" != *[[:cntrl:]]* ]] || return 7
  # The host is followed by a port, a path or the end: `user@` never matches.
  [[ "$url" =~ ^([Hh][Tt][Tt][Pp][Ss]?)://(\[[0-9A-Fa-f:.]+\]|[A-Za-z0-9_]([A-Za-z0-9._-]*[A-Za-z0-9_])?)(:([0-9]{1,5}))?([/?#]|$) ]] || return 7
  scheme=${BASH_REMATCH[1],,} host=${BASH_REMATCH[2]} port=${BASH_REMATCH[5]}
  if [ -z "$port" ]; then port=80; [ "$scheme" = https ] && port=443; fi
  port=$((10#$port)); [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 7
  if [[ "$host" == \[* ]]; then
    host=${host#[}; _trk_board_ip_ok "${host%]}" || return 7; return 0
  fi
  # curl reads a host whose last label is a number as an address (127.1, 0x7f.1).
  if [[ "${host##*.}" =~ ^([0-9]+|0[xX][0-9A-Fa-f]*)$ ]]; then
    _trk_board_ip4_ok "$host" || return 7; return 0
  fi
  # curl answers these itself, with no lookup.
  case "${host,,}" in localhost|*.localhost) return 7 ;; esac
  addrs=$(timeout "$2" getent ahosts "$host" 2>/dev/null)
  while read -r a _; do
    [ -n "$a" ] || continue
    _trk_board_ip_ok "$a" || return 7
    [[ "$a" == *:* ]] && a="[$a]"
    case ",$list," in *",$a,"*) ;; *) list="$list${list:+,}$a" ;; esac
  done <<<"$addrs"
  if [ -z "$list" ]; then [ "${HARNESS_TEST_SANDBOX:-}" = 1 ] || return 7; return 0; fi
  printf '%s:%s:%s' "$host" "$port" "$list"
}

# _trk_board_err <rc> [<http status>] — the one TRK_ERR line; returns <rc>.
_trk_board_err() {
  printf 'board-call-failed rc=%s%s\n' "$1" "${2:+ http=$2}" 2>/dev/null >>"${TRK_ERR:-/dev/null}"
  return "$1"
}

# _trk_board_curl <GET|POST> <url> [<json file> [<idempotency key>]] — one board
# call (moved verbatim from bin/lib/fc-board.sh's _fcb_curl). The command is
# logged first (token as its variable name). In a dry run it is printed and not
# sent, and the answer is empty with rc 0. Otherwise the answer is on stdout and
# a curl failure (including HTTP >= 400, `-f`) is the rc. rc 2 = a bad token,
# rc 7 = a refused host (or curl's own rc 7); see the header.
_trk_board_curl() {
  local method="$1" url="$2" data="${3:-}" idem="${4:-}" line mt="${TRK_BOARD_MAX_TIME:-}" t="${TRK_BOARD_TOKEN:-}" pin err rc=0
  [[ "$mt" =~ ^[1-9][0-9]*$ ]] || mt=30   # 30 = the documented fallback (see the header)
  local args=(-sS -f --max-time "$mt" -H "User-Agent: curl/8")
  line="curl -sS -f --max-time $mt -H \"Authorization: Bearer \$${TRK_BOARD_TOKEN_VAR:-TOKEN}\""
  if [ "$method" = POST ]; then
    args+=(-X POST -H "Content-Type: application/json")
    line="$line -X POST -H 'Content-Type: application/json'"
    [ -n "$idem" ] && { args+=(-H "Idempotency-Key: $idem"); line="$line -H $(_trk_sq "Idempotency-Key: $idem")"; }
    # TRK_BOARD_ORIGIN (optional context): the board's X-Origin header on a
    # POST, one token of [A-Za-z0-9_.-]. Empty = no header, as before.
    [[ "${TRK_BOARD_ORIGIN:-}" =~ ^[A-Za-z0-9_.-]{1,64}$ ]] \
      && { args+=(-H "X-Origin: $TRK_BOARD_ORIGIN"); line="$line -H $(_trk_sq "X-Origin: $TRK_BOARD_ORIGIN")"; }
    args+=(--data-binary "@$data"); line="$line --data-binary @$(_trk_sq "$data")"
  fi
  line="$line $(_trk_sq "$url")"
  _trk_logw "$line"
  _trk_dry && return 0
  case "$t" in ''|*$'\n'*|*$'\r'*) _trk_board_err 2; return ;; esac
  pin=$(_trk_board_pin "$url" "$mt") || { _trk_board_err 7; return; }
  [ -z "$pin" ] || args+=(--resolve "$pin")
  t=${t//\\/\\\\}; t=${t//\"/\\\"}
  printf -v t 'header = "Authorization: Bearer %s"' "$t"
  # stdout passes through on fd 3; only curl's stderr is kept.
  { err=$(curl "${args[@]}" -K - "$url" 2>&1 >&3 3>&- <<<"$t") || rc=$?; } 3>&1
  [ "$rc" = 0 ] && return 0
  if [ "$rc" = 22 ] && [[ "$err" =~ returned\ error:\ ([0-9]{3}) ]]; then _trk_board_err 22 "${BASH_REMATCH[1]}"
  else _trk_board_err "$rc"; fi
}

_trk_board_ok() { # _trk_board_ok <id> — a base to call and an id that is one path segment
  [ -n "${TRK_BOARD_BASE:-}" ] && [[ "${1:-}" =~ ^[A-Za-z0-9_.:-]+$ ]]
}

# _trk_board_req — the request file: TRK_REQ_FILE, or a temp file the verb
# removes (_trk_board_req_done).
_trk_board_req() {
  if [ -n "${TRK_REQ_FILE:-}" ]; then printf '%s' "$TRK_REQ_FILE"
  else mktemp "${TMPDIR:-/tmp}/trk-board.XXXXXX"; fi
}
_trk_board_req_done() { [ -n "${TRK_REQ_FILE:-}" ] || rm -f "${1:-}"; }

# One ticket, as the list and read routes return it (`.ticket // .`), normalized.
# shellcheck disable=SC2016
_TRK_BOARD_ROW='(.ticket // .) | {id: (.id | tostring), key: (.key // null),
  title: (.title // ""), status: (.status // null),
  labels: [(.labels // [])[]? | if type=="object" then (.name // "") else tostring end],
  waitingOn: ((.waitingOn // .waiting_on) | if . == null or . == "" then null else tostring end),
  triageVerdict: ((.triageVerdict // .triage_verdict) | if . == null or . == "" then null else tostring end),
  url: (.url // .href // null)}'

# `state` of one ticket (`.ticket // .`): closed for the closed words the
# gate's keymap uses, else open. The list row and the read both use it, so the
# two cannot disagree.
# shellcheck disable=SC2016
_TRK_BOARD_STATE='(((.status // "") | tostring | ascii_downcase) as $s
          | if (["done","closed","cancelled","canceled","archived"] | index($s)) != null then "closed" else "open" end)'

# The three keys only a LIST row carries (bin/lib/tracker.sh): updatedAt from
# lastActivityAt (else updatedAt), state (above), commentCount only when the
# board sent a number.
_TRK_BOARD_LIST_KEYS='(.ticket // .) | {updatedAt: ((.lastActivityAt // .updatedAt) | trk_iso),
  state: '"$_TRK_BOARD_STATE"',
  commentCount: (.commentCount | if type == "number" then . else null end)}'

# trk_board_ticket_raw <id> — the ONE ticket GET, raw answer, curl's rc. Honours
# TRK_DRY like every call here: bin/lib/fc-board.sh prints it in a dry run.
trk_board_ticket_raw() {
  _trk_board_ok "${1:-}" || return 1
  _trk_board_curl GET "$TRK_BOARD_BASE/tickets/$1"
}

# trk_board_boards_raw — GET <base>/boards, raw answer, curl's rc. rc 1 and no
# call without a base. A read: sent under TRK_DRY too (BH-10072).
trk_board_boards_raw() {
  local TRK_DRY=0
  [ -n "${TRK_BOARD_BASE:-}" ] || return 1
  _trk_board_curl GET "$TRK_BOARD_BASE/boards"
}

# trk_board_tickets_raw <board-id> — GET <base>/boards/<id>/tickets, raw answer,
# curl's rc. rc 1 and no call when the id is not one path segment. A read: sent
# under TRK_DRY too (BH-10072).
trk_board_tickets_raw() {
  local TRK_DRY=0
  _trk_board_ok "${1:-}" || return 1
  _trk_board_curl GET "$TRK_BOARD_BASE/boards/$1/tickets"
}

trk_board_list() {
  local TRK_DRY=0 boards bid rows
  [ -n "${TRK_BOARD_BASE:-}" ] || return 1
  boards=$(_trk_board_curl GET "$TRK_BOARD_BASE/boards") || return 1
  bid=$(printf '%s' "$boards" | jq -r '(.boards? // .) | if type == "array" then (.[0].id // empty | tostring) else empty end' 2>/dev/null)
  [[ "$bid" =~ ^[A-Za-z0-9_.:-]+$ ]] || return 1
  rows=$(_trk_board_curl GET "$TRK_BOARD_BASE/boards/$bid/tickets") || return 1
  printf '%s' "$rows" | jq -ce "${_TRK_ISO_JQ:-} (.tickets? // .) | if type == \"array\" then [.[] | ($_TRK_BOARD_ROW) + ($_TRK_BOARD_LIST_KEYS)] else error end" 2>/dev/null || return 1
}

# trk_board_read <id> — always SENT, even under TRK_DRY: a read writes nothing.
trk_board_read() {
  local TRK_DRY=0 raw
  raw=$(trk_board_ticket_raw "${1:-}") || return 1
  printf '%s' "$raw" | jq -ce "select(((.ticket // .) | type) == \"object\" and ((.ticket // .) | has(\"id\")))
    | . as \$r | ($_TRK_BOARD_ROW) + {state: ((\$r.ticket // \$r) | $_TRK_BOARD_STATE),
      body: ((\$r.ticket // \$r) | (.description // .body // \"\")),
      comments: [((\$r.comments // \$r.ticket.comments // [])[]? | {
        author: (.author | if type == \"object\" then (.name // .userId // null) elif type == \"string\" then . else null end),
        body: (.body // \"\"), createdAt: (.createdAt // .created_at // null), internal: (.isInternal == true)})]}" 2>/dev/null \
    || return 1
}

trk_board_comment() {
  local id="${1:-}" f="${2:-}" req rc=0
  _trk_board_ok "$id" && [ -r "$f" ] || return 1
  req=$(_trk_board_req) || return 1
  jq -n --rawfile body "$f" '{body: $body}' > "$req" 2>/dev/null || { _trk_board_req_done "$req"; return 1; }
  _trk_board_curl POST "$TRK_BOARD_BASE/tickets/$id/comments" "$req" || rc=1
  _trk_board_req_done "$req"
  return "$rc"
}

# trk_board_transition <id> <todo|in_progress|review|done|closed> — prints the
# board's answer. rc 0 only when curl succeeded AND the answer names the target
# status: a 200 that did not move the ticket is a failure. TRK_CURL_RC is left
# in the caller's shell with curl's own rc, for a caller whose log names it.
trk_board_transition() {
  local id="${1:-}" s="${2:-}" req resp
  TRK_CURL_RC=0
  case "$s" in todo|in_progress|review|done|closed) ;; *) return 3 ;; esac
  _trk_board_ok "$id" || return 1
  req=$(_trk_board_req) || return 1
  printf '{"toStatus":"%s","sortOrder":999999}\n' "$s" > "$req" || { _trk_board_req_done "$req"; return 1; }
  if _trk_dry; then
    _trk_board_curl POST "$TRK_BOARD_BASE/tickets/$id/move" "$req"
    _trk_board_req_done "$req"; return 0
  fi
  resp=$(_trk_board_curl POST "$TRK_BOARD_BASE/tickets/$id/move" "$req") || TRK_CURL_RC=$?
  _trk_board_req_done "$req"
  [ -n "$resp" ] && printf '%s\n' "$resp"
  [ "$TRK_CURL_RC" = 0 ] && grep -q "\"$s\"" <<<"$resp" || return 1
  return 0
}

# trk_board_turn <id> <client|team> — POST <base>/tickets/<id>/turn with
# {"to":"<side>"}: whose court the ticket is in. The board's raw answer is on
# stdout and curl's rc is the rc. A side that is not exactly client or team is
# rc 3, and an id or base that _trk_board_ok refuses is rc 1; neither sends.
# A dry run prints the command and sends nothing (rc 0, no answer), as
# trk_board_comment. Callers: bin/lib/prebuild-repro/stop.sh (_prs_turn).
trk_board_turn() {
  local id="${1:-}" side="${2:-}" req rc=0
  case "$side" in client|team) ;; *) return 3 ;; esac
  _trk_board_ok "$id" || return 1
  req=$(_trk_board_req) || return 1
  jq -nc --arg s "$side" '{to: $s}' > "$req" 2>/dev/null || { _trk_board_req_done "$req"; return 1; }
  _trk_board_curl POST "$TRK_BOARD_BASE/tickets/$id/turn" "$req" || rc=$?
  _trk_board_req_done "$req"
  return "$rc"
}

trk_board_label_add()    { return 3; }
trk_board_label_remove() { return 3; }

trk_board_link_pr() {
  local id="${1:-}" url="${2:-}" f rc=0 esc
  [[ "$url" =~ ^https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/[0-9]+$ ]] || return 1
  _trk_board_ok "$id" || return 1
  f=$(mktemp "${TMPDIR:-/tmp}/trk-board.XXXXXX") || return 1
  esc=$(printf '%s' "$url" | sed -e 's/&/\&amp;/g' -e 's/"/\&quot;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g')
  printf '<p>PR: <a href="%s">%s</a></p>' "$esc" "$esc" > "$f"
  trk_board_comment "$id" "$f" || rc=$?
  rm -f "$f"
  return "$rc"
}

# trk_board_close_out <id> <bodyfile> [<status>] — the comment, THEN the move.
# `review` is the contract's terminal default, never `done` unless asked.
trk_board_close_out() {
  trk_board_comment "${1:-}" "${2:-}" || return 1
  trk_board_transition "${1:-}" "${3:-review}"
}

# trk_board_create_ticket — the new tracker_create form (bin/lib/tracker.sh,
# BH-7922) on the board's children route: POST <base>/boards/<first board
# id>/tickets with {title, description} (the body, footers included), and the
# idempotency key `create-<sha256 of title and body>` (or TRK_CREATE_IDEM when
# the caller sets it), so a retried create is collapsed by the board. Relations are the text footers. The board takes no
# labels: each --label is a relationErrors entry and the ticket is still
# created. Prints {id, key, url, relationErrors}.
trk_board_create_ticket() {
  local boards bid req resp rc=0 idem id key url rel
  [ -n "${TRK_BOARD_BASE:-}" ] && [ -n "${TRK_CREATE_TITLE:-}" ] && [ -r "${TRK_CREATE_BODY:-}" ] || return 1
  boards=$(TRK_DRY=0 _trk_board_curl GET "$TRK_BOARD_BASE/boards") || return 1
  bid=$(printf '%s' "$boards" | jq -r '(.boards? // .) | if type == "array" then (.[0].id // empty | tostring) else empty end' 2>/dev/null)
  [[ "$bid" =~ ^[A-Za-z0-9_.:-]+$ ]] || { printf 'tracker: board answered no board id\n' >&2; return 1; }
  # TRK_CREATE_IDEM (optional context): the caller's own key, one token of
  # [A-Za-z0-9_.:-]. Empty = the content key, as before.
  if [[ "${TRK_CREATE_IDEM:-}" =~ ^[A-Za-z0-9_.:-]{1,128}$ ]]; then idem="$TRK_CREATE_IDEM"
  else idem="create-$( { printf '%s\n' "$TRK_CREATE_TITLE"; cat "$TRK_CREATE_BODY"; } | sha256sum | cut -c1-64)"; fi
  rel=$(printf '%s' "${TRK_CREATE_LABELS:-}" | jq -Rsc 'split("\n") | map(select(. != "") | "label \(.): board has no labels")')
  req=$(_trk_board_req) || return 1
  jq -n --arg t "$TRK_CREATE_TITLE" --rawfile d "$TRK_CREATE_BODY" '{title: $t, description: $d}' > "$req" 2>/dev/null \
    || { _trk_board_req_done "$req"; return 1; }
  if _trk_dry; then
    _trk_board_curl POST "$TRK_BOARD_BASE/boards/$bid/tickets" "$req" "$idem"
    _trk_board_req_done "$req"; return 0
  fi
  resp=$(_trk_board_curl POST "$TRK_BOARD_BASE/boards/$bid/tickets" "$req" "$idem") || rc=$?
  _trk_board_req_done "$req"
  [ "$rc" = 0 ] || { printf 'tracker: board create failed (curl rc %s)\n' "$rc" >&2; return 1; }
  id=$(printf '%s' "$resp" | jq -r '(.ticket // .) | .id // empty | tostring' 2>/dev/null)
  key=$(printf '%s' "$resp" | jq -r '(.ticket // .) | .key // empty | tostring' 2>/dev/null)
  url=$(printf '%s' "$resp" | jq -r '(.ticket // .) | (.url // .href // empty) | tostring' 2>/dev/null)
  if ! [[ "$id" =~ ^[A-Za-z0-9_.:-]+$ ]] || [ -z "$key" ]; then
    printf 'tracker: board create answered with no ticket id or key; the ticket may exist\n' >&2
    return 1
  fi
  jq -nc --arg i "$id" --arg k "$key" --arg u "$url" --argjson r "$rel" \
    '{id: $i, key: $k, url: (if $u == "" then null else $u end), relationErrors: $r}'
}

# trk_board_search — tracker_search on the board: the ticket list of every
# state (trk_board_list); bin/lib/tracker.sh keeps the title matches.
trk_board_search() { trk_board_list; }
