#!/bin/bash
# hub-load: cuts the settle-pass branch and the open-pass call from the rendered bin/merge-conductor.sh, to test the code as it ships
# tests/mc-eject-handoff.bh-11152-test.sh — a green head the merge queue
# ejected for failing checks goes to bin/blocked-resolver.sh as
# `queue-dequeued`, not to WAIT_CI; a HEAD_MOVED row with red CI and a
# lead/human BLOCK goes to it as head-not-reapproved (BH-11152 items 1 and 4).
# Drives the code as it ships: the settle-pass branch and the open-pass call
# line are cut from the rendered bin/merge-conductor.sh, stuck_rekick from
# bin/lib/mc/classify.sh, and bin/merge-conductor.d/bh-11152-eject-handoff.sh
# is sourced whole.
#   §E1 settle pass, CHECKS_FAILED on a green head -> BLOCKED_HUMAN
#       queue-dequeued, no WAIT_CI, the hand-off line, one launch after the mark
#   §E1b a batch-wide dequeue (no CHECKS_FAILED code) -> WAIT_CI as before
#   §E2 open pass, a culprit row in WAIT_CI with green CI -> the park; a second
#       call launches nothing; a failed runs read retries, then hands off
#   §E3 brqd_note writes .dequeue (the checks, the batch run, the head)
#   §E4 an autopilot BLOCK for this head is in the brief; for another head not
#   §E5 the reason round-trips: br_handoff_lines, br_reason_of, the owners,
#       the parked-row pass
#   §E2b the culprit WHY cut from its 2 writers in the render parks (BH-11746)
#   §E6 the negatives: the row stays WAIT_CI and nothing launches; n-t: any
#       WHY but the culprit WHY for this head (BH-11746 allow-list)
#   §H1-H6 stuck_rekick HEAD_MOVED
#   §Z  0 vendor calls
# Run: bash tests/mc-eject-handoff.bh-11152-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-eject-handoff.bh-11152: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
. "$REPO/tests/lib/bh-11152.sh" || exit 1
MC="$REPO/bin/merge-conductor.sh"
FRAG="$REPO/bin/merge-conductor.d/bh-11152-eject-handoff.sh"
[ -r "$FRAG" ] && ok || bad "P0 $FRAG is missing"
[ -r "$REPO/catalog/lanes.d/merge-conductor.knobs.d/MC_EJECT_HANDOFF.json" ] && ok || bad "P0 the MC_EJECT_HANDOFF knob row is missing"
[ -r "$REPO/catalog/lanes.d/merge-conductor.knobs.d/MC_HEADMOVED_BLOCK_HANDOFF.json" ] && ok || bad "P0 the MC_HEADMOVED_BLOCK_HANDOFF knob row is missing"
b11_mc_drv "$REPO" "$T" || exit 1

# The code as it ships, cut from the render.
awk '/ejected from the merge queue on \$\{QHEAD:0:8\} — cause/{p=1} p{print} p&&/WAIT_CI "queue-ejected\$\{QEWHY/{exit}' "$MC" > "$T/settle.sh"
grep -q 'mc_ejh_settle' "$T/settle.sh" && ok || bad "P0 the settle-pass branch of $MC calls mc_ejh_settle"
grep -E '^ *command -v mc_ejh_apply ' "$MC" > "$T/open.sh"
[ "$(grep -c . "$T/open.sh")" = 1 ] && ok || bad "P0 one open-pass call line for mc_ejh_apply in $MC"
grep -E '^ *mapfile -t PROWS ' "$MC" > "$T/prows.sh"
awk '/^        case "\$QWHY" in queue-ejected-twice\*\)/{p=1} p{print} p&&/^        esac$/{exit}' "$MC" > "$T/prowcase.sh"

