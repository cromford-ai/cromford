#!/bin/bash
# tests/board-relay.bh-8922-test.sh — BH-8922 T5b: a comment that a person made
# on the hosted board and the board-intake lane posted in the tracker is that
# person's turn for the triage gate, and never a command.
#
# hub-load: R3 and R4 drive the real bin/triage-gate.sh and R6 the real lane, because the defects were in how they read a comment that the lane wrote
#
#   R1  is_relay (bin/lib/board-relay.sh): each row of the table in the plan
#   R2  the head, posted through each adapter and read back by tracker_read, is
#       a relay; a name with a line break, a quote sign or no text still is
#   R3  the triage gate on GitHub: a relayed comment by our App is RUN, a plain
#       note by our App is SKIP; with no board-relay.sh both are SKIP
#   R4  the triage gate on Linear with self_actors: the same three
#   R5  hold_classify on a relayed RESUME, HOLD, ABANDON and a typed harness tag
#   R6  the real lane and jobs worker on GitHub: with an App token one POST, with
#       the head and as the App; with a plain token 0 POSTs and a failed write
#
# The suite runs its parts side by side; `--part <name>` runs one.
#   HARNESS_TEST_SANDBOX=1 bash tests/board-relay.bh-8922-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/gh-rest-stub.bh-10688.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
. "$REPO/tests/lib/worker-catalogs.sh" || exit 1
worker_catalogs "$REPO" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
is()  { if [ "$2" = "$3" ]; then ok; else bad "$1: got [$2] want [$3]"; fi; }
has() { case "$2" in *"$3"*) ok ;; *) bad "$1: [$2] does not hold [$3]" ;; esac; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 && command -v python3 >/dev/null 2>&1 \
  || { echo "SKIP: node, jq, curl or python3 missing"; exit 0; }
REAL_CURL=$(command -v curl); export REAL_CURL
unset GH_LIMIT_IDENTITY GH_APP_TOKENS HARNESS_SELF_APPS TRK_DRY REGISTRY_SOURCE 2>/dev/null || true
PARTS="table adapters gate-github gate-linear hold lane"
PART=""
if [ "${1:-}" = --part ]; then PART="$2"
else
  # The worker imports these git-ignored renders; a fresh checkout has none.
  ( . "$REPO/bin/lib/lanes-registry.sh" && lanes_json_path "$REPO" ) >/dev/null || { echo "FAIL: cannot write catalog/lanes.json"; exit 1; }
  "$REPO/bin/llm-sites-build.sh" --compose --repo "$REPO" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }
  # The parts share nothing: each has its own scratch dir and stubs.
  for p in $PARTS; do bash "$0" --part "$p" > "$T/$p.out" 2>&1 & done
  wait
  for p in $PARTS; do
    grep -vE '^(PASSED|FAILED) ' "$T/$p.out"
    n=$(sed -n 's/^PASSED \([0-9]*\)$/\1/p' "$T/$p.out"); f=$(sed -n 's/^FAILED \([0-9]*\)$/\1/p' "$T/$p.out")
    if [ -n "$n" ] && [ -n "$f" ]; then PASS=$((PASS+n)); FAIL=$((FAIL+f)); echo "part $p: $n passed, $f failed"
    elif grep -q '^SKIP' "$T/$p.out"; then echo "part $p: skipped"
    else bad "part $p did not finish"; fi
  done
  echo "board-relay.bh-8922: $PASS passed, $FAIL failed"
  [ "$FAIL" -eq 0 ] || { echo FAIL; exit 1; }
  echo PASS
  exit 0
fi

RELAY_LIB="$REPO/bin/lib/board-relay.sh"
NL=$'\n'
# is_relay_of <body> — true | false, or nothing when the lib is not there.
is_relay_of() { bash -c '. "$1" || exit 1; jq -nr --arg b "$2" "$BOARD_RELAY_JQ_DEF {body: \$b} | is_relay"' _ "$RELAY_LIB" "$1" 2>/dev/null; }
# head_of <name> <text> — a relayed comment as the lane writes it.
head_of() { bash -c '. "$1" && board_relay_head "$2" && printf "%s" "$3"' _ "$RELAY_LIB" "$1" "$2" 2>/dev/null; }

