#!/bin/bash
# tests/hosted-board-assign.bh-12021-test.sh — BH-12021: an assign to a builder
# agent by a person starts the build, also after a lane comment. A lane's assign
# does not. Over real curl against the REAL jobs worker on node:sqlite
# (tests/lib/hosted-board-worker.bh-8918.mjs) with the real gate scripts.
#   G1  lane comment, then an assign by the operator or an owner member: the
#       plain gate RUNs, --buildable and --buildable-strict say OK
#   G2  every assign that must not start a build: the plain gate SKIPs and
#       --buildable names the lane comment. Another reason still blocks.
#   G3  --signal moves on a person's assign and not on a lane's assign
#   G4  agents unknown: --buildable-strict is unreadable, --buildable stays open,
#       the self-write check RUNs and --signal gives no digest
# hub-load: the gate runs whole over a real worker; the rule under test is its answer, not one lib function
#
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/hosted-board-assign.bh-12021-test.sh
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
for L in bin/triage-gate.sh bin/board-fetch.sh bin/jobs-client.sh bin/gate-selfwrite.py bin/triage-signal.py; do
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
sql() { curl -sS -X POST "$BASE/__sql" -d "$(jq -nc --arg s "$1" '{sql:$s, params:$ARGS.positional}' --args "${@:2}")" >/dev/null; }

P=hbassign
LANE=$(HARNESS_SECRET=fixture-harness-secret bash "$H/bin/jobs-client.sh" hosted-board-token issue "$P" HS 2>/dev/null | sed -n 's/^HBASSIGN_INTERNAL_API_TOKEN=//p')
[ -n "$LANE" ] || bad "setup: no lane token"
OP=fixture-operator-token
curl -sS -X POST "$BASE/api/hosted-board-admin/setup" -H 'Authorization: Bearer fixture-harness-secret' \
  -d "$(jq -nc --arg h "$(printf '%s' "$OP" | sha256sum | cut -d' ' -f1)" '{project:"*",role:"operator",tokenHash:$h}')" >/dev/null
printf '%s org/%s %s /api/hosted-board/%s 0 hub\n' "$P" "$P" "$BASE" "$P" >> "$H/fleet.conf"
printf 'HBASSIGN_API_BASE=%s\nHBASSIGN_INTERNAL_API_TOKEN=%s\n' "$BASE" "$LANE" > "$H/env/$P.env"
sql "INSERT INTO settings (key,value,actor,updated_at) VALUES (?,?,'fixture','2026-12-27T00:00:00Z')" "tracker_adapter.$P" board
sql "INSERT INTO settings (key,value,actor,updated_at) VALUES (?,?,'fixture','2026-12-27T00:00:00Z')" "hosted_board_agents.$P" \
  '[{"id":"builder","role":"builder","name":"Builder"},{"id":"critic","role":"reviewer"}]'
sql "INSERT INTO hosted_board_members (id, project, kind, email, display_name, role, invited_by, invited_at, accepted_at, updated_at) VALUES ('m-own','$P','person','own@example.test','Own','owner','op','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z','2026-12-01T00:00:00Z')"

api() { # api <token> <tail> <body> -> the answer
  curl -sS -X POST "$BASE/api/hosted-board/$P/$2" -H "Authorization: Bearer $1" -H 'User-Agent: curl/8' -d "$3"
}
gate() { bash "$H/bin/triage-gate.sh" "$P" "$@" 2>/dev/null; }
T1=2026-12-01T01:00:00Z; T2=2026-12-01T02:00:00Z; T3=2026-12-01T03:00:00Z
B='{"kind":"agent","id":"builder"}'
comment() { # comment <token> <at>
  local c; c=$(api "$1" "tickets/$ID/comments" '{"body":"a note"}' | jq -r '.id')
  sql "UPDATE hosted_board_comments SET created_at=? WHERE id=?" "$2" "$c"
}
assign() { # assign <token> <at> [assignee]
  api "$1" "tickets/$ID/assign" "${3:-$B}" >/dev/null
  sql "UPDATE hosted_board_events SET at=? WHERE id=(SELECT MAX(id) FROM hosted_board_events WHERE ticket_id=? AND kind='assigned')" "$2" "$ID"
}
# A ticket whose newest comment is by a lane at T1, on a board that the gate has
# read. The worker clock is fixed, so its last activity is set back.
ticket() {
  ID=$(api "$LANE" boards/product-board/tickets '{"title":"A ticket"}' | jq -r '.id')
  comment "$LANE" "$T1"
  sql "UPDATE hosted_board_tickets SET last_activity_at=? WHERE id=?" "$T1" "$ID"
  gate --seed >/dev/null
}
RUN="RUN board-changed"; SKIP="SKIP self-writes-only"; SYS="BLOCKED newest-comment-system"
row() { # row <name> <plain> <buildable>; the plain gate consumes, so it is last
  eq "$1: --buildable" "$(gate --buildable "$ID")" "$3"
  eq "$1: --buildable-strict" "$(gate --buildable-strict "$ID")" "$3"
  eq "$1: the plain gate" "$(gate)" "$2"
}