HEAD=f2dc9499aaaabbbbccccddddeeeeffff00001111
OTHER=0123456789abcdef0123456789abcdef01234567
URL=https://github.com/o/r/pull/9
KEY='o/r#9'
NAMES='Unit tests (incl. Inner Circle parity guard), Unit tests shard 4/4'
RESET() { local f; for f in log trans attempts launch vendor runs; do : > "$T/$f.txt"; done
  : > "$T/rows.tsv"; printf green > "$T/ci.txt"; printf 0 > "$T/runs.rc"; : > "$T/vd.txt"
  printf '%s (CHECKS_FAILED on draft #2601, dequeued 2026-11-26T18:42:00Z)\n' "https://github.com/o/r/actions/runs/777" > "$T/runs.txt"
  scratch_rm "$T/state" 2>/dev/null; mkdir -p "$T/state/eject-cause"
  printf '1795000000\t%s\tfirst\tchecks\t%s\n' "$HEAD" "$NAMES" > "$T/state/eject-cause/o_r_9"; }
n() { grep -c . "$T/$1.txt" 2>/dev/null; }
SETTLE() { ( . "$T/mc-drv.sh"; P=tproj; SLUG=o/r; PROVIDER=mergify; QKEY="$KEY"; QHEAD="$HEAD"; QURL="$URL"; QREV="$HEAD"
  QVERDICT=APPROVE; QREC=-; QEC=$(printf 'checks\t%s' "$NAMES"); QEWHY="checks ($NAMES)"; QDQ="${1-checks-failed:$NAMES}"
  . "$T/settle.sh" ); }
OPEN() { ( . "$T/mc-drv.sh"; P=tproj; SLUG=o/r; NUM=9; KEY="$KEY"; HEAD="$HEAD"; URL="$URL"; QUEUE=1; STATE=WAIT_CI
  CI="${OCI:-green}"; WHY="${OWHY:-ejected on f2dc9499 as the culprit: never re-queued; only a new head clears it}"
  MC_EJH_REQUEUE_DUE="${ODUE:-0}"; REVIEWED="$HEAD"; VERDICT=APPROVE; MSTATE=UNSTABLE; REC=-
  . "$T/open.sh"; printf '%s\t%s\n' "$STATE" "$WHY" > "$T/open.out" ); }
HANDOFF_RE='^([0-9]{4}-[0-9]{2}-[0-9]{2} [0-9:]{8})Z ([^ ]+) (BLOCKED_AGENT|RED_TWICE) ([^ :]+).*(https://github\.com/[^ ]+)$'

# ── §E1: settle pass ───────────────────────────────────────────────────────
RESET; SETTLE; b11_mc_wait_launch "$T" 1 || true
grep -qP "^o/r#9\tBLOCKED_HUMAN\tqueue-dequeued: checks \(\Q$NAMES\E\)\t$HEAD" "$T/trans.txt" && ok || bad "E1 the row parks BLOCKED_HUMAN queue-dequeued with the names: $(cat "$T/trans.txt")"
grep -qP '\tWAIT_CI\t' "$T/trans.txt" && bad "E1 no WAIT_CI row for that head: $(cat "$T/trans.txt")" || ok
L=$(grep 'BLOCKED_AGENT queue-dequeued' "$T/log.txt")
grep -qE "$HANDOFF_RE" <<<"2026-11-26 18:42:00Z $L" && ok || bad "E1 the hand-off line has the br_handoff_lines shape: $L"
printf '2026-11-26 18:42:00Z %s\n' "$L" | sed -nE "s#$HANDOFF_RE#\\4#p" | grep -qx queue-dequeued && ok || bad "E1 br_handoff_lines reads the reason queue-dequeued"
[ "$(n launch)" = 1 ] && grep -q "^$KEY tproj marks=1$" "$T/launch.txt" && ok || bad "E1 one launch, BR_ONLY_PR, after the ejhfix mark: $(cat "$T/launch.txt")"
grep -qxF "ejhfix $KEY $HEAD" "$T/attempts.txt" && ok || bad "E1 the ejhfix mark"
[ "$(head -1 "$T/state/eject-runs/o_r_9" 2>/dev/null)" = "$HEAD" ] && grep -q 'actions/runs/777' "$T/state/eject-runs/o_r_9" && ok || bad "E1 the runs file names the head and the batch run"
[ "$(cut -f5 "$T/trans.txt" | head -1)" = 0 ] && ok || bad "E1 the transition comes before the mark (marks at transition: $(cut -f5 "$T/trans.txt"))"
SETTLE; sleep 0.3
[ "$(n launch)" = 1 ] && ok || bad "E1 a second settle of the same head launches nothing more: $(n launch)"

