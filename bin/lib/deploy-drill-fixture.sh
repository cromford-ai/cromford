# shellcheck shell=bash
# bin/lib/deploy-drill-fixture.sh — the scratch world a deploy revert is played
# in (BH-11925). Sourced, never executed; defines ddf_* functions only. It is in
# bin/ and not in tests/ because the hub, where the monthly drill runs
# (bin/deploy-revert-drill.sh), does not receive tests/.
#
# The lanes are the REAL scripts of <src-bin>, reached through links. Only the
# edges are fake:
#   curl      the version endpoint, which answers the served sha, and the page
#             that the smoke check loads
#   gh        PR create, and the REST calls of gh_rest, on the local git origin
#   node      the sign-in check; qa-unbanned runs it or answers its own code
#   jobs-client, lane-alert, alert-line, beat, lead-verdict, merge-queue, sleep
# A fake that gets a call it does not know writes one line to calls/vendor and
# fails. An empty calls/vendor is the proof that no vendor was called.
#
# The world is <w>: bin/ fakebin/ env/ logs/ state/ (what the real lanes write)
# fake/ (what the fakes store) calls/ origins/ dev/ repos/<project>. Every lane
# in it starts under `env -i` (ddf_run), so no secret of the box reaches it.
#
#   ddf_make <w> <src-bin> [project]     build the world, one good commit on main
#   ddf_project <w> <project>            add one more project (own origin)
#   ddf_commit <w> <p> <file> <text> <n> [merge]  one PR merged to main: prints
#                                        its sha. `merge` = a true merge commit.
#   ddf_serve <w> <p> <sha>              production serves this sha ("" = it names none)
#   ddf_set <w> <key> <value>            a settings row (last one wins)
#   ddf_queue <w> <p> <sha>...           the merges wait for the train, in order
#   ddf_train <w> <p> <now>              one departure of the real train
#   ddf_run <w> <now> <script> [args]    run bin/<script> at clock <now>
#   ddf_row <w> <kind> <key>             status<TAB>detail of a ledger row
#   ddf_ready <w> <p> <drill status> <drill epoch>  the two rows act mode needs
#   ddf_drill_row <w> <status> <epoch>   the drill row alone
#   ddf_good <w> <p> <sha>               the watch row after a good window on <sha>
#   ddf_tick <w> <p> <now>               one run of the real live check watch
#   ddf_merge_pr <w> <p> <n>             merge a fake PR to main: prints the sha
#   ddf_reset <w>                        clear calls, ledger, settings and state
#
# What a test can write to change an answer (ddf_reset clears all of it):
#   fake/page-<p>     one HTTP code per page load, in order; the last one stays.
#                     `<code> <sha>` also makes production serve <sha> from then.
#   fake/signin-<p>   the same for the sign-in check: landed, bounce, timeout,
#                     nobrowser, clerk503, clerk429, banned, hang
#   fake/unban-rc     qa-unbanned.sh answers this code and runs nothing
#   fake/deployments.tsv  slug, id, sha, environment, state; newest first
#   <x>-down          worker settings put pause list list-rows label pr-create
#                     commits claim wake pull: that call fails
#                     (a ledger kind in put-down: only that kind)
#   no-lead-token, lead-refused, lead-exists   lead-verdict.sh refuses, for that reason

DDF_T0=1798000000   # the fixed clock of the world, 2026-12-22
# shellcheck disable=SC2034 # read by the suites and the drill
DDF_WINDOW_S=1800   # deploy_watch.window_min, in seconds
DDF_DATA='calls fake logs state builds'   # what ddf_reset empties

ddf_git() {
  local at="${DDF_AT:-$DDF_T0}"
  env GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0 \
    GIT_AUTHOR_NAME=fixture GIT_AUTHOR_EMAIL=fixture@example.test \
    GIT_COMMITTER_NAME=fixture GIT_COMMITTER_EMAIL=fixture@example.test \
    GIT_AUTHOR_DATE="@$at +0000" GIT_COMMITTER_DATE="@$at +0000" git "$@"
}

