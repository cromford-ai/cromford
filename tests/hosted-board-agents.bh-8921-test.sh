#!/bin/bash
# tests/hosted-board-agents.bh-8921-test.sh — BH-8921: "assigned to a builder
# agent" is the build trigger on a hosted board, over real curl against the REAL
# jobs worker on node:sqlite (tests/lib/hosted-board-worker.bh-8918.mjs).
#   T-1 assign to a builder agent: --buildable and --buildable-strict say OK
#   T-2 a researcher, a reviewer, a person who is a viewer, an unknown agent,
#       and unassigned: BLOCKED not-assigned-to-builder. With a newest comment
#       by a lane the reason is newest-comment-system
#   T-3 a project with no settings row, and one with no builder in its row:
#       an unassigned ticket stays OK. A client turn still names the client.
#   T-4 one gate call is one ticket read
#   T-5 bin/lib/rt/shards.sh keeps a board unit that is only not assigned, and
#       drops the same reason on a queue unit and any other reason on a board unit
#   T-6 bin/board-closeout.sh does not refuse a finished build of a ticket that
#       a person took over; it still refuses a client turn
#   T-7 the launch (bin/lib/rb/gates.sh) and the pool spawn (bin/fly-pool.sh)
#       refuse an unassigned ticket, and go on for an assigned one, a repair row
#       and an id that is not a UUID; the assign alone lifts the refusal
#   T-8 both picks of bin/fly-dispatch.sh skip an unassigned job and take the
#       assigned job behind it
# hub-load: the gate and the close-out run whole over a real worker; the rule under test is their answer, not one lib function
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/hosted-board-agents.bh-8921-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/board-conformance-fixture.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
eq()  { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: expected '$3', got '$2'"; fi; }
command -v node >/dev/null 2>&1 && command -v jq >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 \
  || { echo "SKIP: node, jq or curl missing"; exit 0; }
HARNESS_TEST_SANDBOX=1 "$REPO/bin/lanes-build.sh" --root "$REPO" --write >/dev/null || { echo "FAIL: cannot write catalog/lanes.json"; exit 1; }
"$REPO/bin/llm-sites-build.sh" --compose --repo "$REPO" >/dev/null || { echo "FAIL: cannot compose catalog/llm-sites.json"; exit 1; }

bc_fixture_setup || { echo "FAIL: fixture setup"; exit 1; }
rm -f "$T/stub/curl"
H="$HARNESS"
for L in bin/triage-gate.sh bin/board-fetch.sh bin/jobs-client.sh bin/board-closeout.sh bin/internal-token-for.sh; do
  ( cd "$REPO" && scratch_install_closure "$L" "$H" ) >/dev/null || bad "setup: could not install $L"
done
mkdir -p "$H/bin/jobs-client.d" && cp "$REPO/bin/jobs-client.d/bh-8918-hosted-board-token.sh" "$H/bin/jobs-client.d/"
chmod +x "$H/bin/"*.sh 2>/dev/null

NOW=$(date -u +%s)  # determinism: ok the single anchor; the worker clock is pinned to it
: > "$T/w.log"
node "$REPO/tests/lib/hosted-board-worker.bh-8918.mjs" "$T/w.log" "$NOW" > "$T/w.port" 2> "$T/w.err" &
WPID=$!
trap 'kill $WPID 2>/dev/null; __scratch_exit_trap' EXIT
for _ in $(seq 1 200); do [ -s "$T/w.port" ] && break; kill -0 "$WPID" 2>/dev/null || break; sleep 0.05; done # soak-ok: a poll that stops when the port file is written
PORT=$(head -1 "$T/w.port" 2>/dev/null)
if [ -z "$PORT" ]; then
  wait "$WPID"; rc=$?
  [ "$rc" = 3 ] && { echo "SKIP: node:sqlite unavailable"; exit 0; }
  echo "setup: worker did not start: $(cat "$T/w.err")"; exit 1
fi
BASE="http://127.0.0.1:$PORT"
export JOBS_URL="$BASE" BOX_NAME=fixture-hub JOBS_RETRIES=0 JOBS_OVERLOAD_RETRIES=0
sql() { curl -sS -X POST "$BASE/__sql" -d "$(jq -nc --arg s "$1" '{sql:$s, params:$ARGS.positional}' --args "${@:2}")"; }
setting() { sql "INSERT INTO settings (key,value,actor,updated_at) VALUES (?,?,'fixture','2026-12-27T00:00:00Z') ON CONFLICT(key) DO UPDATE SET value=excluded.value" "$1" "$2" >/dev/null; }

# project <name> <PREFIX> -> a hosted project with its token in env/<name>.env
project() {
  local p="$1" up tok
  up=$(printf '%s' "$p" | tr '[:lower:]' '[:upper:]')
  tok=$(HARNESS_SECRET=fixture-harness-secret bash "$H/bin/jobs-client.sh" hosted-board-token issue "$p" "$2" 2>/dev/null \
    | sed -n "s/^${up}_INTERNAL_API_TOKEN=//p")
  [ -n "$tok" ] || bad "setup: no token for $p"
  printf '%s org/%s %s /api/hosted-board/%s 0 hub\n' "$p" "$p" "$BASE" "$p" >> "$H/fleet.conf"
  printf '%s_API_BASE=%s\n%s_INTERNAL_API_TOKEN=%s\n' "$up" "$BASE" "$up" "$tok" > "$H/env/$p.env"
  setting "tracker_adapter.$p" board
  printf '%s' "$tok" > "$T/$p.tok"
}
api() { # api <project> <METHOD> <tail> [body]
  curl -sS -X "$2" "$BASE/api/hosted-board/$1/$3" -H "Authorization: Bearer $(cat "$T/$1.tok")" \
    -H 'User-Agent: curl/8' ${4:+-d "$4"}
}
ticket() { api "$1" POST boards/product-board/tickets '{"title":"A ticket"}' | jq -r '.id'; }
assign() { api "$1" POST "tickets/$2/assign" "$(jq -nc --argjson k "$3" --argjson i "$4" '{kind:$k,id:$i}')" >/dev/null; }
gate() { bash "$H/bin/triage-gate.sh" "$@" 2>/dev/null; }
NOPE="BLOCKED not-assigned-to-builder"

project hbagents HA
project hbplain HP
project hbread HR
setting hosted_board_agents.hbagents '[{"id":"builder","role":"builder","name":"Builder"},{"id":"critic","role":"reviewer"},{"id":"scout","role":"researcher"}]'
setting hosted_board_agents.hbread '[{"id":"scout","role":"researcher"}]'
sql "INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at, accepted_at, updated_at) VALUES ('p-vera','hbagents','person','vera@example.test','Vera','viewer','op','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z')" >/dev/null
A=$(ticket hbagents); P=$(ticket hbplain); R=$(ticket hbread)
for id in "$A" "$P" "$R"; do [[ "$id" =~ ^[0-9a-f-]{36}$ ]] || bad "setup: no ticket id [$id]"; done

# ── T-1, T-4 ───────────────────────────────────────────────────────────────
assign hbagents "$A" '"agent"' '"builder"'
: > "$T/w.log"
eq "T-1 assigned to a builder agent" "$(gate hbagents --buildable "$A")" OK
eq "T-4 the gate made one hosted-board request" "$(grep -c '/api/hosted-board/' "$T/w.log")" 1
grep -qx "GET /api/hosted-board/hbagents/tickets/$A 200 secret=0" "$T/w.log" && ok "T-4 it is a 200 read of the ticket" || bad "T-4 log: $(tr '\n' ';' < "$T/w.log")"
eq "T-1 strict" "$(gate hbagents --buildable-strict "$A")" OK

# ── T-2 ────────────────────────────────────────────────────────────────────
for who in '"agent" "scout"' '"agent" "critic"' '"agent" "nobody"' '"person" "p-vera"' '"person" "builder"' 'null null'; do
  # shellcheck disable=SC2086  # two JSON words
  assign hbagents "$A" $who
  eq "T-2 assigned to [$who]" "$(gate hbagents --buildable "$A")" "$NOPE"
done
eq "T-2 strict, unassigned" "$(gate hbagents --buildable-strict "$A")" "$NOPE"
# The self-write reason wins: the shard guard keeps NOPE and must drop this one.
S=$(ticket hbagents)
api hbagents POST "tickets/$S/comments" '{"body":"a lane note"}' >/dev/null
eq "T-2 unassigned, newest comment by a lane" "$(gate hbagents --buildable "$S")" "BLOCKED newest-comment-system"

# ── T-3 ────────────────────────────────────────────────────────────────────
eq "T-3 no settings row, unassigned" "$(gate hbplain --buildable "$P")" OK
assign hbplain "$P" '"person"' '"ann"'
eq "T-3 no settings row, a person" "$(gate hbplain --buildable "$P")" OK
eq "T-3 a row with no builder, unassigned" "$(gate hbread --buildable "$R")" OK
api hbagents POST "tickets/$A/turn" '{"to":"client"}' >/dev/null
eq "T-3 a client turn names the client first" "$(gate hbagents --buildable "$A")" "BLOCKED waitingOn=client"
api hbagents POST "tickets/$A/turn" '{"to":"team"}' >/dev/null

# ── T-5 the shard guard, extracted by its markers ──────────────────────────
G="$T/guard"; mkdir -p "$G/bin" "$G/state" "$G/logs"
cat > "$G/bin/triage-gate.sh" <<'EOC'
#!/bin/bash
case "${3:-}" in
  tk-un|tk-unq) echo "BLOCKED not-assigned-to-builder" ;;
  tk-client) echo "BLOCKED waitingOn=client" ;;
  *) echo OK ;;
