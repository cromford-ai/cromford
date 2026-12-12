#!/bin/bash
# hub-load: replays the project-4 #2542 sequence against functions cut from the rendered bin/merge-conductor.sh
# tests/replay-2542.bh-11152-test.sh — the project-4 #2542 sequence (BH-11152)
# replayed as a regression fixture. The PR had no owner for 84 hours (a green
# head the queue ejected sat in WAIT_CI), then for 7.5 hours (the review fix
# rounds were spent by conflict rounds, and the rebuild waited for a re-review
# the block gate refused). The inputs are the incident's log lines; the times
# where this code acts are the ticks it acts on. A fake clock (now.txt) drives
# the conductor; the resolver and the conductor share one rows file.
#   §R1 each step names its owner (a conductor state, or a resolver action)
#   §R2 inside each segment no step leaves the row more than 60 minutes
#       without a transition
# Segment A is the eject (2026-11-26). Segment B starts at the 2026-11-30
# 07:01 conflict: between them the resolver's fix round with the batch checks
# runs on a box, which a fixture cannot run.
# Run: bash tests/replay-2542.bh-11152-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: replay-2542.bh-11152: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
. "$REPO/tests/lib/bh-11152.sh" || exit 1
b11_mc_drv "$REPO" "$T" || exit 1
b11_br_drv "$REPO" "$T" || exit 1
MC="$REPO/bin/merge-conductor.sh"
awk '/ejected from the merge queue on \$\{QHEAD:0:8\} — cause/{p=1} p{print} p&&/WAIT_CI "queue-ejected\$\{QEWHY/{exit}' "$MC" > "$T/settle.sh"
grep -E '^ *command -v mc_ejh_apply ' "$MC" > "$T/open.sh"
F2=f2dc9499aaaabbbbccccddddeeeeffff00001111
CB=cbbc3c279734cbbc3c279734cbbc3c279734cbbc
URL=https://github.com/o/r/pull/2542
KEY='o/r#2542'
NAMES='Unit tests (incl. Inner Circle parity guard), Unit tests shard 4/4'
for f in log trans attempts launch say enq abandon alerts; do : > "$T/$f.txt"; done
: > "$T/rows.tsv"; : > "$T/vd.txt"; printf 1 > "$T/runs.rc"
mkdir -p "$T/state/eject-cause"; printf '1795000000\t%s\tfirst\tchecks\t%s\n' "$F2" "$NAMES" > "$T/state/eject-cause/o_r_2542"
at() { date -u -d "$1" +%s > "$T/now.txt"; }   # the fake clock: a fixed UTC time, never the wall clock
STEPS="$T/steps.tsv"; : > "$STEPS"
step() { printf '%s\t%s\t%s\t%s\n' "$1" "$(cat "$T/now.txt")" "$2" "$3" >> "$STEPS"; }   # step <segment> <owner> <what>
row() { awk -F'\t' -v k="$KEY" '$1 == k { print $2 "\t" $7 }' "$T/rows.tsv"; }
REC() { cat "$T/bh/state/blocked-resolver/tproj/tproj-TP-9.json"; }

# ── Segment A: the eject on a green head ──────────────────────────────────
at 2026-11-26T18:42:00Z
( . "$T/mc-drv.sh"; P=tproj; SLUG=o/r; PROVIDER=mergify; QKEY="$KEY"; QHEAD="$F2"; QURL="$URL"; QREV="$F2"; QVERDICT=APPROVE; QREC=-
  QEC=$(printf 'checks\t%s' "$NAMES"); QEWHY="checks ($NAMES)"; QDQ=""; printf green > "$T/ci.txt"; . "$T/settle.sh" )
