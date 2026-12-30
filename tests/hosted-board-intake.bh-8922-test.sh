#!/bin/bash
# tests/hosted-board-intake.bh-8922-test.sh — BH-8922 T5: the board-intake lane,
# bin/hosted-board-intake.sh, end to end. The REAL lane and the REAL
# bin/lib/tracker.sh adapters copy stub trackers into the REAL jobs worker
# (tests/lib/hosted-board-worker.bh-8918.mjs, node:sqlite) over real curl, and
# the ticket route reads the copy back.
#
# hub-load: drives the real lane for whole ticks; the lane reads fleet-conf, the jobs client and the tracker adapters, and the exactly-once writes are in the tick, not in one library function
#
#   I1  GitHub, Jira, Linear: a changed title and a new comment are in the
#       ticket route's answer after one tick; Jira's internal comment stays
#       internal; a thread longer than one apply body arrives whole
#   I2  a second tick inserts and updates 0 rows
#   I3  a Jira move and one tick: ONE transition, and the row has the status
#       Jira shows, also when that is not the requested one. A replay of the
#       request and a second tick send nothing. Comment and turn too
#   I4  --box runs this box's projects and sends a pending write with no wake;
#       another box's project is not touched. A write that arrives during a
#       tick goes out in the same run
#   I5  a tick killed after the claim: the next one makes 0 calls and ends the
#       write (done when the tracker shows it, else failed)
#   I6  the status map: each row of the table in docs/HOSTED-BOARD.md
#   I7  low GitHub budget: 0 issue calls, the write stays pending
#   I8  two failed ticks write no alert, the third writes one, a good tick
#       closes it; the other project still completes; no token in the error
#   I9  no switch, or the adapter `board`: 0 vendor calls, 0 worker writes
#   I10 the new files name no tracker credential
#   I11 the watermark: kept while tickets are left or one failed, else moved
#   K   each lane.board-intake.* settings row reaches the tick through the lane
#       registry (the other parts have no registry and set the env names)
#   B1  budget: 0 calls to a host the suite does not play
#
# The suite runs its parts side by side; `--part <name>` runs one.
#   HARNESS_TEST_SANDBOX=1 bash tests/hosted-board-intake.bh-8922-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
. "$(dirname "$0")/lib/tracker-jira-stub.sh" || exit 1
. "$(dirname "$0")/lib/linear-stub.bh-7923.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
. "$REPO/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$REPO" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
is()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got [$2] want [$3]"; fi; }
has() { case "$2" in *"$3"*) ok ;; *) bad "$1: [$2] does not hold [$3]" ;; esac; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  || { echo "SKIP: node, jq or curl missing"; exit 0; }
REAL_CURL=$(command -v curl); export REAL_CURL
# install_lane <root> — the closure of every script the lane runs or sources.
# The adapters, the jobs-client modules and the executed helpers are not on a
# static `.` line, so each is installed by name.
install_lane() {
  for f in bin/hosted-board-intake.sh bin/lib/tracker.sh bin/lib/tracker/linear.sh bin/lib/tracker/jira.sh \
           bin/lib/tracker/github-issues.sh bin/lib/tracker/board.sh bin/jobs-client.sh bin/fleet-conf.sh \
           bin/box-for.sh bin/box-name.sh bin/alert-line.sh bin/lib/gh-budget.sh bin/lib/gh-app-auth.sh bin/lib/lane-gate.sh; do
    ( cd "$REPO" && scratch_install_closure "$f" "$1" ) >/dev/null || { echo "FAIL: could not install $f"; return 1; }
  done
  for m in $(sed -n 's/^JC_MODULES="\(.*\)"$/\1/p' "$REPO/bin/jobs-client.sh"); do
    ( cd "$REPO" && scratch_install_closure "bin/lib/jobs/$m.sh" "$1" ) >/dev/null || { echo "FAIL: could not install jobs module $m"; return 1; }
  done
}
PARTS="github jira jira-writes jira-killed linear box box-fails knobs"
PART=""
if [ "${1:-}" = --part ]; then PART="$2"
else
  # The worker imports these git-ignored renders; a fresh checkout has none.
  ( . "$REPO/bin/lib/lanes-registry.sh" && lanes_json_path "$REPO" ) >/dev/null || { echo "FAIL: cannot write catalog/lanes.json"; exit 1; }
  "$REPO/bin/llm-sites-build.sh" --compose --repo "$REPO" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }
  # The parts share nothing: each has its own copy of the lane, worker and stubs.
  export HBI_TREE="$T/tree"; mkdir -p "$HBI_TREE"; install_lane "$HBI_TREE" || exit 1
  for p in $PARTS; do bash "$0" --part "$p" > "$T/$p.out" 2>&1 & done
  wait
  for p in $PARTS; do
    grep -vE '^(PASSED|FAILED) ' "$T/$p.out"
    n=$(sed -n 's/^PASSED \([0-9]*\)$/\1/p' "$T/$p.out"); f=$(sed -n 's/^FAILED \([0-9]*\)$/\1/p' "$T/$p.out")
    if [ -n "$n" ] && [ -n "$f" ]; then PASS=$((PASS+n)); FAIL=$((FAIL+f)); echo "part $p: $n passed, $f failed"
    elif grep -q '^SKIP' "$T/$p.out"; then echo "part $p: skipped"
    else bad "part $p did not finish"; fi
  done
  is "I10 no tracker credential is named" "$(cat "$REPO/bin/hosted-board-intake.sh" "$REPO/bin/lib/hosted-board-intake.sh" | grep -cE 'JIRA_(API_TOKEN|EMAIL|BASE)|LINEAR_API_KEY|GH_TOKEN|GITHUB_TOKEN|INTERNAL_API_TOKEN')" 0
  echo "hosted-board-intake.bh-8922: $PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ] || { echo FAIL; exit 1; }
  echo PASS
  exit 0