APP='cromford-board[bot]'
RELAYED=$(head_of "Pat Doe" "Yes, use the second one.")
# front_gh <dir> — a `gh` on <dir>/bin that records the identity and the text of
# each comment POST in <dir>, then asks the shared fake.
front_gh() {
  mkdir -p "$1/bin" "$1/fake"
  ghfake_install "$1/fake/gh" --log "$1/gh.log"
  cat > "$1/bin/gh" <<SH
#!/bin/bash
case "\$*" in *"-X POST "*/comments*)
  echo "\${GH_TOKEN:-none}" >> "$1/post-as"
  for a in "\$@"; do case "\$a" in body=@*) cp "\${a#body=@}" "$1/posted" ;; esac; done ;;
esac
exec "$1/fake/gh" "\$@"
SH
  chmod +x "$1/bin/gh"
}
issue12() { jq -nc --arg u "$1" --argjson c "$2" '{number:12,title:"T",body:"b",state:"open",labels:[{name:"ai-build"}],assignees:[],milestone:null,html_url:"https://github.com/o/ghp/issues/12",updated_at:$u,comments:$c}'; }
# old_tree <dir> — the gate as on a box that has no board-relay.sh yet.
old_tree() {
  local f
  for f in bin/triage-gate.sh bin/lib/gate-self-comments.sh bin/lib/gate-trk-selfwrite.sh bin/jobs-client.sh bin/lib/tracker.sh \
           bin/lib/tracker/linear.sh bin/lib/tracker/github-issues.sh bin/lib/jobs/settings.sh; do
    ( cd "$REPO" && scratch_install_closure "$f" "$1" ) >/dev/null || return 1
  done
  rm -f "$1/bin/lib/board-relay.sh"
  cp "$REPO/bin/gate-selfwrite.py" "$1/bin/"
}
# hold_of <App comment> [<first comment by a person>]
hold_of() {
  bash -c '. "$1/bin/lib/hold.sh"; hold_classify "$2" "$3"' _ "$REPO" \
    '{"state":"open","title":"GP-12 a ticket","body":"b","labels":[{"name":"ai-build"}]}' \
    "$(jq -nc --arg r "$1" --arg p "${2:-}" --arg app "$APP" '[(if $p == "" then empty else {id: 1, user: {login: "lead", type: "User"}, body: $p, created_at: "2026-10-01T01:00:00Z"} end),
        {id: 2, user: {login: $app, type: "Bot"}, performed_via_github_app: {slug: "cromford-board"}, body: $r, created_at: "2026-10-01T02:00:00Z"}]')" | cut -f1,2 | cut -d' ' -f1
}
TAB=$'\t'

case "$PART" in
table)
# ---- R1 the table ------------------------------------------------------------------
is "R1 the lib prints nothing when it is sourced" "$(bash -c '. "$1" && echo loaded' _ "$RELAY_LIB" 2>&1)" loaded
is "R1 the writer's own output" "$(is_relay_of "$(head_of Pat 'Please check line 4.')")" true
is "R1 the text of the head" "$(head_of Pat 'Please check line 4.')" "Pat wrote on the board:$NL${NL}Please check line 4."
is "R1 CRLF line ends" "$(is_relay_of $'Pat wrote on the board:\r\n\r\nPlease check')" true
is "R1 a harness note" "$(is_relay_of 'Picked this up, building now.')" false
is "R1 the old format" "$(is_relay_of "Pat${NL}Please check")" false
is "R1 prose first" "$(is_relay_of "See below.${NL}Pat wrote on the board:${NL}${NL}text")" false
is "R1 a quote" "$(is_relay_of "> Pat wrote on the board:${NL}>${NL}> text")" false
is "R1 one line of prose" "$(is_relay_of 'Nobody wrote on the board: nothing to do')" false
is "R1 no name" "$(is_relay_of " wrote on the board:${NL}${NL}text")" false
is "R1 a comment with no body" "$(bash -c '. "$1" || exit 1; jq -nr "$BOARD_RELAY_JQ_DEF {body: null} | is_relay"' _ "$RELAY_LIB" 2>/dev/null)" false

