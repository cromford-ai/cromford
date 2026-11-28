#!/bin/bash
# tests/hold-review-date.bh-9559-test.sh — BH-9581 (BH-9559 part B section
# 4): bin/human-gate-reask.sh, run the way cron runs it, against the REAL jobs
# worker (tests/lib/human-gate-harness.sh) and a fake gh.
#
#   H1 a HOLD issue with no gate: one row lane hold with review_at ~ now + 7 d;
#      the next tick asks nothing again
#   H2 a gate whose review date is 1 s past: one comment, asked_again_at set,
#      review_at moves one window
#   H3 a second tick in the same window: 0 comments
#   H4 the fake gh log has 0 label DELETE calls
#   H5 an undated `parked` gets a row with a review date; `parked-until-…` none
#   H6 human_gate.reask.enabled=0: 0 gh calls, no gate written
#   H7 a failed re-ask comment: no /reasked, the next tick asks again
#   H8 the hold label is removed: the gate closes (answered, answered_by NULL,
#      "closed: ..."), no comment, the marker goes; a later due date asks
#      nothing (BH-9581 review: a stale gate never stays open)
#   H9 a due gate whose issue no longer carries the label: closed, no comment
# Run from anywhere (exit 0 = pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/human-gate-harness.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
done_() { echo "hold-review-date: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit $?; }

hgh_setup bin/human-gate-reask.sh bin/lib/preplan-lib.sh; rc=$?
[ "$rc" = 3 ] && { echo "hold-review-date: SKIPPED, no jq or no node:sqlite"; exit 0; }
[ "$rc" = 0 ] || { bad "setup failed"; done_; }
B=9582 # fixed (D48): each run has its own scratch DB
printf 'bp o/r - - 2 box 1.1.1.1\ninapp o/inapp https://inapp.test /api/board 3 box 1.1.1.2\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
printf 'Ticket keys look like BP-<issue-number>.\n' > "$H/prompts/bp.md"
NH=$((B + 1)); NP=$((B + 2)); ND=$((B + 3))
gh_route "labels=hold" "[{\"number\":$NH,\"labels\":[{\"name\":\"hold\"},{\"name\":\"ai-build\"}]}]"
gh_route "labels=parked" "[{\"number\":$NP,\"labels\":[{\"name\":\"parked\"}]},{\"number\":$ND,\"labels\":[{\"name\":\"parked-until-2026-12-01\"}]}]"
# The issue reads of the due path (section 4 reads the label again first).
gh_route "repos/o/r/issues/$NH" "{\"number\":$NH,\"state\":\"open\",\"labels\":[{\"name\":\"hold\"}]}"
gh_route "repos/o/r/issues/$NP" "{\"number\":$NP,\"state\":\"open\",\"labels\":[{\"name\":\"parked\"}]}"
# drop_route <substring> — remove a fake gh route, so a later gh_route wins.
drop_route() { grep -vF "$1"$'\t' "$T/gh-routes.tsv" > "$T/gh-routes.tmp"; mv "$T/gh-routes.tmp" "$T/gh-routes.tsv"; }
LOG="$H/logs/human-gate-reask.log"
run() { : > "$LOG"; bash "$H/bin/human-gate-reask.sh" >"$T/run.out" 2>&1; RRC=$?; }
comments_on() { grep -c -- "-X POST repos/o/r/issues/$1/comments" "$T/gh.log"; }
near() { # near <iso> <seconds from now> — within one hour
  local t; t=$(date -u -d "$1" +%s 2>/dev/null) || return 1
  local d=$(( t - $(date -u +%s) - $2 )); [ "${d#-}" -le 3600 ]
}

# ══ H1, H5 ════════════════════════════════════════════════════════════════════
run
[ "$RRC" = 0 ] && ok || bad "H1: rc $RRC: $(cat "$T/run.out")"
ROW=$(sql "SELECT lane, reason, gate_class, status, default_answer FROM human_gates WHERE repo='bp' AND key='BP-$NH'")
[ "$ROW" = $'hold\thold\tdefaultable\topen\tkeep the hold' ] && ok || bad "H1: the row is [$ROW] $(cat "$LOG")"
near "$(sql "SELECT review_at FROM human_gates WHERE key='BP-$NH'")" $((7 * 86400)) && ok || bad "H1: review_at is not now + 7 d: $(sql "SELECT review_at FROM human_gates WHERE key='BP-$NH'")"
[ "$(sql "SELECT lane, review_at IS NOT NULL FROM human_gates WHERE repo='bp' AND key='BP-$NP'")" = $'parked\t1' ] && ok || bad "H5: the undated parked item has no dated row"
[ "$(sql "SELECT count(*) FROM human_gates WHERE key='BP-$ND'")" = 0 ] && ok || bad "H5: a parked-until item got a row"
[ "$(comments_on "$NH")" = 0 ] && ok || bad "H1: the first tick commented"
P0=$(reqs 'POST /api/human-gates$')
run
[ "$(reqs 'POST /api/human-gates$')" = "$P0" ] && ok || bad "H1: the next tick asked the same item again"
grep -q 'held items 2, new gates 0, due 0, asked again 0' "$LOG" && ok || bad "H1: the summary: $(cat "$LOG")"

# ══ H2-H3 ═════════════════════════════════════════════════════════════════════
sql "UPDATE human_gates SET review_at='$(iso -1)' WHERE key='BP-$NH' RETURNING id" >/dev/null
run
[ "$(comments_on "$NH")" = 1 ] && ok || bad "H2: $(comments_on "$NH") comments, want 1: $(cat "$LOG")"
grep -q 'still carries the hold label' "$T/gh.bodies" && grep -q 'Remove the hold label when the reason is gone' "$T/gh.bodies" && ok || bad "H2: the comment text: $(cat "$T/gh.bodies")"
# The thread intake does not read hold gates, so the comment must not invite an ANSWER: reply.
grep -q 'ANSWER' "$T/gh.bodies" && bad "H2: the comment asks for an ANSWER: reply nobody reads: $(cat "$T/gh.bodies")" || ok
[ "$(sql "SELECT asked_again_at IS NOT NULL, status FROM human_gates WHERE key='BP-$NH'")" = $'1\topen' ] && ok || bad "H2: asked_again_at not set"
near "$(sql "SELECT review_at FROM human_gates WHERE key='BP-$NH'")" $((7 * 86400)) && ok || bad "H2: review_at did not move one window"
run
[ "$(comments_on "$NH")" = 1 ] && ok || bad "H3: a second tick commented again"

# ══ H7 ════════════════════════════════════════════════════════════════════════
sql "UPDATE human_gates SET review_at='$(iso -1)' WHERE key='BP-$NP' RETURNING id" >/dev/null
touch "$T/gh-fail-post"; run; rm -f "$T/gh-fail-post"
[ "$(sql "SELECT asked_again_at IS NULL FROM human_gates WHERE key='BP-$NP'")" = 1 ] && ok || bad "H7: a failed comment still stamped /reasked"
A0=$(comments_on "$NP"); run
[ "$(comments_on "$NP")" = $((A0 + 1)) ] && [ "$(sql "SELECT asked_again_at IS NOT NULL FROM human_gates WHERE key='BP-$NP'")" = 1 ] && ok || bad "H7: the next tick did not ask again"

# ══ H4 ════════════════════════════════════════════════════════════════════════
grep -E -- '-X DELETE|--method DELETE' "$T/gh.log" && bad "H4: a label DELETE call" || ok
grep -E 'labels/' "$T/gh.log" && bad "H4: a label write" || ok

# ══ H8 ════════════════════════════════════════════════════════════════════════
[ -e "$H/state/human-gate-reask/bp/BP-$NH-hold" ] && ok || bad "H8: no marker before the label goes"
drop_route "labels=hold"; gh_route "labels=hold" "[]"
C0=$(comments_on "$NH"); run
[ "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE key='BP-$NH'")" = $'answered\tNULL\tclosed: the hold label was removed' ] && ok \
  || bad "H8: the gate is [$(sql "SELECT status, answered_by, answer FROM human_gates WHERE key='BP-$NH'")] $(cat "$LOG")"
[ ! -e "$H/state/human-gate-reask/bp/BP-$NH-hold" ] && ok || bad "H8: the marker stayed"
sql "UPDATE human_gates SET review_at='$(iso -1)' WHERE key='BP-$NH' RETURNING id" >/dev/null
run
[ "$(comments_on "$NH")" = "$C0" ] && ok || bad "H8: a closed gate was asked again"

# ══ H9 ════════════════════════════════════════════════════════════════════════
drop_route "repos/o/r/issues/$NP"; gh_route "repos/o/r/issues/$NP" "{\"number\":$NP,\"state\":\"closed\",\"labels\":[{\"name\":\"parked\"}]}"
sql "UPDATE human_gates SET review_at='$(iso -1)' WHERE key='BP-$NP' RETURNING id" >/dev/null
C0=$(comments_on "$NP"); run
[ "$(comments_on "$NP")" = "$C0" ] && ok || bad "H9: a closed issue got a re-ask comment"
[ "$(sql "SELECT status, answered_by FROM human_gates WHERE key='BP-$NP'")" = $'answered\tNULL' ] && ok || bad "H9: the gate is [$(sql "SELECT status, answered_by FROM human_gates WHERE key='BP-$NP'")] $(cat "$LOG")"
grep -q 'closed 1' "$LOG" && ok || bad "H9: the summary: $(cat "$LOG")"

# ══ H6 ════════════════════════════════════════════════════════════════════════
setrow human_gate.reask.enabled 0
G0=$(grep -c . "$T/gh.log"); P0=$(reqs 'POST /api/human-gates'); D0=$(reqs 'GET /api/human-gates')
NH2=$((B + 4)); gh_route "labels=hold" "[{\"number\":$NH2,\"labels\":[{\"name\":\"hold\"}]}]"
run
[ "$RRC" = 0 ] && [ "$(grep -c . "$T/gh.log")" = "$G0" ] && ok || bad "H6: flag 0 made gh calls"
[ "$(reqs 'POST /api/human-gates')" = "$P0" ] && [ "$(reqs 'GET /api/human-gates')" = "$D0" ] && ok || bad "H6: flag 0 made gate requests"
grep -q 'kill flag human_gate.reask.enabled is 0' "$LOG" && ok || bad "H6: no kill-flag log line"
done_