fi

# ---- the stub trackers -------------------------------------------------------
jira_stub_setup "$T" || { echo "FAIL: jira stub setup"; exit 1; }
JS="$JIRA_STUB_STATE"
LKEY=lin_api_fixture8922sentinel
export LS_KEY_EXPECT="$LKEY" TRK_LINEAR_API=https://linear.example/graphql
l7923_setup "$T" "$REPO/tests/fixtures/linear-stub.bh-7923" || { echo "FAIL: linear stub setup"; exit 1; }
mkdir -p "$T/front" "$T/run"
GHF="$T/front/gh"
export FRONT="$T/run" JSTUB="$T/jstub/curl" LSTUB="$T/l7923/curl"
# The front curl: the worker over the real curl, each tracker to its stub, and
# every other host is refused and counted (B1). Arms, files in $FRONT:
#   auto-status  a full Jira read shows this status (a workflow rule moved on)
#   on-search    a script that runs once, at the first Jira search
#   hang-move    a Jira transition POST never answers (the suite kills the lane)
#   leak         Linear answers 401 with the key in its message
cat > "$T/front/curl" <<'SH'
#!/bin/bash
url=""; out=""; fmt=""; m=GET; prev=""
for a in "$@"; do
  case "$prev" in -o) out="$a" ;; -w) fmt="$a" ;; -X) m="$a" ;; esac
  case "$a" in http://*|https://*) url="$a" ;; esac
  prev="$a"
done
case "$url" in
  "$JOBS_URL"/*) exec "$REAL_CURL" "$@" ;;
  "$JIRA_STUB_GW"/*)
    echo "$m ${url#"$JIRA_STUB_GW"}" >> "$FRONT/vendor.log"
    case "$m $url" in
      "POST "*/search/jql) if [ -f "$FRONT/on-search" ]; then mv "$FRONT/on-search" "$FRONT/on-search.ran"; bash "$FRONT/on-search.ran" >/dev/null 2>&1; fi ;;
      "POST "*/transitions) if [ -f "$FRONT/hang-move" ]; then : > "$FRONT/hanging"; exec tail -f /dev/null; fi ;;
    esac
    "$JSTUB" "$@"; rc=$?
    case "$url" in *description*) [ -f "$FRONT/auto-status" ] && jq --arg s "$(cat "$FRONT/auto-status")" '.fields.status.name = $s' "$out" > "$out.n" && mv "$out.n" "$out" ;; esac
    exit "$rc" ;;
  https://linear.example/graphql)
    echo "POST linear" >> "$FRONT/vendor.log"
    if [ -f "$FRONT/leak" ]; then
      printf '{"errors":[{"message":"bad key %s and ghp_fixtureStray8922"}]}' "$(sed -n 's/^LINEAR_API_KEY=//p' "$HARNESS/env/lin.env")" > "$out"; printf 401; exit 0
    fi
    exec "$LSTUB" "$@" ;;
  *) echo "$m $url" >> "$FRONT/refused.log"; exit 7 ;;
esac
SH
chmod +x "$T/front/curl"

# GitHub: one issue file and one comments file, read at call time. A PATCH
# moves the issue, a POST adds a comment.
GW="$T/ghw"; mkdir -p "$GW"
gh_world() {
  ghfake_install "$GHF" --log "$T/run/gh.log"
  ghfake_api "$GHF" GET rate_limit --cat "$GW/rate.json"
  ghfake_api "$GHF" GET repos/o/ghp/issues --status 200 --cat "$GW/list.json"
  ghfake_api "$GHF" GET repos/o/ghp/issues/12 --status 200 --if -f "$GW/closed" --cat "$GW/12-closed.json" --else --cat "$GW/12.json" --fi
  ghfake_api "$GHF" GET repos/o/ghp/issues/12/comments --status 200 --cat "$GW/12-comments.json"
  ghfake_api "$GHF" PATCH repos/o/ghp/issues/12 --status 200 --touch "$GW/closed" --cat "$GW/12-closed.json"
  ghfake_api "$GHF" POST repos/o/ghp/issues/12/comments --status 201 --json '{"id":9100}'
}
gh_rate() { jq -nc --argjson n "$1" '{resources:{core:{remaining:$n,limit:5000,reset:1},graphql:{remaining:$n,limit:5000,reset:1}}}' > "$GW/rate.json"; }
gh_issue() { # gh_issue <title> <updated_at> <comment count>
  local i
  i=$(jq -nc --arg t "$1" --arg u "$2" --argjson c "$3" '{number:12,title:$t,body:"gh body",state:"open",labels:[{name:"ai-build"}],html_url:"https://github.com/o/ghp/issues/12",updated_at:$u,comments:$c}')
  printf '%s\n' "$i" > "$GW/12.json"; jq -c '[.]' <<<"$i" > "$GW/list.json"
  jq -c '.state = "closed"' <<<"$i" > "$GW/12-closed.json"
  jq -nc --argjson c "$3" '[range($c) | {id: (9001 + .), user: {login: "client"}, body: "gh comment \(. + 1)", created_at: "2026-10-01T01:00:00Z"}]' > "$GW/12-comments.json"
}
gh_rate 5000; gh_issue "GH title" 2026-10-01T01:00:00Z 1; gh_world

