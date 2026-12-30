#!/bin/bash
# tests/lib/linear-stub.bh-7923.sh — a STATEFUL Linear GraphQL stub plus the
# jobs-worker settings route (BH-7923). A create is stored, and the next search,
# list, read or comment sees it, so a filer's second run can prove it creates
# nothing. Sourced by tests/trk-file.bh-7923-test.sh and
# tests/filers-dedupe-create-test.sh. No network. It does not change
# tests/lib/linear-stub.bh-7920.sh (a fixture player for other suites).
#
#   l7923_setup <scratch root> <fixture dir>
#                         writes $root/l7923/curl and $root/l7923/gh, exports
#                         LS_STATE, LS_FIX and the jobs client env, and puts
#                         $root/l7923 first on PATH. The issue store starts as
#                         <fixture dir>/issues.json.
#   l7923_set <key> <value>      one settings row (200)
#   l7923_unset <key>            drop a row (the worker answers 404)
#   l7923_count [<op>]           Linear requests so far (all, or one operation)
#   l7923_issue_count            issues in the store
#   l7923_issue <identifier>     one stored issue, compact JSON
#   l7923_seed <identifier> <title> <body> [<state type>] [<updatedAt>] [<labels csv>]
#                                put an issue in the store without a request
#   l7923_arm <ratelimit|fail> [<op>]  every later request for <op> (default:
#                                any op) answers 429 RATELIMITED, or a 400
#   l7923_disarm                 drop every arm
#   l7923_gh_calls               lines in gh.log (the gh stub always fails)
#
# THE OPERATIONS, routed on the operation name in the query text:
#   TrkTeam      the fixture team (team.json) with the fixture labels
#   TrkLabels    the fixture labels whose name equals variables.name (ci)
#   TrkCreate    appends CRO-<seq> (title, description, labels by id), success
#   TrkSearch    stored issues whose title holds variables.q (ci), first variables.n
#   TrkIssues    stored issues on the label (ci), open unless the query has no
#                state filter, updatedAt >= variables.since when the query has it
#   TrkIssue     one stored issue by identifier, with its comments
#   TrkIssueMeta the same issue as a mutation reads it (uuid, team, states)
#   TrkComment   appends a comment to the stored issue (by uuid)
#   TrkAddLabel  adds a fixture label to the stored issue (by uuid)
# Any other operation answers 400. Each request is one `<seq> <op>` line in
# $LS_STATE/reqs. The stub never writes argv, a header or a request body:
# the key rides on curl's argv and is only compared with LS_KEY_EXPECT
# (`badauth <seq>` in $LS_STATE/authbad when it differs).

l7923_setup() {
  local root="$1" fix="$2"
  mkdir -p "$root/l7923" "$root/l7923s" || return 1
  export LS_STATE="$root/l7923s" LS_FIX="$fix"
  export HARNESS_SECRET=fixture-secret JOBS_URL=https://jobs.example JOBS_RETRIES=0 JOBS_TIMEOUT=5
  cp "$fix/issues.json" "$LS_STATE/issues.json" || return 1
  case ":$PATH:" in *":$root/l7923:"*) ;; *) export PATH="$root/l7923:$PATH" ;; esac
  cat > "$root/l7923/curl" <<'SH'
#!/bin/bash
S="$LS_STATE"; F="$LS_FIX"; url=""; data=""; out=""; fmt=""; auth=""
while [ $# -gt 0 ]; do
  case "$1" in
    --data-binary|-d) data="${2#@}"; shift ;;
    -o) out="$2"; shift ;;
    -w) fmt="$2"; shift ;;
    -X|-m|--max-time|--connect-timeout|-u) shift ;;
    -H) case "$2" in Authorization:*) auth="${2#Authorization: }" ;; esac; shift ;;
    http*) url="$1" ;;
  esac
  shift
done
emit() { # emit <code> <body>
  if [ -n "$out" ]; then printf '%s' "$2" > "$out"; else printf '%s' "$2"; fi
  [ -n "$fmt" ] && printf '%s' "$fmt" | sed "s/%{http_code}/$1/g"
  exit 0
}
case "$url" in
  https://jobs.example/api/settings/*)
    key="${url##*/}"; echo "$key" >> "$S/settings.log"
    f="$S/setting-$key"
    [ -r "$f" ] && emit "$(head -1 "$f")" "$(sed -n '2,$p' "$f")"
    emit 404 '{"error":"no such setting"}' ;;
  https://jobs.example/*) emit 404 '{}' ;;
  https://linear.example/graphql) ;;
  *) echo "$url" >> "$S/outside.log"; emit 000 '' ;;
