#!/bin/bash
# tests/human-gate-default.bh-9559-test.sh — BH-9581 (BH-9559 part B section
# 2 and the ticket-reply half of section 3): bin/human-gate-sweep.sh, run the
# way cron runs it, against the REAL jobs worker (tests/lib/human-gate-harness.sh).
#
#   D1 a plan gate 1 s past its deadline: defaulted, comment_posted 1, one
#      "No reply by" comment, queue-line-put.sh once (the plan lane resumes)
#   D2 the comment POST fails: no stamp, no release; the next tick posts once
#      and releases once; the default is applied once
#   D3 the sweep route answers 404: one log line, rc 0
#   D4 a product-board plan gate past its deadline (no comment channel): it
#      is NEVER defaulted (BH-9581 refute review: wrong-data, the client may
#      have answered on the board): closed (answered, answered_by NULL), 0
#      comments, 0 requeues, one log line, nochannel 1 in the summary
#   D4c the console answer to a board plan gate (hg_release plan with
#      HG_ANSWERED_BY=console) posts the answer on board ticket 7004 (bin/trk)
#      and requeues under the keymap's board id and the queue line's size and
#      kind; D4b an unmapped board key is refused
#      (rc 7, no requeue) (BH-9581 refute review); D4d a defaulted issues-board
#      plan gate whose requeue fails: one log line and one alert line
#   D5 the kill flag human_gate.default.enabled=0: 0 comments, the row stays open
#   D6 an irreversible gate past its deadline: 0 comments, 0 releases, open
#   P4 a person's `ANSWER: yes` comment answers the gate (by reply) and
#      releases it once
#   P5 a bot's `ANSWER:` comment, and an ANSWER: older than the gate, do nothing
#   P6 an `ANSWER:` from an author with author_association NONE, CONTRIBUTOR
#      or none at all answers nothing (BH-9581 review: auth)
#   P7 two open gates on one ticket: a plain `ANSWER:` answers neither (one
#      log line); `ANSWER g-<id>:` answers that gate only, and the other stays
#      open on the next tick (one comment answers one gate)
#   P8 a hold gate and a plan gate on one ticket: a plain `ANSWER:` answers
#      the plan gate; the hold gate stays open with no answer
#   P9 a conductor gate on a PR thread: an OWNER's or a MEMBER's `ANSWER:`
#      (plain or `ANSWER g-<id>:`) answers nothing, no label is written and
#      the PR's comments are not read (BH-9581 review: no answer lifts a
#      conductor park; its note comes from the owner-checked console only)
#   D7 a contract-era plan gate (created before human_gate.sweep_epoch) past
#      its deadline is not defaulted on the first tick: open, a fresh
#      deadline, 0 comments, 0 releases (BH-9581 review)
#   D8 the client answers a plan gate in plain words (no ANSWER:, author
#      association NONE): at the deadline the gate is closed, no "No reply"
#      comment, no requeue (BH-9581 review: wrong-data)
#   D9 the plan-blocked notice itself (a User, "We stopped before building
#      this one."), a bot and a comment older than the gate are not a reply:
#      the default applies once
#   D11 a tackler gate on an issues-board ticket past its deadline: defaulted,
#      comment_posted 2, 0 thread comments (its question is on the console
#      card only; BH-9581 refute review: wrong-data), 0 requeues
#   D12 a needs-human gate past its deadline whose step a person did on the
#      thread (`HUMAN-STEP-DONE: ...`, the hold comment's own lift): closed
#      (answered, answered_by NULL), 0 "No reply" comments, 0 releases,
#      stepdone 1 (BH-9581 refute review: wrong-data); the next tick posts
#      nothing
#   D13 a needs-human gate past its deadline with only a bot's
#      HUMAN-STEP-DONE, a person's comment that is not a done, and a done
#      older than the ask: the default applies once (one "No reply" comment,
#      "keep the builds paused")
#   D14 a needs-human gate before its deadline: a person's `RESUME` on the
#      thread closes it in the reply intake, with no comment; an unreadable
#      thread at the deadline defaults nothing
#   D10 the thread is unreadable at the deadline: no comment, no release, the
#      row waits; the next tick reads it and applies the default once
# Run from anywhere (exit 0 = pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/human-gate-harness.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
done_() { echo "human-gate-default: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit $?; }

hgh_setup bin/human-gate-sweep.sh; rc=$?
[ "$rc" = 3 ] && { echo "human-gate-default: SKIPPED, no jq or no node:sqlite"; exit 0; }
[ "$rc" = 0 ] || { bad "setup failed"; done_; }
printf 'cromford example-org/cromford - - 3 box 1.1.1.1\nproject-1 example-org/project-1 https://x.test /api/board 2 box 1.1.1.2\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf"
SWEEP="$H/bin/human-gate-sweep.sh"
LOG="$H/logs/human-gate-sweep.log"
run() { : > "$LOG"; bash "$SWEEP" >"$T/run.out" 2>&1; RRC=$?; }
posts_on() { grep -c -- "-X POST repos/example-org/cromford/issues/$1/comments" "$T/gh.log"; }
qlp_of() { grep -c " $1 " "$T/qlp.log"; }
B=9582 # fixed (D48): each run has its own scratch DB
# The schema seeded human_gate.sweep_epoch at setup time, and gate() rows are
# created 2026-11-12 by default, so every row here would be "contract era".
# D7 sets the epoch to now itself; every other case runs after the grace.
setrow human_gate.sweep_epoch 2026-01-01T00:00:00Z

# ══ D1 ════════════════════════════════════════════════════════════════════════
N1=$((B + 1)); K1="BH-$N1"
ID1=$(gate cromford "$K1" plan plan_blocked defaultable "$(iso -1)")
run
[ "$RRC" = 0 ] && ok || bad "D1: rc $RRC: $(cat "$T/run.out")"
[ "$(sql "SELECT status, answer, answered_by, comment_posted FROM human_gates WHERE id=$ID1")" = $'defaulted\tthe default answer\tdefault\t1' ] && ok \
  || bad "D1: the row is [$(sql "SELECT status, answer, answered_by, comment_posted FROM human_gates WHERE id=$ID1")]"
[ "$(posts_on "$N1")" = 1 ] && ok || bad "D1: $(posts_on "$N1") comments on #$N1, want 1"
grep -q 'No reply by .* UTC, so we applied the default: the default answer\.' "$T/gh.bodies" && ok || bad "D1: the comment text is wrong: $(cat "$T/gh.bodies")"
[ "$(qlp_of "$K1")" = 1 ] && ok || bad "D1: queue-line-put.sh ran $(qlp_of "$K1") times for $K1, want 1: $(cat "$T/qlp.log")"
grep -q "human-gate answer (plan): the default answer" "$T/qlp.log" && ok || bad "D1: the requeue does not carry the answer"
grep -qE 'defaulted 1, posted 1, released 1, retry 0, more=false' "$LOG" && ok || bad "D1: the summary line: $(tail -1 "$LOG")"
# The next tick: nothing again.
run
[ "$(posts_on "$N1")" = 1 ] && [ "$(qlp_of "$K1")" = 1 ] && ok || bad "D1: a second tick posted or released again"

# ══ D2 ════════════════════════════════════════════════════════════════════════
N2=$((B + 2)); K2="BH-$N2"
ID2=$(gate cromford "$K2" plan plan_blocked defaultable "$(iso -1)")
touch "$T/gh-fail-post"; run; rm -f "$T/gh-fail-post"
[ "$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID2")" = $'defaulted\t0' ] && ok || bad "D2: after a failed post the row is [$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID2")]"
[ "$(qlp_of "$K2")" = 0 ] && ok || bad "D2: a failed post still released"
grep -q "gate $ID2 .*failed; retried next tick" "$LOG" && ok || bad "D2: no failure log line: $(cat "$LOG")"
R1=$(sql "SELECT resolved_at FROM human_gates WHERE id=$ID2")
A2=$(posts_on "$N2")   # the failed attempt is in gh.log too
run
[ "$(posts_on "$N2")" = $((A2 + 1)) ] && ok || bad "D2: the retry tick posted $(( $(posts_on "$N2") - A2 )) times, want 1"
[ "$(qlp_of "$K2")" = 1 ] && ok || bad "D2: the retry tick released $(qlp_of "$K2") times, want 1"
[ "$(sql "SELECT comment_posted, resolved_at FROM human_gates WHERE id=$ID2")" = $'1\t'"$R1" ] && ok || bad "D2: the default was applied again or not stamped"
grep -qE 'defaulted 0, posted 1, released 1, retry 1' "$LOG" && ok || bad "D2: the retry tick's summary: $(tail -1 "$LOG")"

# ══ D3 ════════════════════════════════════════════════════════════════════════
touch "$T/route404.sweep"; run; rm -f "$T/route404.sweep"
[ "$RRC" = 0 ] && ok || bad "D3: rc $RRC"
[ "$(grep -c 'sweep answered 404' "$LOG")" = 1 ] && ok || bad "D3: want one 404 log line: $(cat "$LOG")"

# ══ D4 ════════════════════════════════════════════════════════════════════════
# A board plan gate past its deadline is closed, never defaulted: the client
# answers on the board, where the sweep cannot read. The keymap and the queue
# line exist, so a default WOULD requeue if the sweep released it.
K4="TK-$((B + 4))"
printf '{"%s":"7004","7004":"%s"}\n' "$K4" "$K4" > "$H/state/project-1.keymap.json"
printf '%s 7004 size=L kind=migration :: earlier triage project=project-1\n' "$K4" >> "$H/logs/READY-QUEUE.log"
ID4=$(gate project-1 "$K4" plan plan_blocked defaultable "$(iso -1)")
G0=$(grep -c 'comments' "$T/gh.log")
run
[ "$(sql "SELECT status, answered_by, comment_posted FROM human_gates WHERE id=$ID4")" = $'answered\tNULL\t0' ] && ok \
  || bad "D4: the row is [$(sql "SELECT status, answered_by, comment_posted FROM human_gates WHERE id=$ID4")]"
[ "$(sql "SELECT answer FROM human_gates WHERE id=$ID4")" != "the default answer" ] && ok || bad "D4: the default answer was stored"
[ "$(grep -c 'comments' "$T/gh.log")" = "$G0" ] && ok || bad "D4: a product-board gate made a gh comments call"
[ "$(qlp_of "$K4")" = 0 ] && ok || bad "D4: a board plan gate was requeued by a default: [$(grep " $K4 " "$T/qlp.log")]"
grep -q "gate $ID4 (plan project-1 $K4): no comment channel; closed 1 plan gate(s), no default, nothing released" "$LOG" && ok \
  || bad "D4: no close log line: $(cat "$LOG")"
grep -q 'nochannel 1, stepdone 0;' "$LOG" && ok || bad "D4: the summary does not count it: $(tail -1 "$LOG")"
run
[ "$(qlp_of "$K4")" = 0 ] && ok || bad "D4: the next tick requeued the closed gate"
# D4c: the owner's console answer still releases a board plan gate, under
# the keymap's board id 7004 and the queue line's size L and kind migration.
console_release() { ( . "$H/bin/lib/human-gate.sh" && HG_ANSWERED_BY=console hg_release plan "$1" "$2" "$3" ) 2>"$T/cr.err"; }
console_release project-1 "$K4" "the console answer"; crc=$?
[ "$crc" = 0 ] && ok || bad "D4c: rc $crc: $(cat "$T/cr.err")"
grep -qx "project-1 $K4 7004 L migration human-gate answer (plan): the console answer" "$T/qlp.log" && ok \
  || bad "D4c: the requeue is not board id 7004, size L, kind migration: [$(grep " $K4 " "$T/qlp.log")]"
# The planner reads the board thread, so the console answer is posted there
# first, under the same board id (BH-9581 refute review, data-loss).
grep -qx "comment project-1 7004 --body-file .*" "$T/trk.log" && grep -qF "given on the team console: the console answer" "$T/trk.bodies" && ok \
  || bad "D4c: the answer was not posted on board ticket 7004: [$(cat "$T/trk.log")]"
# D4b: a board key with no keymap entry and no queue line is refused: no
# requeue under a guessed id, rc 7, one stderr line.
K4b="TK-$((B + 14))"
console_release project-1 "$K4b" "the console answer"; crc=$?
[ "$crc" = 7 ] && ok || bad "D4b: want rc 7, got $crc"
[ "$(qlp_of "$K4b")" = 0 ] && ok || bad "D4b: an unresolved board key was requeued: [$(grep " $K4b " "$T/qlp.log")]"
[ "$(grep -c . "$T/trk.log")" = 1 ] && ok || bad "D4b: an unresolved board key got a thread post: [$(cat "$T/trk.log")]"
grep -q "hgr_plan: project-1 $K4b: refused: no ticket id" "$T/cr.err" && ok || bad "D4b: no refusal line: $(cat "$T/cr.err")"
rm -f "$H/state/project-1.keymap.json"

# D4d: the default comment posts, then the release fails (queue-line-put rc
# 1): the row is defaulted, so the sweep raises one alert line.
N4d=$((B + 24)); K4d="BH-$N4d"
cp "$H/bin/queue-line-put.sh" "$T/qlp.keep"
printf '#!/bin/bash\necho "queue-line-put: disk full" >&2\nexit 1\n' > "$H/bin/queue-line-put.sh"
ID4d=$(gate cromford "$K4d" plan plan_blocked defaultable "$(iso -1)")
: > "$T/alert.log"
run
cp "$T/qlp.keep" "$H/bin/queue-line-put.sh"
[ "$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID4d")" = $'defaulted\t1' ] && ok || bad "D4d: the row is [$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID4d")]"
grep -q "gate $ID4d (plan cromford $K4d): hg_release rc 1" "$LOG" && ok || bad "D4d: no release log line: $(cat "$LOG")"
[ "$(grep -c "gate $ID4d .*requeue $K4d by hand" "$T/alert.log")" = 1 ] && ok || bad "D4d: want one alert line: [$(cat "$T/alert.log")]"

# ══ D5 ════════════════════════════════════════════════════════════════════════
N5=$((B + 5)); K5="BH-$N5"
setrow human_gate.default.enabled 0
ID5=$(gate cromford "$K5" plan plan_blocked defaultable "$(iso -1)")
run
[ "$(sql "SELECT status FROM human_gates WHERE id=$ID5")" = open ] && ok || bad "D5: flag 0 changed the row"
[ "$(posts_on "$N5")" = 0 ] && [ "$(qlp_of "$K5")" = 0 ] && ok || bad "D5: flag 0 posted or released"
setrow human_gate.default.enabled 1

# ══ D6 ════════════════════════════════════════════════════════════════════════
N6=$((B + 6)); K6="BH-$N6"
ID6=$(gate cromford "$K6" conductor migration-gated irreversible "$(iso -60)")
ID6b=$(gate cromford "$K6" plan never-seeded irreversible "$(iso -60)")
run
[ "$(sql "SELECT group_concat(status) FROM human_gates WHERE id IN ($ID6, $ID6b)")" = "open,open" ] && ok || bad "D6: an irreversible gate moved"
[ "$(posts_on "$N6")" = 0 ] && [ "$(qlp_of "$K6")" = 0 ] && ok || bad "D6: an irreversible gate was posted or released"
sql "UPDATE human_gates SET status='answered' WHERE id IN ($ID6, $ID6b, $ID5) RETURNING id" >/dev/null

# ══ P4 ════════════════════════════════════════════════════════════════════════
N7=$((B + 7)); K7="BH-$N7"
ID7=$(gate cromford "$K7" plan plan_blocked defaultable "$(iso 86400)" "$(iso -3600)")
gh_route "issues/$N7/comments" "$(jq -nc --arg old "$(iso -7200)" --arg new "$(iso -60)" '[
  {created_at: $old, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "ANSWER: an old answer"},
  {created_at: $new, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "ANSWER: yes, per client\nthanks"}]')"
run
[ "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$ID7")" = $'answered\treply\tyes, per client thanks' ] && ok \
  || bad "P4: the row is [$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$ID7")]"
[ "$(qlp_of "$K7")" = 1 ] && ok || bad "P4: released $(qlp_of "$K7") times, want 1"
grep -q "$K7: answered by operator on the thread (plan); release rc 0" "$LOG" && ok || bad "P4: no answer log line: $(cat "$LOG")"
run
[ "$(qlp_of "$K7")" = 1 ] && ok || bad "P4: a second tick released again"

# ══ P5 ════════════════════════════════════════════════════════════════════════
N8=$((B + 8)); K8="BH-$N8"
ID8=$(gate cromford "$K8" plan plan_blocked defaultable "$(iso 86400)" "$(iso -3600)")
gh_route "issues/$N8/comments" "$(jq -nc --arg old "$(iso -7200)" --arg new "$(iso -60)" '[
  {created_at: $old, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "ANSWER: before the gate"},
  {created_at: $new, user: {login: "harness-app[bot]", type: "Bot"}, author_association: "NONE", body: "ANSWER: yes"},
  {created_at: $new, user: {login: "harness-app", type: "Bot"}, author_association: "MEMBER", body: "ANSWER: yes"},
  {created_at: $new, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "I think the answer: is yes"}]')"
run
[ "$(sql "SELECT status FROM human_gates WHERE id=$ID8")" = open ] && ok || bad "P5: a bot's or an old ANSWER answered the gate"
[ "$(qlp_of "$K8")" = 0 ] && ok || bad "P5: released"

# ══ P6 ════════════════════════════════════════════════════════════════════════
N9=$((B + 9)); K9="BH-$N9"
ID9=$(gate cromford "$K9" plan plan_blocked defaultable "$(iso 86400)" "$(iso -3600)")
gh_route "issues/$N9/comments" "$(jq -nc --arg new "$(iso -60)" '[
  {created_at: $new, user: {login: "stranger", type: "User"}, author_association: "NONE", body: "ANSWER: merge it"},
  {created_at: $new, user: {login: "drive-by", type: "User"}, author_association: "CONTRIBUTOR", body: "ANSWER: merge it"},
  {created_at: $new, user: {login: "noassoc", type: "User"}, body: "ANSWER: merge it"},
  {created_at: $new, user: {login: "fake", type: "User"}, author_association: "XOWNER", body: "ANSWER: merge it"}]')"
run
[ "$(sql "SELECT status, answer FROM human_gates WHERE id=$ID9")" = $'open\tNULL' ] && ok || bad "P6: a non-member ANSWER answered the gate: [$(sql "SELECT status, answer FROM human_gates WHERE id=$ID9")]"
[ "$(qlp_of "$K9")" = 0 ] && ok || bad "P6: a non-member ANSWER released"
grep -q 'replies: scanned [1-9][0-9]*, answered 0' "$LOG" && ok || bad "P6: the summary: $(cat "$LOG")"

# ══ P7 ════════════════════════════════════════════════════════════════════════
N10=$((B + 10)); K10="BH-$N10"
ID10a=$(gate cromford "$K10" plan plan_blocked defaultable "$(iso 86400)" "$(iso -3600)")
ID10b=$(gate cromford "$K10" plan plan_blocked defaultable "$(iso 86400)" "$(iso -3500)")
gh_route "issues/$N10/comments" "$(jq -nc --arg new "$(iso -60)" '[
  {created_at: $new, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "ANSWER: yes to both"}]')"