# Jira: CROM-1 and CROM-2 from the fixtures, one search page that lists them.
jira_list() { # jira_list <updated of CROM-1> <comment total of CROM-1>
  jq -nc --slurpfile a "$JS/issue-CROM-1.json" --slurpfile b "$JIRA_STUB_FIX/issue-CROM-2.json" --arg u "$1" --argjson c "$2" \
    '{issues: [($a[0] | .fields.updated = $u | .fields.comment = {total: $c}),
               ($b[0] | .fields.updated = "2026-09-01T01:00:00.000+0000" | .fields.comment = {total: 1})], isLast: true}' > "$JS/search-page1.json"
}
cp "$JIRA_STUB_FIX/issue-CROM-1.json" "$JS/issue-CROM-1.json"
jq '.comments[1].jsdPublic = false' "$JIRA_STUB_FIX/comments-CROM-1.json" > "$JS/comments-CROM-1.json"
jira_list 2026-10-01T01:00:00.000+0000 3

l7923_seed CRO-7 "Linear title" "lin body" unstarted 2026-10-01T01:00:00.000Z ai-build
lin_edit() { jq -c "$1" "$LS_STATE/issues.json" > "$T/run/i.json" && cp "$T/run/i.json" "$LS_STATE/issues.json"; }
lin_edit 'map(.comments = [{id: "lcm-1", body: "lin comment 1", createdAt: "2026-10-01T01:00:00.000Z", author: "client"}])'

# ---- the box -------------------------------------------------------------------
H="$T/h"
mkdir -p "$H/flags" "$H/catalog" "$H/locks"
if [ -n "${HBI_TREE:-}" ]; then cp -R "$HBI_TREE/." "$H/" || { echo "FAIL: could not copy the lane tree"; exit 1; }
else install_lane "$H" || exit 1; fi
LANE="$H/bin/hosted-board-intake.sh"
cat > "$H/fleet.conf" <<'CONF'
# <project> <repo> <prod> <board-api-prefix> <offset> <box>
ghp    o/ghp   -  -       1  box-a
jproj  o/jproj -  -       2  box-a
lin    o/lin   -  -       3  box-a
brd    o/brd   -  /api/b  4  box-a
far    o/far   -  -       5  box-b
# @project-field ghp ticket_key_prefix GP
CONF
printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LKEY" > "$H/env/lin.env"
cp "$H/env/lin.env" "$H/env/far.env"
: > "$H/env/ghp.env"; : > "$H/env/brd.env"

NOW=$(date -u +%s)  # determinism: ok the single anchor; the worker clock is pinned to it
SECRET=fixture-harness-secret
: > "$T/w.log"
node "$REPO/tests/lib/hosted-board-worker.bh-8918.mjs" "$T/w.log" "$NOW" > "$T/w.port" 2> "$T/w.err" &
WPID=$!
trap 'kill $WPID 2>/dev/null; __scratch_exit_trap' EXIT
for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$WPID" 2>/dev/null || break; sleep 0.05; done  # soak-ok: the step of a bounded wait that ends when the port file exists
PORT=$(head -1 "$T/w.port" 2>/dev/null)
if [ -z "$PORT" ]; then
  wait "$WPID"; rc=$?
  [ "$rc" = 3 ] && { echo "SKIP: node:sqlite unavailable"; exit 0; }
  echo "FAIL: worker did not start: $(cat "$T/w.err")"; exit 1
fi
export HARNESS="$H" FLEET_CONF="$H/fleet.conf" JOBS_URL="http://127.0.0.1:$PORT" HARNESS_SECRET="$SECRET" BOX_NAME=box-a \
  JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_TIMEOUT=20 GH_ETAG=0 GH_TOKEN=ghs_fixture8922 GH_BUDGET_TTL_S=0 GH_BUDGET_DB=0
export PATH="$T/front:$PATH"
unset TRK_DRY TRK_LIST_MAX REGISTRY_SOURCE LANE_GATE_RUN HUB_BOX_NAME 2>/dev/null || true

sql() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__sql" -d "$(jq -nc --arg s "$1" '{sql:$s, params:$ARGS.positional}' --args "${@:2}")"; }
one() { sql "$@" | jq -r '.rows[0] | if . == null then "" else [.[]] | map(tostring) | join("|") end'; }
setrow() { sql "INSERT INTO settings (key,value,note,actor,updated_at) VALUES (?,?,'','fixture','2026-10-01T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value" "$1" "$2" >/dev/null; }
for kv in tracker_adapter.jproj=jira tracker_jira.jproj.write_projects=CROM tracker_jira.jproj.read_projects=CROM \
          tracker_jira.jproj.waiting_on_field=customfield_10050 tracker_jira.jproj.triage_verdict_field=customfield_10051 \
          "tracker_jira.jproj.status_map=in_progress=In Progress;review=In Review;done=Done" \
          tracker_adapter.lin=linear tracker_adapter.far=linear tracker_adapter.brd=board; do setrow "${kv%%=*}" "${kv#*=}"; done

LOG="$H/logs/board-intake.log"
# lane <args…> — one run. The settings cache of the box is dropped first, so a
# row the suite just wrote is read.
lane() { rm -f "$H/state/settings-cache.json"; scratch_rm "$H/state/lane-gate"; : > "$LOG"; bash "$LANE" "$@" >"$T/run/lane.out" 2>&1; LRC=$?; }
line() { grep -E "(^| )$1 source=" "$LOG" | tail -1; }
vendor() { cat "$FRONT/vendor.log" 2>/dev/null | grep -cE -- "${1:-.}"; }
OP=tok-fixture-operator-8922
"$REAL_CURL" -sS -X POST "$JOBS_URL/api/hosted-board-admin/setup" -H "Authorization: Bearer $SECRET" \
  -d "$(jq -nc --arg h "$(printf '%s' "$OP" | sha256sum | cut -d' ' -f1)" '{project:"*",tokenHash:$h,role:"operator"}')" > "$T/run/setup.out"
