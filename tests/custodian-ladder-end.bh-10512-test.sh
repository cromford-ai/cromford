#!/bin/bash
# tests/custodian-ladder-end.bh-10512-test.sh — BH-10512 (rest of BH-9554,
# items 12, 18, 19): the custodian's last rung, return_todo. It drives the REAL
# lane bin/custodian.sh tick against the REAL jobs worker routes
# (worker/jobs/src/routes/custody.js, the settings and ledger routes) on
# node:sqlite with the composed schema (worker/jobs/schema.d/*-bh-10512-custodian.sql
# included), through tests/lib/custody.bh-9554.mjs, and the REAL
# bin/lib/jobs/custody.sh and bin/lib/comment-mark.sh. The tracker contract
# bin/lib/tracker.sh is the vendor seam: the scratch copy is a stub that
# records every call, so 0 GitHub or board calls. The lane row is
# catalog/lanes.d/custodian.json and the cron line cron/lanes/787-custodian.cron.
# Every ticket key is unique to this run.
#
#   E1  GitHub issue, due return_todo: one comment, then label_remove ai-build;
#       row settled closed; actions claim, return_todo, settle; a second tick
#       does nothing
#   E2  board ticket: comment, then transition todo; row settled
#   E3  next action reoffer: no tracker call, not_dispatched=1
#   E4  return_todo not due yet: nothing
#   E5  issue closed: no write, settled with "closed on the tracker"
#   E6  issue with only ai-build-later: no write, settled "no ai-build label"
#   E7  comment rc 1: no label_remove, row open, one alert, failed action row,
#       retry deadline ~60 min; after the fix the next tick returns it once
#   E8  label_remove rc 1 after the comment: retry posts no second comment
#   E9  kill flag 0: no tracker call, skipped action row, one alert; a second
#       tick does nothing. E9b kill flag x: acts as 1
#   E10 max_per_tick 1 with 2 due rows: 1 returned, 1 untouched, one cap alert
#   E11 the worker does not answer: exit 1, one settings alert, 0 tracker calls
#   E12 two ticks at once on one row (two harness roots, so the CAS decides):
#       exactly 1 comment and 1 label_remove
#   E13 jira project: no write, alert names unsupported-tracker:jira, row open
#   E14 flags/lane-off-custodian: exit 0, no due read
#   E15 cron fragment and lane row agree
#   E16 retry_min 5: a failed step sets deadline ~ now + 5 min
#   E17 a return_todo row due only because a lane lease ended (deadline ahead)
#       waits; once the deadline passes it is returned
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/custodian-ladder-end.bh-10512-test.sh
set -uo pipefail
# shellcheck source=tests/lib/scratch.sh
. "$(dirname "$0")/lib/scratch.sh" || exit 1
# shellcheck source=tests/lib/custody-fixture.bh-9554.sh
. "$(dirname "$0")/lib/custody-fixture.bh-9554.sh" || exit 1
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); echo "  ok   $1"; }
bad() { FAIL=$((FAIL+1)); echo "  FAIL $1"; }
REPO="$CF_REPO"

# E15 reads only the repo, so it runs even where node:sqlite is missing.
echo "E15: the cron fragment and the lane row agree"
CR="$REPO/cron/lanes/787-custodian.cron"
[ "$(grep -cE '^\*/5 \* \* \* \* /root/harness/bin/hub-lease\.sh check && /root/harness/bin/custodian\.sh tick ' "$CR" 2>/dev/null)" = 1 ] \
  && ok "E15 one */5 line runs custodian.sh tick behind hub-lease.sh check" || bad "E15 cron: $(cat "$CR" 2>&1)"
LJ="$REPO/catalog/lanes.d/custodian.json"
[ "$(jq -c '[.script, .scope, .cadence, .switch.name]' "$LJ" 2>/dev/null)" = '["bin/custodian.sh","hub","*/5 * * * *","lane-off-custodian"]' ] \
  && ok "E15 lane row: script, scope hub, cadence, switch" || bad "E15 lane row: $(cat "$LJ" 2>&1)"

custody_fixture_start
( cd "$REPO" && scratch_install_closure bin/custodian.sh "$H" ) >/dev/null 2>&1 || { echo "setup: could not install bin/custodian.sh"; exit 1; }
[ -x "$H/bin/custodian.sh" ] || { echo "setup: no bin/custodian.sh in the closure"; exit 1; }
export LANE_GATE_DISABLE=1 TMPDIR="$T"
FX="$T/fx"; mkdir -p "$FX" "$H/flags"
export CUST_FX="$FX"