esac
EOC
chmod +x "$G/bin/triage-gate.sh"
sed -n '/# >>> client-court guard/,/# <<< client-court guard/p' "$REPO/bin/lib/rt/shards.sh" > "$G/guard.sh"
[ -s "$G/guard.sh" ] || bad "T-5 no guard block in bin/lib/rt/shards.sh"
printf '{"HA-9":"tk-unq"}\n' > "$G/state/x.keymap.json"
for par in 0 1; do
  printf 'tk-un\tboard\tboard b: NEW tk-un "a"\ntk-client\tboard\tboard b: NEW tk-client "b"\nHA-9\tqueue\tHA-9 (target main)\ntk-ok\tboard\tboard b: NEW tk-ok "c"\n' > "$G/units"
  SHARD_ON=1 HARNESS="$G" PROJECT=x LOG="$G/logs/l" SHARD_UNITS="$G/units" STAMP=s TRIAGE_COURT_PARALLEL="$par" \
    bash -c 'triage_shard_concurrency() { echo 3; }; if :; then . "$HARNESS/guard.sh"; fi' 2>"$G/err"
  eq "T-5 parallel=$par: kept units ($(cat "$G/err"))" "$(cut -f1 "$G/units" | tr '\n' ' ')" "tk-un tk-ok "
