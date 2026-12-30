#!/bin/bash
# tests/client-approval-take.bh-9900-test.sh — BH-9900 (BH-9887 slice C1):
# bin/client-approval-take.sh asks the jobs worker (POST /api/client-approvals)
# whether the client approved ONE withheld head on the product board. The
# worker makes the board call and writes the row; the box asserts nothing.
#
# WHAT IS DRIVEN. The real take script, the real bin/lib/client-approval.sh,
# tracker.sh, board.sh, fleet-conf.sh, internal-token-for.sh and alert-line.sh
# in a scratch tree. The jobs client is a stub (bin/jobs-client.sh in the
# scratch tree): _jobs_req answers from $ROWS/answer-status + answer-body with
# the real client's rc contract (2xx 0, 409 9, 404 2, else 1), setting_get
# reads $ROWS/<key>, job_ledger_put records. The status publish seams are stub
# libs (bin/lib/verdicts.sh: vd_standing; bin/lib/verdict-status.sh:
# vs_publish, la_decide). The hold comment goes to the C0 fake board
# (tests/fixtures/client-approval/fake-board.py on 127.0.0.1).
#   T1-T10 the answer table, the throttle, the lock, bad args
#   P1-P5  the status publish after `approved` (P6 is M3 in the hook suite)
#   HC1-HC5 the hold comment: once, escaped, no jargon, cap, per head
#   X1-X5  exit paths       D1 code fallbacks equal the seed rows
#   B1     every HTTP request is on 127.0.0.1; no secret in any log
#   RT     the C0/C2 readers give the same answers on a marker with take fields
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/client-approval-take.bh-9900-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: expected '$3', got '$2'"; fi; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }
command -v python3 >/dev/null || { echo "python3 missing — skipping"; exit 0; }

H="$T/h"; ROWS="$T/rows"; FB="$T/fb"
TOKEN=fixture-board-token-9900
SECRET=fixture-harness-secret-9900
export FLEET_CONF="$H/fleet.conf"
mkdir -p "$H/bin/lib" "$H/env" "$H/logs" "$H/state" "$H/locks" "$ROWS" "$FB"
cat > "$H/bin/jobs-client.sh" <<'SH'
# stub jobs client (no network). setting_get <key> -> $ROWS/<key>, rc 2 no row.
setting_get() { [ -r "$ROWS/$1" ] || return 2; cat "$ROWS/$1"; }
# _jobs_req <method> <path> [body] — the real client's rc contract.
_jobs_req() {
  local code body
  printf '%s %s %s\n' "$1" "$2" "${3:-}" >> "$ROWS/jobs-calls"
  JOBS_HTTP=""; JOBS_BODY=""
  [ -e "$ROWS/nosecret" ] && return 1
  code=$(cat "$ROWS/answer-status" 2>/dev/null || echo 200)
  body=$(cat "$ROWS/answer-body" 2>/dev/null)
  [ "$code" = 000 ] && return 1
  JOBS_HTTP="$code"; JOBS_BODY="$body"
  case "$code" in
    2*) printf '%s' "$body"; return 0 ;;
    409) printf '%s' "$body"; return 9 ;;
    404) return 2 ;;
    *) return 1 ;;
  esac
}
job_ledger_put() { printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >> "$ROWS/ledger-calls"; [ ! -e "$ROWS/ledger-fail" ]; }
SH
cat > "$H/bin/lib/verdicts.sh" <<'SH'
# stub: vd_standing -> $ROWS/standing ("<WORD>\t<source>"), rc 1 none, rc 2 on standing-fail
vd_standing() {
  printf '%s\n' "$*" >> "$ROWS/vd-calls"
  [ -e "$ROWS/standing-fail" ] && return 2
  [ -r "$ROWS/standing" ] || return 1
  printf '%s\t9\t2026-11-28T00:00:00Z\t-\t-\n' "$(cat "$ROWS/standing")"
}
SH
cat > "$H/bin/lib/verdict-status.sh" <<'SH'
# stub: vs_publish records and answers $ROWS/vs-rc; la_decide answers $ROWS/la-rc.
vs_publish() { printf '%s|%s|%s|%s|%s\n' "$@" >> "$ROWS/vs-calls"; return "$(cat "$ROWS/vs-rc" 2>/dev/null || echo 0)"; }
la_decide() { printf '%s\n' "$*" >> "$ROWS/la-calls"; LA_REASON="stub reason"; return "$(cat "$ROWS/la-rc" 2>/dev/null || echo 0)"; }
la_memo_reset() { :; }
SH
for f in bin/client-approval-take.sh bin/fleet-conf.sh bin/internal-token-for.sh bin/lib/tracker.sh bin/alert-line.sh bin/lib/client-approval.sh; do
  [ -e "$DIR/$f" ] || { echo "NOTE: $f missing (red run)"; continue; }
  scratch_install_closure "$f" "$H" >/dev/null || { echo "FAIL: closure of $f"; exit 1; }
