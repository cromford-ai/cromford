# tests/lib/fake-flow-world.d/8.sh: fake-world additions for the PR area (#9958).
# owner: BH-9924.8
#   ffw_open_pr <repo> <n> <head-ref> <sha> <mergeable_state> [<file>...]
#                  the PR in the open-PR list ($T/ffw-gh/<r>/pulls.1.json, the
#                  collect.sh read), and three path fixtures: pulls/<n> (state
#                  open, head sha/ref, base main, mergeable_state, html_url),
#                  pulls/<n>/files (the files given) and compare/<sha>...main
#                  (the files in FFW_BASE_FILES, space-separated).
#   ffw_main_red <repo> <decision> <job> <sha>   one main_red_verdicts row, one
#                  pause_flags row main-red-<o>-<r> active 1 and one main_red
#                  row (job, sha, since, run_url). A job of `-` writes the
#                  verdict only (a verdict with no live freeze).
#   ffw_pr_error <repo> <head-sha> <job> <error>   one main_red_pr_errors row
#   ffw_gh_comment_writable   wraps the fake gh: `-X POST
#                  repos/<o>/<r>/issues/<n>/comments -F body=@<file>` appends
#                  {id, body} to $T/ffw-gh/<r>/comments.<n>.json (the file the
#                  GET answers) and logs the call. The status in
#                  $T/ffw-gh/<r>/comments.<n>.post-status (when present) fails
#                  it. Every other write is still refused (404).
#   ffw_fake_box_for <h> <box>   <h>/bin/box-for.sh prints <box>
ffw_open_pr() {
  local repo="$1" n="$2" ref="$3" sha="$4" ms="$5" r f
  shift 5
  r="${repo#*/}"; f="$T/ffw-fix/pr8-${repo//\//_}-$n"
  mkdir -p "$T/ffw-fix" "$T/ffw-gh/$r"
  [ -s "$T/ffw-gh/$r/pulls.1.json" ] || echo '[]' > "$T/ffw-gh/$r/pulls.1.json"
  jq -c --argjson n "$n" --arg h "$ref" '. + [{number: $n, head: {ref: $h}}]' "$T/ffw-gh/$r/pulls.1.json" > "$f.list" \
    && mv "$f.list" "$T/ffw-gh/$r/pulls.1.json"
  jq -nc --argjson n "$n" --arg h "$ref" --arg s "$sha" --arg m "$ms" --arg r "$repo" \
    '{number: $n, state: "open", merged_at: null, mergeable_state: $m, head: {ref: $h, sha: $s}, base: {ref: "main"},
      html_url: ("https://github.example/" + $r + "/pull/" + ($n | tostring))}' > "$f.json"
  jq -nc '[$ARGS.positional[] | {filename: .}]' --args "$@" > "$f.files.json"
  # shellcheck disable=SC2086 # FFW_BASE_FILES is a space-separated list
  jq -nc '{files: [$ARGS.positional[] | {filename: .}]}' --args ${FFW_BASE_FILES:-} > "$f.compare.json"
  ffw_gh_path "repos/$repo/pulls/$n" 200 "$f.json"
  ffw_gh_path "repos/$repo/pulls/$n/files*" 200 "$f.files.json"
  ffw_gh_path "repos/$repo/compare/$sha...main" 200 "$f.compare.json"
}
ffw_main_red() {
  local repo="$1" d="$2" job="$3" sha="$4" name at="${FFW_NOW_ISO:-2026-11-01T00:00:00Z}"
  name="main-red-${repo//\//-}"
  ffw_sql "INSERT INTO main_red_verdicts (repo, decision, reason, sha, at) VALUES (?,?,?,?,?)
           ON CONFLICT(repo) DO UPDATE SET decision=excluded.decision, sha=excluded.sha, at=excluded.at" \
    "$repo" "$d" fixture "$sha" "$at" >/dev/null
  [ "$job" = - ] && return 0
  ffw_sql "INSERT INTO pause_flags (name, active, actor, reason, updated_at) VALUES (?,1,'fixture','main red',?)
           ON CONFLICT(name) DO UPDATE SET active=1, updated_at=excluded.updated_at" "$name" "$at" >/dev/null
  ffw_sql "INSERT INTO main_red (name, slug, project, active, sha, workflow, job, run_url, since, reason, updated_at) VALUES (?,?,?,1,?,'ci',?,?,?,'fixture',?)
           ON CONFLICT(name) DO UPDATE SET sha=excluded.sha, job=excluded.job, run_url=excluded.run_url, since=excluded.since, updated_at=excluded.updated_at" \
    "$name" "$repo" "${repo#*/}" "$sha" "$job" "https://github.example/$repo/actions/runs/77" "$at" "$at" >/dev/null
}
ffw_pr_error() {
  ffw_sql "INSERT INTO main_red_pr_errors (repo, head, job, error, run_at, at) VALUES (?,?,?,?,?,?)" \
    "$1" "$2" "$3" "$4" "${FFW_NOW_ISO:-2026-11-01T00:00:00Z}" "${FFW_NOW_ISO:-2026-11-01T00:00:00Z}" >/dev/null
}
ffw_gh_comment_writable() {
  [ -f "$T/ffw-stub/gh-c" ] && return 0
  mv -f "$T/ffw-stub/gh" "$T/ffw-stub/gh-c"
  sed "s#__FFW_T__#$T#g" > "$T/ffw-stub/gh" <<'GH'
#!/bin/bash
# fake gh comment writer (tests/lib/fake-flow-world.d/8.sh): no network
T="__FFW_T__"; D="$T/ffw-gh"
all="$*"; m=GET; path=""; bf=""; inc=0
a=("$@"); [ "${1:-}" = api ] && shift
while [ $# -gt 0 ]; do
  case "$1" in
    -i) inc=1; shift ;;
    -X) m="$2"; shift 2 ;;
    -F|-f) case "$2" in body=@*) bf="${2#body=@}" ;; esac; shift 2 ;;
    -H) shift 2 ;;
    *) [ -z "$path" ] && path="$1"; shift ;;
  esac
done
if [ "$m" = POST ] && [[ "$path" =~ ^repos/[^/]+/([^/]+)/issues/([0-9]+)/comments$ ]]; then
  r="${BASH_REMATCH[1]}"; n="${BASH_REMATCH[2]}"; f="$D/$r/comments.$n.json"
  echo "$all" >> "$T/ffw-gh.log"
  send() { if [ "$inc" = 1 ]; then printf 'HTTP/2 %s\r\nserver: fixture\r\n\r\n%s' "$1" "$2"; else printf '%s' "$2"; fi; [ "${1:0:1}" = 2 ] && exit 0; exit 1; }
  if [ -f "$D/$r/comments.$n.post-status" ]; then send "$(cat "$D/$r/comments.$n.post-status")" '{"message":"fixture"}'; fi
  mkdir -p "$D/$r"; [ -s "$f" ] || echo '[]' > "$f"
  jq -c --rawfile b "$bf" '. + [{id: (length + 1), body: $b}]' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
  send 201 '{"id":1}'
fi
exec "$T/ffw-stub/gh-c" "${a[@]}"
GH
  chmod +x "$T/ffw-stub/gh"
}
ffw_fake_box_for() {
  mkdir -p "$1/bin"
  printf '#!/bin/bash\necho %s\n' "$2" > "$1/bin/box-for.sh"
  chmod +x "$1/bin/box-for.sh"
}