api() { # api <METHOD> <path under the project> [<body> [<idempotency key>]]
  local a=(-sS -X "$1" -H "Authorization: Bearer $OP" -H 'content-type: application/json')
  [ -n "${3:-}" ] && a+=(-d "$3"); [ -n "${4:-}" ] && a+=(-H "Idempotency-Key: $4")
  "$REAL_CURL" "${a[@]}" "$JOBS_URL/api/hosted-board/$2"
}
tid() { one "SELECT id FROM hosted_board_tickets WHERE project=? AND external_id=?" "$1" "$2"; }
ticket() { api GET "$1/tickets/$(tid "$1" "$2")"; }
wstat() { one "SELECT status FROM hosted_board_tracker_writes WHERE project=? AND id=?" "$1" "$2"; }
record() { # record <project> <external id> <verb path> <body> <key> — sets WID
  local r; r=$(api POST "$1/tickets/$(tid "$1" "$2")/$3" "$4" "$5"); WID=$(jq -r '.write.id // empty' <<<"$r")
  [ -n "$WID" ] || bad "setup: no write recorded for $1 $2 $3: $r"
}

mirror_on() { local p; for p in "$@"; do setrow "tracker_mirror.$p" 1; done; }

again() { # again <project> — I2: a tick with no change writes nothing
  local before; before=$(one "SELECT (SELECT COUNT(*) FROM hosted_board_tickets), (SELECT COUNT(*) FROM hosted_board_comments)")
  lane "$1"
  has "I2 $1 second tick" "$(line "$1")" "tickets=+0/~0 comments=+0/~0"
  has "I2 $1 is good" "$(line "$1")" "ok=1"
  is "I2 $1 the row counts are equal" "$(one "SELECT (SELECT COUNT(*) FROM hosted_board_tickets), (SELECT COUNT(*) FROM hosted_board_comments)")" "$before"
}

case "$PART" in
github)
mirror_on ghp
lane ghp; is "I1 github first tick: rc" "$LRC" 0
has "I1 github log line" "$(line ghp)" "ghp source=github-issues listed=1 read=1 tickets=+1/~0 comments=+1/~0 writes=0/0 left=0 ok=1"
is "I1 github key, status, title" "$(ticket ghp 12 | jq -r '[.key,.status,.title,.externalStatus] | join("|")')" "GP-12|todo|GH title|open"
gh_issue "GH title 2" 2026-10-02T01:00:00Z 2
lane ghp
is "I1 github the change is in the ticket route" "$(ticket ghp 12 | jq -r '.title')|$(ticket ghp 12 | jq -r '[.comments[].body] | sort | join(",")')" "GH title 2|gh comment 1,gh comment 2"
has "I1 github counts of the change" "$(line ghp)" "tickets=+0/~1 comments=+1/~0"

again ghp
# ---- I7 the GitHub budget --------------------------------------------------------------------------
gh_rate 10; rm -f "$GW/closed"
record ghp 12 comments '{"body":"wait for budget"}' k-gh-budget
: > "$T/run/gh.log"; : > "$T/w.log"
lane ghp
is "I7 low budget: no issue call, the write waits" "$LRC|$(grep -c 'issues' "$T/run/gh.log")|$(wstat ghp "$WID")" "0|0|pending"
is "I7 and no tick was started" "$(grep -c '/hosted-board-intake/' "$T/w.log")" 0
has "I7 the log says budget low" "$(cat "$LOG")" "budget low"
gh_rate 5000; lane ghp
is "I7 the budget is back: the write is sent" "$(wstat ghp "$WID")|$(grep -c -- '-X POST repos/o/ghp/issues/12/comments' "$T/run/gh.log")" "done|1"

# A list that stopped early is not a good tick, and the watermark stays.
w=$(one "SELECT mirror_watermark FROM hosted_board_boards WHERE project='ghp'")
gh_issue "GH title 3" 2026-10-09T01:00:00Z 2
BOARD_INTAKE_LIST_MAX=1 lane ghp
has "I11 github a list at its limit is not good, and what it had is stored" "$(line ghp)" "tickets=+0/~1"
has "I11 github it says so" "$(line ghp)" "ok=0 error=the list stopped at 1 rows"
is "I11 github the watermark stays" "$(one "SELECT mirror_watermark FROM hosted_board_boards WHERE project='ghp'")" "$w"

;;

jira)
# ---- I9 no switch ----
: > "$T/w.log"
lane jproj; is "I9 no switch row: rc" "$LRC" 0
is "I9 no switch row: no vendor call, no intake request" "$(vendor)|$(grep -c hosted-board-intake "$T/w.log")" "0|0"
for v in 0 adopted; do
  setrow tracker_mirror.jproj "$v"; lane jproj
  is "I9 the switch row is $v: no vendor call, no intake request" "$(vendor)|$(grep -c hosted-board-intake "$T/w.log")" "0|0"
done
mirror_on jproj
lane jproj; is "I1 jira first tick: rc" "$LRC" 0
has "I1 jira log line" "$(line jproj)" "jproj source=jira listed=2 read=2 tickets=+2/~0"
is "I1 jira key, status, verdict" "$(ticket jproj CROM-1 | jq -r '[.key,.status,.triageVerdict,.externalStatus] | join("|")')" "CROM-1|todo|ready|To Do"
is "I1 the jira internal comment is internal, the others are not" \
  "$(one "SELECT GROUP_CONCAT(external_id || '=' || is_internal) FROM (SELECT * FROM hosted_board_comments WHERE project='jproj' AND ticket_id=? ORDER BY external_id)" "$(tid jproj CROM-1)")" "20001=0,20002=1,20003=0"