# ── §E1b: a batch-wide dequeue stays WAIT_CI for the bystander gate ───────
RESET; SETTLE ''
grep -qP '\tWAIT_CI\tqueue-ejected: checks' "$T/trans.txt" && ok || bad "E1b no CHECKS_FAILED code: WAIT_CI as before: $(cat "$T/trans.txt")"
[ "$(n launch)" = 0 ] && ok || bad "E1b nothing launched"
RESET; printf red > "$T/ci.txt"; SETTLE
grep -qP '\tWAIT_CI\t' "$T/trans.txt" && [ "$(n launch)" = 0 ] && ok || bad "E1b a red head: WAIT_CI, nothing launched"

# ── §E2: open pass ─────────────────────────────────────────────────────────
RESET; printf 'ejected %s %s\n' "$KEY" "$HEAD" >> "$T/attempts.txt"
OPEN; b11_mc_wait_launch "$T" 1 || true
[ "$(cat "$T/open.out")" = "$(printf 'BLOCKED_HUMAN\tqueue-dequeued: checks (%s)' "$NAMES")" ] && ok || bad "E2 STATE/WHY become the park: $(cat "$T/open.out")"
grep -qP '^o/r#9\tBLOCKED_HUMAN\tqueue-dequeued' "$T/trans.txt" && ok || bad "E2 the park is written"
[ "$(n launch)" = 1 ] && ok || bad "E2 one launch: $(n launch)"
OPEN; sleep 0.3
[ "$(n launch)" = 1 ] && [ "$(grep -c BLOCKED_AGENT "$T/log.txt")" = 1 ] && ok || bad "E2 a second call launches and logs nothing more (launch $(n launch))"
# A failed runs read: no mark, two retries, then the hand-off without runs.
RESET; printf 'ejected %s %s\n' "$KEY" "$HEAD" >> "$T/attempts.txt"; printf 2 > "$T/runs.rc"
OPEN; sleep 0.3
[ "$(n launch)" = 0 ] && ! grep -qxF "ejhfix $KEY $HEAD" "$T/attempts.txt" && ok || bad "E2 an unreadable runs read writes no mark and launches nothing"
( . "$T/mc-drv.sh"; P=tproj; SLUG=o/r; QKEY="$KEY"; QHEAD="$HEAD"; QURL="$URL"; QWHY=$(printf 'queue-dequeued: checks (%s)' "$NAMES"); . "$T/prowcase.sh" )
sleep 0.3
[ "$(n launch)" = 0 ] && [ "$(grep -c "^ejhfix-unread $KEY $HEAD$" "$T/attempts.txt")" = 2 ] && ok || bad "E2 the parked-row pass asks again (unread $(grep -c "^ejhfix-unread" "$T/attempts.txt"))"
( . "$T/mc-drv.sh"; P=tproj; SLUG=o/r; QKEY="$KEY"; QHEAD="$HEAD"; QURL="$URL"; QWHY=$(printf 'queue-dequeued: checks (%s)' "$NAMES"); . "$T/prowcase.sh" )
b11_mc_wait_launch "$T" 1 || true
[ "$(n launch)" = 1 ] && grep -q 'starts with the check names only' "$T/log.txt" && ok || bad "E2 the third failed read hands off without runs (launch $(n launch))"
# The read cap is the knob MC_EJH_RUNS_READ_MAX (row default 3): 1 = no retry.
grep -q '"default": 3' "$REPO/catalog/lanes.d/merge-conductor.knobs.d/MC_EJH_RUNS_READ_MAX.json" && ok || bad "E2 the MC_EJH_RUNS_READ_MAX knob row (default 3) is missing"
RESET; printf 'ejected %s %s\n' "$KEY" "$HEAD" >> "$T/attempts.txt"; printf 2 > "$T/runs.rc"
( export MC_EJH_RUNS_READ_MAX=1; OPEN ); b11_mc_wait_launch "$T" 1 || true
[ "$(n launch)" = 1 ] && [ "$(grep -c "^ejhfix-unread" "$T/attempts.txt")" = 0 ] && grep -q 'starts with the check names only' "$T/log.txt" && ok || bad "E2 MC_EJH_RUNS_READ_MAX=1: the first failed read hands off without runs (launch $(n launch))"
( . "$T/mc-drv.sh"; MC_EJH_RUNS_READ_MAX=x; [ "$(mc_ejh_runs_read_max)" = 3 ] && MC_EJH_RUNS_READ_MAX=99 && [ "$(mc_ejh_runs_read_max)" = 10 ] ) && ok || bad "E2 MC_EJH_RUNS_READ_MAX: a non-number reads 3, 99 clamps to 10"