ddf_project() { # <w> <project>
  local w="$1" p="$2" o="$1/origins/$2.git"
  mkdir -p "$w/origins" "$w/dev" "$w/repos"
  ddf_git init -q --bare "$o" && ddf_git -C "$o" symbolic-ref HEAD refs/heads/main || return 1
  ddf_git init -q "$w/dev/$p" && ddf_git -C "$w/dev/$p" checkout -q -B main || return 1
  mkdir -p "$w/dev/$p/src"
  echo base > "$w/dev/$p/src/base.ts"
  ddf_git -C "$w/dev/$p" add -A && ddf_git -C "$w/dev/$p" commit -q -m "base" \
    && ddf_git -C "$w/dev/$p" remote add origin "$o" \
    && ddf_git -C "$w/dev/$p" push -q origin main \
    && ddf_git clone -q "$o" "$w/repos/$p" || return 1
  printf '%s org/%s https://%s.example.test - 1 box-drill 192.0.2.1\n' "$p" "$p" "$p" >> "$w/fleet.conf"
  printf 'VERSION_URL=https://%s.example.test/version\nDEPLOY_ROLLBACK=on\nQA_CLERK_SECRET_KEY=key-fixture-1\nQA_TEST_USER_ID=user_fixture1\n' "$p" > "$w/env/$p.env"
  ddf_git -C "$w/dev/$p" rev-parse HEAD > "$w/live/$p"
}

ddf_make() { # <w> <src-bin> [project]
  local w="$1" src="$2" p="${3:-drill-fixture}" f
  [ -d "$src/lib" ] || return 1
  for f in bin fakebin env locks live home tmp $DDF_DATA; do mkdir -p "$w/$f" || return 1; done
  for f in "$src"/*; do ln -s "$f" "$w/bin/${f##*/}" || return 1; done
  # The catalog, without the lane registry: a lane composes that one again in a
  # new tree (30 s), and through a link it would write into the real catalog/.
  mkdir "$w/catalog" || return 1
  for f in "$src"/../catalog/*; do
    case "${f##*/}" in lanes.d|lanes.json) ;; *) [ -e "$f" ] && ln -s "$(cd "${f%/*}" && pwd)/${f##*/}" "$w/catalog/" ;; esac
  done
  echo '{"lanes":[]}' > "$w/catalog/lanes.json"
  for f in jobs-client.sh lane-alert.sh alert-line.sh beat.sh lead-verdict.sh merge-queue.sh qa-unbanned.sh; do rm -f "$w/bin/$f"; done
  : > "$w/fleet.conf"; : > "$w/env/global.env"; : > "$w/calls/vendor"
  _ddf_fakes "$w" || return 1
  chmod +x "$w/bin/jobs-client.sh" "$w/bin/lane-alert.sh" "$w/bin/alert-line.sh" "$w/bin/beat.sh" \
    "$w/bin/lead-verdict.sh" "$w/bin/merge-queue.sh" "$w/bin/qa-unbanned.sh" "$w/fakebin/"*
  ddf_project "$w" "$p"
}