jq '.fields.summary = "Jira title 2"' "$JS/issue-CROM-1.json" > "$T/run/x" && cp "$T/run/x" "$JS/issue-CROM-1.json"
# 40 more comments of 300 bytes against an apply body of 4000: several pages.
jq '.comments as $c | .comments += [range(40) | $c[0] + {id: "77\(100 + .)", body: {type: "doc", version: 1, content: [{type: "paragraph", content: [{type: "text", text: ("page \(.) " + ("x" * 300))}]}]}}] | .total = (.comments | length)' \
  "$JS/comments-CROM-1.json" > "$T/run/x" && cp "$T/run/x" "$JS/comments-CROM-1.json"
jira_list 2026-10-02T01:00:00.000+0000 43
: > "$T/w.log"
BOARD_INTAKE_APPLY_MAX_BYTES=4000 lane jproj
has "I1 jira a long thread arrives whole" "$(line jproj)" "read=1 tickets=+0/~1 comments=+40/~0"
[ "$(grep -c '/jproj/apply 200' "$T/w.log")" -gt 3 ] && ok || bad "I1 the thread did not go in pages: $(grep -c '/jproj/apply 200' "$T/w.log")"
is "I1 jira the change is in the ticket route" "$(ticket jproj CROM-1 | jq -r '.title')|$(one "SELECT comment_count FROM hosted_board_tickets WHERE project='jproj' AND external_id='CROM-1'")" "Jira title 2|43"

again jproj
is "I2 the first list is open only, a later one is since the watermark" \
  "$(jq -r '.jql' "$JS/search-req-1.json" | grep -c 'statusCategory != Done')|$(jq -r '.jql' "$JS/search-req-2.json" | grep -c 'updated >= ')" "1|1"

;;

jira-writes)
mirror_on jproj; lane jproj
# ---- I3 writes ---------------------------------------------------------------------------
moves() { jira_requests | grep -cE '^POST .*/transitions$'; }
rm -f "$JS/requests"
record jproj CROM-1 move '{"toStatus":"in_progress"}' k-move-1
lane jproj
is "I3 one move is one transition" "$(moves)" 1
is "I3 the row has the new status and the write is done" "$(ticket jproj CROM-1 | jq -r .status)|$(wstat jproj "$WID")" "in_progress|done"
has "I3 the log counts it" "$(line jproj)" "writes=1/0"
api POST "jproj/tickets/$(tid jproj CROM-1)/move" '{"toStatus":"in_progress"}' k-move-1 >/dev/null
lane jproj
is "I3 a replay and a second tick send nothing" "$(moves)" 1
echo "In Review" > "$FRONT/auto-status"
record jproj CROM-1 move '{"toStatus":"done"}' k-move-2
lane jproj
is "I3 the row has what the tracker shows, not the request" "$(ticket jproj CROM-1 | jq -r '[.status,.externalStatus] | join("|")')|$(wstat jproj "$WID")|$(moves)" "review|In Review|done|2"
rm -f "$FRONT/auto-status"
: > "$JS/requests"
posts() { jira_requests | grep -cE '^POST .*/comment$'; }
record jproj CROM-1 comments '{"body":"Please check line 4."}' k-comment-1
lane jproj; lane jproj
is "I3 one comment is one POST" "$(posts)|$(wstat jproj "$WID")" "1|done"
is "I3 the comment starts with the relay head" "$(cat "$JS/body-1")" \
  "$(one "SELECT actor_name FROM hosted_board_tracker_writes WHERE id=?" "$WID") wrote on the board:"$'\n\n'"Please check line 4."
record jproj CROM-1 turn '{"to":"client"}' k-turn-1
lane jproj
is "I3 a turn is one PUT and the row follows" "$(jira_req_count '^PUT ')|$(ticket jproj CROM-1 | jq -r .waitingOn)|$(wstat jproj "$WID")" "1|client|done"
: > "$JS/requests"; printf verify_503 > "$JS/arm"
record jproj CROM-1 move '{"toStatus":"in_progress"}' k-move-3
lane jproj; rm -f "$JS/arm"
is "I3 a move with no clear answer that took is done" "$(moves)|$(wstat jproj "$WID")|$(ticket jproj CROM-1 | jq -r .status)" "1|done|in_progress"
record jproj CROM-1 move '{"toStatus":"closed"}' k-move-4
lane jproj; lane jproj
is "I3 a move the tracker does not have fails, with no POST" "$(moves)|$(wstat jproj "$WID")" "1|failed"
has "I3 and says why" "$(ticket jproj CROM-1 | jq -r '.writes[0].error')" "no transition from CROM-1 to closed"
: > "$JS/requests"; printf comment_401 > "$JS/arm"
record jproj CROM-1 comments '{"body":"refused"}' k-comment-2
lane jproj; rm -f "$JS/arm"; lane jproj
is "I3 a refused comment fails and is not sent again" "$(posts)|$(wstat jproj "$WID")" "1|failed"

cat > "$FRONT/on-search" <<SH
"$REAL_CURL" -sS -X POST "$JOBS_URL/api/hosted-board/jproj/tickets/$(tid jproj CROM-1)/comments" -H "Authorization: Bearer $OP" \\
  -H 'content-type: application/json' -H 'Idempotency-Key: k-mid' -d '{"body":"during the tick"}'