done
[ -r "$H/bin/lib/tracker/board.sh" ] || { echo "FAIL: closure did not install bin/lib/tracker/board.sh"; exit 1; }
export ROWS

export FAKE_BOARD_TOKEN="$TOKEN"
python3 -I "$DIR/tests/fixtures/client-approval/fake-board.py" --dir "$FB" >/dev/null 2>&1 &
FBPID=$!
trap 'kill "$FBPID" 2>/dev/null' EXIT
for _ in $(seq 1 50); do [ -s "$FB/port" ] && break; sleep 0.1; done
[ -s "$FB/port" ] || { echo "FAIL: the fake board did not start"; exit 1; }
PORT=$(cat "$FB/port")
# TEST-CHANGE BH-11972: the board adapter refuses a loopback host, so the fake
# board has a name; the curl front sends it to 127.0.0.1.
. "$(dirname "$0")/lib/board-net.bh-11972.sh" || exit 1
mkdir -p "$T/netbin" && board_front "$T/netbin" || exit 1
export PATH="$T/netbin:$PATH"
BASE="http://board.invalid:$PORT"

cat > "$H/fleet.conf" <<'CONF'
# <project> <repo> <prod> <board-api-prefix> <offset> [box] [ip]
project-3  example-org/project-3  https://om.example  /api/feature-board  6 box-1 192.0.2.1
CONF
printf 'PROJECT_3_OS_API_BASE=%s/\nproject-3_OS_INTERNAL_API_TOKEN=%s\n' "$BASE" "$TOKEN" > "$H/env/project-3.env"
mkdir -p "$FB/script"; printf '201\n{"id":"c1"}' > "$FB/script/comment"

SLUG=example-org/project-3
hx() { printf '%040x' "$1"; }
mk() { printf '%s/state/client-approval/project-3/%s-%s.json' "$H" "$1" "$2"; }
mf() { jq -r "$3" "$(mk "$1" "$2")" 2>/dev/null; }
# mark <pr> [status] [jq-update] — the C0 marker of a request the board took
mark() {
  local f; f=$(mk "$1" "$(hx "$1")"); mkdir -p "${f%/*}"
  jq -nc --argjson pr "$1" --arg h "$(hx "$1")" --arg s "${2:-done}" --argjson c "$(date -u +%s)" \
    '{v:1,project:"project-3",repo:"example-org/project-3",pr:$pr,head:$h,ticket_id:"tk_\($pr)",status:$s,attempts:0,
      last_http:"201",checked_at:$c,request_id:"req_\($pr)",approvers:["Dana"],comment:"posted",comment_attempts:0,hub:"written"}' \
    | jq -c "${3:-.}" > "$f"
}
# age <pr> — the last take was long ago (past poll_s and absent_recheck_s)
age() { local f; f=$(mk "$1" "$(hx "$1")"); jq -c '.take_at = 1' "$f" > "$f.t" && mv "$f.t" "$f"; }
answer() { printf '%s' "$1" > "$ROWS/answer-status"; printf '%s' "${2:-}" > "$ROWS/answer-body"; }
run() { # run <pr> [head] — the real script; prints rc=<n>
  ( cd "$T" && HARNESS="$H" ROWS="$ROWS" HARNESS_SECRET="$SECRET" bash "$H/bin/client-approval-take.sh" project-3 "$SLUG" "$1" "${2:-$(hx "$1")}" >>"$T/run.out" 2>&1 ); echo "rc=$?"
}
ncalls() { local c; c=$(grep -c -- "client-approvals" "$ROWS/jobs-calls" 2>/dev/null); echo "${c:-0}"; }
cnt() { local c; c=$(grep -c -- "$2" "$1" 2>/dev/null); echo "${c:-0}"; }
alerts() { cnt "$H/logs/ALERTS.log" "$1"; }
logc() { cnt "$H/logs/client-approval.log" "$1"; }
ncomments() { # comments the fake board saw for ticket tk_<pr>
  if [ -r "$FB/requests.jsonl" ]; then
    jq -s --arg p "/api/feature-board/tickets/tk_$1/comments" '[.[] | select(.path == $p)] | length' "$FB/requests.jsonl"
  else echo 0; fi
}
lastcomment() { jq -s -r --arg p "/api/feature-board/tickets/tk_$1/comments" '[.[] | select(.path == $p)] | last | .body | tostring' "$FB/requests.jsonl"; }
clear_calls() { rm -f "$ROWS/jobs-calls" "$ROWS/vs-calls" "$ROWS/vd-calls" "$ROWS/la-calls" "$ROWS/ledger-calls"; }
APPROVED='{"result":"approved","verdict":{"id":41,"repo":"example-org/project-3","source":"client-approval","verdict":"MERGE","reviewer":"Dana","report_url":"https://board.example/approvals/1","note":"approved by Dana: https://board.example/approvals/1"}}'