[ "$(row | cut -f1)" = WAIT_CI ] && ok || bad "R1 A1 18:42 the settle pass records the eject: $(row)"
step A "conductor re-entry arm" "EJECT_CAUSE first checks on f2dc9499; the batch-wide dequeue waits for the bystander gate"
printf 'ejected %s %s\n' "$KEY" "$F2" >> "$T/attempts.txt"
OPEN() { ( . "$T/mc-drv.sh"; P=tproj; SLUG=o/r; NUM=2542; KEY="$KEY"; HEAD="$F2"; URL="$URL"; QUEUE=1; STATE=WAIT_CI; CI=green
  WHY="$1"; MC_EJH_REQUEUE_DUE="$2"; REVIEWED="$F2"; VERDICT=APPROVE; MSTATE=UNSTABLE; REC=-; . "$T/open.sh"; printf '%s' "$STATE" ); }
[ "$(OPEN 'queue-ejected — push a fix' 1)" = WAIT_CI ] && ok || bad "R1 A2 the same tick: the re-entry waits one tick"
step A "conductor re-entry arm" "ejected by this same tick; the re-entry decides next tick"
at 2026-11-26T18:47:00Z
[ "$(OPEN 'ejected on f2dc9499 as the culprit: never re-queued; only a new head clears it' 0)" = BLOCKED_HUMAN ] && ok || bad "R1 A3 18:47 the culprit row parks"
b11_mc_wait_launch "$T" 1 || true
case "$(row)" in "BLOCKED_HUMAN	queue-dequeued: checks ($NAMES)") ok ;; *) bad "R1 A3 the row is BLOCKED_HUMAN queue-dequeued: $(row)" ;; esac
[ "$(grep -c . "$T/launch.txt")" = 1 ] && ok || bad "R1 A3 the resolver is launched for this PR"
step A "bin/blocked-resolver.sh (queue-dequeued)" "parked and handed off, resolver launched"
# The resolver tick of the launch: the brief, then the ladder answers fix-round.
b11_br_rec "$T" '{"project":"tproj","rkey":"tproj-TP-9","fixrounds":0,"attempts":[]}'
LAD=$( . "$T/br-drv.sh"; MC_STATE_DIR="$T/state"; . "$REPO/bin/lib/mc-eject-cause.sh"
  brqd_note tproj tproj-TP-9 2542 "$URL" && brqd_ladder tproj 2542 queue-dequeued "$URL" mechanical && echo fix-round )
[ "$LAD" = fix-round ] && ok || bad "R1 A4 the resolver writes the brief and goes to the fix round: $LAD"
case "$(REC | jq -r '.dequeue.brief')" in *"Unit tests shard 4/4"*) ok ;; *) bad "R1 A4 the brief names the failing checks" ;; esac
step A "bin/blocked-resolver.sh fix round" "fix round with the failing batch checks"