# ── G1 ─────────────────────────────────────────────────────────────────────
ticket; [[ "$ID" =~ ^[0-9a-f-]{36}$ ]] || bad "setup: no ticket id [$ID]"
eq "G1 before the assign the board did not change" "$(gate | cut -d' ' -f1,2)" "SKIP no-change"
eq "G1 before the assign: --buildable" "$(gate --buildable "$ID")" "$SYS"
assign "$OP" "$T2"; row "G1 lane comment, then the operator assigns a builder" "$RUN" OK
ticket; assign "$OP" "$T2"
sql "UPDATE hosted_board_events SET actor='m-own' WHERE ticket_id=? AND kind='assigned'" "$ID"
row "G1 an owner member assigns a builder" "$RUN" OK

# ── G2 ─────────────────────────────────────────────────────────────────────
ticket; assign "$LANE" "$T2"; row "G2 a lane assigns a builder" "$SKIP" "$SYS"
ticket; assign "$OP" "$T2"; comment "$LANE" "$T3"; row "G2 a lane comment newer than the assign" "$SKIP" "$SYS"
ticket; assign "$OP" "$T1"; row "G2 the assign and the lane comment in the same second" "$SKIP" "$SYS"
ticket; assign "$OP" "$T2"; assign "$LANE" "$T3"; row "G2 a lane assigns again after a person" "$SKIP" "$SYS"
ticket; assign "$OP" "$T2" '{"kind":"agent","id":"critic"}'; row "G2 a reviewer agent" "$SKIP" "$SYS"
ticket; assign "$OP" "$T2" '{"kind":"person","id":"builder"}'; row "G2 a person named builder" "$SKIP" "$SYS"
ticket; assign "$OP" "$T2"
sql "UPDATE hosted_board_events SET actor='ghost' WHERE ticket_id=? AND kind='assigned'" "$ID"
row "G2 an unknown actor" "$SKIP" "$SYS"
ticket; api "$LANE" "tickets/$ID/turn" '{"to":"client"}' >/dev/null; gate --seed >/dev/null
sql "UPDATE hosted_board_tickets SET last_activity_at=? WHERE id=?" "$T1" "$ID"; gate --seed >/dev/null
assign "$OP" "$T2"; row "G2 the client has the turn" "$RUN" "BLOCKED waitingOn=client"
ticket; comment "$OP" "$T2"; row "G2 a person comments and no builder has it" "$RUN" "BLOCKED not-assigned-to-builder"

# ── G3 ─────────────────────────────────────────────────────────────────────
ticket; S0=$(gate --signal "$ID")
[[ "$S0" =~ ^[0-9a-f]{16}$ ]] && ok "G3 a ticket has a digest" || bad "G3 digest [$S0]"
assign "$LANE" "$T2"; eq "G3 a lane's assign does not move the digest" "$(gate --signal "$ID")" "$S0"
assign "$OP" "$T2"; S1=$(gate --signal "$ID")
[ -n "$S1" ] && [ "$S1" != "$S0" ] && ok "G3 a person's assign moves the digest" || bad "G3 [$S0] -> [$S1]"
assign "$OP" "$T3"; S2=$(gate --signal "$ID")
[ -n "$S2" ] && [ "$S2" != "$S1" ] && ok "G3 a second assign by a person moves it again" || bad "G3 [$S1] -> [$S2]"

# ── G4 ─────────────────────────────────────────────────────────────────────
ticket; LANED=$ID
ID=$(api "$LANE" boards/product-board/tickets '{"title":"No comment"}' | jq -r '.id'); gate --seed >/dev/null
sql "UPDATE hosted_board_tickets SET last_activity_at=? WHERE id=?" "$T2" "$LANED"
sql "ALTER TABLE hosted_board_members RENAME TO hosted_board_members_gone"
eq "G4 agents unknown: strict" "$(gate --buildable-strict "$ID")" "BLOCKED unreadable"
eq "G4 agents unknown: not strict" "$(gate --buildable "$ID")" OK
eq "G4 agents unknown: --assigned" "$(gate --assigned "$ID")" OK
eq "G4 agents unknown: --signal" "$(gate --signal "$ID"; echo "rc=$?")" "rc=1"
eq "G4 agents unknown: the self-write check does not absorb" "$(gate)" "$RUN"
sql "ALTER TABLE hosted_board_members_gone RENAME TO hosted_board_members"
eq "G4 the agents are back" "$(gate --buildable-strict "$ID")" "BLOCKED not-assigned-to-builder"

echo "hosted-board-assign.bh-12021: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ] || { echo FAIL; exit 1; }
echo PASS