esac
n=$(( $(cat "$S/seq" 2>/dev/null || echo 0) + 1 )); echo "$n" > "$S/seq"
q=$(jq -r '.query // ""' "$data" 2>/dev/null)
op=$(printf '%s' "$q" | sed -nE '1s/^(query|mutation) ([A-Za-z]+).*/\2/p')
printf '%s %s\n' "$n" "${op:-none}" >> "$S/reqs"
[ "$auth" = "${LS_KEY_EXPECT:-}" ] || echo "badauth $n" >> "$S/authbad"
for a in "arm-$op" arm-any; do
  [ -r "$S/$a" ] || continue
  case "$(cat "$S/$a")" in
    ratelimit) emit 429 '{"errors":[{"message":"Rate limit exceeded","extensions":{"code":"RATELIMITED"}}]}' ;;
    fail) emit 400 '{"errors":[{"message":"armed failure","extensions":{"code":"INVALID_INPUT"}}]}' ;;
  esac
done
V() { jq -c '.variables // {}' "$data"; }
I="$S/issues.json"
now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
put() { jq -c "$@" "$I" > "$I.tmp" && mv "$I.tmp" "$I"; }
node_row() { # the list/search node shape
  printf '%s' '{identifier, title, url, updatedAt, state: {name: .stateName, type: .stateType},
    labels: {nodes: [.labels[] | {name: .}]}, comments: {nodes: [.comments[] | {id: .id}], pageInfo: {hasNextPage: false}}}'
}
case "$op" in
  TrkTeam)
    emit 200 "$(jq -c --slurpfile l "$F/labels.json" '{data: {teams: {nodes: [{id, labels: {nodes: [$l[0][] | {id, name}]}}]}}}' "$F/team.json")" ;;
  TrkLabels)
    emit 200 "$(jq -c --argjson v "$(V)" '{data: {issueLabels: {nodes: [.[] | select((.name | ascii_downcase) == ($v.name | ascii_downcase))]}}}' "$F/labels.json")" ;;
  TrkCreate)
    seq=$(( $(cat "$S/issue-seq" 2>/dev/null || echo 0) + 1 )); echo "$seq" > "$S/issue-seq"
    key="CRO-$seq"; uuid=$(printf 'c0de0000-0000-4000-8000-%012d' "$seq")
    put --argjson v "$(V)" --slurpfile l "$F/labels.json" --arg k "$key" --arg u "$uuid" --arg now "$now" \
      '. + [{uuid: $u, identifier: $k, title: $v.input.title, description: $v.input.description,
             url: ("https://linear.app/cro/issue/" + $k), stateName: "Todo", stateType: "unstarted",
             labels: [$l[0][] | select(.id as $i | ($v.input.labelIds // []) | index($i)) | .name],
             comments: [], updatedAt: $now}]'
    emit 200 "$(jq -nc --arg k "$key" --arg u "$uuid" '{data: {issueCreate: {success: true, issue: {id: $u, identifier: $k, url: ("https://linear.app/cro/issue/" + $k)}}}}')" ;;
  TrkSearch)
    emit 200 "$(jq -c --argjson v "$(V)" "{data: {issues: {nodes: ([.[] | select((.title | ascii_downcase) | contains(\$v.q | ascii_downcase))][:\$v.n] | map($(node_row)))}}}" "$I")" ;;
  TrkIssues)
    open=0; case "$q" in *'nin: ["completed", "canceled"]'*) open=1 ;; esac
    since=0; case "$q" in *'updatedAt: { gte: $since }'*) since=1 ;; esac
    emit 200 "$(jq -c --argjson v "$(V)" --argjson open "$open" --argjson since "$since" \
      "{data: {issues: {nodes: ([.[] | select(any(.labels[]; ascii_downcase == (\$v.label | ascii_downcase)))
        | select(\$open == 0 or (.stateType != \"completed\" and .stateType != \"canceled\"))
        | select(\$since == 0 or ((.updatedAt | sub(\"\\\\.[0-9]+Z\$\"; \"Z\") | fromdateiso8601) >= (\$v.since | sub(\"\\\\.[0-9]+Z\$\"; \"Z\") | fromdateiso8601)))]
        | map($(node_row))), pageInfo: {hasNextPage: false, endCursor: null}}}}" "$I")" ;;
  TrkIssue)
    # As a GraphQL server: a comment carries its id only when the query selects it.
    cid=0; case "$q" in *'comments(first: 250) { nodes { id '*) cid=1 ;; esac
    b=$(jq -c --argjson v "$(V)" --argjson cid "$cid" 'first(.[] | select(.identifier == $v.id or .uuid == $v.id))
      | {data: {issue: {identifier, title, description, url, state: {name: .stateName, type: .stateType},
         labels: {nodes: [.labels[] | {name: .}]},
         comments: {nodes: [.comments[] | {body, createdAt, user: {name: .author, displayName: .author}, botActor: null} + (if $cid == 1 then {id} else {} end)], pageInfo: {hasNextPage: false}}}}}' "$I")
    [ -n "$b" ] && emit 200 "$b"
    emit 200 '{"data":{"issue":null},"errors":[{"message":"Entity not found: Issue","extensions":{"code":"INVALID_INPUT"}}]}' ;;
  TrkIssueMeta)
    b=$(jq -c --argjson v "$(V)" --slurpfile l "$F/labels.json" 'first(.[] | select(.identifier == $v.id or .uuid == $v.id))
      | . as $i | {data: {issue: {id: .uuid, identifier, state: {id: "st-1"},
         labels: {nodes: [$l[0][] | select(.name as $n | $i.labels | index($n)) | {id, name}]},
         team: {key: "CRO", states: {nodes: [{id: "st-1", name: "Todo", type: "unstarted", position: 1},
           {id: "st-2", name: "Done", type: "completed", position: 2}]}}}}}' "$I")
    [ -n "$b" ] && emit 200 "$b"
    emit 200 '{"data":{"issue":null},"errors":[{"message":"Entity not found: Issue","extensions":{"code":"INVALID_INPUT"}}]}' ;;
  TrkComment)
    v=$(V)
    jq -e --argjson v "$v" 'any(.[]; .uuid == $v.id)' "$I" >/dev/null || emit 200 '{"data":null,"errors":[{"message":"Entity not found"}]}'
    put --argjson v "$v" --arg now "$now" --arg c "cm-$n" \
      'map(if .uuid == $v.id then .comments += [{id: $c, body: $v.body, createdAt: $now, author: "harness"}] | .updatedAt = $now else . end)'
    emit 200 "$(jq -nc --arg c "cm-$n" '{data: {commentCreate: {success: true, comment: {id: $c}}}}')" ;;
  TrkAddLabel)
    v=$(V)
    name=$(jq -r --argjson v "$v" 'first(.[] | select(.id == $v.labelId)) | .name' "$F/labels.json")
    [ -n "$name" ] || emit 200 '{"data":{"issueAddLabel":{"success":false}}}'
    put --argjson v "$v" --arg nm "$name" --arg now "$now" \
      'map(if .uuid == $v.id then .labels = ((.labels + [$nm]) | unique) | .updatedAt = $now else . end)'
    emit 200 '{"data":{"issueAddLabel":{"success":true}}}' ;;
esac
emit 400 '{"errors":[{"message":"unknown operation","extensions":{"code":"GRAPHQL_VALIDATION_FAILED"}}]}'
SH
  cat > "$root/l7923/gh" <<'SH'
#!/bin/bash
echo "gh call" >> "$LS_STATE/gh.log"
exit 1
SH
  chmod +x "$root/l7923/curl" "$root/l7923/gh"
}

l7923_set() {
  jq -n --arg k "$1" --arg v "$2" '{setting:{key:$k,value:$v}}' | { echo 200; cat; } > "$LS_STATE/setting-$1"
}
l7923_unset() { rm -f "$LS_STATE/setting-$1"; }
l7923_count() {
  if [ -n "${1:-}" ]; then cat "$LS_STATE/reqs" 2>/dev/null | awk -v o="$1" '$2 == o' | grep -c .
  else cat "$LS_STATE/reqs" 2>/dev/null | grep -c .; fi
}
l7923_issue_count() { jq 'length' "$LS_STATE/issues.json"; }
l7923_issue() { jq -c --arg k "$1" 'first(.[] | select(.identifier == $k))' "$LS_STATE/issues.json"; }
l7923_seed() {
  local k="$1" t="$2" b="$3" st="${4:-unstarted}" up="${5:-2026-11-26T10:00:00.000Z}" lc="${6:-}"
  jq -c --arg k "$k" --arg t "$t" --arg b "$b" --arg st "$st" --arg up "$up" --arg lc "$lc" \
    '. + [{uuid: ("5eed0000-0000-4000-8000-" + ($k | ascii_downcase | gsub("[^0-9]"; "") | ("000000000000" + .) | .[-12:])),
           identifier: $k, title: $t, description: $b, url: ("https://linear.app/cro/issue/" + $k),
           stateName: (if $st == "completed" then "Done" elif $st == "canceled" then "Canceled" else "Todo" end),
           stateType: $st, labels: ($lc | split(",") | map(select(. != ""))), comments: [], updatedAt: $up}]' \
    "$LS_STATE/issues.json" > "$LS_STATE/issues.json.tmp" && mv "$LS_STATE/issues.json.tmp" "$LS_STATE/issues.json"
}
l7923_arm() { printf '%s\n' "$1" > "$LS_STATE/arm-${2:-any}"; }
l7923_disarm() { rm -f "$LS_STATE"/arm-*; }
l7923_gh_calls() { cat "$LS_STATE/gh.log" 2>/dev/null | grep -c .; }
