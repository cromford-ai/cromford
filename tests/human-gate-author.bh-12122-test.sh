#!/bin/bash
# tests/human-gate-author.bh-12122-test.sh — BH-12122: bin/human-gate-sweep.sh
# closes a needs-human gate only on a TRUSTED author's HUMAN-STEP-DONE: or
# RESUME. Before, any person who could comment closed it. Run the way cron runs
# it, against the REAL jobs worker (tests/lib/human-gate-harness.sh).
#
#   G1 OWNER, MEMBER, COLLABORATOR (and lower-case `owner`) close an open gate,
#      with HUMAN-STEP-DONE: and with RESUME
#   G2 NONE, FIRST_TIMER, FIRST_TIME_CONTRIBUTOR, MANNEQUIN, a user named like
#      our App, a MEMBER bot and an OWNER's mid-line word close nothing; an
#      outsider's gate past its deadline gets its default once; no permission read
#   G3 CONTRIBUTOR or an absent association: write closes, read does not; two
#      words from one login are one permission read
#   G4 past the deadline, permission unreadable: defaulted, comment_posted 0, no
#      comment, one log line; readable on the next tick: the gate closes
#   G5 an open gate, permission unreadable (failed read, empty read): open, one
#      log line, stepdone 0; readable on the next tick: closed
#   G6 an owner's NEEDS-HUMAN, then an outsider's RESUME: the gate stays open
#      and hold_classify on the same thread answers held
#   G7 an owner's done beside an unreadable author's done: the gate closes, on
#      both call sites
#   G8 the ANSWER: read still runs on a thread whose done word is not known
# No network: gh is a PATH stub that fails on an unseeded permission path.
# Fixture times only. Run from anywhere (exit 0 = pass).
# hub-load: the sweep posts its closes with bin/jobs-client.sh, run as cron runs it
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/human-gate-harness.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3] got [$2]"; fi; }
done_() { echo "human-gate-author: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit $?; }

hgh_setup bin/human-gate-sweep.sh; rc=$?
[ "$rc" = 3 ] && { echo "human-gate-author: SKIPPED, no jq or no node:sqlite"; exit 0; }
[ "$rc" = 0 ] || { bad "setup failed"; done_; }
printf 'cromford example-org/cromford - - 3 box 192.0.2.1\n' > "$T/fleet.conf"
export FLEET_CONF="$T/fleet.conf" HARNESS_SELF_APPS="cromford"
# The permission read: $T/perm/<login> holds the word, no file = a failed read.
# Every other call goes to the rig's gh.
mkdir -p "$T/perm"
mv "$T/fakebin/gh" "$T/fakebin/gh-rig"
cat > "$T/fakebin/gh" <<'SH'
#!/bin/bash
case "$*" in
  *"/collaborators/"*"/permission"*)
    printf '%s\n' "$*" >> "$HG_T/perm.log"
    l=$(printf '%s' "$*" | sed -E 's#.*/collaborators/([^/]+)/permission.*#\1#')
    [ -f "$HG_T/perm/$l" ] || exit 1
    cat "$HG_T/perm/$l"; exit 0 ;;
esac
exec "$(dirname "$0")/gh-rig" "$@"
SH
chmod +x "$T/fakebin/gh"
printf 'write\n' > "$T/perm/fixture-private"
printf 'write\n' > "$T/perm/fixture-old"
printf 'read\n'  > "$T/perm/fixture-reader"
: > "$T/perm/fixture-empty"
: > "$T/perm.log"

SWEEP="$H/bin/human-gate-sweep.sh"
LOG="$H/logs/human-gate-sweep.log"
run() { : > "$LOG"; : > "$T/perm.log"; bash "$SWEEP" >"$T/run.out" 2>&1; RRC=$?; }
posts_on() { grep -c -- "-X POST repos/example-org/cromford/issues/$1/comments" "$T/gh.log"; }
nlog() { grep -cF -- "$1" "$LOG"; }
setrow human_gate.sweep_epoch 2026-01-01T00:00:00Z
setrow human_gate.reply_scan_max 200