run
[ "$(sql "SELECT group_concat(status) FROM human_gates WHERE id IN ($ID10a, $ID10b)")" = "open,open" ] && ok || bad "P7: a plain ANSWER answered one of two gates"
[ "$(qlp_of "$K10")" = 0 ] && ok || bad "P7: a plain ANSWER with two gates released"
grep -q "$K10: a plain ANSWER: with 2 open gates; nothing answered" "$LOG" && ok || bad "P7: no ambiguity log line: $(cat "$LOG")"
: > "$T/gh-routes.tsv.p7"; grep -v "issues/$N10/comments" "$T/gh-routes.tsv" > "$T/gh-routes.tsv.p7"; mv "$T/gh-routes.tsv.p7" "$T/gh-routes.tsv"
gh_route "issues/$N10/comments" "$(jq -nc --arg new "$(iso -60)" --arg id "$ID10b" '[
  {created_at: $new, user: {login: "operator", type: "User"}, author_association: "MEMBER", body: ("ANSWER g-" + $id + ": option B")}]')"
run
[ "$(sql "SELECT status, answer, answered_by FROM human_gates WHERE id=$ID10b")" = $'answered\toption B\treply' ] && ok || bad "P7: ANSWER g-<id> did not answer its gate: [$(sql "SELECT status, answer FROM human_gates WHERE id=$ID10b")]"
[ "$(sql "SELECT status, answer FROM human_gates WHERE id=$ID10a")" = $'open\tNULL' ] && ok || bad "P7: ANSWER g-<id> answered the other gate"
[ "$(qlp_of "$K10")" = 1 ] && ok || bad "P7: released $(qlp_of "$K10") times, want 1"
run
[ "$(sql "SELECT status FROM human_gates WHERE id=$ID10a")" = open ] && [ "$(qlp_of "$K10")" = 1 ] && ok || bad "P7: the next tick reused the comment on the other gate"