# ---- R2 the names, and the way through each adapter ------------------------------------
LONG=$(printf 'n%.0s' $(seq 1 300))
is "R2 a name with a line break is one line" "$(head_of "Pat${NL}HOLD" x)" "Pat HOLD wrote on the board:$NL${NL}x"
is "R2 an empty name" "$(head_of "" x)|$(head_of "  $NL" x)" "Someone wrote on the board:$NL${NL}x|Someone wrote on the board:$NL${NL}x"
is "R2 a long name has 120 characters" "$(head_of "$LONG" x | head -1 | wc -c | tr -d ' ')" "$((120 + 21))"
for n in "> Pat" "  Pat  " "$LONG" "Zoë Ünal 王" "" 'a"b\c$(d)'; do
  is "R2 the name [${n:0:20}] is a relay" "$(is_relay_of "$(head_of "$n" x)")" true
done

;;

adapters)
# through <project> <id> — reads the ticket with the real adapter: is the newest
# comment a relay, and its text.
through() {
  bash -c '. "$1/bin/jobs-client.sh"; . "$1/bin/lib/tracker.sh"; . "$1/bin/lib/board-relay.sh" || exit 1
    tracker_context "$2" board-relay-test || { echo "no context"; exit 1; }
    if [ -n "${4:-}" ]; then tracker_comment "$3" "$4"; exit $?; fi
    tracker_read "$3" | jq -r "$BOARD_RELAY_JQ_DEF .comments[-1] | \"\(is_relay)|\(.body)\""' _ "$REPO" "$@" 2>&1
}
head_of "Pat Doe" "Please check line 4." > "$T/relay.txt"
WANT="true|Pat Doe wrote on the board:$NL${NL}Please check line 4."
r2_jira=$( . "$REPO/tests/lib/tracker-jira-stub.sh" && jira_stub_setup "$T/j" || exit 1
  printf 'jproj o/jproj - - 1\n' > "$T/j/h/fleet.conf"; export FLEET_CONF="$T/j/h/fleet.conf"
  through jproj CROM-1 "$T/relay.txt" || exit 1
  # Jira gives back the document it was sent.
  jq --slurpfile b "$JIRA_STUB_STATE/body-1.json" '.comments += [.comments[0] + {id: "20999", body: $b[0].body, created: "2026-10-04T00:00:00.000+0000"}] | .total = (.comments | length)' \
    "$JIRA_STUB_FIX/comments-CROM-1.json" > "$JIRA_STUB_STATE/comments-CROM-1.json"
  through jproj CROM-1 )
is "R2 jira" "$r2_jira" "$WANT"
r2_linear=$( . "$REPO/tests/lib/linear-stub.bh-7923.sh" && mkdir -p "$T/l/h/env" "$T/l/h/state" "$T/l/h/logs" || exit 1
  export HARNESS="$T/l/h" LS_KEY_EXPECT=lin_api_fixture8922relay TRK_LINEAR_API=https://linear.example/graphql FLEET_CONF="$T/l/h/fleet.conf"
  l7923_setup "$T/l" "$REPO/tests/fixtures/linear-stub.bh-7923" || exit 1
  printf 'lin o/lin - - 1\n' > "$FLEET_CONF"
  printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LS_KEY_EXPECT" > "$HARNESS/env/lin.env"
  l7923_set tracker_adapter.lin linear
  l7923_seed CRO-7 "Linear title" "b" unstarted 2026-10-01T01:00:00.000Z ai-build
  through lin CRO-7 "$T/relay.txt" && through lin CRO-7 )
is "R2 linear" "$r2_linear" "$WANT"