_ddf_fakes() { # <w>
  local w="$1"
  # ── the coordination client: rows in a TSV, an outage by a file ───────────
  cat > "$w/bin/jobs-client.sh" <<'SH'
JOBS_URL=http://jobs.example.test
_ddf_row() { awk -F'\t' -v k="$1" -v key="$2" '$1==k && $2==key {r=$3"\t"$4} END{if (r != "") print r}' "$HARNESS/fake/ledger.tsv" 2>/dev/null; }
_ddf_up() { echo "$*" >> "$HARNESS/calls/jobs"; [ ! -f "$HARNESS/worker-down" ]; }
setting_get() {
  local v
  [ -f "$HARNESS/worker-down" ] || [ -f "$HARNESS/settings-down" ] && return 1
  v=$(awk -F'\t' -v k="${1:-}" '$1==k {v=$2} END{print v}' "$HARNESS/fake/settings.tsv" 2>/dev/null)
  [ -n "$v" ] || return 2
  printf '%s' "$v"
}
job_ledger_put() {
  _ddf_up "put $1 $2 $3" || return 1
  [ -f "$HARNESS/put-down" ] && case "$(cat "$HARNESS/put-down")" in ''|"$1") return 1 ;; esac
  # A put with no detail keeps the old one, as the worker's COALESCE does.
  local d="${4:-}"; [ -n "$d" ] || d=$(_ddf_row "$1" "$2" | cut -f2-)
  printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$d" "${DEPLOY_ROLLBACK_NOW:-0}" >> "$HARNESS/fake/ledger.tsv"
}
job_ledger_claim() { # <kind> <key> <status> <stale_s> [terminal csv] [detail]
  local r at; _ddf_up "claim $1 $2 $3" || return 1
  [ -f "$HARNESS/claim-down" ] && return 1
  r=$(_ddf_row "$1" "$2"); r="${r%%	*}"
  if [ -n "$r" ]; then
    case ",${5:-}," in *",$r,"*) printf '%s' "$r"; return 3 ;; esac
    # The fifth column is the time of the write; a seeded row has none: old.
    at=$(awk -F'\t' -v k="$1" -v key="$2" '$1==k && $2==key {a=$5} END{print a+0}' "$HARNESS/fake/ledger.tsv")
    [ "$r" = "$3" ] && [ $(( ${DEPLOY_ROLLBACK_NOW:-0} - at )) -le "$4" ] && { printf '%s' "$r"; return 3; }
  fi
  job_ledger_put "$1" "$2" "$3" "${6:-}" && printf '%s' "$3"
}
wake_lane_put() { _ddf_up "wake $*" || return 1; [ -f "$HARNESS/wake-down" ] && return 1; echo "$*" >> "$HARNESS/calls/wakes"; }
job_ledger_row() {
  local r; _ddf_up "row $1 $2" || return 1
  r=$(_ddf_row "$1" "$2"); [ -n "$r" ] || return 2
  jq -nc --arg s "${r%%	*}" --arg d "${r#*	}" '{status:$s, detail:$d}'
}
job_ledger_get() { local r; _ddf_up "get $1 $2" || return 1; r=$(_ddf_row "$1" "$2"); [ -n "$r" ] || return 2; printf '%s' "${r%%	*}"; }
_jobs_req() { # <method> <path> [body]
  _ddf_up "$1 $2" || return 1
  case "$1 $2" in
    "GET /api/settings"*)
      [ -f "$HARNESS/settings-down" ] && return 1
      awk -F'\t' '{v[$1]=$2} END{for (k in v) print k "\t" v[k]}' "$HARNESS/fake/settings.tsv" 2>/dev/null \
        | jq -Rsc '{settings: [split("\n")[] | select(length > 0) | split("\t") | {key:.[0], value:.[1]}]}' ;;
    "GET /api/ledger?kind=deploy&status=verified&limit="*)
      [ -f "$HARNESS/list-rows-down" ] && return 1
      # The last line of a key is its row; the newest row comes first.
      tac "$HARNESS/fake/ledger.tsv" 2>/dev/null | awk -F'\t' '$1=="deploy" && !seen[$2]++ && $3=="verified"' \
        | jq -Rsc '{ledgers: [split("\n")[] | select(length > 0) | split("\t") | {key:.[1], status:.[2], detail:.[3]}]}' ;;
    "GET /api/ledger?kind="*)
      [ -f "$HARNESS/list-rows-down" ] && return 1
      local q="${2#*\?}" k s="" n=200 x
      for x in ${q//&/ }; do case "$x" in kind=*) k="${x#kind=}" ;; status=*) s="${x#status=}" ;; limit=*) n="${x#limit=}" ;; esac; done
      tac "$HARNESS/fake/ledger.tsv" 2>/dev/null | awk -F'\t' -v k="$k" -v s="$s" '$1==k && !seen[$2]++ && (s == "" || $3==s)' | awk -v n="$n" 'NR<=n' \
        | jq -Rsc '{ledgers: [split("\n")[] | select(length > 0) | split("\t") | {key:.[1], status:.[2], detail:.[3]}]}' ;;
    "PUT /api/pauses")
      [ -f "$HARNESS/pause-down" ] && return 1
      printf '%s\n' "$3" >> "$HARNESS/calls/pauses"
      jq -c --argjson n "$(wc -l < "$HARNESS/calls/pauses")" '. + {id:$n, ended_at:null}' <<<"$3" >> "$HARNESS/fake/pauses.jsonl"
      jq -nc --argjson r "$(tail -1 "$HARNESS/fake/pauses.jsonl")" '{pause:$r}' ;;
    "GET /api/pauses?"*) if [ -s "$HARNESS/fake/pauses.jsonl" ]; then jq -sc '{pauses: map(select(.ended_at == null)), truncated:false}' "$HARNESS/fake/pauses.jsonl"; else echo '{"pauses":[],"truncated":false}'; fi ;;
    "POST /api/pauses/"*/end)
      local id="${2#/api/pauses/}"; id="${id%/end}"
      jq -c --argjson i "$id" 'if .id == $i then .ended_at = "x" else . end' "$HARNESS/fake/pauses.jsonl" > "$HARNESS/fake/pauses.n" && mv "$HARNESS/fake/pauses.n" "$HARNESS/fake/pauses.jsonl"
      echo '{"pause":{}}' ;;
    *) echo "jobs $1 $2" >> "$HARNESS/calls/vendor"; return 1 ;;
  esac
}
deploy_queue_rows_on() { return 1; }
deploy_queue_list() { return 0; }
merge_queue_put() { echo "put $*" >> "$HARNESS/calls/mq"; }
merge_queue_set() { echo "$*" >> "$HARNESS/calls/mq"; }
SH
  cat > "$w/bin/lane-alert.sh" <<'SH'