# ══ P8 ════════════════════════════════════════════════════════════════════════
N11=$((B + 11)); K11="BH-$N11"
ID11h=$(gate cromford "$K11" hold hold defaultable NULL "$(iso -7200)")
ID11p=$(gate cromford "$K11" plan plan_blocked defaultable "$(iso 86400)" "$(iso -3600)")
gh_route "issues/$N11/comments" "$(jq -nc --arg new "$(iso -60)" '[
  {created_at: $new, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "ANSWER: yes, keep the hold"}]')"
run
[ "$(sql "SELECT status, answer FROM human_gates WHERE id=$ID11h")" = $'open\tNULL' ] && ok || bad "P8: the ANSWER touched the hold gate: [$(sql "SELECT status, answer FROM human_gates WHERE id=$ID11h")]"
[ "$(sql "SELECT status FROM human_gates WHERE id=$ID11p")" = answered ] && ok || bad "P8: the plan gate was not answered"

# ══ P9 ════════════════════════════════════════════════════════════════════════
N12=$((B + 12))
ID12=$(gate example-org/demo "PR-$N12" conductor migration-gated irreversible NULL "$(iso -3600)")
gh_route "issues/$N12/comments" "$(jq -nc --arg new "$(iso -60)" --arg id "$ID12" '[
  {created_at: $new, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "ANSWER: no, not applied"},
  {created_at: $new, user: {login: "reader", type: "User"}, author_association: "MEMBER", body: ("ANSWER g-" + $id + ": release it")}]')"