# The tracker seam: every write appends one line to $FX/trk, every read one
# line to $FX/reads. rc of a verb from $FX/<verb>.rc (default 0).
cat > "$H/bin/lib/tracker.sh" <<'STUB'
# shellcheck shell=bash
# test stub of the tracker contract (tests/custodian-ladder-end.bh-10512-test.sh)
_st_rc() { cat "$CUST_FX/$1.rc" 2>/dev/null || echo 0; }
tracker_kind() { cat "$CUST_FX/kind-$1" 2>/dev/null || echo github-issues; }
tracker_context() {
  echo "context $1 ${2:-}" >> "$CUST_FX/reads"
  [ "$(_st_rc context)" = 0 ] || { TRK_CTX_MISSING=token; return 1; }
  TRK_ADAPTER=$(tracker_kind "$1"); return 0
}
trk_gh_issue_number() {
  [ "$(tracker_kind "$1")" = github-issues ] || return 3
  cat "$CUST_FX/num-$2" 2>/dev/null || return 1
}
tracker_read() {
  echo "read $1" >> "$CUST_FX/reads"
  cat "$CUST_FX/read-$1.json" 2>/dev/null || return 1
}
tracker_list() {
  echo "list $*" >> "$CUST_FX/reads"
  jq -c '[.[] | select(.state != "closed")]' "$CUST_FX/list.json" 2>/dev/null || return 1
}
tracker_comment() {
  local rc; rc=$(_st_rc comment)
  echo "comment $1" >> "$CUST_FX/trk"
  { echo "=== $1"; cat "$2"; } >> "$CUST_FX/bodies"
  return "$rc"
}
tracker_label_remove() { echo "label_remove $1 $2" >> "$CUST_FX/trk"; return "$(_st_rc label_remove)"; }
tracker_transition() { echo "transition $1 $2" >> "$CUST_FX/trk"; return "$(_st_rc transition)"; }
STUB
cat > "$H/bin/alert-line.sh" <<'STUB'
#!/bin/bash
# test stub: records each alert as one line
echo "$*" >> "$CUST_FX/alerts"
exit 0
STUB
chmod +x "$H/bin/alert-line.sh"
: > "$FX/trk"; : > "$FX/reads"; : > "$FX/alerts"; : > "$FX/bodies"

row() { hook GET "/__row?project=$1&ticket=$2"; }
acts() { hook GET "/__actions?project=$1&ticket=$2"; }
setk() { hook PUT /__setting "$(jq -nc --arg k "$1" --arg v "$2" '{key:$k,value:$v}')" >/dev/null; }
due_row() { # due_row <project> <key> <state> <next_action>: claimed, then aged into the past
  jc custody claim "$1" "$2" pool "$3" "$4"
  [ "$RC" = 0 ] || { echo "setup: claim $1 $2 rc=$RC $(cat "$T/err")"; return 1; }
  hook POST /__age "$(jq -nc --arg p "$1" --arg k "$2" '{project:$p,ticket:$k,set:{deadline_at:-120,lease_expires_at:-120}}')" > /dev/null
}
gh_issue() { # gh_issue <key> <n> <state> <labels-json>
  echo "$2" > "$FX/num-$1"
  jq -nc --arg n "$2" --arg k "$1" --arg s "$3" --argjson l "$4" '{id:$n,key:$k,state:$s,status:$s,labels:$l}' > "$FX/read-$2.json"
}
tick() { bash "$H/bin/custodian.sh" tick > "$T/tick.out" 2>&1; TRC=$?; }
lastsum() { grep 'CUSTODIAN tick' "$H/logs/custodian.log" | tail -1; }
secs() { jq -rn --arg a "$1" --arg b "$2" '(($b|fromdate) - ($a|fromdate))' 2>/dev/null; }
settle() { jc custody settle "$1" "$2" tester closed; }
cnt() { grep -c -- "$1" "$2" 2>/dev/null; }