# ── T1 + P1: approved, a lead MERGE stands, la_decide 0 ─────────────────────
mark 1; answer 201 "$APPROVED"; printf 'MERGE\tlead' > "$ROWS/standing"
eq "T1 rc" "$(run 1)" rc=0
eq "T1 one worker request" "$(ncalls)" 1
eq "T1 the request" "$(grep client-approvals "$ROWS/jobs-calls" | cut -d' ' -f1-2)" "POST /api/client-approvals"
eq "T1 the body names only repo, pr and head" "$(grep client-approvals "$ROWS/jobs-calls" | cut -d' ' -f3- | jq -c 'keys')" '["head_sha","pr","repo"]'
eq "T1 the body values" "$(grep client-approvals "$ROWS/jobs-calls" | cut -d' ' -f3- | jq -c '[.repo,.pr,.head_sha]')" "[\"$SLUG\",1,\"$(hx 1)\"]"
eq "T1 take" "$(mf 1 "$(hx 1)" .take)" approved
eq "T1 approver" "$(mf 1 "$(hx 1)" .approver)" Dana
eq "T1 approval_url" "$(mf 1 "$(hx 1)" .approval_url)" https://board.example/approvals/1
eq "T1 verdict_id" "$(mf 1 "$(hx 1)" .verdict_id)" 41
eq "T1 take_last_http" "$(mf 1 "$(hx 1)" .take_last_http)" 201
case "$(mf 1 "$(hx 1)" .take_at)" in ''|null|*[!0-9]*) bad "T1 take_at set" ;; *) ok ;; esac
eq "T1 hub row status approved" "$(cut -f1,2,3 "$ROWS/ledger-calls" 2>/dev/null)" "$(printf 'client-approval\texample-org/project-3#1\tapproved')"
eq "P1 one status publish" "$(cnt "$ROWS/vs-calls" .)" 1
eq "P1 the publish" "$(cat "$ROWS/vs-calls" 2>/dev/null)" "$SLUG|$(hx 1)|success|MERGE, client approval by Dana (verdict #41)|https://github.com/$SLUG/pull/1"
eq "P1 la_decide asked as the conductor" "$(cat "$ROWS/la-calls" 2>/dev/null)" "$SLUG 1 $(hx 1) conductor"
eq "P1 published" "$(mf 1 "$(hx 1)" .published)" 1
eq "T1 approved log" "$(logc "approved $SLUG#1@$(hx 1 | cut -c1-8) by Dana")" 1
eq "P1 published log" "$(logc "$SLUG#1@$(hx 1 | cut -c1-8) lead-verdict success published")" 1
# RT: the C0 and C2 readers on the marker with take fields.
RT=$( HARNESS="$H"; . "$H/bin/lib/client-approval.sh"; ca_mark_settled "$(mk 1 "$(hx 1)")" && echo settled; ca_close_candidates project-3 )
eq "RT ca_mark_settled and ca_close_candidates unchanged" "$(printf '%s' "$RT" | tr '\n' ' ')" "settled 1"
# A second run after published=1 asks nothing.
clear_calls
eq "T1b rc" "$(run 1)" rc=0
eq "T1b no request after published=1" "$(ncalls)" 0
eq "T1b no second publish" "$(cnt "$ROWS/vs-calls" .)" 0

