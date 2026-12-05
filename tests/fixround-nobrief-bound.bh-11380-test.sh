#!/bin/bash
# tests/fixround-nobrief-bound.bh-11380-test.sh — a fix round with nothing to
# brief is not queued on the Fly pool every hour on the same head.
#
# THE INCIDENT (2026-12-03/04). 80 fix-round machines in 2 days, 73 of them for
# 2 parks (#11351 queue-ejected-twice: 37; #10753 head-not-reapproved: 36).
# Each round found nothing to brief, zr_nobrief wrote one fix-round-blocked
# attempt (deduped per head), the box answered FIX_RESULT terminal, the head
# gate refused the close ("no real rung ran"), and the next tick queued the
# same round again. bh-10248's park counts only `done` adopts.
#
#   K*   brnb_max / brnb_alert_n: fallbacks, clamps, 0 = off, non-number
#   R*   the REAL br_fix_remote: a head whose record holds a nothing-to-brief
#        attempt queues 0 rows at the bound, ONE NEEDS_HUMAN alert, ONE event,
#        BR_HOLD_PARKED=1, no attempt row; a moved head queues again; knob 2/0
#   D*   the nobrief predicate (brnb_has_nobrief) match / no-match cases
#   E*   the green-at-head eject hold, by reason and CI state
#   G1   queue-ejected-twice green: held with one named reason, one alert
#   Q*   the requeue counter: one warn alert at N queues with no new attempt
#   X*   exit paths: what each one writes and does not write
#   B*   blast radius: 5 ticks, one alert per park
#   S*   status lines only after the fact they name
#   RT1  real zr_nobrief -> real br_fix_adopt (terminal) -> real br_fix_remote
#   W*   wiring: the call sites, the knob rows, the copied green predicate
# Run from anywhere (exit 0 = all pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
FRAG="$DIR/bin/blocked-resolver.d/bh-11380-nobrief-bound.sh"
NNFRAG="$DIR/bin/blocked-resolver.d/bh-10248-nothing-new-park.sh"
ZRFRAG="$DIR/bin/blocked-resolver.d/bh-8328-zero-rung.sh"
DRIVER="$DIR/bin/blocked-resolver.sh"
LANE="$DIR/bin/lib/br/lane.sh"
KD="$DIR/catalog/lanes.d/blocked-resolver.knobs.d"
[ -f "$FRAG" ] || echo "note: $FRAG does not exist (merge base): the cases below run against the driver alone"