# ============================================================================
echo "E1: GitHub issue, due return_todo"
P=p-gh; K=$(uniq_key 1)
gh_issue "$K" 41 open '["ai-build","bug"]'
due_row "$P" "$K" building return_todo
tick
[ "$TRC" = 0 ] && ok "E1 tick exit 0" || bad "E1 tick rc=$TRC $(cat "$T/tick.out")"
[ "$(cat "$FX/trk")" = "$(printf 'comment 41\nlabel_remove 41 ai-build')" ] \
  && ok "E1 one comment, then one label_remove ai-build, in that order" || bad "E1 trk: $(cat "$FX/trk")"
B=$(cat "$FX/bodies")
grep -q 'back to todo' <<<"$B" && grep -q 'The build step' <<<"$B" && grep -qE '[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8} UTC' <<<"$B" \
  && ok "E1 the comment says back to todo, the build step and the deadline" || bad "E1 body: $B"
R=$(row "$P" "$K")
[ "$(jq -c '[(.settled_at != null), .state]' <<<"$R")" = '[true,"closed"]' ] && ok "E1 row settled closed" || bad "E1 row $R"
A=$(acts "$P" "$K")
[ "$(jq -c '[.[].action]' <<<"$A")" = '["claim","return_todo","settle"]' ] && ok "E1 actions claim, return_todo, settle" || bad "E1 actions $(jq -c '[.[]|[.action,.result]]' <<<"$A")"
[ "$(jq -r '.[1].result' <<<"$A")" = started ] && ok "E1 the return_todo action row is started" || bad "E1 act result $(jq -c '.[1]' <<<"$A")"
grep -q 'returned to todo' <<<"$(jq -r '.[2].why' <<<"$A")" && ok "E1 the settle evidence says returned to todo" || bad "E1 settle $(jq -c '.[2]' <<<"$A")"
grep -q 'due=1 returned=1 closed_on_tracker=0 failed=0' <<<"$(lastsum)" && ok "E1 summary returned=1" || bad "E1 summary $(lastsum)"
[ ! -e "$H/state/custodian/marks/$P-$K" ] && ok "E1 the comment mark is cleared after the settle" || bad "E1 mark left"
NA=$(jq length <<<"$A")
tick
[ "$(wc -l < "$FX/trk")" = 2 ] && [ "$(jq length <<<"$(acts "$P" "$K")")" = "$NA" ] \
  && ok "E1 a second tick: 0 tracker calls, 0 new action rows" || bad "E1 second tick trk=$(cat "$FX/trk") acts=$(acts "$P" "$K")"
[ "$(cnt "$P $K\|$P-$K" "$FX/alerts")" = 0 ] && ok "E1 no alert" || bad "E1 alerts $(cat "$FX/alerts")"

# ============================================================================
echo "E2: board ticket"
P=p-board; K=$(uniq_key 2)
echo board > "$FX/kind-$P"
jq -nc --arg k "$K" '[{id:"c0ffee",key:$k,status:"in_progress",state:"open"},{id:"d00d",key:($k+"9"),status:"todo",state:"open"}]' > "$FX/list.json"
due_row "$P" "$K" pr_open return_todo
: > "$FX/trk"; : > "$FX/bodies"
tick
[ "$(cat "$FX/trk")" = "$(printf 'comment c0ffee\ntransition c0ffee todo')" ] && ok "E2 comment, then transition todo" || bad "E2 trk: $(cat "$FX/trk")"
grep -q 'pull request review' "$FX/bodies" && grep -q 'move it to the build column' "$FX/bodies" && ok "E2 board wording" || bad "E2 body $(cat "$FX/bodies")"
[ "$(jq -r '.state' <<<"$(row "$P" "$K")")" = closed ] && ok "E2 row settled closed" || bad "E2 row $(row "$P" "$K")"

# ============================================================================
echo "E3: next action reoffer is not dispatched"
P=p-gh; K=$(uniq_key 3)
gh_issue "$K" 43 open '["ai-build"]'
due_row "$P" "$K" building reoffer
: > "$FX/trk"; : > "$FX/reads"; NA=$(jq length <<<"$(acts "$P" "$K")")
tick
[ ! -s "$FX/trk" ] && [ ! -s "$FX/reads" ] && ok "E3 0 tracker calls" || bad "E3 trk=$(cat "$FX/trk") reads=$(cat "$FX/reads")"
[ "$(jq length <<<"$(acts "$P" "$K")")" = "$NA" ] && ok "E3 no new action row" || bad "E3 actions $(acts "$P" "$K")"
grep -q 'not_dispatched=1' <<<"$(lastsum)" && ok "E3 summary not_dispatched=1" || bad "E3 summary $(lastsum)"
settle "$P" "$K"