SH
: > "$JS/requests"
lane jproj
is "I4 a write that arrives during a tick goes out in the same run" "$(posts)|$(one "SELECT status FROM hosted_board_tracker_writes WHERE project='jproj' ORDER BY rowid DESC LIMIT 1")" "1|done"
has "I4 and is in the log line" "$(line jproj)" "writes=1/0"

;;

jira-killed)
mirror_on jproj; lane jproj
# ---- I5 a killed tick -------------------------------------------------------------------------
killed_tick() { # runs the lane until the transition POST hangs, then kills it
  rm -f "$FRONT/hanging"; : > "$FRONT/hang-move"
  rm -f "$H/state/settings-cache.json"
  setsid bash "$LANE" jproj >"$T/run/killed.out" 2>&1 &
  local pid=$!
  for _ in $(seq 1 600); do [ -e "$FRONT/hanging" ] && break; sleep 0.05; done  # soak-ok: the step of a bounded wait that ends when the lane sent the write
  [ -e "$FRONT/hanging" ] || bad "I5 setup: the lane never sent the transition"
  kill -9 -- "-$pid" 2>/dev/null; wait "$pid" 2>/dev/null
  rm -f "$FRONT/hang-move"
}
sent() { vendor '^POST .*/transitions'; }
record jproj CROM-1 move '{"toStatus":"review"}' k-kill-1
n=$(sent); killed_tick
is "I5 the killed tick left the write in sending, after one call" "$(wstat jproj "$WID")|$(( $(sent) - n ))" "sending|1"
fc=$(one "SELECT mirror_fail_count FROM hosted_board_boards WHERE project='jproj'")
n=$(sent); lane jproj
is "I5 while its lease lives the next tick does nothing" "$(wstat jproj "$WID")|$(( $(sent) - n ))|$(one "SELECT mirror_fail_count FROM hosted_board_boards WHERE project='jproj'")" "sending|0|$fc"
has "I5 and says so" "$(cat "$LOG")" "lease_held"
expire() { sql "UPDATE hosted_board_boards SET mirror_lease_until='2026-01-01T00:00:00Z' WHERE project='jproj'" >/dev/null; }
expire; lane jproj
is "I5 the tracker does not show it: failed, no call" "$(wstat jproj "$WID")|$(( $(sent) - n ))" "failed|0"
has "I5 the reason sends the user to the ticket" "$(ticket jproj CROM-1 | jq -r '.writes[0].error')" "check the ticket in jira"
record jproj CROM-1 move '{"toStatus":"review"}' k-kill-2
killed_tick; echo "status CROM-1 In Review" >> "$JS/writes"
n=$(sent); expire; lane jproj
is "I5 the tracker shows it: done, no call" "$(wstat jproj "$WID")|$(( $(sent) - n ))|$(ticket jproj CROM-1 | jq -r .status)" "done|0|review"

# ---- I6 the status map ---------------------------------------------------------------------------
map() { # map <jira status_map> <status> <state>
  bash -c '. "$1/bin/lib/hosted-board-intake.sh"; TRK_ADAPTER=jira TRK_JIRA_STATUS_MAP="$2"; hbi_map_load; hbi_board_status "$3" "$4"' _ "$H" "$@"
}
M='review=QA Check;done=Shipped;triage=To Do'
while IFS='|' read -r st state want; do
  is "I6 [$st] $state" "$(map "$M" "$st" "$state")" "$want"
done <<'TABLE'
QA Check|open|review
qa check|open|review
Shipped|closed|done
To Do|open|todo
Todo|open|todo
Backlog|open|todo
open|open|todo
In Progress|open|in_progress
In Review|open|review
Done|closed|done
closed|closed|closed
Canceled|closed|closed
Blocked|open|todo
Won't Do|closed|done
|open|todo
TABLE
is "I6 with no map QA Check is only open" "$(map "" "QA Check" open)" todo
is "I6 the Linear states map is read the same way" \
  "$(bash -c '. "$1/bin/lib/hosted-board-intake.sh"; TRK_ADAPTER=linear TRK_LINEAR_STATES="{\"review\":\"Verify\"}"; hbi_map_load; hbi_board_status verify open' _ "$H")" review

;;

linear)
mirror_on lin far
lane lin; is "I1 linear first tick: rc" "$LRC" 0
has "I1 linear log line" "$(line lin)" "lin source=linear listed=1 read=1 tickets=+1/~0 comments=+1/~0"
lin_edit 'map(if .identifier == "CRO-7" then .title = "Linear title 2" | .updatedAt = "2026-10-02T01:00:00.000Z" | .comments += [{id: "lcm-2", body: "lin comment 2", createdAt: "2026-10-02T01:00:00.000Z", author: "dev"}] else . end)'
lane lin
is "I1 linear the change is in the ticket route" "$(ticket lin CRO-7 | jq -r '[.key,.title] | join("|")')|$(ticket lin CRO-7 | jq -r '[.comments[].body] | sort | join(",")')" "CRO-7|Linear title 2|lin comment 1,lin comment 2"