: > "$T/gh.log"
run
[ "$(sql "SELECT status, answer FROM human_gates WHERE id=$ID12")" = $'open\tNULL' ] && ok || bad "P9: a thread ANSWER answered the conductor gate: [$(sql "SELECT status, answer FROM human_gates WHERE id=$ID12")]"
grep -q "issues/$N12/" "$T/gh.log" && bad "P9: the sweep read or wrote the PR: [$(grep "issues/$N12/" "$T/gh.log")]" || ok
grep -q 'labels' "$T/gh.log" && bad "P9: a label was written" || ok

# ══ D7 ════════════════════════════════════════════════════════════════════════
N13=$((B + 13)); K13="BH-$N13"
setrow human_gate.sweep_epoch "$(iso 0)"
ID13=$(gate cromford "$K13" plan plan_blocked defaultable "$(iso -3600)" "$(iso -90000)")
: > "$T/gh.log"
run
[ "$(sql "SELECT status FROM human_gates WHERE id=$ID13")" = open ] && ok || bad "D7: a contract-era gate was defaulted on the first tick"
DL13=$(sql "SELECT deadline_at FROM human_gates WHERE id=$ID13")
[[ "$DL13" > "$(iso 86000)" ]] && ok || bad "D7: the deadline $DL13 is not epoch + 24 h"
[ "$(posts_on "$N13")" = 0 ] && [ "$(qlp_of "$K13")" = 0 ] && ok || bad "D7: a contract-era gate was posted or released"
setrow human_gate.sweep_epoch 2026-01-01T00:00:00Z
sql "UPDATE human_gates SET status='answered' WHERE id=$ID13 RETURNING id" >/dev/null