#!/bin/bash
sev=warn; id=-
case " $* " in *" --resolve "*) echo "$*" >> "$HARNESS/calls/resolved"; exit 0 ;; esac
while [ $# -gt 0 ]; do case "$1" in --severity) sev="$2"; shift 2 ;; --id) id="$2"; shift 2 ;; *) break ;; esac; done
printf '%s\t%s\t%s\n' "$sev" "$id" "$*" >> "$HARNESS/calls/alerts"
SH
  printf '#!/bin/bash\necho "line $*" >> "$HARNESS/calls/alertlines"\n' > "$w/bin/alert-line.sh"
  printf '#!/bin/bash\necho "$1" >> "$HARNESS/calls/beats"\n' > "$w/bin/beat.sh"
  # As the real one: without the lead token, or refused, it is rc 1 and the
  # reason on stderr. lead-exists is the worker's 409 for a second request.
  cat > "$w/bin/lead-verdict.sh" <<'SH'
#!/bin/bash
[ -f "$HARNESS/no-lead-token" ] && { echo "lead-verdict: no readable lead token file" >&2; exit 1; }
[ -f "$HARNESS/lead-refused" ] && { echo "HTTP 503" >&2; exit 1; }
[ -f "$HARNESS/lead-exists" ] && { echo 'lead-verdict: request refused: {"error":"a lead review request for this repo, pr and head_sha already exists with different scope_notes"}' >&2; exit 1; }
echo "$*" >> "$HARNESS/calls/lead"
SH
  cat > "$w/bin/qa-unbanned.sh" <<'SH'
#!/bin/bash
echo "$1 $2 wait=${QA_UNBAN_WAIT:-}" >> "$HARNESS/calls/unban"
[ -s "$HARNESS/fake/unban-rc" ] && exit "$(cat "$HARNESS/fake/unban-rc")"
shift 3; exec "$@"
SH
  printf '#!/bin/bash\nexit 0\n' > "$w/bin/merge-queue.sh"
  cat > "$w/fakebin/sleep" <<'SH'
#!/bin/bash
echo "sleep $*" >> "$HARNESS/calls/sleep"
SH
  # _ddf_next <file> <default> — the next line of a script file; the last stays.
  cat > "$w/fakebin/_ddf_next" <<'SH'
#!/bin/bash
[ -s "$1" ] || { echo "$2"; exit 0; }
head -1 "$1"; [ "$(wc -l < "$1")" -le 1 ] || sed -i 1d "$1"
SH
  cat > "$w/fakebin/curl" <<'SH'
#!/bin/bash
url=""; for a in "$@"; do case "$a" in https://*|http://*) url="$a" ;; esac; done
p="${url#https://}"; p="${p%%.example.test*}"
case "$url" in
  "https://$p.example.test/version") [ -f "$HARNESS/live/$p" ] && { printf '{"sha":"%s"}' "$(cat "$HARNESS/live/$p")"; exit 0; } ;;
  "https://$p.example.test"|"https://$p.example.test/"*)
    if [ -f "$HARNESS/live/$p" ]; then
      read -r code sha <<<"$(_ddf_next "$HARNESS/fake/page-$p" 200)"
      echo "$url $code" >> "$HARNESS/calls/pages"
      [ -z "$sha" ] || echo "$sha" > "$HARNESS/live/$p"
      printf '%s' "$code"; [ "$code" != 000 ]; exit $?
    fi ;;