# ============================================================================
echo "E4: return_todo not due yet"
P=p-gh; K=$(uniq_key 4)
gh_issue "$K" 44 open '["ai-build"]'
jc custody claim "$P" "$K" pool building return_todo
hook POST /__age "$(jq -nc --arg p "$P" --arg k "$K" '{project:$p,ticket:$k,set:{deadline_at:600,lease_expires_at:600}}')" > /dev/null
: > "$FX/trk"; : > "$FX/reads"
tick
[ ! -s "$FX/trk" ] && [ ! -s "$FX/reads" ] && [ "$(jq -r .settled_at <<<"$(row "$P" "$K")")" = null ] \
  && ok "E4 nothing done, row open" || bad "E4 trk=$(cat "$FX/trk") row $(row "$P" "$K")"
grep -q 'due=0 ' <<<"$(lastsum)" && ok "E4 summary due=0" || bad "E4 summary $(lastsum)"
settle "$P" "$K"

# ============================================================================
echo "E5: issue closed on the tracker"
P=p-gh; K=$(uniq_key 5)
gh_issue "$K" 45 closed '["ai-build"]'
due_row "$P" "$K" building return_todo
: > "$FX/trk"
tick
[ ! -s "$FX/trk" ] && ok "E5 no comment, no label call" || bad "E5 trk $(cat "$FX/trk")"
R=$(row "$P" "$K")
[ "$(jq -r .state <<<"$R")" = closed ] && grep -q 'closed on the tracker' <<<"$(jq -r .last_evidence <<<"$R")" \
  && ok "E5 settled closed with 'closed on the tracker'" || bad "E5 row $R"
grep -q 'closed_on_tracker=1' <<<"$(lastsum)" && ok "E5 summary closed_on_tracker=1" || bad "E5 summary $(lastsum)"

# ============================================================================
echo "E6: open issue with only ai-build-later"
P=p-gh; K=$(uniq_key 6)
gh_issue "$K" 46 open '["ai-build-later"]'
due_row "$P" "$K" building return_todo
: > "$FX/trk"
tick
[ ! -s "$FX/trk" ] && ok "E6 no comment, no label call" || bad "E6 trk $(cat "$FX/trk")"
R=$(row "$P" "$K")
[ "$(jq -r .state <<<"$R")" = closed ] && grep -q 'no ai-build label' <<<"$(jq -r .last_evidence <<<"$R")" \
  && ok "E6 settled closed with 'no ai-build label'" || bad "E6 row $R"

# ============================================================================
echo "E7: the comment fails, then the retry returns it"
P=p-gh; K=$(uniq_key 7)
gh_issue "$K" 47 open '["ai-build"]'
due_row "$P" "$K" building return_todo
: > "$FX/trk"; : > "$FX/alerts"; echo 1 > "$FX/comment.rc"
tick
rm -f "$FX/comment.rc"
[ "$(cat "$FX/trk")" = "comment 47" ] && ok "E7 one comment try, no label_remove" || bad "E7 trk $(cat "$FX/trk")"
R=$(row "$P" "$K")
[ "$(jq -r .settled_at <<<"$R")" = null ] && ok "E7 row open" || bad "E7 row $R"
[ "$(cnt "custodian-return-$P-$K" "$FX/alerts")" = 1 ] && [ "$(wc -l < "$FX/alerts")" = 1 ] \
  && ok "E7 one alert custodian-return-$P-$K" || bad "E7 alerts $(cat "$FX/alerts")"
A=$(acts "$P" "$K")
[ "$(jq -r '.[-1] | [.action, .result] | join("|")' <<<"$A")" = "return_todo|failed: comment rc=1" ] \
  && ok "E7 action row return_todo 'failed: comment rc=1'" || bad "E7 actions $(jq -c '[.[]|[.action,.result]]' <<<"$A")"