# ══ D8 ════════════════════════════════════════════════════════════════════════
N14=$((B + 14)); K14="BH-$N14"
ID14=$(gate cromford "$K14" plan plan_blocked defaultable "$(iso -1)" "$(iso -90000)")
ID14b=$(gate cromford "$K14" plan plan_blocked defaultable "$(iso 3600)" "$(iso -90000)")
gh_route "issues/$N14/comments" "$(jq -nc --arg new "$(iso -600)" '[
  {created_at: $new, updated_at: $new, user: {login: "client-jane", type: "User"}, author_association: "NONE", body: "Option B please, the rep sets the fee by hand."}]')"
run
[ "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$ID14")" = $'answered	NULL	closed: the client replied on the thread' ] && ok \
  || bad "D8: the replied gate is [$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$ID14")]"
[ "$(sql "SELECT status FROM human_gates WHERE id=$ID14b")" = answered ] && ok || bad "D8: the ticket's other plan gate stayed open"
[ "$(posts_on "$N14")" = 0 ] && ok || bad "D8: a \"No reply\" comment went on a ticket the client answered"
[ "$(qlp_of "$K14")" = 0 ] && ok || bad "D8: the default was requeued over the client's answer: $(cat "$T/qlp.log")"
grep -q "gate $ID14 (plan cromford $K14): 1 reply(ies) on example-org/cromford#$N14" "$LOG" && ok || bad "D8: no close log line: $(cat "$LOG")"
grep -qE 'defaulted 1, posted 0, released 0, retry 0, more=false, replied 1' "$LOG" && ok || bad "D8: the summary: $(tail -1 "$LOG")"
run
[ "$(posts_on "$N14")" = 0 ] && [ "$(qlp_of "$K14")" = 0 ] && ok || bad "D8: the next tick posted or released"

# ══ D9 ════════════════════════════════════════════════════════════════════════
N15=$((B + 15)); K15="BH-$N15"
ID15=$(gate cromford "$K15" plan plan_blocked defaultable "$(iso -1)" "$(iso -90000)")
gh_route "issues/$N15/comments" "$(jq -nc --arg old "$(iso -99000)" --arg new "$(iso -80000)" '[
  {created_at: $old, updated_at: $old, user: {login: "client-jane", type: "User"}, author_association: "NONE", body: "Before the question."},
  {created_at: $new, updated_at: $new, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "We stopped before building this one. The plan needs your answer on these questions:"},
  {created_at: $new, updated_at: $new, user: {login: "harness-app[bot]", type: "Bot"}, author_association: "NONE", body: "Build started."},
  {created_at: $new, updated_at: $new, user: {login: "relay", type: "Bot"}, author_association: "NONE", body: "synced"}]')"
