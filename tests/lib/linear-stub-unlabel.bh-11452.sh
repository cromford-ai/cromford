#!/bin/bash
# tests/lib/linear-stub-unlabel.bh-11452.sh — adds the TrkRemoveLabel
# operation to the stateful Linear stub of tests/lib/linear-stub.bh-7923.sh
# (BH-11452), without editing that file. Sourced after it.
#
#   l11452_unlabel_setup <scratch root>
#     run after l7923_setup. Moves $root/l7923/curl to curl.l7923 and writes a
#     wrapper curl that answers TrkRemoveLabel itself: it drops the label
#     (by its fixture id) from the stored issue (by uuid), appends
#     `<seq> TrkRemoveLabel` to $LS_STATE/reqs and answers
#     {"data":{"issueRemoveLabel":{"success":true}}}. An arm for
#     TrkRemoveLabel (or any op) answers 429 like the base stub. Every other
#     request is handed to curl.l7923 unchanged.

l11452_unlabel_setup() {
  local root="$1"
  [ -x "$root/l7923/curl" ] || return 1
  [ -x "$root/l7923/curl.l7923" ] || mv "$root/l7923/curl" "$root/l7923/curl.l7923" || return 1
  cat > "$root/l7923/curl" <<'SH'
#!/bin/bash
S="$LS_STATE"; F="$LS_FIX"; data=""; out=""; fmt=""; url=""
a=("$@")
for ((i=0; i<${#a[@]}; i++)); do
  case "${a[$i]}" in
    --data-binary|-d) data="${a[$((i+1))]#@}" ;;
    -o) out="${a[$((i+1))]}" ;;
    -w) fmt="${a[$((i+1))]}" ;;
    http*) url="${a[$i]}" ;;
  esac
done
here="$(dirname "$0")"
[ "$url" = https://linear.example/graphql ] && [ -n "$data" ] || exec "$here/curl.l7923" "$@"
q=$(jq -r '.query // ""' "$data" 2>/dev/null)
op=$(printf '%s' "$q" | sed -nE '1s/^(query|mutation) ([A-Za-z]+).*/\2/p')
[ "$op" = TrkRemoveLabel ] || exec "$here/curl.l7923" "$@"
emit() {
  if [ -n "$out" ]; then printf '%s' "$2" > "$out"; else printf '%s' "$2"; fi
  [ -n "$fmt" ] && printf '%s' "$fmt" | sed "s/%{http_code}/$1/g"
  exit 0
}
n=$(( $(cat "$S/seq" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/seq"
printf '%s %s\n' "$n" "$op" >> "$S/reqs"
for arm in "arm-$op" arm-any; do
  [ -r "$S/$arm" ] && [ "$(cat "$S/$arm")" = ratelimit ] \
    && emit 429 '{"errors":[{"message":"Rate limit exceeded","extensions":{"code":"RATELIMITED"}}]}'
done
v=$(jq -c '.variables // {}' "$data")
name=$(jq -r --argjson v "$v" 'first(.[] | select(.id == $v.labelId)) | .name // empty' "$F/labels.json")
[ -n "$name" ] || emit 200 '{"data":{"issueRemoveLabel":{"success":false}}}'
I="$S/issues.json"
jq -c --argjson v "$v" --arg nm "$name" \
  'map(if .uuid == $v.id then .labels = [.labels[] | select(. != $nm)] else . end)' "$I" > "$I.tmp" && mv "$I.tmp" "$I"
emit 200 '{"data":{"issueRemoveLabel":{"success":true}}}'
SH
  chmod +x "$root/l7923/curl"
}