# ── T2: pending ─────────────────────────────────────────────────────────────
clear_calls; mark 2; answer 200 '{"result":"pending"}'
eq "T2 rc" "$(run 2)" rc=0
eq "T2 take" "$(mf 2 "$(hx 2)" .take)" pending
case "$(mf 2 "$(hx 2)" .take_at)" in ''|null|*[!0-9]*) bad "T2 take_at set" ;; *) ok ;; esac
eq "T2 no publish" "$(cnt "$ROWS/vs-calls" .)" 0
eq "T2 no approver" "$(mf 2 "$(hx 2)" '.approver // "none"')" none
eq "T2 a run inside poll_s asks nothing" "$(run 2; ncalls)" "$(printf 'rc=0\n1')"
age 2; eq "T2 a run past poll_s asks again" "$(run 2; ncalls)" "$(printf 'rc=0\n2')"

# ── T3: mismatch ────────────────────────────────────────────────────────────
clear_calls; mark 3; answer 409 '{"result":"mismatch"}'
eq "T3 rc" "$(run 3)" rc=0
eq "T3 take" "$(mf 3 "$(hx 3)" .take)" mismatch
eq "T3 a run inside poll_s asks nothing" "$(run 3; ncalls)" "$(printf 'rc=0\n1')"
age 3; run 3 >/dev/null
eq "T3 asked again past poll_s" "$(ncalls)" 2
eq "T3 one log line per head" "$(logc "$SLUG#3@$(hx 3 | cut -c1-8) the board answer does not match")" 1

# ── T4: off and not-client-mode are terminal ────────────────────────────────
for w in off not-client-mode; do
  clear_calls; mark 4; answer 409 "{\"result\":\"$w\"}"
  eq "T4($w) rc" "$(run 4)" rc=0
  eq "T4($w) take" "$(mf 4 "$(hx 4)" .take)" off
  age 4; run 4 >/dev/null
  eq "T4($w) a later run makes no request" "$(ncalls)" 1
done

# ── T5: not-configured: ONE ALERTS line across 3 runs ───────────────────────
clear_calls; mark 5; answer 503 '{"result":"not-configured"}'
for _ in 1 2 3; do run 5 >/dev/null; age 5; done
eq "T5 take" "$(mf 5 "$(hx 5)" .take)" not-configured
eq "T5 three requests" "$(ncalls)" 3
eq "T5 ONE ALERTS line" "$(alerts 'set the jobs worker secret CLIENT_APPROVAL_BOARDS')" 1
eq "T5 attempts are not spent" "$(mf 5 "$(hx 5)" '.take_attempts // 0')" 0

# ── T6: 404 (route not deployed) ────────────────────────────────────────────
clear_calls; mark 6; answer 404 ''
eq "T6 rc" "$(run 6)" rc=0
eq "T6 take" "$(mf 6 "$(hx 6)" .take)" absent-route
f6=$(mk 6 "$(hx 6)"); jq -c --argjson t "$(( $(date -u +%s) - 600 ))" '.take_at = $t' "$f6" > "$f6.t" && mv "$f6.t" "$f6"
run 6 >/dev/null
eq "T6 600 s later (past poll_s, inside absent_recheck_s) no request" "$(ncalls)" 1
age 6; run 6 >/dev/null
eq "T6 past absent_recheck_s asked again" "$(ncalls)" 2
eq "T6 one log line per head" "$(logc "$SLUG#6@$(hx 6 | cut -c1-8) the jobs worker has no /api/client-approvals route")" 1

# ── T7: 502 x5: cap-spent + ONE ALERTS line; 6th run no request ─────────────
clear_calls; mark 7; answer 502 '{"result":"board-error","board_status":500}'
for _ in 1 2 3 4 5; do run 7 >/dev/null; age 7; done
eq "T7 take" "$(mf 7 "$(hx 7)" .take)" cap-spent
eq "T7 attempts" "$(mf 7 "$(hx 7)" .take_attempts)" 5
eq "T7 five requests" "$(ncalls)" 5
run 7 >/dev/null
eq "T7 a 6th run makes no request" "$(ncalls)" 5
eq "T7 ONE ALERTS line" "$(alerts "client-approval: the jobs worker could not read the project-3 board approval for PR https://github.com/$SLUG/pull/7")" 1
mark 8; answer 502 '{"result":"board-error"}'; clear_calls; run 8 >/dev/null
eq "T7b one 502 is a failed attempt, not cap-spent" "$(mf 8 "$(hx 8)" .take):$(mf 8 "$(hx 8)" .take_attempts)" failed:1