D=$(secs "$(jq -r .updated_at <<<"$R")" "$(jq -r .deadline_at <<<"$R")")
[ "$D" = 3600 ] && ok "E7 deadline = now + 60 min" || bad "E7 deadline delta $D row $R"
grep -q 'failed=1' <<<"$(lastsum)" && ok "E7 summary failed=1" || bad "E7 summary $(lastsum)"
hook POST /__age "$(jq -nc --arg p "$P" --arg k "$K" '{project:$p,ticket:$k,set:{deadline_at:-60}}')" > /dev/null
: > "$FX/trk"
tick
[ "$(cat "$FX/trk")" = "$(printf 'comment 47\nlabel_remove 47 ai-build')" ] && ok "E7 retry: 1 comment, 1 label_remove" || bad "E7 retry trk $(cat "$FX/trk")"
[ "$(jq -r .state <<<"$(row "$P" "$K")")" = closed ] && ok "E7 retry settles the row" || bad "E7 retry row $(row "$P" "$K")"

# ============================================================================
echo "E8: the move fails after the comment; the retry posts no second comment"
P=p-gh; K=$(uniq_key 8)
gh_issue "$K" 48 open '["ai-build"]'
due_row "$P" "$K" building return_todo
: > "$FX/trk"; : > "$FX/alerts"; echo 1 > "$FX/label_remove.rc"
tick
rm -f "$FX/label_remove.rc"
[ "$(cat "$FX/trk")" = "$(printf 'comment 48\nlabel_remove 48 ai-build')" ] && ok "E8 one comment, one failed label_remove" || bad "E8 trk $(cat "$FX/trk")"
[ "$(jq -r .settled_at <<<"$(row "$P" "$K")")" = null ] && [ "$(cnt "custodian-return-$P-$K" "$FX/alerts")" = 1 ] \
  && ok "E8 row open, one alert" || bad "E8 row $(row "$P" "$K") alerts $(cat "$FX/alerts")"
grep -q 'failed: move rc=1' <<<"$(acts "$P" "$K")" && ok "E8 failed action row names the move" || bad "E8 actions $(acts "$P" "$K")"
[ -e "$H/state/custodian/marks/$P-$K" ] && ok "E8 the comment mark is written" || bad "E8 no mark file"
hook POST /__age "$(jq -nc --arg p "$P" --arg k "$K" '{project:$p,ticket:$k,set:{deadline_at:-60}}')" > /dev/null
: > "$FX/trk"
tick
[ "$(cat "$FX/trk")" = "label_remove 48 ai-build" ] && ok "E8 retry: 0 comments, 1 label_remove" || bad "E8 retry trk $(cat "$FX/trk")"
[ "$(jq -r .state <<<"$(row "$P" "$K")")" = closed ] && ok "E8 retry settles" || bad "E8 retry row $(row "$P" "$K")"
[ ! -e "$H/state/custodian/marks/$P-$K" ] && ok "E8 the mark is cleared after the settle" || bad "E8 mark left"

# ============================================================================
echo "E9: kill flag 0"
P=p-gh; K=$(uniq_key 9)
gh_issue "$K" 49 open '["ai-build"]'
due_row "$P" "$K" building return_todo
setk custody.kill.return_todo 0
: > "$FX/trk"; : > "$FX/reads"; : > "$FX/alerts"
tick
[ ! -s "$FX/trk" ] && [ ! -s "$FX/reads" ] && ok "E9 0 tracker calls" || bad "E9 trk $(cat "$FX/trk") reads $(cat "$FX/reads")"
[ "$(jq -r '.[-1] | [.action, .result] | join("|")' <<<"$(acts "$P" "$K")")" = "return_todo|skipped" ] \
  && ok "E9 action row return_todo skipped" || bad "E9 actions $(acts "$P" "$K")"
[ "$(cnt 'custodian-kill-return_todo' "$FX/alerts")" = 1 ] && ok "E9 one alert custodian-kill-return_todo" || bad "E9 alerts $(cat "$FX/alerts")"
grep -q 'skipped_kill=1' <<<"$(lastsum)" && ok "E9 summary skipped_kill=1" || bad "E9 summary $(lastsum)"
NA=$(jq length <<<"$(acts "$P" "$K")")
tick
[ ! -s "$FX/trk" ] && [ "$(jq length <<<"$(acts "$P" "$K")")" = "$NA" ] && [ "$(wc -l < "$FX/alerts")" = 1 ] \
  && ok "E9 a second tick before the retry: nothing new" || bad "E9 second trk $(cat "$FX/trk") alerts $(cat "$FX/alerts")"