again lin
# ---- I11 the watermark ------------------------------------------------------------------------------
l7923_seed CRO-8 "Second" "b" unstarted 2026-10-03T01:00:00.000Z ai-build
l7923_seed CRO-9 "Third" "b" unstarted 2026-10-04T01:00:00.000Z ai-build
mark() { one "SELECT COALESCE(mirror_watermark,'none') FROM hosted_board_boards WHERE project='far'"; }
BOARD_INTAKE_READS_MAX=2 lane far
has "I11 a first copy larger than the read limit is good and says what is left" "$(line far)" "read=2 tickets=+2/~0"
has "I11 left" "$(line far)" "left=1 ok=1"
is "I11 the watermark waits for the rest" "$(mark)" none
BOARD_INTAKE_READS_MAX=2 lane far
has "I11 the next tick reads the rest" "$(line far)" "read=1 tickets=+1/~0"
is "I11 the watermark is the newest change minus the overlap" "$(mark)" "2026-10-04T00:59:00Z"
# A first copy of two ticks. CRO-8 closes between them, and another ticket changes
# after that. The next list still names CRO-8.
first_copy() { sql "UPDATE hosted_board_boards SET mirror_watermark=NULL WHERE project='far'" >/dev/null; sql "DELETE FROM hosted_board_tickets WHERE project='far'" >/dev/null; }
cp "$LS_STATE/issues.json" "$T/run/keep.json"; first_copy
BOARD_INTAKE_READS_MAX=2 lane far
GONE=$(one "SELECT external_id FROM hosted_board_tickets WHERE project='far' ORDER BY external_id LIMIT 1")
LATE=$(jq -r --argjson have "$(sql "SELECT external_id AS x FROM hosted_board_tickets WHERE project='far'" | jq -c '[.rows[].x]')" '[.[].identifier | select(. as $i | $have | index($i) | not)][0]' "$LS_STATE/issues.json")
NOW=$(date -u +%s); fmt() { jq -rn --argjson s "$1" '$s | todateiso8601'; }
lin_edit "map(if .identifier == \"$GONE\" then .stateType = \"completed\" | .stateName = \"Done\" | .updatedAt = \"$(fmt "$NOW")\" elif .identifier == \"$LATE\" then .updatedAt = \"$(fmt $((NOW + 600)))\" else . end)"
BOARD_INTAKE_READS_MAX=2 lane far
has "I11 the first copy ends in its second tick" "$(line far)" "left=0 ok=1"
lane far
is "I11 a ticket that closed during the first copy is closed on the board" "$(one "SELECT status FROM hosted_board_tickets WHERE project='far' AND external_id='$GONE'")" done
cp "$T/run/keep.json" "$LS_STATE/issues.json"; first_copy
BOARD_INTAKE_READS_MAX=9 lane far
is "I11 a first copy in one tick: the newest change minus the overlap" "$(mark)" "2026-10-04T00:59:00Z"
lin_edit 'map(if .identifier == "CRO-9" then .updatedAt = "2026-10-06T01:00:00.000Z" | .comments = [{body: "no id", createdAt: "2026-10-06T01:00:00.000Z", author: "x"}]
  elif .identifier == "CRO-8" then .updatedAt = "2026-10-05T01:00:00.000Z" | .title = "Second, edited" else . end)'
lane far
has "I11 one bad ticket: the other is applied, the tick is not good" "$(line far)" "read=1 tickets=+0/~1"
has "I11 and the reason names it" "$(line far)" "ok=0 error=CRO-9"
is "I11 the watermark does not move" "$(mark)" "2026-10-04T00:59:00Z"
# A ticket that left the list (label or access lost) must not stop the tick.
lin_edit 'map(select(.identifier != "CRO-9"))'
sql "UPDATE hosted_board_tickets SET external_read_at='2026-01-01T00:00:00Z' WHERE project='far' AND external_id='CRO-9'" >/dev/null
lane far
has "I11 a gone ticket is logged and the tick is good" "$(line far)" "ok=1"
has "I11 its line" "$(cat "$LOG")" "far CRO-9 was not read"
is "I11 its row stays" "$(one "SELECT title FROM hosted_board_tickets WHERE project='far' AND external_id='CRO-9'")" Third

mv "$H/env/lin.env" "$T/run/lin.env"; : > "$H/env/lin.env"
lane lin
has "I8 a missing credential is on the banner" "$(one "SELECT mirror_error FROM hosted_board_boards WHERE project='lin'")" "context"
mv "$T/run/lin.env" "$H/env/lin.env"; lane lin
JOBS_URL=http://127.0.0.1:1 lane lin  # soak-ok: port 1 is a closed port on purpose, nothing listens there
is "I8 a worker that does not answer: rc 0 and one line" "$LRC|$(grep -c ' lin ' "$LOG")" "0|1"

;;

box)
# ---- I9 the adapter `board` ----
: > "$T/w.log"
setrow tracker_mirror.brd 1
lane brd; is "I9 the adapter board: rc" "$LRC" 0
is "I9 no vendor call" "$(vendor)|$(cat "$T/run/gh.log" 2>/dev/null | grep -c issues)" "0|0"
is "I9 no intake request reached the worker" "$(grep -c hosted-board-intake "$T/w.log")" 0
lane --nope; is "I9 usage is rc 2" "$LRC" 2
mirror_on ghp jproj lin far
lane --box; is "I4 --box rc" "$LRC" 0
record ghp 12 move '{"toStatus":"closed"}' k-gh-close
: > "$T/run/gh.log"
lane --box
is "I4 the poll sends the write" "$(wstat ghp "$WID")|$(ticket ghp 12 | jq -r .status)|$(grep -c -- '-X PATCH' "$T/run/gh.log")" "done|closed|1"
is "I4 each project of this box has a line" "$(grep -oE '[a-z]+ source=[a-z-]+' "$LOG" | sort | tr '\n' ',')" "ghp source=github-issues,jproj source=jira,lin source=linear,"
is "I4 a project of another box is not touched" "$(one "SELECT COUNT(*) FROM hosted_board_boards WHERE project='far'")" 0
;;