# ── T8: the lock is held ────────────────────────────────────────────────────
clear_calls; mark 9; answer 200 '{"result":"pending"}'
exec 8>"$H/locks/client-approval-project-3-9.lock"; flock -n 8
eq "T8 rc" "$(run 9)" rc=0
eq "T8 no request while the lock is held" "$(ncalls)" 0
exec 8>&-

# ── T9: the request is not settled ──────────────────────────────────────────
for s in failed new cap-spent no-ticket absent-route; do
  clear_calls; mark 10 "$s"
  eq "T9($s) rc" "$(run 10)" rc=0
  eq "T9($s) no request" "$(ncalls)" 0
done
eq "T9 sent is asked" "$(clear_calls; mark 10 sent; run 10; ncalls)" "$(printf 'rc=0\n1')"

# ── T10: bad arguments ──────────────────────────────────────────────────────
clear_calls
before=$(find "$H/state" -type f | wc -l)
for a in "project-3 $SLUG x $(hx 11)" "project-3 $SLUG 11 nothex" "project-3 bad 11 $(hx 11)" "bad/x $SLUG 11 $(hx 11)" "project-3 example-org/other 11 $(hx 11)" "project-3 $SLUG 11"; do
  # shellcheck disable=SC2086
  rc=$( ( HARNESS="$H" ROWS="$ROWS" bash "$H/bin/client-approval-take.sh" $a >/dev/null 2>&1 ); echo $? )
  eq "T10 bad args ($a) exit 2" "$rc" 2
done
eq "T10 nothing written" "$(find "$H/state" -type f | wc -l)" "$before"
eq "T10 no request" "$(ncalls)" 0

# ── P2: a standing BLOCK ────────────────────────────────────────────────────
clear_calls; mark 21; answer 201 "$APPROVED"; printf 'BLOCK\tlead' > "$ROWS/standing"
run 21 >/dev/null
eq "P2 no publish under a standing BLOCK" "$(cnt "$ROWS/vs-calls" .)" 0
eq "P2 published 0" "$(mf 21 "$(hx 21)" .published)" 0
eq "P2 take still approved" "$(mf 21 "$(hx 21)" .take)" approved
# ── P3: nothing stands ──────────────────────────────────────────────────────
clear_calls; mark 22; rm -f "$ROWS/standing"
run 22 >/dev/null
eq "P3 no publish with nothing standing" "$(cnt "$ROWS/vs-calls" .)" 0
eq "P3 published no-standing" "$(mf 22 "$(hx 22)" .published)" no-standing
# P3b: the lead MERGE lands later; the next take publishes with no new worker request.
clear_calls; printf 'MERGE-WITH-NOTES\tlead' > "$ROWS/standing"; age 22
run 22 >/dev/null
eq "P3b the retry asks the worker nothing" "$(ncalls)" 0
eq "P3b publishes once the lead MERGE stands" "$(cnt "$ROWS/vs-calls" .)" 1
eq "P3b published" "$(mf 22 "$(hx 22)" .published)" 1
# ── P4: la_decide not 0 (head moved) ────────────────────────────────────────
clear_calls; mark 23; printf 'MERGE\tlead' > "$ROWS/standing"; echo 2 > "$ROWS/la-rc"
run 23 >/dev/null
eq "P4 no publish when la_decide is 2" "$(cnt "$ROWS/vs-calls" .)" 0
eq "P4 published 0" "$(mf 23 "$(hx 23)" .published)" 0
echo 1 > "$ROWS/la-rc"; clear_calls; mark 24; run 24 >/dev/null
eq "P4b no publish when la_decide is 1" "$(cnt "$ROWS/vs-calls" .)" 0
rm -f "$ROWS/la-rc"
# ── P5: vs_publish fails: published 0 + ONE ALERTS line ─────────────────────
clear_calls; mark 25; echo 1 > "$ROWS/vs-rc"
run 25 >/dev/null; age 25; run 25 >/dev/null
eq "P5 published 0" "$(mf 25 "$(hx 25)" .published)" 0
eq "P5 two tries" "$(cnt "$ROWS/vs-calls" .)" 2
eq "P5 ONE ALERTS line" "$(alerts "client-approval: the client approved PR https://github.com/$SLUG/pull/25")" 1
rm -f "$ROWS/vs-rc"