# ── §E2b: the culprit WHY round-trips from its writers (BH-11746) ─────────
# The open pass hands off only a row whose WHY the re-entry arm wrote for a
# culprit. Cut each writer line from the render, expand it with this HEAD, and
# feed it to the open pass: each must park and launch once. A reworded writer
# turns this red (the count must stay 2).
sed -nE 's/.*WHY="(ejected on \$\{HEAD:0:8\} as the culprit:[^"]*)".*/\1/p' "$MC" > "$T/culprit-why.txt"
[ "$(grep -c . "$T/culprit-why.txt")" = 2 ] && ok || bad "E2b two culprit WHY writers in $MC: $(grep -c . "$T/culprit-why.txt")"
i=0
while IFS= read -r W; do
  i=$((i+1)); W=$(eval "printf '%s' \"$W\"")
  case "$W" in "ejected on ${HEAD:0:8} as the culprit:"*) ok ;; *) bad "E2b.$i the writer expands with this head: $W" ;; esac
  RESET; printf 'ejected %s %s\n' "$KEY" "$HEAD" >> "$T/attempts.txt"
  OWHY="$W" OPEN; b11_mc_wait_launch "$T" 1 || true
  [ "$(cat "$T/open.out")" = "$(printf 'BLOCKED_HUMAN\tqueue-dequeued: checks (%s)' "$NAMES")" ] && ok || bad "E2b.$i the culprit WHY parks: $(cat "$T/open.out")"
  [ "$(n launch)" = 1 ] && [ "$(grep -c BLOCKED_AGENT "$T/log.txt")" = 1 ] && ok || bad "E2b.$i one launch and one hand-off line (launch $(n launch))"
done < "$T/culprit-why.txt"
( . "$T/mc-drv.sh"
  mc_ejh_culprit_why "ejected on f2dc9499 as the culprit: x" f2dc9499aaaa && echo c1
  mc_ejh_culprit_why "ejected on f2dc9499 as the culprit: x" f2dc949 || echo c2
  mc_ejh_culprit_why "ejected on  as the culprit: x" "" || echo c3
  mc_ejh_culprit_why "" f2dc9499aaaa || echo c4 ) > "$T/e2b.txt" 2>&1
[ "$(tr '\n' ' ' < "$T/e2b.txt")" = "c1 c2 c3 c4 " ] && ok || bad "E2b mc_ejh_culprit_why: this head yes; a head under 8 chars, no head, no WHY no: $(cat "$T/e2b.txt")"

# ── §E5: the reason round-trips ───────────────────────────────────────────
( . "$T/mc-drv.sh"
  [ "$(br_reason_of "queue-dequeued: checks (x)")" = queue-dequeued ] && echo r1
  mc_handoff_owns "queue-dequeued: checks (x)" && echo r2
  mc_resolver_owns "queue-dequeued: checks (x)" && echo r3 ) > "$T/e5.txt"
