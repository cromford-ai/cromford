# tests/lib/fake-flow-world.d/5.sh: fake-world additions for the archived rows (#9957).
# owner: BH-9924.5
#   ffw_queue_row <p> <KEY> <status> <enqueued_at>   one build_queue row
#   ffw_closed_issue <repo> <n>   repos/<repo>/issues/<n> answers a CLOSED issue
ffw_queue_row() {
  ffw_sql "INSERT INTO build_queue (project, ticket_key, status, enqueued_at, updated_at) VALUES (?,?,?,?,?)" "$1" "$2" "$3" "$4" "$4" >/dev/null
}
ffw_closed_issue() {
  mkdir -p "$T/ffw-fix"
  jq -nc --argjson n "$2" '{number: $n, state: "closed", title: ("closed " + ($n | tostring)), body: "", labels: [{name: "ai-build"}], html_url: null}' \
    > "$T/ffw-fix/issue-${1//\//_}-$2.json"
  ffw_gh_path "repos/$1/issues/$2" 200 "$T/ffw-fix/issue-${1//\//_}-$2.json"
}