ASK=2026-11-12T00:00:00Z; PAST=2026-11-13T00:00:00Z; FUTURE=2099-01-01T00:00:00Z
T2=2026-12-02T00:00:00Z
# C <association|-> <login> <type> <body> — one REST comment, after the ask.
C() {
  jq -nc --arg a "$1" --arg l "$2" --arg t "$3" --arg b "$4" --arg at "$T2" '
    {id: 1, body: $b, created_at: $at, updated_at: $at, user: {login: $l, type: $t}}
    + (if $a == "-" then {} else {author_association: $a} end)'
}
L() { local IFS=,; printf '[%s]' "$*"; }
# nh <issue> <deadline> <comments-json> — one needs-human gate and its thread.
nh() { gate cromford "BH-$1" needs-human needs-human defaultable "$2" "$ASK" >/dev/null; gh_route "issues/$1/comments" "$3"; }
st() { sql "SELECT status, comment_posted FROM human_gates WHERE key='BH-$1'" | tr '\t' ':'; }
DONE="HUMAN-STEP-DONE: the key is set"
retire() { sql "UPDATE human_gates SET status='answered' WHERE status='open' RETURNING id" >/dev/null; }

# ══ G1, G2, G3: open gates ════════════════════════════════════════════════════
n=100
CLOSES="" STAYS=""
closes() { n=$((n + 1)); nh "$n" "$FUTURE" "$(L "$2")"; CLOSES="$CLOSES$n|$1"$'\n'; }
stays()  { n=$((n + 1)); nh "$n" "$FUTURE" "$(L "$2")"; STAYS="$STAYS$n|$1"$'\n'; }
verdicts() {
  local k lab
  while IFS='|' read -r k lab; do [ -n "$k" ] && eq "$lab closes" "$(st "$k" | cut -d: -f1)" answered; done <<<"$CLOSES"
  while IFS='|' read -r k lab; do [ -n "$k" ] && eq "$lab stays open" "$(st "$k" | cut -d: -f1)" open; done <<<"$STAYS"
}
for a in OWNER MEMBER COLLABORATOR owner; do
  closes "G1 $a done"   "$(C "$a" fixture-maintainer User "$DONE")"
  closes "G1 $a RESUME" "$(C "$a" fixture-maintainer User "RESUME, the key is in the vault")"
done
for a in NONE FIRST_TIMER FIRST_TIME_CONTRIBUTOR MANNEQUIN; do
  stays "G2 $a done"   "$(C "$a" fixture-outsider User "$DONE")"
  stays "G2 $a RESUME" "$(C "$a" fixture-outsider User RESUME)"
done
stays "G2 a user named like our App" "$(C NONE cromford User "$DONE")"
stays "G2 a bot with MEMBER"         "$(C MEMBER 'relay[bot]' Bot "$DONE")"
stays "G2 an owner's mid-line word"  "$(C OWNER fixture-maintainer User "Looking now, the HUMAN-STEP-DONE: comes later")"
run
eq "G1 rc" "$RRC" 0
verdicts
eq "G2 no permission read for a settled association" "$(wc -l < "$T/perm.log" | tr -d ' ')" 0
eq "G2 an outsider's gate writes no line" "$(grep -c fixture-outsider "$LOG")" 0
retire # each later tick reads its own threads only

CLOSES="" STAYS=""
closes "G3 CONTRIBUTOR with write"        "$(C CONTRIBUTOR fixture-private User "$DONE"),$(C CONTRIBUTOR fixture-private User RESUME)"
closes "G3 absent association with write" "$(C - fixture-old User RESUME)"
stays  "G3 CONTRIBUTOR with read"         "$(C CONTRIBUTOR fixture-reader User "$DONE")"
run
verdicts
eq "G3 two words from one login are one read" "$(grep -c fixture-private "$T/perm.log")" 1
eq "G3 the read names the ticket's repo" "$(grep -c 'repos/example-org/cromford/collaborators/fixture-old/permission' "$T/perm.log")" 1
eq "G3 a known reader writes no line" "$(grep -c fixture-reader "$LOG")" 0
retire

# ══ G2 past the deadline: the default, once, as on a silent thread ════════════
nh 201 "$PAST" "$(L "$(C NONE fixture-outsider User "$DONE")")"
run
eq "G2 deadline: defaulted" "$(st 201)" "defaulted:1"
eq "G2 deadline: one comment" "$(posts_on 201)" 1
eq "G2 deadline: no permission read" "$(wc -l < "$T/perm.log" | tr -d ' ')" 0
run
eq "G2 deadline: still one comment after the next tick" "$(posts_on 201)" 1