[ "$(tr '\n' ' ' < "$T/e5.txt")" = "r1 r2 r3 " ] && ok || bad "E5 br_reason_of, mc_handoff_owns, mc_resolver_owns accept queue-dequeued: $(cat "$T/e5.txt")"
printf '%s\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tqueue-dequeued: checks (x)\t%s\n' "$KEY" "$HEAD" "$HEAD" "$URL" > "$T/prows.tsv"
PR=$( MC_ROWS="$T/prows.tsv"; SLUG=o/r; . "$T/prows.sh"; printf '%s' "${#PROWS[@]}:${PROWS[0]:-}" )
case "$PR" in 1:o/r#9*) ok ;; *) bad "E5 the parked-row pass reads a queue-dequeued park: $PR" ;; esac

# ── §E6: the negatives (open pass) ────────────────────────────────────────
neg() { # neg <label> — the row must stay WAIT_CI and nothing may launch
  OPEN; sleep 0.2
  case "$(cut -f1 "$T/open.out")" in WAIT_CI) ok ;; *) bad "E6$1 the state is unchanged: $(cat "$T/open.out")" ;; esac
  [ "$(n launch)" = 0 ] && [ "$(n trans)" = 0 ] && ok || bad "E6$1 no transition and no launch (trans $(n trans), launch $(n launch))"; }
SEED() { RESET; printf 'ejected %s %s\n' "$KEY" "$HEAD" >> "$T/attempts.txt"; }
SEED; OCI=red neg a
SEED; printf '1795000000\t%s\tfirst\tchecks\t\n' "$HEAD" > "$T/state/eject-cause/o_r_9"; neg b
SEED; printf '1795000000\t%s\tfirst\tconflict\tCONFLICT_WITH_BASE_BRANCH\n' "$HEAD" > "$T/state/eject-cause/o_r_9"; neg c
SEED; printf 'requeued %s %s 1795000000\n' "$KEY" "$HEAD" >> "$T/attempts.txt"; neg d
SEED; printf 'batchvictim %s %s\n' "$KEY" "$HEAD" >> "$T/attempts.txt"; neg e
SEED; printf 'dqwculprit %s %s\n' "$KEY" "$HEAD" >> "$T/attempts.txt"; neg f
SEED; OWHY="batch-victim: waiting on the solo re-run" neg g
SEED; OWHY="main-red freeze: the queue is held" neg h
SEED; printf '1795000000\t%s\tfirst\tchecks\t%s\n' "$OTHER" "$NAMES" > "$T/state/eject-cause/o_r_9"; neg i
SEED; ( export MC_EJECT_HANDOFF=0; neg j )
SEED; ODUE=1 neg k
RESET; neg l   # no live ejection on this head
# BH-11746: the open pass is an allow-list. Every WAIT_CI reason other than
# the culprit WHY for this head leaves the row as it is: no park file, no mark.
negx() { neg "$1"
  [ ! -e "$T/state/eject-runs/o_r_9" ] && ! grep -q '^ejhfix' "$T/attempts.txt" && ok || bad "E6$1 no park file and no ejhfix mark"; }
SEED; ODUE=0 OWHY="queue-ejected — main at abc1234 failed Unit tests for 2 PRs tested alone; main could not be read this tick, asked again next tick" negx n
SEED; ODUE=0 OWHY="queue-ejected: checks ($NAMES) — push a fix; the next head is enqueued on its own merits" negx o
SEED; ODUE=0 OWHY="queue-ejected — main at abc1234 failed Unit tests for 2 PRs tested alone; re-queued once main moves" negx p
SEED; ODUE=0 OWHY="queue-ejected: requeue waits for the pre-queue run on main abc123456789: no verdict yet" negx q
SEED; ODUE=0 OWHY="queue-ejected — the batch failure could not be read this tick; asked again next tick" negx r
SEED; ODUE=0 OWHY="ejected on 01234567 as the culprit: never re-queued; only a new head clears it" negx s
SEED; ODUE=0 OWHY="dequeue-watch named this head the culprit of its batch; a fix round owns it" negx t
SEED; ( SETTLE_CI=1; printf 'dqwculprit %s %s\n' "$KEY" "$HEAD" >> "$T/attempts.txt"; SETTLE )
grep -qP '\tWAIT_CI\t' "$T/trans.txt" && [ "$(n launch)" = 0 ] && ok || bad "E6m the settle pass leaves a dequeue-watch culprit to that lane"