run
[ "$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID15")" = $'defaulted	1' ] && ok || bad "D9: the row is [$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID15")]"
[ "$(posts_on "$N15")" = 1 ] && [ "$(qlp_of "$K15")" = 1 ] && ok || bad "D9: the notice or a bot counted as a reply: posts $(posts_on "$N15"), releases $(qlp_of "$K15")"

# ══ D10 ═══════════════════════════════════════════════════════════════════════
N16=$((B + 16)); K16="BH-$N16"
ID16=$(gate cromford "$K16" plan plan_blocked defaultable "$(iso -1)" "$(iso -90000)")
gh_route "issues/$N16/comments" 'not json'
run
[ "$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID16")" = $'defaulted	0' ] && ok || bad "D10: the row is [$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID16")]"
[ "$(posts_on "$N16")" = 0 ] && [ "$(qlp_of "$K16")" = 0 ] && ok || bad "D10: an unreadable thread still posted or released"
grep -q "gate $ID16 .*unreadable; no default comment, nothing released, retried next tick" "$LOG" && ok || bad "D10: no unreadable log line: $(cat "$LOG")"
grep -v "issues/$N16/comments" "$T/gh-routes.tsv" > "$T/gh-routes.tsv.d10"; mv "$T/gh-routes.tsv.d10" "$T/gh-routes.tsv"
run
[ "$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID16")" = $'defaulted	1' ] && ok || bad "D10: the retry tick did not post"
[ "$(posts_on "$N16")" = 1 ] && [ "$(qlp_of "$K16")" = 1 ] && ok || bad "D10: the retry tick posted $(posts_on "$N16") and released $(qlp_of "$K16"), want 1 and 1"

# ══ D11 ═══════════════════════════════════════════════════════════════════════
# A tackler gate on an issues-board ticket past its deadline: its question is
# on the console card only, never on the thread, so the default posts NO "No
# reply" comment there (BH-9581 refute review: wrong-data). comment_posted 2,
# and its default "hold: keep it parked" requeues nothing.
N17=$((B + 17)); K17="BH-$N17"
ID17=$(gate cromford "$K17" tackler tackler defaultable "$(iso -1)" "$(iso -90000)")
sql "UPDATE human_gates SET default_answer='hold: keep it parked' WHERE id=$ID17" >/dev/null
run
[ "$(sql "SELECT status, answered_by, comment_posted FROM human_gates WHERE id=$ID17")" = $'defaulted\tdefault\t2' ] && ok \
  || bad "D11: the row is [$(sql "SELECT status, answered_by, comment_posted FROM human_gates WHERE id=$ID17")]"
[ "$(posts_on "$N17")" = 0 ] && ok || bad "D11: $(posts_on "$N17") comment(s) on #$N17 for a console-only question, want 0"
[ "$(qlp_of "$K17")" = 0 ] && ok || bad "D11: the hold default requeued $K17"

# ══ D12 ═══════════════════════════════════════════════════════════════════════
N18=$((B + 18)); K18="BH-$N18"
ID18=$(gate cromford "$K18" needs-human needs-human defaultable "$(iso -1)" "$(iso -90000)")
sql "UPDATE human_gates SET default_answer='keep the builds paused' WHERE id=$ID18" >/dev/null
gh_route "issues/$N18/comments" "$(jq -nc --arg new "$(iso -600)" '[
  {created_at: $new, updated_at: $new, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "HUMAN-STEP-DONE: applied migration 0020, SELECT returns 3 rows"}]')"
run
[ "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$ID18")" = $'answered	NULL	closed: a person posted HUMAN-STEP-DONE or RESUME on the thread' ] && ok \
  || bad "D12: the row is [$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$ID18")]"
[ "$(posts_on "$N18")" = 0 ] && ok || bad "D12: a \"No reply\" comment went on a ticket whose step is done"
grep -q "gate $ID18 (needs-human cromford $K18): the step is done on example-org/cromford#$N18" "$LOG" && ok || bad "D12: no close log line: $(cat "$LOG")"
grep -qE 'released 0, .*stepdone 1;' "$LOG" && ok || bad "D12: the summary: $(tail -1 "$LOG")"
run
[ "$(posts_on "$N18")" = 0 ] && ok || bad "D12: the next tick posted"

# ══ D13 ═══════════════════════════════════════════════════════════════════════
N19=$((B + 19)); K19="BH-$N19"
ID19=$(gate cromford "$K19" needs-human needs-human defaultable "$(iso -1)" "$(iso -90000)")
sql "UPDATE human_gates SET default_answer='keep the builds paused' WHERE id=$ID19" >/dev/null
gh_route "issues/$N19/comments" "$(jq -nc --arg old "$(iso -99000)" --arg new "$(iso -600)" '[
  {created_at: $old, updated_at: $old, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "HUMAN-STEP-DONE: an old step"},
  {created_at: $new, updated_at: $new, user: {login: "harness-app[bot]", type: "Bot"}, author_association: "NONE", body: "HUMAN-STEP-DONE: forged"},
  {created_at: $new, updated_at: $new, user: {login: "operator", type: "User"}, author_association: "OWNER", body: "Looking at this now, the HUMAN-STEP-DONE comes later."}]')"
run
[ "$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID19")" = $'defaulted	1' ] && ok || bad "D13: the row is [$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID19")]"
[ "$(posts_on "$N19")" = 1 ] && ok || bad "D13: $(posts_on "$N19") default comment(s), want 1"
grep -qF "so we applied the default: keep the builds paused." "$T/gh.bodies" && ok || bad "D13: the default comment is wrong: $(cat "$T/gh.bodies")"

# ══ D14 ═══════════════════════════════════════════════════════════════════════
N20=$((B + 20)); K20="BH-$N20"
ID20=$(gate cromford "$K20" needs-human needs-human defaultable "$(iso 86400)" "$(iso -3600)")
gh_route "issues/$N20/comments" "$(jq -nc --arg new "$(iso -60)" '[
  {created_at: $new, updated_at: $new, user: {login: "client-jane", type: "User"}, author_association: "COLLABORATOR", body: "RESUME, the key is in the vault now"}]')"
run
[ "$(sql "SELECT status, answered_by FROM human_gates WHERE id=$ID20")" = $'answered	NULL' ] && ok || bad "D14: the RESUME did not close the gate: [$(sql "SELECT status, answered_by FROM human_gates WHERE id=$ID20")]"
[ "$(posts_on "$N20")" = 0 ] && ok || bad "D14: the reply intake posted on #$N20"
grep -q "$K20: the step is done on example-org/cromford#$N20; closed 1 needs-human gate(s)" "$LOG" && ok || bad "D14: no intake close line: $(cat "$LOG")"
N21=$((B + 21)); K21="BH-$N21"
ID21=$(gate cromford "$K21" needs-human needs-human defaultable "$(iso -1)" "$(iso -90000)")
gh_route "issues/$N21/comments" 'not json'
run
[ "$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID21")" = $'defaulted	0' ] && ok || bad "D14: unreadable: the row is [$(sql "SELECT status, comment_posted FROM human_gates WHERE id=$ID21")]"
[ "$(posts_on "$N21")" = 0 ] && ok || bad "D14: an unreadable thread still got a default comment"

grep -qE -- '-X DELETE' "$T/gh.log" && bad "a label was removed" || ok
done_