HB="$T/hub"; mkdir -p "$HB/rec" "$HB/bin" "$HB/box"
CK=tproj-TP-9
PR=https://github.com/o/tproj/pull/93
HA=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
HBB=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
NB="nothing to brief a fix round with (no posted findings, no conflict, no readable failing job): the round did not start, no rung counted"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.log"\n' "$HB" > "$HB/bin/lane-alert.sh"
printf '#!/bin/bash\necho box-small\n' > "$HB/bin/box-for.sh"
chmod +x "$HB/bin/lane-alert.sh" "$HB/bin/box-for.sh"
lift() { awk -v n="$1" '$0 ~ "^"n"\\(\\) \\{" {f=1} f{print} f&&/^}/{exit}' "$2"; }
{ lift br_fix_remote "$DRIVER"; lift br_fix_adopt "$DRIVER"; lift br_hop_labels "$LANE"; } > "$HB/driver.sh"
[ "$(grep -c '^br_fix_remote() {\|^br_fix_adopt() {\|^br_hop_labels() {' "$HB/driver.sh")" = 3 ] && ok || bad "F1 br_fix_remote / br_fix_adopt / br_hop_labels could not be lifted"
cat > "$HB/stubs.sh" <<EOF
H="$HB"; ST="$HB/st"; REPOS="$HB/repos"; LOG="$HB/br.log"; OBSERVE=0
STAMP() { printf '2026-12-04T00:00:00Z'; }
say() { printf '%s\n' "\$*" >> "$HB/say.log"; }
br_load() { cat "$HB/rec/\$2.json" 2>/dev/null || echo '{}'; }
br_save() { [ -f "$HB/rec-ro" ] && return 1; printf '%s\n' "\$3" > "$HB/rec/\$2.json"; }
br_json_edit() { [ -f "$HB/rec-ro" ] && return 1; local p="\$1" k="\$2" f="\$3" c; shift 3; c=\$(br_load "\$p" "\$k" | jq -c "\$@" "\$f") && [ -n "\$c" ] && br_save "\$p" "\$k" "\$c"; }
br_event() { printf '%s\n' "\$*" >> "$HB/events.log"; }
fix_round_adopt() { return 0; }
br_fix_terminal() { printf '%s\n' "\$*" >> "$HB/terminal.log"; }
br_fix_terminal_word() { printf 'PARK'; }
mc_slug_of_url() { printf 'o/tproj'; }
mc_num_of_url() { printf '%s' "\${1##*/}"; }
mc_pr_live_head() { printf '%s\n' "\$*" >> "$HB/live-reads.log"; [ -f "$HB/live-fail" ] && return 1; cat "$HB/live"; }
mc_ci_state() { printf '%s\n' "\$*" >> "$HB/ci-reads.log"; cat "$HB/ci" 2>/dev/null || printf none; }
mc_queue_batch_only() { [ -f "$HB/batch-only" ]; }
br_queue_batch() { cat "$HB/batch" 2>/dev/null || printf 'none -'; }
is_hub_box() { return 1; }
br_hop_record() { br_load "\$1" "\$2"; }
fix_round_enqueue() {
  [ -f "$HB/enq-fail" ] && return 1
  if [ -f "$HB/enq-dup" ]; then printf '{"id":5,"duplicate":true,"status":"claimed"}'; return 0; fi
  printf '%s\n' "\$*" >> "$HB/enqueue.log"; printf '{"id":5}'
}
EOF
RESET() { # RESET <attempts-json> [live-head] — a fresh hub record and fresh logs
  rm -f "$HB"/rec/*.json "$HB/rec-ro" "$HB/live-fail" "$HB/batch-only" "$HB/batch" "$HB/enq-fail" "$HB/enq-dup" "$HB/hold"
  for f in say events alerts enqueue live-reads ci-reads terminal; do : > "$HB/$f.log"; done
  printf none > "$HB/ci"
  jq -nc --argjson a "${1:-[]}" --arg u "$PR" '{project:"tproj",fixrounds:0,attempts:$a,sup_pr:$u}' > "$HB/rec/$CK.json"
  printf '%s' "${2:-$HA}" > "$HB/live"
}
# nb_att [head] [detail] [action] — one attempt as zr_nobrief writes it
nb_att() { jq -nc --arg h "${1-$HA}" --arg d "${2:-$NB}" --arg a "${3:-fix-round-blocked}" --arg u "$PR" \
  '{at:"2026-12-03T00:00:00Z",action:$a,reason:"head-not-reapproved",detail:$d,url:$u} + (if $h == "" then {} else {head:$h} end)'; }
NBREC() { RESET "[{\"action\":\"fix-round\"},$(nb_att "$@")]"; }
HUB() { # HUB <fn> <args...> — stubs + fragments + lifted driver functions, a clean shell
  ( unset BR_FIX_NOBRIEF_MAX BR_FIX_REQUEUE_ALERT_N BR_FIX_NOTHING_NEW_MAX BR_HOP_RUNG BRNB_HEAD
    for e in ${HUBENV:-}; do export "${e?}"; done
    bash -c '. "$1"; for f in "$2" "$3" "$4"; do [ -f "$f" ] && . "$f"; done; . "$5"; HOLDF=$6; shift 6
      BR_HOLD_PARKED=0; "$@"; rc=$?; printf "%s" "$BR_HOLD_PARKED" > "$HOLDF"; exit $rc' \
      _ "$HB/stubs.sh" "$ZRFRAG" "$NNFRAG" "$FRAG" "$HB/driver.sh" "$HB/hold" "$@" )
}
REC() { jq -r "$1" "$HB/rec/$CK.json" 2>/dev/null; }
REMOTE() { # REMOTE <reason> [times] — the real br_fix_remote, n ticks
  local i; for i in $(seq 1 "${2:-1}"); do HUB br_fix_remote tproj "$CK" "$1" "$PR" - - "$CK" 0 >/dev/null 2>&1; done; }
NQ() { grep -c . "$HB/enqueue.log"; }
NA() { grep -c . "$HB/alerts.log"; }
HOLD() { cat "$HB/hold" 2>/dev/null; }
HN() { HUB brnb_has_nobrief "$(cat "$HB/rec/$CK.json")" "${1:-$HA}" >/dev/null 2>&1 && echo yes || echo no; }

# K — the knobs
K() { HUBENV="${2:-}" HUB "$1" 2>/dev/null; }
[ "$(K brnb_max)" = 1 ] && ok || bad "K1 BR_FIX_NOBRIEF_MAX fallback is 1: '$(K brnb_max)'"
[ "$(K brnb_alert_n)" = 3 ] && ok || bad "K2 BR_FIX_REQUEUE_ALERT_N fallback is 3: '$(K brnb_alert_n)'"
[ "$(K brnb_max BR_FIX_NOBRIEF_MAX=99)" = 5 ] && [ "$(K brnb_alert_n BR_FIX_REQUEUE_ALERT_N=99)" = 20 ] && ok || bad "K3 clamps 5 and 20"
[ "$(K brnb_max BR_FIX_NOBRIEF_MAX=0)" = 0 ] && [ "$(K brnb_alert_n BR_FIX_REQUEUE_ALERT_N=0)" = 0 ] && ok || bad "K4 0 is off"
[ "$(K brnb_max BR_FIX_NOBRIEF_MAX=x)" = 1 ] && [ "$(K brnb_alert_n BR_FIX_REQUEUE_ALERT_N=-2)" = 3 ] && ok || bad "K5 a non-number is the fallback"
[ "$(K brnb_max BR_FIX_NOBRIEF_MAX=2)" = 2 ] && [ "$(K brnb_alert_n BR_FIX_REQUEUE_ALERT_N=4)" = 4 ] && ok || bad "K6 an in-range value is kept"

# R — the REAL br_fix_remote on a head whose round found nothing to brief
NBREC; REMOTE head-not-reapproved 3
[ "$(NQ)" = 0 ] && ok || bad "R1 3 ticks on a no-brief head queue 0 rows: $(NQ) enqueues"
[ "$(NA)" = 1 ] && grep -q "^--id br-nobrief:tproj:$CK:${HA:0:12} blocked-resolver NEEDS_HUMAN:" "$HB/alerts.log" && ok || bad "R2 one NEEDS_HUMAN alert keyed on the head: $(cat "$HB/alerts.log")"
[ "$(grep -c resolver_fix_nobrief_park "$HB/events.log")" = 1 ] && ok || bad "R2 one park event: $(cat "$HB/events.log")"
[ "$(HOLD)" = 1 ] && ok || bad "R2 BR_HOLD_PARKED=1 after the call: '$(HOLD)'"
[ "$(REC '.attempts | length')" = 2 ] && ok || bad "R3 the hub writes no attempt row: $(REC '.attempts | length')"
printf '%s' "$HBB" > "$HB/live"; : > "$HB/alerts.log"; REMOTE head-not-reapproved
[ "$(NQ)" = 1 ] && [ "$(REC '.nobrief // "none"')" = none ] && ok || bad "R4 a moved head queues 1 row and drops .nobrief: $(NQ); $(REC '.nobrief')"
[ "$(HOLD)" = 0 ] && ok || bad "R4 a queued round keeps BR_HOLD_PARKED=0: '$(HOLD)'"
NBREC; HUBENV=BR_FIX_NOBRIEF_MAX=2 REMOTE head-not-reapproved
[ "$(NQ)" = 1 ] && [ "$(REC '.nobrief.retries')" = 1 ] && [ ! -s "$HB/alerts.log" ] && ok || bad "R5 knob 2: tick 1 queues 1 (retries 1), no alert: $(NQ); $(REC '.nobrief')"
HUBENV=BR_FIX_NOBRIEF_MAX=2 REMOTE head-not-reapproved
[ "$(NQ)" = 1 ] && [ "$(NA)" = 1 ] && ok || bad "R5 knob 2: tick 2 queues 0 and alerts: $(NQ) enqueues, $(NA) alerts"
NBREC; HUBENV=BR_FIX_NOBRIEF_MAX=0 REMOTE head-not-reapproved 2
[ "$(NQ)" = 2 ] && [ ! -s "$HB/alerts.log" ] && ok || bad "R6 knob 0 is today's behaviour, 1 row per tick: $(NQ)"

# D — the predicate
NBREC; [ "$(HN)" = yes ] && ok || bad "D1 nothing-to-brief on the live head matches"
NBREC AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA; [ "$(HN)" = yes ] && ok || bad "D2 an upper-case stored head matches"
NBREC "$HA" "worktree add failed on box-small"; [ "$(HN)" = no ] && ok || bad "D3 a setup-blocked detail does not match"
NBREC "$HBB"; [ "$(HN)" = no ] && ok || bad "D4 a nothing-to-brief on an older head does not match"
NBREC ""; [ "$(HN)" = no ] && ok || bad "D5 an attempt with no head does not match"
NBREC "$HA" "the round said: nothing to brief" fix-round; [ "$(HN)" = no ] && ok || bad "D6 a fix-round mid-string mention does not match"
NBREC "$HA" "$NB" fix-round; [ "$(HN)" = no ] && ok || bad "D6b another action with the same detail does not match"
NBREC; touch "$HB/live-fail"; REMOTE head-not-reapproved
[ "$(NQ)" = 0 ] && [ "$(HOLD)" = 1 ] && [ ! -s "$HB/alerts.log" ] && [ "$(REC '.nobrief // "none"')" = none ] && ok || bad "D7 a nobrief record with an unreadable head: held this tick, nothing written: $(NQ); $(REC '.nobrief')"
grep -q 'could not be read' "$HB/say.log" && ok || bad "D7 the hold is said: $(cat "$HB/say.log")"
# a stale .nobrief on an older head is deleted when the live head has none
RESET "[$(nb_att "$HBB")]"; jq -c --arg h "$HBB" '.nobrief={head:$h,retries:0,alerted:true}' "$HB/rec/$CK.json" > "$HB/x" && mv "$HB/x" "$HB/rec/$CK.json"
REMOTE head-not-reapproved
[ "$(NQ)" = 1 ] && [ "$(REC '.nobrief // "none"')" = none ] && ok || bad "D8 a stale .nobrief on another head is dropped, the round queued: $(NQ); $(REC '.nobrief')"

# E — the green-at-head eject hold: 0 = held (no row), 1 = queued
E() { # E <reason> <ci> [batch-only-result]
  RESET; printf '%s' "$2" > "$HB/ci"
  [ -n "${3:-}" ] && { touch "$HB/batch-only"; printf '%s 99' "$3" > "$HB/batch"; }
  REMOTE "$1"; NQ; }
[ "$(E queue-ejected-twice green)" = 0 ] && ok || bad "E1 queue-ejected-twice, green, not batch-only: held"
[ "$(E queue-ejected-twice green success)" = 0 ] && ok || bad "E2 batch-only repo, batch success: held"
[ "$(E queue-ejected-twice pending)" = 1 ] && ok || bad "E3 CI pending: queued"
[ "$(E queue-ejected-twice none)" = 1 ] && ok || bad "E4 CI none: queued"
[ "$(E queue-ejected-twice red)" = 1 ] && ok || bad "E5 CI red: queued"
[ "$(E queue-ejected-twice green failure)" = 1 ] && ok || bad "E6 batch-only repo, batch failure: queued"
[ "$(E red-twice green)" = 1 ] && ok || bad "E7 red-twice green: queued (today's path)"
[ "$(E queue-dequeued green)" = 1 ] && ok || bad "E8 queue-dequeued green: queued (#11181 owns it)"
[ "$(E head-not-reapproved green)" = 1 ] && ok || bad "E9 head-not-reapproved green: queued"
RESET; REMOTE review-changes-requested
[ ! -s "$HB/live-reads.log" ] && [ ! -s "$HB/ci-reads.log" ] && [ "$(NQ)" = 1 ] && ok || bad "E10 no nobrief attempt and another reason: 0 reads, queued"

# G1 — one tick held with one named reason; three ticks one alert
RESET; printf green > "$HB/ci"; REMOTE queue-ejected-twice
[ "$(NQ)" = 0 ] && [ "$(grep -c 'HELD green-at-head' "$HB/say.log")" = 1 ] && [ "$(HOLD)" = 1 ] && ok || bad "G1 one tick: 0 rows, one HELD green-at-head line, BR_HOLD_PARKED=1: $(cat "$HB/say.log")"
REMOTE queue-ejected-twice 2
[ "$(NQ)" = 0 ] && [ "$(NA)" = 1 ] && grep -q "^--id br-green-eject:tproj:$CK:${HA:0:12} " "$HB/alerts.log" && ok || bad "G1 three ticks: 0 rows, 1 alert: $(cat "$HB/alerts.log")"
[ "$(REC '.green_hold.head')" = "$HA" ] && [ "$(REC '.attempts | length')" = 0 ] && ok || bad "G1 .green_hold on the head, no attempt row: $(REC '.green_hold')"
printf '%s' "$HBB" > "$HB/live"; REMOTE queue-ejected-twice
[ "$(NA)" = 2 ] && ok || bad "G2 a new green head alerts once more: $(NA)"

# Q — the requeue counter (a plain park, the round queued every tick)
RESET; REMOTE review-changes-requested 2
[ ! -s "$HB/alerts.log" ] && [ "$(REC '.requeue.n')" = 2 ] && ok || bad "Q1 two queues: no alert yet, n=2: $(REC '.requeue')"
REMOTE review-changes-requested
[ "$(NA)" = 1 ] && grep -q "^--id br-requeue:tproj:$CK:" "$HB/alerts.log" && grep -q 'queued 3 times' "$HB/alerts.log" && ok || bad "Q1 the third queue: exactly 1 alert line: $(cat "$HB/alerts.log")"
REMOTE review-changes-requested 2
[ "$(NA)" = 1 ] && [ "$(REC '.requeue.n')" = 5 ] && ok || bad "Q2 five queues: still 1 alert: $(NA), $(REC '.requeue')"
RESET; REMOTE review-changes-requested 2
jq -c '.attempts += [{action:"fix-round"}]' "$HB/rec/$CK.json" > "$HB/x" && mv "$HB/x" "$HB/rec/$CK.json"
REMOTE review-changes-requested 2
[ ! -s "$HB/alerts.log" ] && [ "$(REC '.requeue.n')" = 2 ] && ok || bad "Q3 an attempt between queues resets the count: $(REC '.requeue')"
RESET; REMOTE review-changes-requested 2; printf '%s' "$HBB" > "$HB/live"
jq -c --arg h "$HBB" '.sup_head=$h' "$HB/rec/$CK.json" > "$HB/x" && mv "$HB/x" "$HB/rec/$CK.json"
REMOTE review-changes-requested 2
[ ! -s "$HB/alerts.log" ] && [ "$(REC '.requeue.n')" = 2 ] && [ "$(REC '.requeue.head')" = "$HBB" ] && ok || bad "Q4 a moved head resets the count: $(REC '.requeue')"
RESET; REMOTE review-changes-requested 2; HUBENV=BR_HOP_RUNG=mechanical REMOTE review-changes-requested
[ ! -s "$HB/alerts.log" ] && [ "$(REC '.requeue.n')" = 1 ] && ok || bad "Q5 another rung word resets the count: $(REC '.requeue')"
RESET; REMOTE review-changes-requested 2; touch "$HB/enq-dup"; REMOTE review-changes-requested 2
[ ! -s "$HB/alerts.log" ] && [ "$(REC '.requeue.n')" = 2 ] && ok || bad "Q6 a duplicate answer is not counted: $(REC '.requeue')"
rm -f "$HB/enq-dup"; touch "$HB/enq-fail"; REMOTE review-changes-requested 2
[ ! -s "$HB/alerts.log" ] && [ "$(REC '.requeue.n')" = 2 ] && ok || bad "Q7 a failed enqueue is not counted: $(REC '.requeue')"
RESET; HUBENV=BR_FIX_REQUEUE_ALERT_N=0 REMOTE review-changes-requested 4
[ ! -s "$HB/alerts.log" ] && ok || bad "Q8 knob 0: no requeue alert"

# X — exit paths
NBREC; REMOTE head-not-reapproved
for k in fixrounds mechanicals rebuilds pr_attempts requeue; do
  [ "$(REC ".$k // \"none\"")" = "$( [ "$k" = fixrounds ] && echo 0 || echo none)" ] && ok || bad "X1 a no-brief park leaves .$k alone: $(REC ".$k")"
done
[ "$(REC '.nobrief.alerted')" = true ] && [ "$(REC '.nobrief.head')" = "$HA" ] && ok || bad "X2 .nobrief alerted on the head: $(REC '.nobrief')"
NBREC; touch "$HB/rec-ro"; REMOTE head-not-reapproved 3
[ "$(NQ)" = 0 ] && [ ! -s "$HB/alerts.log" ] && [ ! -s "$HB/events.log" ] && ok || bad "X3 an unwritable record: 0 rows, no alert, no event: $(NQ); $(cat "$HB/alerts.log")"
NBREC; touch "$HB/rec-ro"; HUBENV=BR_FIX_NOBRIEF_MAX=2 REMOTE head-not-reapproved
[ "$(NQ)" = 0 ] && ok || bad "X4 a retry count that cannot be written queues nothing: $(NQ)"
RESET; printf green > "$HB/ci"; touch "$HB/rec-ro"; REMOTE queue-ejected-twice 2
[ "$(NQ)" = 0 ] && [ ! -s "$HB/alerts.log" ] && ok || bad "X5 green hold with an unwritable record: held, no alert"

# B — blast radius: 5 ticks, two parks, one alert each
NBREC; CK0=$CK; CK=tproj-TP-10; cp "$HB/rec/$CK0.json" "$HB/rec/$CK.json"
for i in 1 2 3 4 5; do REMOTE head-not-reapproved; CK=$CK0 REMOTE head-not-reapproved; done
[ "$(NA)" = 2 ] && [ "$(grep -c "$CK0" "$HB/alerts.log")" = 1 ] && [ "$(NQ)" = 0 ] && ok || bad "B1 5 ticks, 2 parks: 2 alerts, 0 rows: $(cat "$HB/alerts.log")"
CK=$CK0
[ "$(grep -c 'PARKED no-brief' "$HB/say.log")" = 10 ] && ok || bad "B2 each tick says PARKED no-brief: $(grep -c 'PARKED no-brief' "$HB/say.log")"

# S — status lines
NBREC "$HBB"; REMOTE head-not-reapproved
! grep -q 'PARKED no-brief' "$HB/say.log" && ok || bad "S1 no PARKED no-brief line when the live head has no nobrief attempt"
RESET; printf pending > "$HB/ci"; REMOTE queue-ejected-twice
! grep -q 'HELD green-at-head' "$HB/say.log" && ok || bad "S2 no HELD line without an affirmative green"
RESET; REMOTE review-changes-requested 3
grep -q 'queued 3 times' "$HB/alerts.log" && [ "$(REC '.requeue.alerted')" = true ] && ok || bad "S3 the requeue alert after its flag is saved: $(REC '.requeue')"

# RT1 — real zr_nobrief on a box copy -> real br_fix_adopt -> real br_fix_remote
RESET '[{"action":"fix-round"}]'
cp "$HB/rec/$CK.json" "$HB/box/rec.json"
( BOXREC="$HB/box/rec.json" bash -c '. "$1"; . "$2"; br_load() { cat "$BOXREC"; }; br_save() { printf "%s\n" "$3" > "$BOXREC"; }; zr_nobrief tproj "$3" head-not-reapproved "$4" "$5"' \
    _ "$HB/stubs.sh" "$ZRFRAG" "$CK" "$PR" "$HA" ) >/dev/null 2>&1
[ "$(jq '[.attempts[] | select(.action == "fix-round-blocked" and .head == "'"$HA"'")] | length' "$HB/box/rec.json")" = 1 ] && ok || bad "RT1 the real zr_nobrief wrote one attempt on the box copy: $(cat "$HB/box/rec.json")"
ROW=$(jq -nc --rawfile ro "$HB/box/rec.json" '{id:8, claimed_by:"box-small", result:"terminal", record_out:$ro}')
HUB br_fix_adopt tproj "$CK" head-not-reapproved "$PR" - - "$CK" "$ROW" >/dev/null 2>&1
[ "$(REC '[.attempts[] | select(.action == "fix-round-blocked")] | length')" = 1 ] && [ -s "$HB/terminal.log" ] && ok || bad "RT1 the adopt saved the box's one could-not-start attempt and took the terminal: $(REC '.attempts')"
REMOTE head-not-reapproved 2
[ "$(NQ)" = 0 ] && [ "$(NA)" = 1 ] && ok || bad "RT1 after the adopt the real br_fix_remote queues 0 rows, one alert: $(NQ), $(NA)"

# W — the wiring
RB=$(lift br_fix_remote "$DRIVER")
[ "$(grep -c 'brnb_gate' "$DRIVER")" = 1 ] && [ "$(grep -c 'brnb_note' "$DRIVER")" = 1 ] \
  && [ "$(printf '%s\n' "$RB" | grep -c 'command -v brnb_gate >/dev/null 2>&1 && brnb_gate ')" = 1 ] \
  && [ "$(printf '%s\n' "$RB" | grep -c 'command -v brnb_note >/dev/null 2>&1 && brnb_note ')" = 1 ] && ok || bad "W1 one guarded brnb_gate and one guarded brnb_note, both in br_fix_remote"
jq -e '.env == "BR_FIX_NOBRIEF_MAX" and .default == 1 and .min == 0 and .max == 5 and .read_in == "bin/blocked-resolver.d/bh-11380-nobrief-bound.sh"' "$KD/BR_FIX_NOBRIEF_MAX.json" >/dev/null 2>&1 \
  && jq -e '.env == "BR_FIX_REQUEUE_ALERT_N" and .default == 3 and .min == 0 and .max == 20 and .read_in == "bin/blocked-resolver.d/bh-11380-nobrief-bound.sh"' "$KD/BR_FIX_REQUEUE_ALERT_N.json" >/dev/null 2>&1 \
  && ok || bad "W2 the two knob rows"
grep -qF 'mc_ci_state "$slug" "$cur")" = green' "$DRIVER" && grep -qF 'br_queue_batch "$slug" "$num" | cut -d'"' '"' -f1)" = success' "$DRIVER" \
  && ok || bad "W3 the supersede guard's green predicate (the source brnb_green_eject copies) is unchanged"

echo "fixround-nobrief-bound: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