done

# ── T-6 the close-out ──────────────────────────────────────────────────────
B="$T/builds/hbagents-HA-1-202612270000"; mkdir -p "$B"
printf 'PR_CREATED https://github.com/org/hbagents/pull/42\n' > "$B/RESULT"
printf 'something\n' > "$B/what.txt"; printf '## QA screens\nNo screens.\n' > "$B/plan.md"
assign hbagents "$A" '"person"' '"p-vera"'
bash "$H/bin/board-closeout.sh" hbagents "$A" HA-1 "$B" >/dev/null 2>"$T/co.err"; RC=$?
eq "T-6 a reassigned ticket is closed out ($(tail -c 300 "$T/co.err"))" "$RC" 0
eq "T-6 the close-out comment is on the ticket" "$(api hbagents GET "tickets/$A" | jq '[.comments[] | select(.body | contains("pull/42"))] | length')" 1
api hbagents POST "tickets/$A/turn" '{"to":"client"}' >/dev/null
B2="$T/builds/hbagents-HA-1-202612270100"; cp -R "$B" "$B2"
bash "$H/bin/board-closeout.sh" hbagents "$A" HA-1 "$B2" >/dev/null 2>"$T/co.err"; eq "T-6 a client turn is still refused" "$?" 4

api hbagents POST "tickets/$A/turn" '{"to":"team"}' >/dev/null

