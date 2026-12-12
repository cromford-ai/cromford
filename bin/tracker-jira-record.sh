#!/bin/bash
# bin/tracker-jira-record.sh — record Jira fixtures from a real site, and
# compare a recorded set with a hand-written one (BH-7925).
#
# OPERATOR-TOOL: a person with read access to a Jira sandbox site, on the box that holds the project's Jira env file, when the hand-written Jira fixtures must be checked against a real site (record, then compare).
#
#   bin/tracker-jira-record.sh record [--rename OLD=NEW]... <project> <out-dir> <KEY>...
#   bin/tracker-jira-record.sh compare <recorded-dir> <fixture-dir>
#
# RECORD reads <project>'s Jira context (trk_jira_context: the env file and the
# tracker_jira.<project>.* rows), checks every KEY against the read allowlist
# before any request, and then sends GET requests only, each through the Jira
# seam (_trk_jira_http in bin/lib/tracker/jira.sh):
#   /rest/api/3/myself                                   -> myself.json
#   the adapter's issue read and its whole comment thread
#   (_trk_jira_fetch)                                    -> issue-<KEY>.json, comments-<KEY>.json
#   /rest/api/3/issue/<KEY>/transitions                  -> transitions-<KEY>.json
#   /rest/api/3/search/jql?jql=<the KEYs' projects and
#   the build label>, one page of trk_search.max_rows    -> search-page1.json
# These are the file names tests/lib/tracker-jira-stub.sh serves.
# comments-<KEY>.json is the whole thread as one page.
#
# RECORD refuses (rc 1, no request) when the context has no JIRA_SITE: with no
# host there is nothing to scrub the site name with or check it against.
#
# THE SCRUB, before any file is written. Every account (an object with an
# accountId, or an ADF mention node {"type":"mention","attrs":{"id","text"}})
# gets a number n in order of first sight: myself, then each KEY's issue,
# comments and transitions in argument order, then the search. Its accountId
# (or mention attrs.id) becomes fixture-account-<n>, its emailAddress
# user<n>@example.com and its displayName (or the mention text without the @)
# Fixture User <n>, in that object and in every string of every file; a
# mention's attrs.text becomes @Fixture User <n>. avatarUrls are dropped. The
# real cloud id becomes 33333333-3333-3333-3333-333333333333 in every string,
# in any letter case, and the real site host sandbox-example.atlassian.net.
# The same input gives the same bytes.
# --rename OLD=NEW (repeatable) then rewrites the issue key OLD to NEW in every
# string and file name (CROM-1 does not match inside CROM-10 or XCROM-1).
# walk() is bottom-up: an accountId string is already fixture-account-<n>
# when its object is visited, so the object takes <n> from it.
#
# THE LEAK CHECK, after the scrub, fail-closed. If any output still holds the
# token, the credential email, the real cloud id (any case), the real site
# host, an account-id-shaped string (<digits>:<36 hex or dash> or a 24-hex id)
# or an email address outside example.com, nothing is written: rc 1 and one
# line that names the file and the kind, never the value. The token and the
# email reach grep through a file descriptor, never through argv.
#
# ATOMIC. The files go to <out-dir>.tmp.<pid>, then one mv to <out-dir>. An
# <out-dir> that exists is refused. On any failure no <out-dir> and no temp dir
# is left.
#
# Exit: 0 written; 1 a bad context, a refused KEY, a leak, bad JSON or a 4xx;
# 75 rate-limited, 5xx or no answer (retry later); 2 usage.
#
# COMPARE prints `MISSING <file> <path>` for every leaf path that a file of
# <fixture-dir> has and the same file of <recorded-dir> lacks. Array indexes
# fold to [], so an array of 3 and an array of 0 have the same path. A path
# only in the recorded file prints nothing. Only file names in both dirs are
# read. Exit 1 if a line was printed, or if a file of either dir is not valid
# JSON (one stderr line names it); else 0.
set -uo pipefail

DIR=$(cd "$(dirname "$0")/.." && pwd)
FX_CLOUD=33333333-3333-3333-3333-333333333333
FX_HOST=sandbox-example.atlassian.net
KEY_RE='^[A-Z][A-Z0-9_]{1,9}-[1-9][0-9]*$'