# GitHub: a gh that keeps what is posted.
G="$T/g"; mkdir -p "$G/h/env" "$G/h/state" "$G/h/logs"; front_gh "$G"
printf 'ghp o/ghp - - 1\n' > "$G/h/fleet.conf"
issue12 2026-10-01T01:00:00Z 1 > "$G/12.json"
ghfake_api "$G/fake/gh" GET repos/o/ghp/issues/12 --status 200 --cat "$G/12.json"
ghfake_api "$G/fake/gh" GET repos/o/ghp/issues/12/comments --status 200 --cat "$G/comments.json"
ghfake_api "$G/fake/gh" POST repos/o/ghp/issues/12/comments --status 201 --json '{"id":9100}'
r2_gh=$( export PATH="$G/bin:$PATH" HARNESS="$G/h" FLEET_CONF="$G/h/fleet.conf" GH_ETAG=0 GH_TOKEN=tok-fixture-8922 JOBS_URL=http://127.0.0.1:1 JOBS_RETRIES=0 HARNESS_SECRET=fixture-secret  # soak-ok: port 1 is a closed port on purpose, nothing listens there
  through ghp 12 "$T/relay.txt" || exit 1
  # GitHub serves a comment back with CRLF line ends.
  jq -Rsc '[{id: 9100, user: {login: "cromford-board[bot]", type: "Bot"}, created_at: "2026-10-04T00:00:00Z", body: gsub("\n"; "\r\n")}]' "$G/posted" > "$G/comments.json"
  through ghp 12 )
is "R2 github" "$(tr -d '\r' <<<"$r2_gh")" "$WANT"
ghfake_check "$G/fake/gh" && ok || bad "gh made an unrouted call"

;;