esac
echo "curl $url" >> "$HARNESS/calls/vendor"; exit 97
SH
  # The texts of bin/qa-signin-check.mjs, bin/qa-drive.mjs and playwright.
  cat > "$w/fakebin/node" <<'SH'
#!/bin/bash
p="${2#https://}"; p="${p%%.example.test*}"
case "$1" in */qa-signin-check.mjs) ;; *) echo "node $*" >> "$HARNESS/calls/vendor"; exit 97 ;; esac
a=$(_ddf_next "$HARNESS/fake/signin-$p" landed); echo "$p $a" >> "$HARNESS/calls/signins"
case "$a" in
  landed) echo "LANDED:https://$p.example.test/dashboard"; echo "TITLE:Dashboard"; exit 0 ;;
  bounce) echo "FAIL:Error: bounced back to /sign-in" ;;
  timeout) echo "FAIL:TimeoutError: page.waitForURL: Timeout 30000ms exceeded." ;;
  nobrowser) echo "FAIL:Error: browserType.launch: Executable doesn't exist at /x/chrome" ;;
  clerk503) echo "FAIL:Error: sign-in token mint HTTP 503" ;;
  clerk429) echo "FAIL:Error: clerk user read HTTP 429" ;;
  banned) echo "FAIL:Error: QA user $QA_TEST_USER_ID is BANNED in Clerk. A ticket would mint and the session would bounce to /sign-in." ;;
  hang) exit 124 ;;
esac
exit 1
SH
  cat > "$w/fakebin/gh" <<'SH'