# ── HC1: hold ───────────────────────────────────────────────────────────────
HOLD='{"result":"hold","approver":"Dana <Lead>","reason":"<b>x</b> the copy on the members page is wrong"}'
clear_calls; mark 31; answer 200 "$HOLD"
eq "HC1 rc" "$(run 31)" rc=0
eq "HC1 take" "$(mf 31 "$(hx 31)" .take)" hold
eq "HC1 hold_reason" "$(mf 31 "$(hx 31)" .hold_reason)" "<b>x</b> the copy on the members page is wrong"
eq "HC1 hold_comment" "$(mf 31 "$(hx 31)" .hold_comment)" posted
eq "HC1 ONE comment" "$(ncomments 31)" 1
eq "HC1 no publish" "$(cnt "$ROWS/vs-calls" .)" 0
C=$(lastcomment 31)
case "$C" in *"Dana &lt;Lead&gt;"*) ok ;; *) bad "HC1 the comment names the approver, escaped: $C" ;; esac
case "$C" in *"&lt;b&gt;x&lt;/b&gt; the copy on the members page is wrong"*) ok ;; *) bad "HC1 the reason arrives escaped: $C" ;; esac
case "$C" in *"<b>x"*) bad "HC1 raw HTML from the reason reached the comment" ;; *) ok ;; esac
case "$C" in *"https://github.com/$SLUG/pull/31"*) ok ;; *) bad "HC1 the comment links the PR: $C" ;; esac
grep -qiE 'moves forward on its own|verdict|conductor|lead_authority|la_decide|withheld|harness' <<<"$C" && bad "HC1 internal words in the client comment: $C" || ok
grep -q '—' <<<"$C" && bad "HC1 no em dash in the client comment" || ok
eq "HC1 hold log" "$(logc "hold $SLUG#31@$(hx 31 | cut -c1-8) by Dana <Lead>")" 1
# HC2: a second run: no request, no second comment.
clear_calls; age 31; run 31 >/dev/null
eq "HC2 no request after a hold" "$(ncalls)" 0
eq "HC2 no second comment" "$(ncomments 31)" 1
# HC3: no reason: a generic sentence.
clear_calls; mark 32; answer 200 '{"result":"hold","approver":"Dana"}'
run 32 >/dev/null
C=$(lastcomment 32)
case "$C" in *"No reason was given"*) ok ;; *) bad "HC3 no reason: the generic sentence: $C" ;; esac
eq "HC3 hold_reason empty" "$(mf 32 "$(hx 32)" '.hold_reason // ""')" ""
# HC3b: the reason is cut to the hold_reason_max_chars row.
clear_calls; mark 33; printf '10' > "$ROWS/client_approval_board.hold_reason_max_chars"
answer 200 '{"result":"hold","approver":"Dana","reason":"0123456789ABCDEF"}'
run 33 >/dev/null
eq "HC3b the reason is cut to the row" "$(mf 33 "$(hx 33)" .hold_reason)" 0123456789
rm -f "$ROWS/client_approval_board.hold_reason_max_chars"
# HC4: the comment fails x5 -> cap-spent + ONE ALERTS line; the board is asked once.
clear_calls; mark 34; answer 200 '{"result":"hold","approver":"Dana","reason":"no"}'
printf '500\n{"error":"down"}' > "$FB/script/comment"
for _ in 1 2 3 4 5 6; do run 34 >/dev/null; age 34; done
eq "HC4 hold_comment" "$(mf 34 "$(hx 34)" .hold_comment)" cap-spent
eq "HC4 attempts" "$(mf 34 "$(hx 34)" .hold_comment_attempts)" 5
eq "HC4 five comment tries" "$(ncomments 34)" 5
eq "HC4 one worker request (a crash retries the comment only)" "$(ncalls)" 1
eq "HC4 ONE ALERTS line" "$(alerts "client-approval: the project-3 client put PR https://github.com/$SLUG/pull/34")" 1
printf '201\n{"id":"c1"}' > "$FB/script/comment"
# HC5: a NEW head of the same PR after a hold asks again.
clear_calls; NEWH=$(printf 'f%039x' 31)
fn=$(mk 31 "$NEWH"); jq -c --arg h "$NEWH" '.head = $h | del(.take, .take_at, .hold_reason, .hold_comment, .approver)' "$(mk 31 "$(hx 31)")" > "$fn"
answer 200 '{"result":"pending"}'
run 31 "$NEWH" >/dev/null
eq "HC5 the new head is asked" "$(ncalls)" 1
eq "HC5 the new head's take" "$(mf 31 "$NEWH" .take)" pending
eq "HC5 the old head stays hold" "$(mf 31 "$(hx 31)" .take)" hold