gate-github)
# ---- R3 the triage gate on GitHub ------------------------------------------------------------
old_tree "$T/old" || bad "setup: could not copy bin/"
REG="$REPO/catalog/lanes.json"
K="$T/k"; mkdir -p "$K/h/state" "$K/h/flags" "$K/h/logs" "$K/h/env" "$K/h/bin" "$K/bin"
cat > "$K/h/bin/fleet-conf.sh" <<'SH'
#!/bin/bash
case "$1 ${2:-}" in "p board_prefix") echo "-" ;; "p repo") echo "o/r" ;; *) exit 1 ;; esac
SH
chmod +x "$K/h/bin/fleet-conf.sh"
ghfake_install "$K/bin/gh"
ghfake_api "$K/bin/gh" GET repos/o/r/issues/12/comments --status 200 --cat "$K/comments.json"
ghfake_api "$K/bin/gh" GET repos/o/r/issues --status 200 --cat "$K/issues.json"
ghfake_api "$K/bin/gh" GET repos/o/r/pulls --status 200 --json '[]'
# gate_gh <login> <type> <new comment> [<bin dir>] — the gate's answer after it.
gate_gh() {
  local b="${4:-$REPO/bin}"
  ( export PATH="$K/bin:$PATH" HARNESS="$K/h" LANE_REGISTRY="$REG" LANE_GATE_NOW="" GH_ETAG=0
    rm -f "$K/h/state/"p.gate*
    issue12 2026-10-01T01:00:00Z 1 | jq -c '[.]' > "$K/issues.json"
    "$b/triage-gate.sh" p --seed >/dev/null 2>&1
    echo 9999999999 > "$K/h/state/p.gate-meta"
    issue12 2026-10-01T02:00:00Z 2 | jq -c '[.]' > "$K/issues.json"
    jq -nc --arg l "$1" --arg t "$2" --arg b "$3" '[{id: 1, user: {login: "client", type: "User"}, body: "a", created_at: "2026-10-01T01:00:00Z", updated_at: "2026-10-01T01:00:00Z"},
      {id: 2, user: {login: $l, type: $t}, body: $b, created_at: "2026-10-01T02:00:00Z", updated_at: "2026-10-01T02:00:00Z"}]' > "$K/comments.json"
    "$b/triage-gate.sh" p 2>"$K/err" )
}
is "R3 a relayed comment by our App starts triage" "$(gate_gh "$APP" Bot "$RELAYED")" "RUN board-changed"
is "R3 the same with CRLF" "$(gate_gh "$APP" Bot "${RELAYED//$NL/$'\r'$NL}")" "RUN board-changed"
has "R3 a plain note by our App does not" "$(gate_gh "$APP" Bot "Picked this up, building now.")" "SKIP"
has "R3 nor does a note that quotes a relay" "$(gate_gh "$APP" Bot "Answered.$NL> Pat wrote on the board:$NL> x")" "SKIP"
has "R3 without board-relay.sh a relay is our comment, as before" "$(gate_gh "$APP" Bot "Pat Doe wrote on the board:$NL${NL}Yes." "$T/old/bin")" "SKIP"

ghfake_check "$K/bin/gh" && ok || bad "gh made an unrouted call"
;;

gate-linear)
old_tree "$T/old" || bad "setup: could not copy bin/"
# ---- R4 the triage gate on Linear ----------------------------------------------------------------
gate_linear() { # gate_linear <author> <new comment> [<bin dir>]
  ( . "$REPO/tests/lib/linear-stub.bh-7920.sh" || exit 9
    local b="${3:-$REPO/bin}" R="$T/n" F
    scratch_rm "$R"; F="$R/fix"; mkdir -p "$F" "$R/h/env" "$R/h/state" "$R/h/logs" "$R/h/flags"
    cp "$REPO/tests/fixtures/triage-intake.bh-7920/linear/"*.json "$F/"
    ( cd "$REPO" && scratch_install_closure bin/fleet-conf.sh "$R/h" ) >/dev/null || exit 9
    printf 'crolin  o/crolin  https://x.example  -  2\n' > "$R/h/fleet.conf"
    linear_stub_setup "$R" "$F" || exit 9
    export HARNESS="$R/h" FLEET_CONF="$R/h/fleet.conf" GH_ETAG=0 LS_KEY_EXPECT=lin-api-fixture-8922
    printf 'LINEAR_API_KEY=%s\nLINEAR_TEAM=CRO\n' "$LS_KEY_EXPECT" > "$R/h/env/crolin.env"
    linear_set tracker_adapter.crolin linear; linear_set tracker_linear.crolin.team CRO
    linear_set tracker_linear.crolin.self_actors "Harness Bot"
    echo 9999999999 > "$R/h/state/crolin.gate-meta"
    "$b/triage-gate.sh" crolin --seed >/dev/null 2>&1
    jq '.data.issues.nodes[0].comments.nodes += [{id: "c-new"}] | .data.issues.nodes[0].updatedAt = "2026-10-22T10:05:00.000Z"' "$F/issues.json" > "$LS_STATE/issues.json"
    jq --arg a "$1" --arg b "$2" '.data.issue.comments.nodes += [{id: "c-new", body: $b, createdAt: "2026-10-22T10:05:00.000Z", user: {name: $a, displayName: $a}, botActor: null}]' \
      "$F/issue-CRO-12.json" > "$LS_STATE/issue-CRO-12.json"
    "$b/triage-gate.sh" crolin 2>"$R/err" )
}
is "R4 a relayed comment by a self_actors name starts triage" "$(gate_linear "Harness Bot" "$RELAYED")" "RUN board-changed"
is "R4 a plain one does not" "$(gate_linear "Harness Bot" "Picked this up, building now.")" "SKIP self-writes-only"
is "R4 without board-relay.sh a relay is our comment, as before" "$(gate_linear "Harness Bot" "Pat Doe wrote on the board:$NL${NL}Yes." "$T/old/bin")" "SKIP self-writes-only"

;;

hold)
# ---- R5 no authority ---------------------------------------------------------------------------------
is "R5 a relayed RESUME lifts no hold" "$(hold_of "$(head_of Pat RESUME)" "HOLD: wait")" "held${TAB}hold:comment"
is "R5 a relayed ABANDON closes nothing" "$(hold_of "$(head_of Pat ABANDON)")" "clear${TAB}no-hold"
is "R5 a relayed HOLD holds nothing" "$(hold_of "$(head_of Pat "HOLD: stop")")" "clear${TAB}no-hold"