# ══ G4 ════════════════════════════════════════════════════════════════════════
nh 202 "$PAST" "$(L "$(C CONTRIBUTOR fixture-gone User "$DONE")")"
run
eq "G4 the row waits" "$(st 202)" "defaulted:0"
eq "G4 no comment" "$(posts_on 202)" 0
eq "G4 one line with the login" "$(grep 'BH-202' "$LOG" | grep -c fixture-gone)" 1
eq "G4 one line in all" "$(nlog BH-202)" 1
eq "G4 stepdone 0" "$(grep -cE 'released 0, .*stepdone 0;' "$LOG")" 1
eq "G4 no done line" "$(nlog 'the step is done')" 0
printf 'write\n' > "$T/perm/fixture-gone"
run
eq "G4 readable: closed" "$(st 202 | cut -d: -f1)" answered
eq "G4 readable: no default comment" "$(posts_on 202)" 0
eq "G4 readable: stepdone 1" "$(grep -cE 'stepdone 1;' "$LOG")" 1
rm -f "$T/perm/fixture-gone"

# ══ G5, G8 ════════════════════════════════════════════════════════════════════
nh 203 "$FUTURE" "$(L "$(C - fixture-gone User "$DONE")")"
nh 204 "$FUTURE" "$(L "$(C CONTRIBUTOR fixture-empty User RESUME)")"
run
eq "G5 failed read: open" "$(st 203 | cut -d: -f1)" open
eq "G5 empty read: open" "$(st 204 | cut -d: -f1)" open
eq "G5 failed read: one line" "$(grep 'BH-203' "$LOG" | grep -c fixture-gone)" 1
eq "G5 empty read: one line" "$(grep 'BH-204' "$LOG" | grep -c fixture-empty)" 1
eq "G5 two lines in all" "$(grep -cE 'BH-20[34]' "$LOG")" 2
eq "G5 stepdone 0" "$(grep -cE 'stepdone 0;' "$LOG")" 1
eq "G5 no done line" "$(nlog 'the step is done')" 0
printf 'maintain\n' > "$T/perm/fixture-gone"
printf 'admin\n' > "$T/perm/fixture-empty"
run
eq "G5 readable: closed" "$(st 203 | cut -d: -f1) $(st 204 | cut -d: -f1)" "answered answered"
rm -f "$T/perm/fixture-gone" "$T/perm/fixture-empty"
nh 208 "$FUTURE" "$(L "$(C - fixture-gone User "$DONE")" "$(C OWNER fixture-maintainer User "ANSWER: the key is set")")"
run
# An answer is a note on a needs-human row, which stays open (human-gates-answer.js).
eq "G8 the owner's ANSWER: still answers" "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE key='BH-208'" | tr '\t' ':')" "open:reply:the key is set"

# ══ G6 ════════════════════════════════════════════════════════════════════════
NHC=$(C OWNER fixture-maintainer User "NEEDS-HUMAN: set the key" | jq -c '.created_at="2026-12-01T00:00:00Z" | .updated_at=.created_at')
TH=$(L "$NHC" "$(C NONE fixture-outsider User RESUME)")
nh 205 "$FUTURE" "$TH"
run
eq "G6 the gate stays open" "$(st 205 | cut -d: -f1)" open
ISSUE='{"number":205,"state":"open","title":"BH-205: x","body":"","labels":[{"name":"ai-build"}]}'
HC=$( . "$H/bin/lib/hold.sh"; hold_classify "$ISSUE" "$TH" example-org/cromford ); HRC=$?
eq "G6 hold_classify rc" "$HRC" 1
eq "G6 hold_classify" "${HC%% *}" $'held\thold:waiting-on-human'
retire

# ══ G7 ════════════════════════════════════════════════════════════════════════
BOTH=$(L "$(C - fixture-gone User "$DONE")" "$(C OWNER fixture-maintainer User "$DONE")")
nh 206 "$FUTURE" "$BOTH"
nh 207 "$PAST" "$BOTH"
run
eq "G7 open: closed" "$(st 206 | cut -d: -f1)" answered
eq "G7 past the deadline: closed" "$(st 207 | cut -d: -f1)" answered
eq "G7 no default comment" "$(posts_on 207)" 0
eq "G7 no not-known line" "$(nlog fixture-gone)" 0
done_