# ── §E3/E4: the resolver writes the brief ─────────────────────────────────
b11_br_drv "$REPO" "$T" || exit 1
b11_br_rec "$T" '{"project":"tproj","rkey":"tproj-TP-9","fixrounds":0,"attempts":[]}'
printf '%s\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tqueue-dequeued: checks (%s)\t%s\n' "$KEY" "$HEAD" "$HEAD" "$NAMES" "$URL" > "$T/rows.tsv"
mkdir -p "$T/state/eject-runs"; printf '%s\n%s (CHECKS_FAILED on draft #2601)\n' "$HEAD" https://github.com/o/r/actions/runs/777 > "$T/state/eject-runs/o_r_9"
printf '1795000000\t%s\tfirst\tchecks\t%s\n' "$HEAD" "$NAMES" > "$T/state/eject-cause/o_r_9"
BRQ() { ( . "$T/br-drv.sh"; MC_STATE_DIR="$T/state"; mc_handoff_id() { printf '%s' "${1//[^A-Za-z0-9._-]/_}"; }
  mc_eject_runs_file() { printf '%s/eject-runs/%s' "$MC_STATE_DIR" "$(mc_handoff_id "$1")"; }
  . "$REPO/bin/lib/mc-eject-cause.sh"; brqd_note tproj tproj-TP-9 9 "$URL" ); }
REC() { cat "$T/bh/state/blocked-resolver/tproj/tproj-TP-9.json"; }
: > "$T/ap_head.txt"; BRQ; RC=$?
[ "$RC" = 0 ] && ok || bad "E3 brqd_note rc $RC"
BRIEF=$(REC | jq -r '.dequeue.brief // empty')
case "$BRIEF" in *"Unit tests shard 4/4"*) ok ;; *) bad "E3 the brief names the suites: $BRIEF" ;; esac
case "$BRIEF" in *"actions/runs/777"*) ok ;; *) bad "E3 the brief names the batch run" ;; esac
[ "$(REC | jq -r '.dequeue.head')" = "$HEAD" ] && [ "$(REC | jq -r '.dequeue.class')" = eject-checks ] && ok || bad "E3 .dequeue.head and class: $(REC | jq -c .dequeue)"
case "$BRIEF" in *AUTOPILOT*) bad "E4 no autopilot comment: no findings section" ;; *) ok ;; esac
BRQ; RC=$?
[ "$RC" = 1 ] && ok || bad "E3 a brief for this head is not written twice (rc $RC)"
b11_br_rec "$T" '{"project":"tproj","rkey":"tproj-TP-9","fixrounds":0,"attempts":[]}'
printf '%s' "$HEAD" > "$T/ap_head.txt"; printf -- '- [BLOCK user-flows] app/nav.ts:12: the page has no registry entry\n' > "$T/ap_body.txt"
BRQ
case "$(REC | jq -r '.dequeue.brief')" in *"AUTOPILOT REVIEW FINDINGS (harness-review-autopilot on f2dc9499aaaa)"*"no registry entry"*) ok ;; *) bad "E4 the autopilot BLOCK for this head is in the brief: $(REC | jq -r '.dequeue.brief')" ;; esac
b11_br_rec "$T" '{"project":"tproj","rkey":"tproj-TP-9","fixrounds":0,"attempts":[]}'
printf '%s' "$OTHER" > "$T/ap_head.txt"; BRQ
case "$(REC | jq -r '.dequeue.brief')" in *AUTOPILOT*) bad "E4 an autopilot BLOCK for another head is not in the brief" ;; *) ok ;; esac
# The ladder starts at the fix round for this park; another reason is untouched.
LAD=$( . "$T/br-drv.sh"; MC_STATE_DIR="$T/state"; . "$REPO/bin/lib/mc-eject-cause.sh"
  brqd_ladder tproj 9 queue-dequeued "$URL" mechanical && echo yes; brqd_ladder tproj 9 red-twice "$URL" mechanical || echo no )