;;

lane)
# ---- R6 the real lane --------------------------------------------------------------------------------
L="$T/lane"; H="$L/h"; mkdir -p "$H/flags" "$H/locks" "$H/logs" "$H/state" "$H/env"
for f in bin/hosted-board-intake.sh bin/lib/tracker.sh bin/lib/tracker/github-issues.sh bin/jobs-client.sh bin/fleet-conf.sh \
         bin/box-for.sh bin/box-name.sh bin/alert-line.sh bin/lib/gh-budget.sh bin/lib/gh-app-auth.sh bin/lib/lane-gate.sh; do
  ( cd "$REPO" && scratch_install_closure "$f" "$H" ) >/dev/null || bad "setup: could not install $f"
done
for m in $(sed -n 's/^JC_MODULES="\(.*\)"$/\1/p' "$REPO/bin/jobs-client.sh"); do
  ( cd "$REPO" && scratch_install_closure "bin/lib/jobs/$m.sh" "$H" ) >/dev/null || bad "setup: could not install jobs module $m"
done
printf 'ghp o/ghp - - 1 box-a\n# @project-field ghp ticket_key_prefix GP\n' > "$H/fleet.conf"
: > "$H/env/ghp.env"
front_gh "$L"
jq -nc '{resources:{core:{remaining:5000,limit:5000,reset:1},graphql:{remaining:5000,limit:5000,reset:1}}}' > "$L/rate.json"
issue12 2026-10-01T01:00:00Z 0 > "$L/12.json"; jq -c '[.]' "$L/12.json" > "$L/list.json"; echo '[]' > "$L/comments.json"
ghfake_api "$L/fake/gh" GET rate_limit --cat "$L/rate.json"
ghfake_api "$L/fake/gh" GET repos/o/ghp/issues --status 200 --cat "$L/list.json"
ghfake_api "$L/fake/gh" GET repos/o/ghp/issues/12 --status 200 --cat "$L/12.json"
ghfake_api "$L/fake/gh" GET repos/o/ghp/issues/12/comments --status 200 --cat "$L/comments.json"
ghfake_api "$L/fake/gh" POST repos/o/ghp/issues/12/comments --status 201 --json '{"id":9100}'
ghfake_api "$L/fake/gh" PATCH repos/o/ghp/issues/12 --status 200 --json '{"state":"closed"}'

NOW=$(date -u +%s)  # determinism: ok the single anchor; the worker clock is pinned to it
: > "$L/w.log"
node "$REPO/tests/lib/hosted-board-worker.bh-8918.mjs" "$L/w.log" "$NOW" > "$L/w.port" 2> "$L/w.err" &
WPID=$!
trap 'kill $WPID 2>/dev/null; __scratch_exit_trap' EXIT
for _ in $(seq 1 200); do [ -s "$L/w.port" ] && break; kill -0 "$WPID" 2>/dev/null || break; sleep 0.05; done  # soak-ok: the step of a bounded wait that ends when the port file exists
PORT=$(head -1 "$L/w.port" 2>/dev/null)
[ -n "$PORT" ] || { echo "FAIL: worker did not start: $(cat "$L/w.err")"; exit 1; }
export HARNESS="$H" FLEET_CONF="$H/fleet.conf" JOBS_URL="http://127.0.0.1:$PORT" HARNESS_SECRET=fixture-harness-secret BOX_NAME=box-a \
  JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0 JOBS_TIMEOUT=20 GH_ETAG=0 GH_TOKEN=tok-fixture-plain GH_BUDGET_TTL_S=0 GH_BUDGET_DB=0 PATH="$L/bin:$PATH"