usage() {
  printf 'usage: %s record [--rename OLD=NEW]... <project> <out-dir> <KEY>...\n       %s compare <recorded-dir> <fixture-dir>\n' "$0" "$0" >&2
  exit 2
}
# say <msg...> writes `<STAMP> <msg>` to stderr: the standard say (BH-10695)
# with LOG pointed at stderr. Nothing else here reads LOG.
LOG=/dev/stderr
# shellcheck disable=SC1091
. "$DIR/bin/lib/std/log.sh"

# The scrub, one jq program over every file: $names[i] is the name of input i.
# shellcheck disable=SC2016
SCRUB_JQ='
def uniq_in_order: reduce .[] as $x ([]; if any(.[]; . == $x) then . else . + [$x] end);
[inputs] as $docs
| def mention: .type == "mention" and ((.attrs.id? | type) == "string");
  ([$docs[] | .. | objects
    | if (.accountId | type) == "string" then .accountId elif mention then .attrs.id else empty end] | uniq_in_order) as $ids
| ([$ids | to_entries[] | .value as $id | (.key + 1) as $n
    | ([$docs[] | .. | objects | select(.accountId == $id)] | .[0]) as $o
    | ([$docs[] | .. | objects | select(mention and .attrs.id == $id) | .attrs.text | select(type == "string") | ltrimstr("@")] | .[0]) as $mname
    | (if ($o.displayName | type) == "string" then $o.displayName else $mname end) as $name
    | [[$id, "fixture-account-\($n)"]]
      + (if ($o.emailAddress | type) == "string" and ($o.emailAddress | length) > 0 then [[$o.emailAddress, "user\($n)@example.com"]] else [] end)
      + (if ($name | type) == "string" and ($name | length) >= 3 then [[$name, "Fixture User \($n)"]] else [] end)
   ] | add // []) as $acct
| ($acct
   + (if $cloud != "" and $cloud != $fxcloud then [[$cloud, $fxcloud]] else [] end)
   + (if $host != "" and $host != $fxhost then [[$host, $fxhost]] else [] end)
  | sort_by(-(.[0] | length))) as $pairs
| def rep: reduce $pairs[] as $p (.; split($p[0]) | join($p[1]));
  def cl: if $cloud != "" and $cloud != $fxcloud and ($cloud | test("^[0-9A-Fa-f-]+$")) then gsub($cloud; $fxcloud; "i") else . end;
  def ren: reduce $renames[] as $r (.; gsub("(?<![A-Za-z0-9])" + $r[0] + "(?![0-9])"; $r[1]));
  [range(0; $docs | length) as $i
   | {name: ($names[$i] | ren),
      doc: ($docs[$i]
            | walk(if type == "object" then
                     del(.avatarUrls)
                     | if (.accountId | type) == "string" and (.accountId | test("^fixture-account-[0-9]+$")) then
                         (.accountId | ltrimstr("fixture-account-")) as $n
                         | (if has("displayName") then .displayName = "Fixture User \($n)" else . end)
                         | (if has("emailAddress") then .emailAddress = "user\($n)@example.com" else . end)
                       else . end
                     | if mention and (.attrs.id | test("^fixture-account-[0-9]+$")) then
                         .attrs.text = "@Fixture User \(.attrs.id | ltrimstr("fixture-account-"))"
                       else . end
                   elif type == "string" then rep | cl | ren
                   else . end))}]
'

# _rec_fail <tmp> <rc> — remove the temp dirs and return rc.
RAW=""; TMPOUT=""
rec_cleanup() { [ -n "$RAW" ] && rm -rf "$RAW"; [ -n "$TMPOUT" ] && rm -rf "$TMPOUT"; RAW=""; TMPOUT=""; }

record() {
  local -a renames=() keys=() names=() files=()
  local project out k rc proj projs="" jql max fields enc kind f host cloud
  while [ $# -gt 0 ]; do
    case "$1" in
      --rename)
        [ $# -ge 2 ] || usage
        local old="${2%%=*}" new="${2#*=}"
        [[ "$old" =~ $KEY_RE ]] && [[ "$new" =~ $KEY_RE ]] && [ "$2" != "$old" ] || { say "--rename $2 is not OLD=NEW issue keys"; exit 2; }
        renames+=("$old" "$new"); shift 2 ;;
      --*) usage ;;
      *) break ;;
    esac
  done
  [ $# -ge 3 ] || usage
  project="$1"; out="$2"; shift 2
  keys=("$@")
  out="${out%/}"
  [ -e "$out" ] && { say "$out already exists; nothing written"; return 1; }
  [ -d "$(dirname "$out")" ] || { say "the parent of $out is not a directory"; return 1; }

  # shellcheck source=bin/lib/tracker.sh
  . "$DIR/bin/lib/tracker.sh" || return 1
  tracker_load jira || { say "the jira adapter did not load"; return 1; }
  TRK_DRY=0; TRK_LOG=""; TRK_ERR=""; TRK_REQ_FILE=""
  trk_jira_context "$project" || { say "the jira context for $project did not load; nothing written"; return 1; }
  [ -n "${TRK_JIRA_SITE:-}" ] || { say "the jira context for $project has no JIRA_SITE; the host scrub needs it; nothing sent"; return 1; }
  # Every KEY passes the read guard before the first request.
  for k in "${keys[@]}"; do
    _trk_jira_guard "$k" read || { say "$k is refused by the read allowlist; nothing sent"; return 1; }
    proj="${k%-*}"
    case " $projs " in *" $proj "*) ;; *) projs="${projs:+$projs }$proj" ;; esac
  done

  RAW=$(mktemp -d "${TMPDIR:-/tmp}/trk-record.XXXXXX") || return 1
  trap rec_cleanup EXIT
  rc=0
  _trk_jira_http GET /rest/api/3/myself > "$RAW/myself.json" || rc=$?
  [ "$rc" = 0 ] || { say "GET /rest/api/3/myself answered rc $rc; nothing written"; rec_cleanup; return "$rc"; }
  names+=(myself.json); files+=("$RAW/myself.json")
  for k in "${keys[@]}"; do
    _trk_jira_fetch "$k" "$RAW/issue-$k.json" "$RAW/thread-$k.json" || rc=$?
    [ "$rc" = 0 ] || { say "the read of $k answered rc $rc; nothing written"; rec_cleanup; return "$rc"; }
    jq -c '{startAt: 0, maxResults: length, total: length, comments: .}' "$RAW/thread-$k.json" > "$RAW/comments-$k.json" \
      || { say "the thread of $k is not JSON; nothing written"; rec_cleanup; return 1; }
    _trk_jira_http GET "/rest/api/3/issue/$k/transitions" > "$RAW/transitions-$k.json" || rc=$?
    [ "$rc" = 0 ] || { say "GET the transitions of $k answered rc $rc; nothing written"; rec_cleanup; return "$rc"; }
    names+=("issue-$k.json" "comments-$k.json" "transitions-$k.json")
    files+=("$RAW/issue-$k.json" "$RAW/comments-$k.json" "$RAW/transitions-$k.json")
  done
  # shellcheck disable=SC2086 # validated Jira project keys, split on purpose
  jql="project in ($(printf '"%s",' $projs | sed 's/,$//')) AND labels = \"${TRK_JIRA_LABEL:-ai-build}\" ORDER BY updated DESC"
  max=$(_trk_search_max 2>/dev/null)   # settings row trk_search.max_rows (bin/lib/tracker.sh)
  fields="$(_trk_jira_fields),updated,comment"
  enc=$(jq -rn --arg j "$jql" '$j | @uri')
  _trk_jira_http GET "/rest/api/3/search/jql?jql=$enc&maxResults=$max&fields=$fields" > "$RAW/search-page1.json" || rc=$?
  [ "$rc" = 0 ] || { say "GET /rest/api/3/search/jql answered rc $rc; nothing written"; rec_cleanup; return "$rc"; }
  names+=(search-page1.json); files+=("$RAW/search-page1.json")
  for f in "${files[@]}"; do
    jq -e 'type == "object"' "$f" >/dev/null 2>&1 || { say "$(basename "$f") is not a JSON object; nothing written"; rec_cleanup; return 1; }
  done

  host="${TRK_JIRA_SITE#https://}"; host="${host%%/*}"
  cloud="${TRK_JIRA_BASE%/}"; cloud="${cloud##*/}"
  jq -n -c --argjson names "$(printf '%s\n' "${names[@]}" | jq -R . | jq -sc .)" \
     --argjson renames "$( [ "${#renames[@]}" -gt 0 ] && printf '%s\n' "${renames[@]}" | jq -R . | jq -sc '[range(0; length; 2) as $i | [.[$i], .[$i+1]]]' || echo '[]')" \
     --arg cloud "$cloud" --arg fxcloud "$FX_CLOUD" --arg host "$host" --arg fxhost "$FX_HOST" \
     "$SCRUB_JQ" "${files[@]}" > "$RAW/scrubbed.json" 2>/dev/null \
    || { say "the scrub failed; nothing written"; rec_cleanup; return 1; }

  TMPOUT="$out.tmp.$$"
  mkdir "$TMPOUT" || { say "could not make $TMPOUT"; TMPOUT=""; rec_cleanup; return 1; }
  local n i name
  n=$(jq length "$RAW/scrubbed.json")
  for ((i = 0; i < n; i++)); do
    name=$(jq -r --argjson i "$i" '.[$i].name' "$RAW/scrubbed.json")
    [[ "$name" =~ ^[A-Za-z0-9_.-]+\.json$ ]] || { say "bad output name $name; nothing written"; rec_cleanup; return 1; }
    jq --argjson i "$i" '.[$i].doc' "$RAW/scrubbed.json" > "$TMPOUT/$name" || { rec_cleanup; return 1; }
  done
  # The leak check: never print the value, only the file and the kind.
  for f in "$TMPOUT"/*.json; do
    kind=""
    [ -n "${TRK_JIRA_TOKEN:-}" ] && grep -qFf <(printf '%s\n' "$TRK_JIRA_TOKEN") -- "$f" && kind="the API token"
    [ -z "$kind" ] && [ -n "${TRK_JIRA_EMAIL:-}" ] && grep -qiFf <(printf '%s\n' "$TRK_JIRA_EMAIL") -- "$f" && kind="the credential email"
    [ -z "$kind" ] && [ -n "$cloud" ] && [ "$cloud" != "$FX_CLOUD" ] && grep -qiF -- "$cloud" "$f" && kind="the real cloud id"
    [ -z "$kind" ] && [ "$host" != "$FX_HOST" ] && grep -qiF -- "$host" "$f" && kind="the real site host"
    [ -z "$kind" ] && grep -qE -e '[0-9]+:[0-9A-Fa-f-]{36}' -e '(^|[^0-9A-Za-z])[0-9a-fA-F]{24}([^0-9A-Za-z]|$)' -- "$f" && kind="an account id"
    [ -z "$kind" ] && grep -oE '[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}' -- "$f" | grep -qviE '@example\.com$' && kind="an email address outside example.com"
    if [ -n "$kind" ]; then
      say "$(basename "$f") still holds $kind after the scrub; nothing written"
      rec_cleanup; return 1
    fi
  done
  mv "$TMPOUT" "$out" || { say "could not move the recording to $out"; rec_cleanup; return 1; }
  TMPOUT=""
  rec_cleanup
  printf 'tracker-jira-record: wrote %s files to %s\n' "$n" "$out"
  return 0
}

# leaves <file> — every leaf path, array indexes folded to [], one per line.
# shellcheck disable=SC2016
LEAVES_JQ='
def seg: if type == "number" then "[]" elif test("^[A-Za-z_][A-Za-z0-9_]*$") then "." + . else "[" + tojson + "]" end;
[paths(scalars) | map(seg) | join("")]
+ [paths(type == "array" and length == 0) | (map(seg) | join("")) + "[]"]
+ [paths(type == "object" and length == 0) | map(seg) | join("")]
| .[] | select(. != "")'

compare() {
  local rec="${1:-}" fix="${2:-}" f b miss=0 out fl rl
  [ $# -eq 2 ] && [ -d "$rec" ] && [ -d "$fix" ] || usage
  for f in "$fix"/*.json; do
    [ -e "$f" ] || continue
    b=$(basename "$f")
    [ -r "$rec/$b" ] || continue
    fl=$(jq -r "$LEAVES_JQ" "$f" 2>/dev/null) || { say "$f is not valid JSON"; return 1; }
    rl=$(jq -r "$LEAVES_JQ" "$rec/$b" 2>/dev/null) || { say "$rec/$b is not valid JSON"; return 1; }
    out=$(comm -23 <([ -n "$fl" ] && printf '%s\n' "$fl" | LC_ALL=C sort -u) \
                   <([ -n "$rl" ] && printf '%s\n' "$rl" | LC_ALL=C sort -u))
    [ -n "$out" ] || continue
    while IFS= read -r p; do printf 'MISSING %s %s\n' "$b" "$p"; miss=1; done <<<"$out"
  done
  [ "$miss" = 0 ]
}

[ $# -ge 1 ] || usage
case "$1" in
  record) shift; record "$@"; exit $? ;;
  compare) shift; compare "$@"; exit $? ;;
  *) usage ;;
esac