echo "E9b: kill flag x acts as 1"
setk custody.kill.return_todo x
hook POST /__age "$(jq -nc --arg p "$P" --arg k "$K" '{project:$p,ticket:$k,set:{deadline_at:-60}}')" > /dev/null
tick
[ "$(cat "$FX/trk")" = "$(printf 'comment 49\nlabel_remove 49 ai-build')" ] && [ "$(jq -r .state <<<"$(row "$P" "$K")")" = closed ] \
  && ok "E9b a bad kill value falls back to 1: returned" || bad "E9b trk $(cat "$FX/trk") row $(row "$P" "$K")"
setk custody.kill.return_todo 1

# ============================================================================
echo "E10: max_per_tick 1 with 2 due rows"
P=p-gh; K1=$(uniq_key 101); K2=$(uniq_key 102)
gh_issue "$K1" 101 open '["ai-build"]'; gh_issue "$K2" 102 open '["ai-build"]'
due_row "$P" "$K1" building return_todo; due_row "$P" "$K2" building return_todo
setk custody.return_todo.max_per_tick 1
: > "$FX/trk"; : > "$FX/alerts"
tick
NS=0; for k in "$K1" "$K2"; do [ "$(jq -r .settled_at <<<"$(row "$P" "$k")")" != null ] && NS=$((NS+1)); done
[ "$NS" = 1 ] && [ "$(cnt '^comment' "$FX/trk")" = 1 ] && ok "E10 exactly 1 returned" || bad "E10 settled=$NS trk $(cat "$FX/trk")"
NU=0; for k in "$K1" "$K2"; do [ "$(jq length <<<"$(acts "$P" "$k")")" = 1 ] && NU=$((NU+1)); done
[ "$NU" = 1 ] && ok "E10 1 row untouched (claim only)" || bad "E10 untouched=$NU"
[ "$(cnt 'custodian-return-cap' "$FX/alerts")" = 1 ] && [ "$(wc -l < "$FX/alerts")" = 1 ] && ok "E10 one alert custodian-return-cap" || bad "E10 alerts $(cat "$FX/alerts")"
grep -q 'capped=1' <<<"$(lastsum)" && ok "E10 summary capped=1" || bad "E10 summary $(lastsum)"
setk custody.return_todo.max_per_tick 20
settle "$P" "$K1"; settle "$P" "$K2"

# ============================================================================
echo "E11: the worker does not answer"
P=p-gh; K=$(uniq_key 11)
gh_issue "$K" 51 open '["ai-build"]'
due_row "$P" "$K" building return_todo
: > "$FX/trk"; : > "$FX/reads"; : > "$FX/alerts"
JOBS_URL="http://127.0.0.1:1" bash "$H/bin/custodian.sh" tick > "$T/tick.out" 2>&1; TRC=$?
[ "$TRC" = 1 ] && ok "E11 exit 1" || bad "E11 rc=$TRC $(cat "$T/tick.out")"
[ "$(cnt 'custodian-settings-unreachable' "$FX/alerts")" = 1 ] && [ "$(wc -l < "$FX/alerts")" = 1 ] \
  && ok "E11 exactly one alert custodian-settings-unreachable" || bad "E11 alerts $(cat "$FX/alerts")"
[ ! -s "$FX/trk" ] && [ ! -s "$FX/reads" ] && ok "E11 0 tracker calls" || bad "E11 trk $(cat "$FX/trk")"
settle "$P" "$K"

# ============================================================================
echo "E12: two ticks at once on one row"
P=p-gh; K=$(uniq_key 12)
gh_issue "$K" 52 open '["ai-build"]'
due_row "$P" "$K" building return_todo
H2="$T/h2"; mkdir -p "$H2/logs" "$H2/state" "$H2/env" "$H2/flags"; ln -s "$H/bin" "$H2/bin"; : > "$H2/env/global.env"
: > "$FX/trk"
bash "$H/bin/custodian.sh" tick > "$T/t1.out" 2>&1 &
W1=$!
HARNESS="$H2" JOBS_HARNESS="$H2" HARNESS_ENV_DIR="$H2/env" bash "$H2/bin/custodian.sh" tick > "$T/t2.out" 2>&1 &
W2=$!
wait "$W1"; wait "$W2"
[ "$(cnt '^comment 52' "$FX/trk")" = 1 ] && [ "$(cnt '^label_remove 52' "$FX/trk")" = 1 ] \
  && ok "E12 exactly 1 comment and 1 label_remove" || bad "E12 trk $(cat "$FX/trk")"