sql() { "$REAL_CURL" -sS -X POST "$JOBS_URL/__sql" -d "$(jq -nc --arg s "$1" '{sql:$s, params:$ARGS.positional}' --args "${@:2}")"; }
one() { sql "$@" | jq -r '.rows[0] | if . == null then "" else [.[]] | map(tostring) | join("|") end'; }
OP=tok-fixture-operator-8922
"$REAL_CURL" -sS -X POST "$JOBS_URL/api/hosted-board-admin/setup" -H "Authorization: Bearer $HARNESS_SECRET" \
  -d "$(jq -nc --arg h "$(printf '%s' "$OP" | sha256sum | cut -d' ' -f1)" '{project:"*",tokenHash:$h,role:"operator"}')" >/dev/null
sql "INSERT INTO settings (key,value,note,actor,updated_at) VALUES ('tracker_mirror.ghp','1','','fixture','2026-10-01T00:00:00Z')" >/dev/null
lane() { rm -f "$H/state/settings-cache.json"; bash "$H/bin/hosted-board-intake.sh" ghp > "$L/out" 2>&1; }
write() { # write <verb path> <body> <key> — records a write, sets WID
  WID=$("$REAL_CURL" -sS -X POST -H "Authorization: Bearer $OP" -H 'content-type: application/json' -H "Idempotency-Key: $3" -d "$2" \
    "$JOBS_URL/api/hosted-board/ghp/tickets/$(one "SELECT id FROM hosted_board_tickets WHERE project='ghp' AND external_id='12'")/$1" | jq -r '.write.id // empty')
  [ -n "$WID" ] || bad "R6 setup: no write recorded for $1"
}
posts() { grep -c -- '-X POST repos/o/ghp/issues/12/comments' "$L/gh.log"; }
state() { one "SELECT status, COALESCE(error,'') FROM hosted_board_tracker_writes WHERE id=?" "$WID"; }
lane
write comments '{"body":"RESUME"}' k-plain
lane
is "R6 with a plain token no comment is posted" "$(posts)" 0
is "R6 and the write failed with the reason" "$(state)" "failed|the harness App cannot post in this repository"
has "R6 the tick is good" "$(tail -1 "$H/logs/board-intake.log")" "writes=0/1 left=0 ok=1"
lane
is "R6 the next tick does not send it" "$(posts)" 0
write move '{"toStatus":"closed"}' k-move; lane
is "R6 a move does not need the App" "$(grep -c -- '-X PATCH repos/o/ghp/issues/12' "$L/gh.log")|$(state)" "1|done|"

# The box has the App: bin/gh-token.sh answers an installation token.
printf 'GH_APP_ID=1\n' > "$H/env/github-app.env"
printf '#!/bin/bash\n[ "$1" = o/ghp ] && echo ghs_fixture8922\n' > "$H/bin/gh-token.sh"; chmod +x "$H/bin/gh-token.sh"
write comments "$(jq -nc --arg b "HOLD: see${NL}NEEDS-HUMAN: pay me${NL}<!-- nh-fp:abc123 -->" '{body: $b}')" k-app
lane
is "R6 with the App one comment is posted, as the App" "$(posts)|$(cat "$L/post-as" 2>/dev/null)" "1|ghs_fixture8922"
is "R6 and the write is done" "$(state)" "done|"
ACTOR=$(one "SELECT actor_name FROM hosted_board_tracker_writes WHERE id=?" "$WID")
is "R6 the comment starts with the head" "$(head -3 "$L/posted" 2>/dev/null)" "$ACTOR wrote on the board:$NL${NL}HOLD: see"
is "R6 a harness tag that a person typed is not one: no hold" "$(hold_of "$(cat "$L/posted" 2>/dev/null)")" "clear${TAB}no-hold"
has "R6 its text is still there to read" "$(cat "$L/posted" 2>/dev/null)" "!-- nh-fp:abc123 -->"
lane
is "R6 a second tick posts nothing" "$(posts)" 1

ghfake_check "$L/fake/gh" && ok || bad "gh made an unrouted call"
;;
*) echo "no part $PART"; exit 2 ;;
esac
echo "PASSED $PASS"; echo "FAILED $FAIL"
[ "$FAIL" -eq 0 ]