# ── T-7 the launch and the pool spawn, extracted by their markers ──────────
span() { awk -v m="$1" '{l=$0; sub(/^ +/,"",l)} index(l,"# >>> " m)==1{f=1;next} index(l,"# <<< " m)==1{exit} f' "$REPO/$2"; }
span "assign gate" bin/lib/rb/gates.sh > "$T/launch.sh"; span "assign gate" bin/fly-pool.sh > "$T/spawn.sh"
( cd "$REPO" && scratch_install_closure bin/lib/assign-gate.sh "$H" ) >/dev/null || bad "setup: could not install assign-gate.sh"
launch() { # launch <ticket> <KEY> -> "<rc> <first word and reason of RESULT>"
  rm -rf "$T/lb"; mkdir -p "$T/lb"
  ( PROJECT=hbagents TICKET="$1" KEY="$2" BUILD="$T/lb"
    STAMP() { printf TS; }; RESULT() { printf '%s\n' "$*" > "$BUILD/RESULT"; }
    . "$T/launch.sh"; exit 0 ) >/dev/null 2>&1
  echo "$? $(cut -d' ' -f1-2 "$T/lb/RESULT" 2>/dev/null)"
}
spawn() { ( set -u; unset PROJECT; P=hbagents TICKET="$1" KEY="$2"; say() { :; }; . "$H/bin/lib/assign-gate.sh"
  eval "f() { $(cat "$T/spawn.sh")
    return 0; }"; f; echo $? ); }
U=$(ticket hbagents)
eq "T-7 launch, unassigned" "$(launch "$U" HA-2)" "3 BUILD_DEFERRED not-assigned-to-builder"
eq "T-7 spawn, unassigned" "$(spawn "$U" HA-2)" 1
# A harness comment, the client turn and waiting results must not hide the assignee.
api hbagents POST "tickets/$U/comments" '{"body":"a lane note"}' >/dev/null
eq "T-7 the harness comment is the newest" "$(gate hbagents --buildable "$U")" "BLOCKED newest-comment-system"
eq "T-7 launch, unassigned, newest comment by the harness" "$(launch "$U" HA-2)" "3 BUILD_DEFERRED not-assigned-to-builder"
eq "T-7 spawn, unassigned, newest comment by the harness" "$(spawn "$U" HA-2)" 1
mkdir -p "$H/state/remote-results/hbagents"; echo '{}' > "$H/state/remote-results/hbagents/x.json"
eq "T-7 launch, unassigned, with results that wait" "$(launch "$U" HA-2)" "3 BUILD_DEFERRED not-assigned-to-builder"
rm -f "$H/state/remote-results/hbagents/x.json"
api hbagents POST "tickets/$U/turn" '{"to":"client"}' >/dev/null
eq "T-7 launch, unassigned, waits on the client" "$(launch "$U" HA-2)" "3 BUILD_DEFERRED not-assigned-to-builder"
api hbagents POST "tickets/$U/turn" '{"to":"team"}' >/dev/null
eq "T-7 launch, a repair row of an open PR" "$(launch "$U" LR-HA-2)" "0 "
eq "T-7 launch, an id that is no UUID" "$(launch 123 HA-2)" "0 "
assign hbagents "$U" '"agent"' '"builder"'
eq "T-7 launch, the assign alone lifts it" "$(launch "$U" HA-2)" "0 "
eq "T-7 spawn, assigned" "$(spawn "$U" HA-2)" 0
assign hbagents "$U" null null
eq "T-7 spawn, unassigned after the enqueue" "$(spawn "$U" HA-2)" 1

# ── T-8 the dispatcher's two picks: HA-1 (unassigned) is first in both ─────
# The picks ask the whole client-court question (BH-12021), and the newest comment
# of $A is a close-out by a lane. So HA-2 is a fresh ticket with no comment.
mkdir -p "$T/q"; A=$(ticket hbagents); assign hbagents "$A" '"agent"' '"builder"'
( cd "$REPO" && scratch_install_closure bin/lib/dispatch-court.sh "$H" ) >/dev/null || bad "setup: could not install dispatch-court.sh"
jq -nc --arg t "$U" '{key:"HA-1",ticket_id:$t}' > "$T/q/HA-1.json"
jq -nc --arg t "$A" '{key:"HA-2",ticket_id:$t}' > "$T/q/HA-2.json"
span "next job pick" bin/fly-dispatch.sh > "$T/pick.sh"; span "rows pick" bin/fly-dispatch.sh > "$T/rows.sh"
pick() { # pick <file|rows>
  ( p=hbagents; qdir="$T/q"; STATE_DIR="$T/st"; BIN="$H/bin"; rows_only=0; next_job=""; : > "$T/say"
    mkdir -p "$STATE_DIR"; say() { echo "$2" >> "$T/say"; }; . "$H/bin/lib/dispatch-court.sh"
    queue_row_job_file() { printf '{}' > "$2"; }
    rlist=$(printf 'x\tHA-1\t%s\tx\tx\tx\t1\tx\tx\tx\t{}\nx\tHA-2\t%s\tx\tx\tx\t1\tx\tx\tx\t{}\n' "$U" "$A")
    f() { . "$T/pick.sh"; if [ "$1" = rows ]; then rows_only=1; . "$T/rows.sh"; fi; }; f "$1"
    basename "${next_job:-none}" ) 2>"$T/pick.err"
}
eq "T-8 file pick takes the assigned job" "$(pick file)" HA-2.json
eq "T-8 rows pick takes the assigned job" "$(pick rows)" HA-2.json
grep -q 'skipping HA-1 ' "$T/say" && ok "T-8 the skip is in the log" || bad "T-8 log: $(cat "$T/say") $(cat "$T/pick.err")"

echo "hosted-board-agents.bh-8921: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || { echo FAIL; exit 1; }
echo PASS