[ "$(jq '[.[] | select(.action == "return_todo")] | length' <<<"$(acts "$P" "$K")")" = 1 ] \
  && ok "E12 one return_todo action row (the CAS loser wrote none)" || bad "E12 actions $(acts "$P" "$K")"

# ============================================================================
echo "E13: a jira project"
P=p-jira; K=$(uniq_key 13)
echo jira > "$FX/kind-$P"
due_row "$P" "$K" building return_todo
: > "$FX/trk"; : > "$FX/alerts"
tick
[ ! -s "$FX/trk" ] && ok "E13 no tracker write" || bad "E13 trk $(cat "$FX/trk")"
grep -q "custodian-return-$P-$K.*unsupported-tracker:jira" "$FX/alerts" && ok "E13 alert names unsupported-tracker:jira" || bad "E13 alerts $(cat "$FX/alerts")"
[ "$(jq -r .settled_at <<<"$(row "$P" "$K")")" = null ] && ok "E13 row open" || bad "E13 row $(row "$P" "$K")"

# ============================================================================
echo "E14: the lane flag stops the tick"
touch "$H/flags/lane-off-custodian"
N0=$(cnt '/api/custody/due' "$T/srv.log")
tick
[ "$TRC" = 0 ] && [ "$(cnt '/api/custody/due' "$T/srv.log")" = "$N0" ] && ok "E14 exit 0, no due read" || bad "E14 rc=$TRC due reads $N0 -> $(cnt '/api/custody/due' "$T/srv.log")"
grep -q 'lane off' "$H/logs/custodian.log" && ok "E14 one log line" || bad "E14 log"
rm -f "$H/flags/lane-off-custodian"

# ============================================================================
echo "E16: retry_min 5"
P=p-gh; K=$(uniq_key 16)
gh_issue "$K" 56 open '["ai-build"]'
due_row "$P" "$K" building return_todo
setk custody.return_todo.retry_min 5
echo 1 > "$FX/comment.rc"
tick
rm -f "$FX/comment.rc"
R=$(row "$P" "$K")
D=$(secs "$(jq -r .updated_at <<<"$R")" "$(jq -r .deadline_at <<<"$R")")
[ "$D" = 300 ] && ok "E16 deadline = now + 5 min" || bad "E16 deadline delta $D row $R"
setk custody.return_todo.retry_min 60

# ============================================================================
echo "E17: due only by an ended lease, deadline ahead: wait for the deadline"
P=p-gh; K=$(uniq_key 17)
gh_issue "$K" 57 open '["ai-build"]'
jc custody claim "$P" "$K" pool building return_todo
hook POST /__age "$(jq -nc --arg p "$P" --arg k "$K" '{project:$p,ticket:$k,set:{deadline_at:1200,lease_expires_at:-60}}')" > /dev/null
: > "$FX/trk"; : > "$FX/reads"; NA=$(jq length <<<"$(acts "$P" "$K")")
tick
[ ! -s "$FX/trk" ] && [ ! -s "$FX/reads" ] && [ "$(jq length <<<"$(acts "$P" "$K")")" = "$NA" ] \
  && ok "E17 0 tracker calls, no action row" || bad "E17 trk $(cat "$FX/trk") actions $(acts "$P" "$K")"
grep -q 'waiting=' <<<"$(lastsum)" && ! grep -q 'waiting=0 ' <<<"$(lastsum)" && ok "E17 counted waiting" || bad "E17 summary $(lastsum)"
hook POST /__age "$(jq -nc --arg p "$P" --arg k "$K" '{project:$p,ticket:$k,set:{deadline_at:-60}}')" > /dev/null
tick
[ "$(cat "$FX/trk")" = "$(printf 'comment 57\nlabel_remove 57 ai-build')" ] && [ "$(jq -r .state <<<"$(row "$P" "$K")")" = closed ] \
  && ok "E17 the deadline passed: returned" || bad "E17 trk $(cat "$FX/trk") row $(row "$P" "$K")"

echo "custodian-ladder-end: $PASS ok, $FAIL failed"
[ "$FAIL" = 0 ]