#!/bin/bash
echo "$*" >> "$HARNESS/calls/gh"
compgen -e | sort > "$HARNESS/calls/envnames"   # names only: what reached a lane
J="$HARNESS/fake/prs.jsonl"
iso() { date -u -d "@$DEPLOY_ROLLBACK_NOW" '+%Y-%m-%dT%H:%M:%SZ'; }
if [ "${1:-} ${2:-}" = "pr create" ]; then
  [ -f "$HARNESS/pr-create-down" ] && exit 1
  n=$(( $(cat "$HARNESS/fake/prnum" 2>/dev/null || echo 900) + 1 )); echo "$n" > "$HARNESS/fake/prnum"
  while [ $# -gt 0 ]; do case "$1" in -R) slug="$2"; shift ;; -H) head="$2"; shift ;; -t) title="$2"; shift ;; --body-file) bf="$2"; shift ;; esac; shift; done
  if [ "$bf" = - ]; then cat > "$HARNESS/calls/body-$n"; else cp "$bf" "$HARNESS/calls/body-$n"; fi
  # The author is an App of ours, by the list that the rollback guard reads.
  who=$(. "$HARNESS/bin/lib/gh-pr-list.sh" >/dev/null 2>&1; harness_pr_authors | tr ' ' '\n' | sed -n 's#^app/##p' | tail -n 1)
  jq -nc --argjson n "$n" --arg s "$slug" --arg h "$head" --arg t "$title" --rawfile b "$HARNESS/calls/body-$n" --arg c "$(iso)" --arg w "$who[bot]" \
    '{slug:$s, number:$n, title:$t, state:"open", html_url:"https://github.com/\($s)/pull/\($n)", user:{login:$w}, head:{ref:$h, repo:{full_name:$s}}, base:{ref:"main", repo:{full_name:$s}}, body:$b, created_at:$c, merged_at:null}' >> "$J"
  echo "https://github.com/$slug/pull/$n"; exit 0
fi
[ "${1:-} ${2:-}" = "api -i" ] || { echo "gh $*" >> "$HARNESS/calls/vendor"; exit 97; }
m="$4"; path="$5"; page=1; prev=""; input=""; body=""
for a in "$@"; do
  case "$prev $a" in "-F page="*) page="${a#page=}" ;; "--input "*) input="$a" ;; esac
  case "$a" in body=@*) body="${a#body=@}" ;; esac
  prev="$a"
done
reply() { printf 'HTTP/2 %s\r\n\r\n' "$1"; printf '%s\n' "$2"; [ "${1%??}" = 2 ]; exit $?; }
r="${path#repos/}"; slug="${r%%/*}"; r="${r#*/}"; slug="$slug/${r%%[/?]*}"; r="${r#*/}"
case "$m $r" in
  "GET pulls"|"GET pulls?"*)
    [ -f "$HARNESS/list-down" ] && reply 500 '{}'
    [ "$page" = 1 ] && [ -s "$J" ] && reply 200 "$(jq -sc --arg s "$slug" 'map(select(.slug == $s and .state == "open"))' "$J")"
    reply 200 '[]' ;;
  "GET commits/"*/pulls*)
    [ -f "$HARNESS/commits-down" ] && reply 500 '{}'
    s="${r#commits/}"; s="${s%%/*}"
    reply 200 "$(awk -F'\t' -v s="$s" '$1==s {print}' "$HARNESS/fake/merged.tsv" 2>/dev/null \
      | jq -Rsc --arg slug "$slug" '[split("\n")[] | select(length>0) | split("\t") | {number:(.[1]|tonumber), title:.[3], html_url:"https://github.com/\($slug)/pull/\(.[1])", head:{ref:.[2]}}]')" ;;
  "POST issues/"*/labels)
    n="${r#issues/}"; n="${n%%/*}"
    [ -f "$HARNESS/label-down" ] && reply 500 '{}'
    if [ -n "$input" ]; then l=$(jq -r '.labels | join(",")' "$input"); else l=$(printf '%s\n' "$@" | sed -n 's/^labels\[\]=//p' | paste -sd,); fi
    echo "$slug $n $l" >> "$HARNESS/calls/labels"; reply 200 '[]' ;;
  "POST issues/"*/comments)
    n="${r#issues/}"; n="${n%%/*}"; echo "comment $slug $n" >> "$HARNESS/calls/ticket"
    [ -n "$body" ] && { echo "== $n"; cat "$body"; echo; } >> "$HARNESS/calls/comments"
    reply 201 '{"id":1}' ;;
  "PATCH issues/"*) n="${r#issues/}"; echo "reopen $slug $n" >> "$HARNESS/calls/ticket"; reply 200 '{"state":"open"}' ;;
  "PATCH pulls/"*) n="${r#pulls/}"; echo "closepr $slug $n" >> "$HARNESS/calls/ticket"
    jq -c --argjson n "$n" 'if .number == $n then .state="closed" else . end' "$J" > "$J.n" && mv "$J.n" "$J"; reply 200 '{"state":"closed"}' ;;
  "GET pulls/"*)
    [ -f "$HARNESS/pull-down" ] && reply 500 '{}'
    n="${r#pulls/}"; o=$(jq -c --argjson n "$n" 'select(.number == $n)' "$J" 2>/dev/null)
    [ -n "$o" ] || reply 404 '{}'
    # head.sha is what the branch holds now, so a push to it moves the head.
    h=$(git -C "$HARNESS/origins/${slug#org/}.git" rev-parse -q --verify "refs/heads/$(jq -r .head.ref <<<"$o")" 2>/dev/null)
    reply 200 "$(jq -c --arg h "$h" '.head.sha = (if $h == "" then null else $h end)' <<<"$o")" ;;
  "GET deployments"|"GET deployments?"*)
    reply 200 "$(awk -F'\t' -v s="$slug" '$1==s' "$HARNESS/fake/deployments.tsv" 2>/dev/null \
      | jq -Rsc '[split("\n")[] | select(length>0) | split("\t") | {id:(.[1]|tonumber), sha:.[2], environment:.[3]}]')" ;;
  "GET deployments/"*/statuses*)
    n="${r#deployments/}"; n="${n%%/*}"
    reply 200 "$(awk -F'\t' -v s="$slug" -v n="$n" '$1==s && $2==n {print $5}' "$HARNESS/fake/deployments.tsv" | jq -Rsc '[split("\n")[] | select(length>0) | {state:.}]')" ;;
  *) echo "gh $m $path" >> "$HARNESS/calls/vendor"; reply 404 '{}' ;;