# ── Segment B: the conflict, the conflict rounds, the lead BLOCK ──────────
at 2026-11-30T07:01:00Z
( . "$T/mc-drv.sh"; mc_transition "$KEY" BLOCKED_HUMAN "conflict-unresolvable: lib/nav.ts" "$F2" "$F2" "$URL" APPROVE DIRTY - >/dev/null )
step B "bin/blocked-resolver.sh (conflict-unresolvable)" "main moved; the merge conflicts"
b11_br_rec "$T" '{"project":"tproj","rkey":"tproj-TP-9","fixrounds":0,"mechanicals":1,"attempts":[]}'
RR() { ( . "$T/br-drv.sh"; br_record tproj tproj-TP-9 fix-round conflict-unresolvable "$1" fixrounds "$URL" "$2" ); }
at 2026-11-30T07:48:00Z; RR "agent rc=0, verify rc=1 — no verified commit" "$F2"; step B "bin/blocked-resolver.sh (conflict round 1)" "no verified commit"
at 2026-11-30T08:31:00Z; RR "pushed cbbc3c27" "$F2"; step B "bin/blocked-resolver.sh (conflict round 2)" "pushed cbbc3c27, CI red"
at 2026-11-30T08:35:00Z
( . "$T/mc-drv.sh"; mc_transition "$KEY" HEAD_MOVED "head moved to cbbc3c27" "$CB" "$F2" "$URL" APPROVE UNSTABLE - >/dev/null )
step B "conductor HEAD_MOVED" "the conductor sees the pushed head"
at 2026-11-30T09:23:00Z
printf '%s\n' "$CB" > "$T/vd.txt"; printf '%s\tBLOCK\tlead\t7\n' "$CB" > "$T/vd.tsv"
printf -- '- [BLOCK user-flows] app/(app)/inner-circle/page.tsx: the page has no registry entry\n' > "$T/note.txt"
step B "conductor HEAD_MOVED" "lead BLOCK row on cbbc3c27; the block gate refuses its re-review"
# The TTL tick: stuck_rekick hands it to the resolver.
at 2026-11-30T09:35:00Z
( . "$T/mc-drv.sh"; stuck_rekick "$KEY" HEAD_MOVED "-" o/r 2542 "$URL" "$CB" UNSTABLE MERGEABLE main main red BLOCK "$F2" mergify 0 )
case "$(row)" in "BLOCKED_HUMAN	head-not-reapproved:"*) ok ;; *) bad "R1 B5 HEAD_MOVED past its TTL with CI red and a BLOCK goes to the resolver: $(row)" ;; esac
grep -q 'the alert is the action' "$T/log.txt" && bad "R1 B5 no 'the alert is the action' line" || ok
step B "bin/blocked-resolver.sh (head-not-reapproved)" "HEAD_MOVED past its TTL handed off"
# The review fix round runs: the conflict rounds did not spend it.
at 2026-11-30T09:48:00Z
printf '%s' "$CB" > "$T/cur.txt"; printf red > "$T/ci.txt"; printf 0 > "$T/judged.rc"; printf 0 > "$T/vd.rc"
: > "$T/say.txt"; ( . "$T/br-drv.sh"; OBSERVE=1; br_fix_terminal() { say "TERMINAL"; }; br_fix_round tproj 2542 head-not-reapproved "$URL" - TP-9 ) >/dev/null 2>&1
grep -q 'WOULD run a fix round' "$T/say.txt" && ok || bad "R1 B6 a review fix round runs after 2 conflict rounds: $(cat "$T/say.txt")"
( . "$T/br-drv.sh"; br_record tproj tproj-TP-9 fix-round head-not-reapproved "agent rc=0, verify rc=1 — no verified commit" fixrounds "$URL" "$CB" )
step B "bin/blocked-resolver.sh (review round 1)" "review fix round against the lead's findings"
# The next tick at the cap: the waiver lets the rebuild run on this tick.
at 2026-11-30T10:30:00Z
: > "$T/say.txt"; ( . "$T/br-drv.sh"; br_fix_round tproj 2542 head-not-reapproved "$URL" - TP-9 ) >/dev/null 2>&1
grep -q 'supersede guard waived' "$T/say.txt" && ok || bad "R1 B7 at the review cap the guard is waived: $(cat "$T/say.txt")"
[ "$(grep -c '^enqueue TP-9' "$T/enq.txt")" = 1 ] && ok || bad "R1 B7 a fresh rebuild is enqueued on this tick: $(cat "$T/enq.txt")"
grep -q 'retried next tick' "$T/say.txt" && bad "R1 B7 no 'retried next tick'" || ok
step B "rebuild-fresh job" "the stale PR is closed and the ticket is rebuilt against current main"

# ── §R2: no step older than 60 minutes without a transition ───────────────
GAP=$(awk -F'\t' '{ if ($1 == s && $2 - t > m) m = $2 - t; s = $1; t = $2 } END { print m + 0 }' "$STEPS")
[ "$GAP" -le 3600 ] && ok || bad "R2 the longest gap inside a segment is ${GAP}s (> 3600): $(cat "$STEPS")"
[ "$(cut -f3 "$STEPS" | grep -c .)" = "$(grep -c . "$STEPS")" ] && ok || bad "R1 every step names an owner"
echo "replay-2542 steps (segment, epoch, owner, what):"; cat "$STEPS"

[ "$(grep -c . "$T/vendor.txt")" = 0 ] && ok || bad "Z vendor calls: $(cat "$T/vendor.txt")"
echo "replay-2542.bh-11152: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