box-fails)
mirror_on ghp jproj lin; lane --box
# ---- I8 failures and the alert -----------------------------------------------------------------------
alerts() { cat "$H/logs/ALERTS.log" 2>/dev/null | grep -c 'board-intake'; }
: > "$FRONT/leak"
lane --box; lane --box
is "I8 two failed ticks: no alert" "$(alerts)|$(one "SELECT mirror_fail_count FROM hosted_board_boards WHERE project='lin'")" "0|2"
has "I8 the other projects still complete" "$(line jproj)" "ok=1"
has "I8 the failed one says so" "$(line lin)" "ok=0"
rows_before=$(one "SELECT COUNT(*), MAX(updated_at) FROM hosted_board_tickets WHERE project='lin'")
lane --box
is "I8 the third writes one alert" "$(alerts)" 1
is "I8 a failed list removes no row" "$(one "SELECT COUNT(*), MAX(updated_at) FROM hosted_board_tickets WHERE project='lin'")" "$rows_before"
err=$(one "SELECT mirror_error FROM hosted_board_boards WHERE project='lin'")
has "I8 the banner has the reason" "$err" "401"
is "I8 no token in the row, the log or the alert" "$(cat "$H"/logs/*.log "$T/run/lane.out" <(printf '%s' "$err") | grep -cE "$LKEY|ghp_fixtureStray8922|$JIRA_TOKEN_FX")" 0
lane --box
is "I8 the fourth writes no second alert" "$(alerts)" 1
rm -f "$FRONT/leak"; lane lin
is "I8 a good tick closes the alert" "$(grep 'board-intake' "$H/logs/ALERTS.log" | tail -1 | grep -c 'works again')|$(one "SELECT mirror_fail_count, mirror_error IS NULL FROM hosted_board_boards WHERE project='lin'")" "1|0|1"

;;

knobs)
# ---- K the settings rows ----------------------------------------------------------------------------
# With the real registry in place, a row is the only way a value gets in here.
export LANE_REGISTRY="$REPO/catalog/lanes.json"
[ -r "$LANE_REGISTRY" ] || bad "K setup: no $LANE_REGISTRY"
unset "${!BOARD_INTAKE_@}"
REAL_TIMEOUT=$(command -v timeout); export REAL_TIMEOUT
printf '#!/bin/bash\necho "$*" >> "$FRONT/timeout.log"\nexec "$REAL_TIMEOUT" "$@"\n' > "$T/front/timeout"; chmod +x "$T/front/timeout"
gh_limits() { sed -n 's/^-k 5 \([0-9]*\) gh api .*/\1/p' "$FRONT/timeout.log" | sort -u | tr '\n' ' '; }
knob() { setrow "lane.board-intake.$1" "$2"; }
mirror_on ghp jproj lin far

: > "$FRONT/timeout.log"; lane ghp
is "K the seeded GitHub time limit" "$(gh_limits)" "30 "
knob board_intake_gh_timeout_s 45
: > "$FRONT/timeout.log"; lane ghp
is "K board_intake_gh_timeout_s" "$(gh_limits)" "45 "
jq -c '.[0] as $i | [range(100) | $i + {number: (12 + .), updated_at: "2026-10-03T01:00:00Z"}]' "$GW/list.json" > "$T/run/x" && cp "$T/run/x" "$GW/list.json"
knob board_intake_reads_max 1; knob board_intake_list_max 100
lane ghp
has "K board_intake_list_max" "$(line ghp)" "listed=100 read=1"
has "K board_intake_list_max: a full list is not good" "$(line ghp)" "ok=0 error=the list stopped at 100 rows"

l7923_seed CRO-8 "Second" "b" unstarted 2026-10-03T01:00:00.000Z ai-build
l7923_seed CRO-9 "Third" "b" unstarted 2026-10-04T01:00:00.000Z ai-build
knob board_intake_reads_max 2; lane far
has "K board_intake_reads_max" "$(line far)" "read=2 tickets=+2/~0"
has "K board_intake_reads_max: the rest is left" "$(line far)" "left=1 ok=1"
knob board_intake_reads_max soon; lane lin
has "K a row that is no number is the default" "$(line lin)" "read=3 tickets=+3/~0"

jq '.comments as $c | .comments += [range(80) | $c[0] + {id: "77\(100 + .)", body: {type: "doc", version: 1, content: [{type: "paragraph", content: [{type: "text", text: ("page \(.) " + ("x" * 300))}]}]}}] | .total = (.comments | length)' \
  "$JS/comments-CROM-1.json" > "$T/run/x" && cp "$T/run/x" "$JS/comments-CROM-1.json"
jira_list 2026-10-01T01:00:00.000+0000 83
knob board_intake_apply_max_bytes 10000
: > "$T/w.log"; lane jproj
has "K the long thread is whole" "$(line jproj)" "read=2 tickets=+2/~0"
n=$(grep -c '/jproj/apply 200' "$T/w.log")
[ "$n" -gt 3 ] && ok || bad "K board_intake_apply_max_bytes: 80 comments went in $n requests"

: > "$FRONT/leak"
knob board_intake_alert_after 1; lane lin
is "K board_intake_alert_after" "$(grep -c 'board-intake' "$H/logs/ALERTS.log")" 1

;;
*) echo "no part $PART"; exit 2 ;;
esac

# ---- B1 ----
is "B1 no call to another host" "$(cat "$FRONT/refused.log" "$LS_STATE/outside.log" 2>/dev/null | sort | uniq -c)" ""
ghfake_check "$GHF" && ok || bad "B1 gh made an unrouted call"
echo "PASSED $PASS"; echo "FAILED $FAIL"
[ "$FAIL" -eq 0 ]
