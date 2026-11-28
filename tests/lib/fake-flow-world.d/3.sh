# tests/lib/fake-flow-world.d/3.sh: fake-world additions for the gates (#9957).
# owner: BH-9924.3
#   ffw_gh (wrapped)     the base fake gh, plus: `-i` decides whether headers
#                        are printed (hold.sh reads a bare body); a fixture
#                        registered by ffw_gh_path wins (last one first, page 1
#                        only, `[]` on a later page); repos/<o>/<r>/issues/<n>
#                        answers that issue from issues.1.json (labels default
#                        to ai-build: it came from the ai-build listing), else
#                        404; .../issues/<n>/comments answers
#                        $T/ffw-gh/<r>/comments.<n>.json, else []; a
#                        pulls?...head=<branch> query with no fixture is [].
#                        Every
#                        call is still one line in $T/ffw-gh.log; a write is
#                        refused (404) and logged.
#   ffw_gh_path <glob> <status> <body-file>   one fixture by path (glob on the
#                        path with or without its query)
#   ffw_fake_lane_alert <h>   <h>/bin/lane-alert.sh records "$*" in
#                        $T/ffw-alert.log, exit $T/ffw-alert.rc (default 0)
#   ffw_hold <p> <ticket-n> <hold|resume> <at>   one ticket_holds row
eval "$(declare -f ffw_gh | sed '1s/^ffw_gh /_ffw_gh_base /')"
ffw_gh() {
  _ffw_gh_base
  mv -f "$T/ffw-stub/gh" "$T/ffw-stub/gh-base"
  : > "$T/ffw-gh/paths.tsv"
  sed "s#__FFW_T__#$T#g" > "$T/ffw-stub/gh" <<'GH'
#!/bin/bash
# fake gh wrapper (tests/lib/fake-flow-world.d/3.sh): fixtures by path, no network
T="__FFW_T__"; D="$T/ffw-gh"
orig=("$@")
[ "${1:-}" = api ] || exec "$T/ffw-stub/gh-base" "$@"
all="$*"; shift; m=GET; path=""; inc=0; page=1
while [ $# -gt 0 ]; do
  case "$1" in
    -i) inc=1; shift ;;
    --paginate) shift ;;
    -X) m="$2"; shift 2 ;;
    -F|-f) case "$2" in page=*) page="${2#page=}" ;; esac; shift 2 ;;
    -H) shift 2 ;;
    *) [ -z "$path" ] && path="$1"; shift ;;
  esac
done
if [[ "$path" =~ [?\&]page=([0-9]+) ]]; then page="${BASH_REMATCH[1]}"; fi
send() {
  echo "$all" >> "$T/ffw-gh.log"
  if [ "$inc" = 1 ]; then printf 'HTTP/2 %s\r\nserver: fixture\r\n\r\n%s' "$1" "$2"; else printf '%s' "$2"; fi
  [ "${1:0:1}" = 2 ] && exit 0
  echo "gh: fixture HTTP $1" >&2; exit 1
}
[ "$m" = GET ] || send 404 '{"message":"fixture refuses writes"}'
bare="${path%%\?*}"
if [ -s "$D/paths.tsv" ]; then
  while IFS=$'\t' read -r g st bf; do
    [ -n "$g" ] || continue
    # shellcheck disable=SC2053 # the fixture is a glob
    if [[ "$path" == $g || "$bare" == $g ]]; then
      [ "$page" = 1 ] || send 200 '[]'
      send "$st" "$(cat "$bf" 2>/dev/null)"
    fi
  done < <(tac "$D/paths.tsv")
fi
if [[ "$bare" =~ ^repos/[^/]+/([^/]+)/issues/([0-9]+)$ ]]; then
  r="${BASH_REMATCH[1]}"; n="${BASH_REMATCH[2]}"
  b=$(jq -c --argjson n "$n" '[.[] | select(.number == $n)][0] | if . == null then empty else (.labels //= [{"name":"ai-build"}]) end' "$D/$r/issues.1.json" 2>/dev/null)
  [ -n "$b" ] && send 200 "$b"
  send 404 '{"message":"Not Found"}'
fi
if [[ "$bare" =~ ^repos/[^/]+/([^/]+)/issues/([0-9]+)/comments$ ]]; then
  r="${BASH_REMATCH[1]}"; n="${BASH_REMATCH[2]}"
  if [ "$page" = 1 ] && [ -f "$D/$r/comments.$n.json" ]; then send 200 "$(cat "$D/$r/comments.$n.json")"; fi
  send 200 '[]'
fi
# A head= query with no fixture: the branch has no PR, as GitHub answers it.
if [[ "$bare" =~ ^repos/[^/]+/[^/]+/pulls$ ]] && [[ "$path" == *head=* ]]; then send 200 '[]'; fi
exec "$T/ffw-stub/gh-base" "${orig[@]}"
GH
  chmod +x "$T/ffw-stub/gh"
}
ffw_gh_path() {
  mkdir -p "$T/ffw-gh"
  printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$T/ffw-gh/paths.tsv"
}
ffw_fake_lane_alert() {
  mkdir -p "$1/bin"; : > "$T/ffw-alert.log"
  printf '#!/bin/bash\necho "$*" >> "%s/ffw-alert.log"\nexit "$(cat "%s/ffw-alert.rc" 2>/dev/null || echo 0)"\n' "$T" "$T" > "$1/bin/lane-alert.sh"
  chmod +x "$1/bin/lane-alert.sh"
}
FFW_HOLD_SEQ=0
ffw_hold() {
  FFW_HOLD_SEQ=$((FFW_HOLD_SEQ + 1))
  ffw_sql "INSERT INTO ticket_holds (project, ticket, state, \"by\", at, comment_id) VALUES (?,?,?,?,?,?)" \
    "$1" "$2" "$3" fixture-person "$4" "$((900000 + FFW_HOLD_SEQ))" >/dev/null
}