[ "$(printf '%s\n' "$LAD" | tr '\n' ' ')" = "yes no " ] && ok || bad "E3 brqd_ladder: $LAD"

# ── §H: stuck_rekick HEAD_MOVED ───────────────────────────────────────────
CB=cbbc3c279734cbbc3c279734cbbc3c279734cbbc
SR() { ( . "$T/mc-drv.sh"; stuck_rekick "$KEY" "$1" "-" o/r 9 "$URL" "$CB" UNSTABLE MERGEABLE main main "$2" BLOCK "$CB" mergify 0 ) ; }
RESET; printf '%s\n' "$CB" > "$T/vd.txt"; SR HEAD_MOVED red
grep -qP "^o/r#9\tBLOCKED_HUMAN\thead-not-reapproved: HEAD_MOVED past its TTL, CI red, lead/human BLOCK on cbbc3c27\t$CB" "$T/trans.txt" && ok || bad "H1 BLOCKED_HUMAN head-not-reapproved: $(cat "$T/trans.txt")"
L=$(grep 'BLOCKED_AGENT head-not-reapproved' "$T/log.txt")
printf '2026-11-30 13:01:00Z %s\n' "$L" | sed -nE "s#$HANDOFF_RE#\\4#p" | grep -qx head-not-reapproved && ok || bad "H1 the handed-to line has the br_handoff_lines shape: $L"
grep -q 'the alert is the action' "$T/log.txt" && bad "H1 not only 'the alert is the action'" || ok
grep -qxF "hbrefused $KEY $CB" "$T/attempts.txt" && ok || bad "H1 the hbrefused mark"
grep -q 'queue-dequeued\|launch' "$T/log.txt" && bad "H1 no launch from stuck_rekick" || ok
RESET; printf '%s\n' "$CB" > "$T/vd.txt"; SR HEAD_MOVED green
grep -q 'no deterministic re-kick for this state; the alert is the action' "$T/log.txt" && [ "$(n trans)" = 0 ] && ok || bad "H2 green CI: the old line"
RESET; SR HEAD_MOVED red
grep -q 'the alert is the action' "$T/log.txt" && [ "$(n trans)" = 0 ] && ok || bad "H3 no BLOCK row: the old line"
RESET; printf '%s\n' "$CB" > "$T/vd.txt"; ( export ACTIONS=0; SR HEAD_MOVED red )
grep -q 'would hand it to bin/blocked-resolver.sh' "$T/log.txt" && [ "$(n trans)" = 0 ] && [ "$(n attempts)" = 0 ] && ok || bad "H4 observe: a WOULD line, nothing written"
RESET; printf '%s\n' "$CB" > "$T/vd.txt"; ( export MC_HEADMOVED_BLOCK_HANDOFF=0; SR HEAD_MOVED red )
grep -q 'the alert is the action' "$T/log.txt" && [ "$(n trans)" = 0 ] && ok || bad "H5 knob 0: the old line"
RESET; printf '%s\n' "$CB" > "$T/vd.txt"; SR STACKED_WAIT red
grep -q 'stuck in STACKED_WAIT past its TTL — no deterministic re-kick' "$T/log.txt" && [ "$(n trans)" = 0 ] && ok || bad "H6 another state keeps the old line"

# ── §Z: no vendor ─────────────────────────────────────────────────────────
[ "$(grep -c . "$T/vendor.txt")" = 0 ] && ok || bad "Z vendor calls: $(cat "$T/vendor.txt")"

echo "mc-eject-handoff.bh-11152: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