esac
SH
}

ddf_commit() { # <w> <p> <file> <text> <pr> [merge]
  local w="$1" p="$2" f="$3" d="$1/dev/$2" n="$5" sha
  ddf_git -C "$d" pull -q --ff-only origin main || return 1
  if [ "${6:-}" = merge ]; then ddf_git -C "$d" checkout -q -B "ticket/df-$n" || return 1; fi
  mkdir -p "$d/$(dirname "$f")"; printf '%s\n' "$4" >> "$d/$f"
  ddf_git -C "$d" add -A
  if [ "${6:-}" = merge ]; then
    ddf_git -C "$d" commit -q -m "change $n" && ddf_git -C "$d" checkout -q main \
      && ddf_git -C "$d" merge -q --no-ff "ticket/df-$n" -m "Merge pull request #$n from org/ticket/df-$n" || return 1
  else ddf_git -C "$d" commit -q -m "DF-$n: change $f (#$n)" || return 1; fi
  ddf_git -C "$d" push -q origin main || return 1
  sha=$(ddf_git -C "$d" rev-parse HEAD)
  printf '%s\t%s\tticket/df-%s\tchange %s\n' "$sha" "$n" "$n" "$n" >> "$w/fake/merged.tsv"
  printf '%s\n' "$sha"
}
ddf_serve() { printf '%s\n' "$3" > "$1/live/$2"; }
ddf_set() { printf '%s\t%s\n' "$2" "$3" >> "$1/fake/settings.tsv"; }
ddf_row() { awk -F'\t' -v k="$2" -v key="$3" '$1==k && $2==key {r=$3"\t"$4} END{print r}' "$1/fake/ledger.tsv" 2>/dev/null; }