# ── X1-X5: exit paths ───────────────────────────────────────────────────────
clear_calls; answer 200 '{"result":"pending"}'
eq "X1 no marker: rc 0" "$(run 41)" rc=0
eq "X1 no marker: no request" "$(ncalls)" 0
[ -e "$(mk 41 "$(hx 41)")" ] && bad "X1 no marker is written" || ok
mark 42; mv "$H/locks" "$H/locks.d"; : > "$H/locks"
eq "X2 the lock cannot be opened: rc 0" "$(run 42)" rc=0
eq "X2 no request" "$(ncalls)" 0
eq "X2 logged" "$(logc "$SLUG#42@$(hx 42 | cut -c1-8) lock file not writable")" 1
rm -f "$H/locks"; mv "$H/locks.d" "$H/locks"
clear_calls; mark 43; touch "$ROWS/nosecret"
eq "X3 no jobs secret: rc 0" "$(run 43)" rc=0
eq "X3 take failed" "$(mf 43 "$(hx 43)" .take):$(mf 43 "$(hx 43)" .take_attempts)" failed:1
rm -f "$ROWS/nosecret"
clear_calls; mark 44 done '.v = 2'
eq "X4 a v2 marker: rc 0" "$(run 44)" rc=0
eq "X4 no request" "$(ncalls)" 0
mark 45; old="${H}/state/client-approval/project-3/99-$(hx 99).json"; cp "$(mk 45 "$(hx 45)")" "$old"; touch -d '91 days ago' "$old"
run 45 >/dev/null
[ ! -e "$old" ] && ok || bad "X5 ca_prune runs at the end (a 91-day marker is deleted)"

# ── D1: code fallbacks equal the seed rows ──────────────────────────────────
SEED=$(ls "$DIR"/worker/jobs/schema.d/*-bh-9900-client-approval-take-seed.sql 2>/dev/null | head -1)
[ -n "$SEED" ] && ok || bad "D1: the seed fragment exists"
seedv() { grep -o "('client_approval_board\.$1','[0-9]*'" "${SEED:-/dev/null}" | sed -E "s/.*','([0-9]+)'/\1/"; }
codev() { grep -oE "^$1=[0-9]+" "$DIR/bin/lib/client-approval.sh" | cut -d= -f2; }
eq "D1 poll_s" "$(codev CA_POLL_S_DEFAULT)" "$(seedv poll_s)"
eq "D1 hold_reason_max_chars" "$(codev CA_HOLD_REASON_MAX_DEFAULT)" "$(seedv hold_reason_max_chars)"
js=$(grep -oE 'CONFIRM_TIMEOUT_MS_DEFAULT = [0-9]+' "$DIR/worker/jobs/src/lib/client-approval-board.js" 2>/dev/null | grep -oE '[0-9]+$')
eq "D1 confirm_timeout_ms" "$js" "$(seedv confirm_timeout_ms)"
[ -n "$(seedv poll_s)" ] && ok || bad "D1 poll_s is seeded"

# ── B1: no network but 127.0.0.1; no secret in any log ──────────────────────
n=$(jq -s '[.[] | select(.path | startswith("/api/feature-board/"))] | length' "$FB/requests.jsonl" 2>/dev/null)
all=$(jq -s 'length' "$FB/requests.jsonl" 2>/dev/null)
eq "B1 every board request the fake board saw is a board route" "$n" "$all"
grep -rl -- "$TOKEN" "$H/logs" "$H/state" "$T/run.out" 2>/dev/null && bad "B1 the board token is in a log or marker" || ok
grep -rl -- "$SECRET" "$H/logs" "$H/state" "$T/run.out" 2>/dev/null && bad "B1 HARNESS_SECRET is in a log or marker" || ok
grep -E 'https?://' "$H/bin/client-approval-take.sh" | grep -vE '^\s*#' | grep -vE 'https://github.com/' && bad "B1 the take script names no URL but the PR link" || ok

echo "client-approval-take.bh-9900-test: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
