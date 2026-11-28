#!/bin/bash
# tests/human-gate-digest.bh-9559-test.sh — BH-9581 (BH-9559 part B section
# 3): the "Open questions for you" section of bin/daily-digest.sh and the
# console reply `Gate g-<id> …` in bin/unblock-reply.sh, both run as the lanes
# run them, against the REAL jobs worker (tests/lib/human-gate-harness.sh).
#
#   G1 1 irreversible + 2 defaultable gates: irreversible first with its age,
#      then each defaultable gate with its recommended answer, default,
#      deadline and `Gate g-<id> 1`
#   G2 one archie-tg-send.sh call, 0 lane-alert calls
#   G3 GET /api/human-gates/open answers 404: no section, one note, the digest
#      is still sent
#   G4 human_gate.digest.enabled=0: no section
#   P1 an owner sends the digest's own `Gate g-<id> 1` line: answered by
#      console with the recommended answer, the answer posted on the ticket
#      thread (bin/trk) BEFORE hg_release requeues the plan lane once, because
#      the planner reads the thread (BH-9581 refute review); P1b the post
#      fails: no requeue, one alert line, the reply says so
#   P2 a second reply: "already answered", 0 releases
#   P3 a non-owner: 0 HTTP calls
#   P6 `Tackler u-abc123 1` still takes the Tackler path; the grammar's near
#      misses are not a reply
#   P8 an owner's `Tackler <card> hold` on a U14-ASK card closes the tackler
#      gate of that ticket (and only it), and the digest stops listing it
#      (BH-9581 refute review: the sweep defaulted an answered gate)
#   G5 a needs-human gate's digest line offers `Gate g-<id> done: <what you
#      did>` or `HUMAN-STEP-DONE: <what you did>` on the ticket, never the
#      one-tap `Gate g-<id> 1` (BH-9581 r2)
#   P9 a needs-human gate: `Gate g-<id> 1` stores a note, 0 releases, the reply
#      names the done: form, 0 POST; `Gate g-<id> done: rotated the key`
#      through the real unblock-reply.sh posts ONE tagged HUMAN-STEP-DONE:
#      comment, closes the gate, and the reply says `HUMAN-STEP-DONE is
#      posted`; the same reply again is `already answered`, 0 POST
#   P7 a conductor gate: `Gate g-<id> 1`, a "no" and a "yes" each store the
#      answer, the row stays open, no label; with no conductor on this box no
#      keyed re-check starts, so 0 releases (BH-9581 review)
#   G6 a conductor gate's digest line names the next step and offers a note
#      form, never `Gate g-<id> 1`
# Run from anywhere (exit 0 = pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/human-gate-harness.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
done_() { echo "human-gate-digest: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit $?; }

hgh_setup bin/daily-digest.sh bin/unblock-reply.sh; rc=$?
[ "$rc" = 3 ] && { echo "human-gate-digest: SKIPPED, no jq or no node:sqlite"; exit 0; }
[ "$rc" = 0 ] || { bad "setup failed"; done_; }
B=9559 # fixed (D48): each run has its own scratch DB
NOON=$(date -u -d 'today 12:00' +%s)
# digest <days-back> — one digest run for a day nobody has sent yet; the sent text in $T/digest.txt.
digest() {
  : > "$T/tg.log"; : > "$T/alert.log"
  DAILY_DIGEST_NOW=$((NOON - $1 * 86400)) bash "$H/bin/daily-digest.sh" >"$T/dd.out" 2>&1; DRC=$?
  cp "$T/tg.log" "$T/digest.txt"
}
section() { sed -n '/^Open questions for you/,/^$/p' "$T/digest.txt"; }

# ══ G1-G2 ═════════════════════════════════════════════════════════════════════
KI="BH-$((B + 1))"; KD1="BH-$((B + 2))"; KD2="BH-$((B + 3))"
IDD1=$(gate cromford "$KD1" plan plan_blocked defaultable "$(iso 7200)" "$(iso -3600)")
IDI=$(gate cromford "$KI" plan plan_blocked irreversible "$(iso 3600)" "$(date -u -d "@$((NOON - 3*86400 - 4*3600))" +%Y-%m-%dT%H:%M:%SZ)")
IDD2=$(gate cromford "$KD2" tackler tackler defaultable "$(iso 9000)" "$(iso -60)")
digest 0
[ "$DRC" = 0 ] && ok || bad "G1: rc $DRC: $(cat "$T/dd.out")"
SEC=$(section)
[ "$(head -1 <<<"$SEC")" = "Open questions for you (3)" ] && ok || bad "G1: the heading is [$(head -1 <<<"$SEC")] in [$(cat "$T/digest.txt")]"
L2=$(sed -n 2p <<<"$SEC"); L3=$(sed -n 3p <<<"$SEC"); L4=$(sed -n 4p <<<"$SEC")
grep -qF -- "- cromford $KI (plan, plan_blocked), open 3d 4h, no default: Question for $KI plan? Recommended: the recommended answer. Reply \`Gate g-$IDI 1\`" <<<"$L2" \
  && ok || bad "G1: line 1 is not the irreversible gate with its age: [$L2]"
DL1=$(sql "SELECT deadline_at FROM human_gates WHERE id=$IDD1")
grep -qF -- "- cromford $KD1 (plan): Question for $KD1 plan? Recommended: the recommended answer. Default: the default answer at ${DL1:0:10} ${DL1:11:5} UTC. Reply \`Gate g-$IDD1 1\`." <<<"$L3" \
  && ok || bad "G1: line 2 is not the oldest defaultable gate: [$L3]"
grep -qF "Reply \`Gate g-$IDD2 1\`." <<<"$L4" && ok || bad "G1: line 3 is not the newer defaultable gate: [$L4]"
[ "$(grep -c . "$T/tg.log")" -ge 1 ] && [ "$(grep -c 'daily-digest:' "$T/tg.log")" = 1 ] && ok || bad "G2: archie-tg-send.sh calls: $(grep -c 'daily-digest:' "$T/tg.log"), want 1"
[ -s "$T/alert.log" ] && bad "G2: lane-alert.sh was called: $(cat "$T/alert.log")" || ok

# ══ G3 ════════════════════════════════════════════════════════════════════════
touch "$T/route404.open?order=digest"
digest 1
rm -f "$T/route404.open?order=digest"
[ "$(grep -c 'daily-digest:' "$T/tg.log")" = 1 ] && ok || bad "G3: the digest was not sent: $(cat "$T/dd.out")"
grep -q 'Open questions' "$T/digest.txt" && bad "G3: a 404 still gave a section" || ok
grep -q 'human-gates: GET /api/human-gates/open answered 404' "$H/logs/daily-digest.notes.log" && ok || bad "G3: no 404 note"

# ══ G4 ════════════════════════════════════════════════════════════════════════
setrow human_gate.digest.enabled 0
digest 2
[ "$(grep -c 'daily-digest:' "$T/tg.log")" = 1 ] && ok || bad "G4: the digest was not sent"
grep -q 'Open questions' "$T/digest.txt" && bad "G4: flag 0 still gave a section" || ok
setrow human_gate.digest.enabled 1

# ══ P1-P3, P6 the console reply ═══════════════════════════════════════════════
export BOX_CHAT_OWNERS="telegram:operator=operator@example.com"
reply() { # reply <user> <text> -> the reply in $OUT, rc in RRC
  UNBLOCK_TRANSPORT=telegram UNBLOCK_FROM_USER="$1" UNBLOCK_CMD_ID="cmd-$(hgh_seq)" \
    bash "$H/bin/unblock-reply.sh" intercept "$2" >"$T/reply.out" 2>>"$T/ur.err"; RRC=$?
  OUT=$(cat "$T/reply.out")
}
ONE_TAP=$(grep -oE "Gate g-$IDD1 1" <<<"$L3")
: > "$T/qlp.log"
reply operator "[telegram: from operator]"$'\n'"$ONE_TAP"
[ "$RRC" = 0 ] && grep -q "^Gate: recorded your answer for g-$IDD1. 1 of 1 release(s) ran.$" <<<"$OUT" && ok || bad "P1: rc $RRC [$OUT] $(tail -2 "$T/ur.err")"
[ "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$IDD1")" = $'answered\tconsole\tthe recommended answer' ] && ok \
  || bad "P1: the row is [$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$IDD1")]"
[ "$(grep -c " $KD1 " "$T/qlp.log")" = 1 ] && grep -q 'human-gate answer (plan): the recommended answer' "$T/qlp.log" && ok || bad "P1: the plan lane did not requeue once: [$(cat "$T/qlp.log")]"
# P1 the answer reaches the planner (BH-9581 refute review, data-loss): the
# planner reads the ticket thread, not the queue line, so the console answer
# is posted on the ticket (bin/trk, the tracker seam) BEFORE the requeue, with
# the gate id, the answer and the question.
NKD1="${KD1#BH-}"
[ "$(grep -c . "$T/trk.log")" = 1 ] && grep -qx "comment cromford $NKD1 --body-file .*" "$T/trk.log" && ok \
  || bad "P1: want one bin/trk comment on cromford $NKD1: [$(cat "$T/trk.log")]"
grep -qF "Answer to the open question (gate g-$IDD1), given on the team console: the recommended answer" "$T/trk.bodies" \
  && grep -qF "The question was: Question for $KD1 plan?" "$T/trk.bodies" && ok || bad "P1: the thread comment is [$(cat "$T/trk.bodies")]"
[ "$(sed -n 1p "$T/order.log" | cut -d' ' -f1)" = trk ] && [ "$(sed -n 2p "$T/order.log" | cut -d' ' -f1)" = qlp ] && ok \
  || bad "P1: the post did not come before the requeue: [$(cat "$T/order.log")]"
reply operator "gate: g-$IDD1 something else"
grep -q "^Gate: g-$IDD1 is already answered" <<<"$OUT" && ok || bad "P2: [$OUT]"
[ "$(grep -c " $KD1 " "$T/qlp.log")" = 1 ] && ok || bad "P2: a second reply released again"
N0=$(grep -c . "$T/req.log")
reply mallory "Gate g-$IDI applied"
grep -q '^Gate: only an owner' <<<"$OUT" && ok || bad "P3: [$OUT]"
[ "$(grep -c . "$T/req.log")" = "$N0" ] && ok || bad "P3: a non-owner made HTTP calls"
[ "$(sql "SELECT status FROM human_gates WHERE id=$IDI")" = open ] && ok || bad "P3: a non-owner answered the gate"
# An owner's text answer on an irreversible plan gate: the console releases it.
reply operator "Gate g-$IDI I applied the migration"
[ "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$IDI")" = $'answered\tconsole\tI applied the migration' ] && ok || bad "P1: a text answer: [$OUT]"
grep -q 'human-gate answer (plan): I applied the migration' "$T/qlp.log" && ok || bad "P1: the text answer did not requeue: [$(cat "$T/qlp.log")]"
grep -qF "given on the team console: I applied the migration" "$T/trk.bodies" && ok || bad "P1: the text answer was not posted on the thread: [$(cat "$T/trk.bodies")]"
# P1b the thread post fails: the gate keeps the answer, nothing is requeued
# (a requeue without the answer re-asks the client), one alert line names the
# answer, and the owner's reply says what to do.
KF="BH-$((B + 11))"; IDF=$(gate cromford "$KF" plan plan_blocked defaultable "$(iso 7200)" "$(iso -60)")
touch "$T/trk-fail"; : > "$T/alert.log"
reply operator "Gate g-$IDF use the flag"
rm -f "$T/trk-fail"
grep -qF "Gate: recorded your answer for g-$IDF. 0 of 1 release(s) ran. Your answer could not be posted on the $KF thread, so $KF was not planned again." <<<"$OUT" \
  && ok || bad "P1b: the reply is [$OUT]"
[ "$(sql "SELECT status, answer FROM human_gates WHERE id=$IDF")" = $'answered\tuse the flag' ] && ok || bad "P1b: the row is [$(sql "SELECT status, answer FROM human_gates WHERE id=$IDF")]"
[ "$(grep -c " $KF " "$T/qlp.log")" = 0 ] && ok || bad "P1b: a failed post still requeued: [$(grep " $KF " "$T/qlp.log")]"
[ "$(grep -c "human-gate-plan-post-cromford-$KF.*not posted on ticket $((B + 11)).*use the flag" "$T/alert.log")" = 1 ] && ok \
  || bad "P1b: want one alert line: [$(cat "$T/alert.log")]"
# P7 a conductor gate (BH-9581 review): no answer releases it. The one tap, a
# "no" and a "yes" each store a note, the row stays open, no label is written.
NC=$((B + 10)); IDC=$(gate example-org/demo "PR-$NC" conductor migration-gated irreversible NULL "$(iso -60)")
for a in 1 "no, not applied yet" "yes"; do
  reply operator "Gate g-$IDC $a"
  grep -qF "Gate: recorded your answer for g-$IDC. 0 of 1 release(s) ran. A conductor park lifts when its cause changes, not on an answer, so g-$IDC stays open" <<<"$OUT" \
    && ok || bad "P7: [$a] the reply is [$OUT]"
  want="$a"; [ "$a" = 1 ] && want="the recommended answer"
  [ "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$IDC")" = "open"$'\t'"console"$'\t'"$want" ] && ok \
    || bad "P7: [$a] the row is [$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$IDC")]"
done
grep -q 'labels' "$T/gh.log" && bad "P7: a conductor answer wrote a label: [$(cat "$T/gh.log")]" || ok
N0=$(grep -c . "$T/req.log")
reply operator "Tackler u-abc123 1"
grep -q '^Tackler: ' <<<"$OUT" && ok || bad "P6: the Tackler reply did not take the Tackler path: [$OUT]"
grep -q 'human-gates' <(tail -n +"$((N0 + 1))" "$T/req.log") && bad "P6: the Tackler reply touched a gate" || ok
grep -q 'unblock/decisions' <(tail -n +"$((N0 + 1))" "$T/req.log") && ok || bad "P6: the Tackler reply made no ledger read"
for t in "Gate $IDD2 1" "Gate g-$IDD2" "please Gate g-$IDD2 1" "Gate g-$IDD2 1"$'\n'"and more"; do
  reply operator "$t"
  [ "$RRC" = 1 ] && ok || bad "P6: [$t] was read as a reply (rc $RRC)"
done
[ "$(sql "SELECT status FROM human_gates WHERE id=$IDD2")" = open ] && ok || bad "P6: a near miss answered a gate"
# P8 the owner answers the card's own reply line `Tackler <id> hold` (or 1):
# the answer is recorded on the card AND the tackler gate of that ticket
# closes, so the sweep never defaults an answered gate and the digest stops
# listing it (BH-9581 refute review: wrong-data). A plan gate on the same
# ticket stays open: the close is lane tackler only.
KT="BH-$((B + 12))"; CT="u-9581a$((B % 10))"
IDT=$(gate cromford "$KT" tackler tackler defaultable "$(iso 7200)" "$(iso -60)")
IDTP=$(gate cromford "$KT" plan plan_blocked defaultable "$(iso 7200)" "$(iso -60)")
CARDT=$(jq -nc --arg id "$CT" --arg k "$KT" '{id: $id, subject: ("cromford:" + $k), options: ["plan again", "hold"], lifecycle: {project: "cromford", ticket_key: $k}}')
sql "INSERT INTO unblock_decisions (decision_key,project,subject_kind,subject,stall_class,rule_id,rule_cites,evidence,decision,mode,outcome,card,created_at)
     VALUES ('dk-$KT','cromford','build','cromford:$KT','plan_blocked','U14-ASK','G1','{}','escalate','act','escalated','$CARDT','$(iso -60)') RETURNING id" >/dev/null
reply operator "Tackler $CT hold"
grep -q "^Tackler: recorded hold for $CT" <<<"$OUT" && ok || bad "P8: the reply is [$OUT] $(tail -2 "$T/ur.err")"
[ "$(sql "SELECT outcome, answer FROM unblock_decisions WHERE decision_key='dk-$KT'")" = $'answered\thold' ] && ok \
  || bad "P8: the card is [$(sql "SELECT outcome, answer FROM unblock_decisions WHERE decision_key='dk-$KT'")]"
[ "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$IDT")" = $'answered\tNULL\tclosed: answered hold on card '"$CT" ] && ok \
  || bad "P8: the tackler gate is [$(sql "SELECT status, answered_by, answer FROM human_gates WHERE id=$IDT")]"
[ "$(sql "SELECT status FROM human_gates WHERE id=$IDTP")" = open ] && ok || bad "P8: the close reached the plan gate of $KT"
digest 5
grep -qF "g-$IDT" <<<"$(section)" && bad "P8: the digest still lists the answered tackler gate g-$IDT" || ok

# ══ G5 ════════════════════════════════════════════════════════════════════════
KN="BH-$((B + 9))"
IDN=$(gate cromford "$KN" needs-human needs-human defaultable "$(iso 7200)" "$(iso -60)")
digest 3
LN=$(section | grep -F "(needs-human)")
grep -qF "Reply \`Gate g-$IDN done: <what you did>\`, or post \`HUMAN-STEP-DONE: <what you did>\` on the ticket." <<<"$LN" && ok || bad "G5: the needs-human line is [$LN]"
grep -qF "Gate g-$IDN 1" <<<"$LN" && bad "G5: the needs-human line offers the one-tap 1: [$LN]" || ok
# ══ P9 ════════════════════════════════════════════════════════════════════════
export HARNESS_SELF_APPS="cromford cromford-builders"
NSLUG=$("$DIR/bin/fleet-conf.sh" cromford repo)
NN=${KN#BH-}
gh_route "issues/$NN/comments?per_page=100&page=1" '[{"id":1,"body":"NEEDS-HUMAN: rotate the key\n<!-- nh-fp:ab12 -->","created_at":"2026-11-20T00:00:00Z","html_url":"u","user":{"login":"cromford-builders[bot]","type":"Bot"}}]'
: > "$T/gh.log"; : > "$T/gh.bodies"
reply operator "Gate g-$IDN 1"
grep -qF "Gate: recorded your answer for g-$IDN. 0 of 1 release(s) ran. To lift the pause on $KN, answer: Gate g-$IDN done: <what you did>." <<<"$OUT" \
  && ok || bad "P9: [1] the reply is [$OUT]"
[ "$(sql "SELECT status, answered_by FROM human_gates WHERE id=$IDN")" = $'open\tconsole' ] && ok \
  || bad "P9: [1] the row is [$(sql "SELECT status, answered_by FROM human_gates WHERE id=$IDN")]"
grep -q -- '-X POST' "$T/gh.log" && bad "P9: the one-tap 1 posted on GitHub: [$(cat "$T/gh.log")]" || ok
reply operator "Gate g-$IDN done: rotated the key"
grep -qF "Gate: recorded your answer for g-$IDN. 1 of 1 release(s) ran. HUMAN-STEP-DONE is posted on $KN; the pause lifts on the next read." <<<"$OUT" \
  && ok || bad "P9: [done:] the reply is [$OUT] $(tail -3 "$T/ur.err" 2>/dev/null)"
[ "$(grep -c -- "-X POST repos/$NSLUG/issues/$NN/comments" "$T/gh.log")" = 1 ] && ok || bad "P9: want 1 POST: [$(cat "$T/gh.log")]"
PB9=$(tail -1 "$T/gh.bodies" | jq -r '.body' 2>/dev/null)
[ "$(head -1 <<<"$PB9")" = "HUMAN-STEP-DONE: rotated the key" ] && grep -qF "<!-- hg-done:g-$IDN -->" <<<"$PB9" && ok || bad "P9: the posted body is [$PB9]"
[ "$(sql "SELECT status FROM human_gates WHERE id=$IDN")" = answered ] && ok || bad "P9: the gate did not close: [$(sql "SELECT status, answer FROM human_gates WHERE id=$IDN")]"
reply operator "Gate g-$IDN done: rotated the key"
grep -qF "Gate: g-$IDN is already answered." <<<"$OUT" && ok || bad "P9: the second reply is [$OUT]"
[ "$(grep -c -- '-X POST' "$T/gh.log")" = 1 ] && ok || bad "P9: the second reply posted again"
grep -q 'human-step-done' "$H/state/ticket-stage/cromford.tsv" 2>/dev/null && bad "P9: a gate answer wrote a human-step-done row" || ok

# ══ G6 ════════════════════════════════════════════════════════════════════════
digest 4
LC=$(section | grep -F "PR-$NC (conductor")
grep -qF -- "- example-org/demo PR-$NC (conductor, migration-gated), open " <<<"$LC" && grep -qF "Next step: the recommended answer. The park lifts when its cause changes. Note: \`Gate g-$IDC <note>\`." <<<"$LC" \
  && ok || bad "G6: the conductor line is [$LC]"
grep -qF "Gate g-$IDC 1" <<<"$LC" && bad "G6: the conductor line offers the one-tap 1: [$LC]" || ok
done_