ddf_run() { # <w> <now> <script> [args]
  local w="$1" now="$2" s="$3"; shift 3
  env -i PATH="$w/fakebin:$PATH" HOME="$w/home" TMPDIR="$w/tmp" LANG=C HARNESS="$w" FLEET_CONF="$w/fleet.conf" \
    BOX_ID=drill JOBS_BOX=drill LANE_GATE_DISABLE=1 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GH_TOKEN=tok-fixture-1 \
    DEPLOY_ROLLBACK_NOW="$now" DEPLOY_TRAIN_REPO_DIR="${DDF_TRAIN_REPO:-}" REPOS_ROOT="$w/repos" BOX_NAME="${DDF_BOX:-box-drill}" TRAIN_POLLS=1 TRAIN_POLL_SECS=0 \
    ${DR_QA_DONE:+DR_QA_DONE="$DR_QA_DONE"} bash "$w/bin/$s" "$@"
}

ddf_queue() { # <w> <p> <sha>... — through the real writer; no build dir
  local w="$1" p="$2" s; shift 2
  for s in "$@"; do ddf_run "$w" "$DDF_T0" deploy-request.sh "$p" "org/$p" "$s" - || return 1; done
}
ddf_train() { DDF_TRAIN_REPO="$1/repos/$2" ddf_run "$1" "$3" deploy-train.sh "$2" >/dev/null 2>&1; }
ddf_tick() { ddf_run "$1" "$3" deploy-watch.sh --project "$2"; }

ddf_merge_pr() { # <w> <p> <n> — as the merge queue does it: a true merge commit
  local w="$1" p="$2" n="$3" d="$1/dev/$2" ref sha j="$1/fake/prs.jsonl"
  ref=$(jq -r --argjson n "$n" 'select(.number == $n) | .head.ref' "$j"); [ -n "$ref" ] || return 1
  ddf_git -C "$d" pull -q --ff-only origin main && ddf_git -C "$d" fetch -q origin "$ref" \
    && ddf_git -C "$d" merge -q --no-ff FETCH_HEAD -m "Merge pull request #$n from org/$ref" \
    && ddf_git -C "$d" push -q origin main || return 1
  sha=$(ddf_git -C "$d" rev-parse HEAD)
  jq -c --argjson n "$n" 'if .number == $n then .state = "closed" | .merged_at = "x" else . end' "$j" > "$j.n" && mv "$j.n" "$j"
  printf '%s\n' "$sha"
}

ddf_reset() { # <w>
  local w="$1" f
  for f in worker settings put pause list list-rows label pr-create commits claim wake pull; do rm -f "$w/$f-down"; done
  rm -f "$w/no-lead-token" "$w/lead-refused" "$w/lead-exists"
  for f in $DDF_DATA; do rm -rf "${w:?}/$f"; mkdir "$w/$f"; done
  : > "$w/calls/vendor"
}

# ddf_ready — a complete coverage row (deploy_watch) and the drill row, in the
# format their writers use: the live check lane and the monthly drill.
ddf_ready() {
  printf 'deploy_watch\t%s\tgood\t{"v":1,"project":"%s","checks":{"smoke":{"state":"ok","ok_at":%s},"signin":{"state":"ok","ok_at":%s}}}\n' "$2" "$2" "$DDF_T0" "$DDF_T0" >> "$1/fake/ledger.tsv"
  ddf_drill_row "$1" "$3" "$4"
}
ddf_drill_row() { printf 'revert_drill\tfleet\t%s\t{"v":1,"at":%s}\n' "$2" "$3" >> "$1/fake/ledger.tsv"; }
ddf_good() { # <w> <p> <sha>
  jq -nrc --arg p "$2" --arg s "$3" --argjson t "$DDF_T0" '{state:"ok", ok_at:$t, ok_sha:$s, base:null} as $c
    | ["deploy_watch", $p, "good", ({v:1, project:$p, sha:$s, since:($t - 3600), checks:{smoke:$c, signin:$c}} | tojson)] | join("\t")' >> "$1/fake/ledger.tsv"
}
ddf_count() { if [ -f "$1" ]; then grep -c -- "${2:-.}" "$1"; else echo 0; fi; } # <file> [pattern]
