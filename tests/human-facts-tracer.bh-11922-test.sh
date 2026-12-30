#!/bin/bash
# tests/human-facts-tracer.bh-11922-test.sh — BH-11934 (BH-11922.0): a closed
# blocker rebuilds its ticket. The REAL bin/human-gate-sweep.sh over the REAL
# jobs worker on a scratch SQLite file (tests/lib/human-gate-harness.sh), a fake
# gh and a stub bin/launch-fastpath.sh. 0 network calls.
#
# Files under test: bin/human-gate-sweep.sh, bin/lib/human-facts.sh,
# bin/lib/human-facts-act.sh, bin/lib/human-facts-end.sh,
# bin/lib/human-gate-defaults.sh, bin/lib/human-gate.sh,
# worker/jobs/schema.d/202612300127-bh-11922-human-facts-knobs.sql
#
#   P1-P14  hf_parse: the four live forms, and the near misses
#   C1-C5   hf_check: yes, no, unknown and the five fields
#   S1-S12  the sweep step end to end
#   A1-A12  hfa_run: the ledger, the transition, the launch, the return codes
#   G1-G5   the hg_ask hook: byte-identical with the no-ops
#   K1      the four seeded knob rows and the fallback on a bad value
# Each group has its own copy of the scratch harness and database, so the
# groups run at the same time and share nothing.
# hub-load: the sweep and hfa_run reach the real jobs worker through bin/jobs-client.sh, and one lifecycle-stuck call adds the phase columns to the scratch database
# Run from anywhere (exit 0 = pass). With group names (parse check sweep cap
# retry act hook) only those groups run: `bash <this file> act hook`.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/human-gate-harness.sh" || exit 1
. "$(dirname "$0")/lib/wait-for.sh" || exit 1
# A runner can hold its own fd 9; the cases ask whether the LANE leaks its lock.
exec 9>&-
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
is()  { [ "$2" = "$3" ] && ok || bad "$1: got [$2], want [$3]"; }
has() { grep -qF -- "$2" "$3" && ok || bad "$1: no [$2] in: $(cat "$3")"; }
done_() { echo "human-facts-tracer: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit $?; }

hgh_setup bin/human-gate-sweep.sh; rc=$?
[ "$rc" = 3 ] && { echo "human-facts-tracer: SKIPPED, no jq or no node:sqlite"; exit 0; }
[ "$rc" = 0 ] || { bad "setup failed"; done_; }
printf '%s\n' 'cromford example-org/cromford - - 3 box 192.0.2.1' \
  'project-1 example-org/project-1 https://x.test /api/board 2 box 192.0.2.2' \
  'demo-linear example-org/demo-linear - - 4 box 192.0.2.3' \
  'demo-app example-org/demo-app - - 5 box 192.0.2.4' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
setrow tracker_adapter.demo-linear linear

# The launcher stub: one line per launch, `<args>|<phase now>|<ledger status
# now>|<fd 9 open or closed>`, then $HG_T/on-launch when a case wrote one.
cat > "$H/bin/launch-fastpath.sh" <<'STUB'
#!/bin/bash
fd=closed; { true >&9; } 2>/dev/null && fd=open
now=$(node -e '
  const { DatabaseSync } = require("node:sqlite");
  const db = new DatabaseSync(process.env.HG_DB);
  const [p, k] = process.argv.slice(1);
  const q = db.prepare("SELECT phase FROM build_queue WHERE project=? AND ticket_key=?").get(p, k);
  const l = db.prepare("SELECT status FROM ledgers WHERE kind=? AND key LIKE ?").get("human_facts", `${p} ${k} %`);
  console.log(`${q ? q.phase : "none"}|${l ? l.status : "none"}`);' "$1" "$2")
printf '%s|%s|%s\n' "$*" "$now" "$fd" >> "$HG_T/launch.log"
[ -f "$HG_T/on-launch" ] && . "$HG_T/on-launch"
exit 0
STUB
chmod +x "$H/bin/launch-fastpath.sh"
# Per-issue GitHub faults in front of the harness's fake gh.
mkdir -p "$T/ghfault"
cat > "$T/ghfault/gh" <<'STUB'
#!/bin/bash
for f in "$HG_T"/ghstatus.*; do
  [ -e "$f" ] || continue
  case "$*" in *"/issues/${f##*.}"*) printf '%s\n' "$*" >> "$HG_T/gh.log"; printf 'HTTP/2.0 %s x\r\n\r\n{}\n' "$(cat "$f")"; exit 1 ;; esac
done
exec "$HG_FAKEBIN/gh" "$@"
STUB
chmod +x "$T/ghfault/gh"
export HG_FAKEBIN="$T/fakebin" PATH="$T/ghfault:$PATH"
# The worker adds the lifecycle columns on its first lifecycle request.
"$H/bin/jobs-client.sh" lifecycle-stuck cromford > "$T/warm.out" 2>&1 || bad "setup: lifecycle-stuck: $(cat "$T/warm.out")"

ROOT_T="$T"
# grp <name> <function> — run it on its own copy of the harness and database.
grp() {
  ( T="$ROOT_T/g.$1"; mkdir -p "$T"
    cp -r "$ROOT_T/h" "$T/h"; cp "$ROOT_T/d1.sqlite" "$ROOT_T/drv.mjs" "$ROOT_T/init.mjs" "$T/"
    H="$T/h"; export HG_T="$T" HG_DB="$T/d1.sqlite" HARNESS="$H" HARNESS_ENV_DIR="$H/env"
    LOG="$H/logs/human-gate-sweep.log"
    : > "$T/launch.log"; : > "$T/gh.log"; : > "$T/gh.bodies"; : > "$T/req.log"; : > "$LOG"
    PASS=0; FAIL=0; "$2"; echo "$PASS $FAIL" > "$T/result" ) > "$ROOT_T/out.$1" 2>&1
}
tick() { : > "$LOG"; : > "$T/gh.log"; : > "$T/req.log"; : > "$T/launch.log"; bash "$H/bin/human-gate-sweep.sh" > "$T/run.out" 2>&1; RRC=$?; }
# ticket <project> <KEY> <question> [phase_at] [phase]
ticket() {
  local q="${3//\'/\'\'}"
  sql "INSERT INTO build_queue (project,ticket_key,status,enqueued_at,updated_at,phase,phase_at,question)
       VALUES ('$1','$2','failed','2026-01-01T00:00:00Z','2026-01-01T00:00:00Z','${5:-plan_blocked}','${4:-2026-01-01T00:00:00Z}','$q')
       ON CONFLICT(project,ticket_key) DO UPDATE SET phase=excluded.phase, phase_at=excluded.phase_at, question=excluded.question RETURNING ticket_key" >/dev/null
}
issue()  { gh_route "/issues/$1" "{\"number\":$1,\"state\":\"$2\"}"; }
phase()  { sql "SELECT phase FROM build_queue WHERE ticket_key='$1'"; }
moves()  { sql "SELECT count(*) FROM ticket_events WHERE ticket_key='$1' AND to_phase='planned'"; }
led()    { sql "SELECT status FROM ledgers WHERE kind='human_facts' AND key LIKE '% $1 %'"; }
detail() { sql "SELECT detail FROM ledgers WHERE kind='human_facts' AND key LIKE '% $1 %'"; }
launches() { grep -c "^[a-z-]* $1|" "$T/launch.log"; }
ghreads() { grep -c "/issues/$1" "$T/gh.log"; }
open_q() { printf 'Blocked-by #%s (hard) is OPEN and not merged' "$1"; }

# ══ P: the parser. Texts marked live are from the lifecycle-stuck rows of 2026-12-28.
g_parse() {
  parse() { ( . "$H/bin/lib/human-facts.sh" && hf_parse "$1" ) 2>&1 | paste -sd, -; }
  p() { is "$1" "$(parse "$2")" "$3"; }
  p "P1 live BH-10198" 'Blocked-by #10157 (hard) is OPEN and not merged — "Blocked-by: #10157 (hard)" / state OPEN' $'blocker\t10157'
  p "P2 live BH-10691" 'hard dependency not merged — the ticket body says "Blocked-by: #10690 (hard)", and #10690 is OPEN. Its PR #10744 is open too' $'blocker\t10690'
  p "P3 live BH-9396" 'depends on open PR #9192 (bin/lib/migration-rowcount.py is new there)' $'blocker\t9192'
  p "P4 live BH-9934" 'already in an open PR — PR #9996 (head ticket/bh-9934-mac, base main)' $'blocker\t9996'
  p "P4 hyphen" 'already in an open PR - PR #9996' $'blocker\t9996'
  p "P4 en dash" 'already in an open PR – PR #9996' $'blocker\t9996'
  p "P5" "$(open_q 700). $(open_q 65)" $'blocker\t65,blocker\t700'
  p "P5 semicolon, repeat" "$(open_q 65) yet; depends on open PR #700; depends on open PR #65" $'blocker\t65,blocker\t700'
  p "P5 boundary right after a match" 'depends on open PR #65; depends on open PR #700. depends on open PR #9' $'blocker\t9,blocker\t65,blocker\t700'
  p "P5 a line break inside a form" $'the plan stopped. depends on\nopen PR #65' $'blocker\t65'
  p "P6 live BH-9162" 'already done on main by ef145e087 (merged as #9135, 2026-11-09)' ''
  p "P7 live BH-9745" 'already covered by open PRs #9746 (the lane) and #9747' ''
  p "P8 live TK-3873" 'ticket closed and split — "Split into 3 tickets: #3884, #3885, #3886"' ''
  p "P9 live BH-9933" 'the newest comment (2026-11-23) says "PR #10002 is open for this ticket"' ''
  p "P10" 'Blocked-by #5 (soft) is OPEN' ''
  p "P11" 'Blocked-by #5 (hard) is CLOSED' ''
  p "P12" 'this no longer depends on open PR #5' ''
  p "P13" 'depends on open PR owner/repo#5' ''
  p "P14" '' ''
  p "P2 a number before the quote" 'hard dependency not merged: see #7, "Blocked-by: #8 (hard)"' ''
  ( unset HARNESS H; . "$DIR/bin/lib/human-facts.sh"; hf_check cromford BH-1 plan "$(open_q 5)" ) > "$T/noroot" 2>&1; is "no root: rc" "$?" 2
  is "no root: output" "$(cat "$T/noroot")" ""
}

# ══ C: the check
g_check() {
  issue 61001 closed; issue 61002 closed; issue 61003 open; echo 502 > "$T/ghstatus.61004"; echo 404 > "$T/ghstatus.61005"
  chk() { ( . "$H/bin/lib/human-facts.sh" && hf_check cromford BH-8001 plan "$1" ) > "$T/c.out" 2>"$T/c.err"; CRC=$?; IFS=$'\t' read -r ans fact ev act end < "$T/c.out"; }
  chk "$(open_q 61002). $(open_q 61001)"
  is "C1 answer" "$ans|$fact|$act" "yes|blocker|rebuild"
  is "C1 one line" "$(grep -c . "$T/c.out")" 1
  is "C1 fields" "$(awk -F'\t' '{print NF}' "$T/c.out")" 5
  is "C1 end condition" "$(jq -r '.fact + " " + .arg' <<<"$end")" "blocker 61001,61002"
  is "C1 evidence names them" "$ev" "#61001 is closed, #61002 is closed"
  chk "$(open_q 61001). $(open_q 61003)"; is "C2" "$ans|$act" "no|none"
  is "C2 no log line" "$(grep -c . "$LOG")" 0
  chk "$(open_q 61001). $(open_q 61004)"; is "C3" "$ans|$act" "unknown|none"
  is "C3 one log line" "$(grep -c 'unknown.*BH-8001.*#61004.*HTTP 502' "$LOG")" 1
  chk "$(open_q 61003). $(open_q 61004)"; is "C4" "$ans|$act" "unknown|none"
  chk "$(open_q 61005)"; is "C5" "$ans|$act" "unknown|none"
  chk "Which fee field does the rep edit?"; is "no fact: rc and output" "$CRC|$(cat "$T/c.out")" "0|"
  ( . "$H/bin/lib/human-facts.sh" && hf_check no-such-project BH-8001 plan "$(open_q 61001)" ) > "$T/c.out"; is "no repo" "$(cut -f1 "$T/c.out")" unknown
}

# ══ S1-S5, S8, S9, S11, S12: the sweep
g_sweep() {
  # S1: a closed blocker, an open ticket, a row from the backlog
  issue 62001 closed; issue 7001 open
  ticket cromford BH-7001 "$(open_q 62001)"
  tick
  is "S1 rc" "$RRC" 0
  is "S1 phase" "$(phase BH-7001)" planned
  is "S1 one transition" "$(moves BH-7001)" 1
  is "S1 the launch: planned, started, lock closed" "$(cat "$T/launch.log")" "cromford BH-7001|planned|started|closed"
  is "S1 ledger" "$(sql "SELECT key, status, detail FROM ledgers WHERE kind='human_facts'")" $'cromford BH-7001 blocker 62001\tdone\tlaunched'
  is "S1 0 questions" "$(sql "SELECT count(*) FROM human_gates")" 0
  is "S1 0 GitHub writes" "$(grep -cE -- '-X (POST|PATCH|PUT|DELETE)' "$T/gh.log")" 0
  has "S1 facts line" "facts: checked 1, yes 1, no 0, unknown 0, rebuilt 1, failed 0, repeat 0, closed-ticket 0, left 0" "$LOG"
  is "S1 the summary line stays last" "$(tail -1 "$LOG" | grep -c 'defaulted 0, posted 0, .*replies: scanned 0, answered 0')" 1
  # S2: a second tick, then the planner blocks again on the same reason
  tick
  is "S2 second tick" "$(moves BH-7001)|$(launches BH-7001)" "1|0"
  has "S2 nothing to check" "facts: checked 0," "$LOG"
  ticket cromford BH-7001 "$(open_q 62001)"; tick
  is "S2 same reason again" "$(phase BH-7001)|$(moves BH-7001)|$(launches BH-7001)|$(led BH-7001)" "plan_blocked|1|0|done"
  has "S2 repeat" "rebuilt 0, failed 0, repeat 1," "$LOG"
  sql "DELETE FROM build_queue RETURNING 1" >/dev/null
  # S3 open, S4 unreadable, S8 no fact, S9 closed ticket, S12 two blockers
  issue 62003 open; echo 502 > "$T/ghstatus.62004"; issue 7009 closed
  ticket cromford BH-7003 "$(open_q 62003)"
  ticket cromford BH-7004 "$(open_q 62004)"
  ticket cromford BH-7008 "Which fee field does the rep edit?"
  ticket cromford BH-7009 "$(open_q 62001)"
  ticket cromford BH-7012 "$(open_q 62001). $(open_q 62003)"
  ticket cromford BH-7013 "$(open_q 62001)"; echo 502 > "$T/ghstatus.7013"
  ticket cromford BH-7014 "$(open_q 62001)" 2026-01-01T00:00:00Z building
  tick
  local k; for k in 7003 7004 7008 7009 7012 7013; do is "S3-S12 BH-$k waits" "$(phase BH-$k)|$(moves BH-$k)|$(led BH-$k)" "plan_blocked|0|"; done
  is "a building row is not touched" "$(phase BH-7014)" building
  is "S3-S12 0 launches" "$(grep -c . "$T/launch.log")" 0
  is "S4 the log" "$(grep -c 'unknown.*BH-7004.*#62004.*HTTP 502' "$LOG")" 1
  is "S9 own ticket unreadable: the log" "$(grep -c 'unknown.*BH-7013.*HTTP 502' "$LOG")" 1
  is "S8 no read of BH-7008" "$(ghreads 7008)" 0
  has "S3-S12 counts" "facts: checked 5, yes 1, no 2, unknown 2, rebuilt 0, failed 0, repeat 0, closed-ticket 1, left 0" "$LOG"
  # S11: the end-condition seam, once per tick; the shipped one is a no-op
  ( . "$H/bin/lib/human-facts-end.sh"; hfe_tick ) > "$T/hfe.out" 2>&1; is "S11 shipped hfe_tick" "$?|$(cat "$T/hfe.out")" "0|"
  printf 'hfe_tick() { echo x >> "%s/hfe.log"; }\n' "$T" > "$H/bin/lib/human-facts-end.sh"
  sql "DELETE FROM build_queue RETURNING 1" >/dev/null
  tick; is "S11 once" "$(grep -c . "$T/hfe.log")" 1
  # S5: the switch
  ticket cromford BH-7001 "$(open_q 62001)"; sql "DELETE FROM ledgers RETURNING 1" >/dev/null
  setrow human_facts.enabled 0; tick
  is "S5 no read, no action" "$(reqs 'GET /api/lifecycle/stuck')|$(grep -c /issues/ "$T/gh.log")|$(launches BH-7001)|$(phase BH-7001)" "0|0|0|plan_blocked"
  is "S5 no facts line, no hfe_tick" "$(grep -c 'facts:' "$LOG")|$(grep -c . "$T/hfe.log")" "0|1"
}

# ══ S6: the cap. S7: a failed transition is retried. S10: other trackers.
g_cap() {
  gh_route "/issues/63" '{"state":"open"}'
  local i; for i in $(seq 100 159); do echo "('cromford','BH-6$i','failed','x','x','plan_blocked','2026-01-02T00:0$((i % 10)):00Z','$(open_q "63$i")')"; done | paste -sd, - > "$T/rows"
  sql "INSERT INTO build_queue (project,ticket_key,status,enqueued_at,updated_at,phase,phase_at,question) VALUES $(cat "$T/rows") RETURNING 1" >/dev/null
  ticket demo-app DA-6999 "$(open_q 63999)" 2026-01-01T00:00:00Z
  ticket cromford BH-6998 "$(open_q 63998)" 2026-01-03T00:00:00Z
  tick
  is "S6 50 blocker reads" "$(ghreads 63)" 50
  has "S6 the counts" "facts: checked 50, yes 0, no 50, unknown 0, rebuilt 0, failed 0, repeat 0, closed-ticket 0, left 12" "$LOG"
  is "S6 the oldest (of the last project) is read, the newest is left" "$(ghreads 63999)|$(ghreads 63998)" "1|0"
}
g_retry() {
  issue 64001 closed; issue 7007 open; issue 7008 open
  ticket cromford BH-7007 "$(open_q 64001)"
  touch "$T/route404.transition"; tick; rm -f "$T/route404.transition"
  is "S7 tick 1" "$(led BH-7007)|$(launches BH-7007)|$(phase BH-7007)" "failed|0|plan_blocked"
  has "S7 tick 1 counts" "rebuilt 0, failed 1," "$LOG"
  tick
  is "S7 tick 2" "$(led BH-7007)|$(launches BH-7007)|$(phase BH-7007)|$(moves BH-7007)" "done|1|planned|1"
  # S10: a product board, a slice key and a Linear project
  sql "DELETE FROM build_queue RETURNING 1" >/dev/null
  ticket project-1 TK-5 "$(open_q 64001)"; ticket cromford BH-9581.1 "$(open_q 64001)"; ticket demo-linear DL-5 "$(open_q 64001)"
  tick
  is "S10 no board read" "$(reqs 'GET /api/lifecycle/stuck\?project=project-1')" 0
  is "S10 nothing read, nothing launched" "$(grep -c /issues/ "$T/gh.log")|$(grep -c . "$T/launch.log")" "0|0"
  is "S10 all wait" "$(sql "SELECT DISTINCT phase FROM build_queue")" plan_blocked
  has "S10 counts" "facts: checked 0," "$LOG"
  # A stuck read that fails is one log line, and the lane goes on
  touch "$T/route404.stuck"; tick; rm -f "$T/route404.stuck"
  is "a failed stuck read: one line per project" "$(grep -c 'facts: .*lifecycle-stuck failed' "$LOG")" 3
  has "a failed stuck read: the default step runs" "defaulted 0, posted 0" "$LOG"
  setrow lifecycle.stuck.limit 1; ticket cromford BH-7008 "wait"; tick
  has "a truncated list is logged" "facts: cromford: the plan_blocked list is truncated" "$LOG"
}

# ══ A: the action
g_act() {
  act() { : > "$T/launch.log"; ( . "$H/bin/lib/human-facts-act.sh" && hfa_run "$@" ) > "$T/a.out" 2>&1; ARC=$?; }
  run1() { act cromford "$1" rebuild blocker 65001 "#65001 is closed"; }
  ticket cromford BH-5001 q; run1 BH-5001
  is "A1, A3" "$ARC|$(cat "$T/launch.log")|$(led BH-5001)|$(detail BH-5001)" "0|cromford BH-5001|planned|started|closed|done|launched"
  is "A1 the event" "$(sql "SELECT actor, reason FROM ticket_events WHERE ticket_key='BH-5001'")" $'lifecycle\t#65001 is closed'
  run1 BH-5001; is "a repeat" "$ARC|$(launches BH-5001)" "3|0"
  ticket cromford BH-5002 q "" planned; run1 BH-5002
  is "A2 already planned" "$ARC|$(led BH-5002)|$(launches BH-5002)" "0|done|1"
  ticket cromford BH-5004 q "" building; run1 BH-5004
  is "A4 another phase" "$ARC|$(led BH-5004)|$(launches BH-5004)|$(phase BH-5004)" "1|failed|0|building"
  run1 BH-5005; is "A5 no row" "$ARC|$(led BH-5005)|$(launches BH-5005)" "1|failed|0"
  ticket cromford BH-5006 q
  echo 'echo "2026-12-28 00:00:00Z [$1] FASTPATH-DECLINED $2 :: hold label" >> "$HARNESS/logs/$1.log"; echo "$2"; exit 1' > "$T/on-launch"; run1 BH-5006
  is "A6 declined" "$ARC|$(phase BH-5006)|$(led BH-5006)|$(detail BH-5006)" "0|planned|done|planned; declined: hold label"
  rm -f "$T/on-launch"
  act cromford BH-5007 close blocker 65001 ev; is "A7 close" "$ARC|$(led BH-5007)" "5|"
  act cromford BH-5007 other blocker 65001 ev; is "A7 any other word" "$ARC|$(led BH-5007)" "5|"
  ticket cromford BH-5008 q
  touch "$T/route404.claim"; run1 BH-5008; rm -f "$T/route404.claim"
  is "A8 no claim route" "$ARC|$(phase BH-5008)|$(led BH-5008)" "4|plan_blocked|"
  touch "$T/outage"; run1 BH-5008; rm -f "$T/outage"; is "A8 outage" "$ARC|$(phase BH-5008)" "4|plan_blocked"
  act cromford BH-5008 rebuild blocker 65001; is "A9 five arguments" "$ARC" 2
  act cromford BH-5008 rebuild blocker 65001 ""; is "A9 no evidence" "$ARC" 2
  act cromford BH-5008.1 rebuild blocker 65001 ev; is "A9 a slice key" "$ARC" 2
  act ../x BH-5008 rebuild blocker 65001 ev; is "A9 a bad project" "$ARC|$(phase BH-5008)" "2|plan_blocked"
  # A10: the last ledger write fails
  : > "$LOG"; echo 'touch "$HG_T/route404.ledger"' > "$T/on-launch"; run1 BH-5008; rm -f "$T/route404.ledger" "$T/on-launch"
  is "A10" "$ARC|$(led BH-5008)|$(phase BH-5008)|$(grep -c 'BH-5008.*ledger' "$LOG")" "1|started|planned|1"
  # A11: a launcher that hangs; A12: a launcher that is not there
  setrow human_facts.launch_timeout_s 1; ticket cromford BH-5011 q; echo 'exec "$WF_HOLD" 20' > "$T/on-launch"; run1 BH-5011; rm -f "$T/on-launch"
  is "A11 timeout" "$ARC|$(led BH-5011)|$(detail BH-5011)" "0|done|planned; fastpath rc 124"
  mv "$H/bin/launch-fastpath.sh" "$T/lf"; ticket cromford BH-5012 q; run1 BH-5012; mv "$T/lf" "$H/bin/launch-fastpath.sh"
  is "A12 no launcher" "$ARC|$(led BH-5012)|$(detail BH-5012)" "0|done|planned; fastpath rc 127"
}

# ══ G: the hg_ask hook. K: the knobs.
g_hook() {
  cat > "$T/jc" <<'STUB'
#!/bin/bash
[ "$1" = human-gate-put ] && { printf '%s' "$2" > "$HG_T/body"; echo '{"gate":{"deadline_at":"2026-12-30T00:00:00Z"}}'; }
exit 0
STUB
  chmod +x "$T/jc"
  # ask <lane> <default> [replacement definitions]
  ask() { rm -f "$T/body"; ( export HG_JOBS_CLIENT="$T/jc"; . "$H/bin/lib/human-gate.sh"; eval "${3:-}"; hg_ask cromford BH-1 "$1" r_old "Q?" "rec" "r1" "r2" -- "$2" ) > "$T/ask.out" 2>&1; }
  want() { printf '{"repo":"cromford","key":"BH-1","lane":"%s","reason":"%s","question":"Q?","recommended":"rec","reasons":["r1","r2"],"default_answer":"%s"}' "$1" "$2" "$3"; }
  is "G1 hg_topic" "$( . "$H/bin/lib/human-gate-defaults.sh"; hg_topic r q)" none
  is "G1 hg_default" "$( . "$H/bin/lib/human-gate-defaults.sh"; hg_default a b c d e f '100% \n old'; echo .)" '100% \n old.'
  local l new='hg_topic() { echo t_new; }; hg_default() { echo "$4 $5 $7 new"; }'
  for l in plan tackler needs-human; do
    ask "$l" "the old"; is "G2 $l" "$(cat "$T/body")" "$(want "$l" r_old "the old")"
    ask "$l" $'the old\n\n'; is "G2 $l, trailing newlines" "$(cat "$T/body")" "$(want "$l" r_old 'the old\n\n')"
    ask "$l" "the old" "$new"; is "G3 $l" "$(cat "$T/body")" "$(want "$l" t_new "t_new Q? the old new")"
    has "G3 $l, the block" "Default: t_new Q? the old new" "$T/ask.out"
    ask "$l" "the old" 'hg_topic() { :; }; hg_default() { :; }'; is "G3 $l, empty answers" "$(cat "$T/body")" "$(want "$l" r_old "the old")"
  done
  ask conductor "the old" "$new"; is "G4" "$(cat "$T/body")" "$(want conductor r_old "the old")"
  mv "$H/bin/lib/human-gate-defaults.sh" "$T/keep"; ask plan "the old"; mv "$T/keep" "$H/bin/lib/human-gate-defaults.sh"
  is "G5" "$(cat "$T/body")" "$(want plan r_old "the old")"
  is "K1 the seeds" "$(sql "SELECT key, value FROM settings WHERE key LIKE 'human_facts.%' ORDER BY key" | tr '\t\n' '= ')" \
    "human_facts.claim_stale_s=1800 human_facts.enabled=1 human_facts.launch_timeout_s=300 human_facts.scan_max=50 "
  knob() { ( . "$H/bin/lib/human-facts.sh"; hf_knob human_facts.scan_max 50 1 200 ); }
  local v
  for v in abc 0 201 1.5 -3 99999999999999999999; do setrow human_facts.scan_max "$v"; is "K1 bad value $v" "$(knob)" 50; done
  setrow human_facts.scan_max 7; is "K1 a good value" "$(knob)" 7
  touch "$T/outage"; is "K1 an outage" "$(knob)" 50
}

GROUPS_="${*:-parse check sweep cap retry act hook}"
for g in $GROUPS_; do grp "$g" "g_$g" & done
wait
for g in $GROUPS_; do
  cat "$ROOT_T/out.$g"
  if read -r p f < "$ROOT_T/g.$g/result" 2>/dev/null; then PASS=$((PASS + p)); FAIL=$((FAIL + f)); else bad "group $g did not finish"; fi
done
done_
