#!/bin/bash
# hub-load: builds a scratch harness with a fake bin/lane-alert.sh pager and reads two lines of the rendered bin/blocked-resolver.sh; no hub script runs
# tests/br-capped-block.bh-11152-test.sh — at the review fix cap, an
# ALWAYS-BLOCK lead verdict on the head plus a block gate that refuses its
# re-review rebuilds on the same tick (BH-11152 item 3); a refused re-plan
# ends ABANDONED after BR_REPLAN_STALL_TICKS ticks, never "retried next tick"
# for ever; a conductor queue-dequeued park is not declined green-at-head.
# Drives the real chain br_fix_terminal -> brlad_review_replan ->
# br_rebuild_fresh -> br_supersede_guard -> brcb_waive, with GitHub, the
# verdicts table and the queue stubbed (tests/lib/bh-11152.sh).
#   §C1 cap 2/2, lead BLOCK + floor line, conductor row HEAD_MOVED (park-moved-on)
#       -> waiver line, one rebuild job on the same tick
#   §C2 the same through the verdict branch (the row is a park)
#   §C3 the rebuild cap is used -> ABANDONED and one page
#   §C4a-h the negatives -> the old decline
#   §C5 a decline the waiver does not cover (BR_CAPPED_BLOCK_WAIVE=0) on 3
#       ticks -> "retried next tick" on each, never ABANDONED, one page on tick 2
#   §C5a a counted decline the waiver covers -> ABANDONED on tick 2; a MERGE
#       row, a NOTE-only BLOCK, unspent review rounds -> one page, no ABANDONED
#   §C5b-e hold / settle-window / unreadable / a new head -> no count
#   §C6 queue-dequeued on a green head -> no green-at-head decline
#   §C7 BR_REPLAN_STALL_TICKS absent -> 2; 3 -> abandons on tick 3
#   §Z  0 vendor calls
# Run: bash tests/br-capped-block.bh-11152-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: br-capped-block.bh-11152: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
. "$REPO/tests/lib/bh-11152.sh" || exit 1
[ -r "$REPO/bin/blocked-resolver.d/bh-11152-capped-block.sh" ] && ok || bad "P0 the capped-block fragment is missing"
for k in BR_CAPPED_BLOCK_WAIVE BR_REPLAN_STALL_TICKS; do
  [ -r "$REPO/catalog/lanes.d/blocked-resolver.knobs.d/$k.json" ] && ok || bad "P0 the $k knob row is missing"
done
b11_br_drv "$REPO" "$T" || exit 1
URL=https://github.com/o/r/pull/9
CB=cbbc3c279734cbbc3c279734cbbc3c279734cbbc
NEW=dddd3c279734cbbc3c279734cbbc3c279734cbbc
FLOOR='- [BLOCK user-flows] app/(app)/inner-circle/page.tsx: the page has no registry entry, so no menu reaches it
- [NOTE] card.tsx:12: padding'
NOTES='- [BLOCK] card.tsx:12: card padding is 14 px, the prototype has 16 px'
REC() { cat "$T/bh/state/blocked-resolver/tproj/tproj-TP-9.json"; }
n() { grep -c . "$T/$1.txt" 2>/dev/null; }
# A ticket at its review fix cap (2 review rounds after 2 conflict rounds),
# no rebuild yet; the PR on cbbc3c27, CI red, a lead BLOCK with a floor line.
RESET() { local f; for f in say alerts abandon enq bdm vendor pages; do : > "$T/$f.txt"; done
  scratch_rm "$T/bh/state/blocked-resolver/tproj" 2>/dev/null; scratch_rm "$T/bh/state/build-notes" 2>/dev/null
  mkdir -p "$T/bh/state/build-notes"
  b11_br_rec "$T" "$(jq -nc --arg u "$URL" '{project:"tproj",rkey:"tproj-TP-9",fixrounds:4,fixrounds_review:2,rebuilds:0,outcome:"",
    review_fix_heads:["cbbc3c279734cbbc3c279734cbbc3c279734cbbc"],attempts:[
    {at:"2026-11-30T07:48:00Z",action:"fix-round",reason:"conflict-unresolvable",detail:"agent rc=0, verify rc=1 — no verified commit",url:$u},
    {at:"2026-11-30T08:31:00Z",action:"fix-round",reason:"conflict-unresolvable",detail:"pushed cbbc3c27",url:$u},
    {at:"2026-11-30T09:00:00Z",action:"fix-round",reason:"review-changes-requested",detail:"no verified commit",url:$u},
    {at:"2026-11-30T09:30:00Z",action:"fix-round",reason:"review-changes-requested",detail:"no verified commit",url:$u}]}')"
  printf '%s' "$CB" > "$T/cur.txt"; printf red > "$T/ci.txt"; printf 3 > "$T/judged.rc"; printf 0 > "$T/vd.rc"
  printf '%s\tBLOCK\tlead\t7\n' "$CB" > "$T/vd.tsv"; printf '%s\n' "$FLOOR" > "$T/note.txt"
  printf 'o/r#9\tHEAD_MOVED\t1\t%s\t%s\t-\tmoved\t%s\n' "$CB" "$CB" "$URL" > "$T/rows.tsv"; }
TERM() { ( . "$T/br-drv.sh"; br_fix_terminal tproj 9 "${1:-review-changes-requested}" "$URL" - TP-9 ) >/dev/null 2>&1; }
GUARD() { ( . "$T/br-drv.sh"; br_supersede_guard tproj tproj-TP-9 9 "${1:-review-changes-requested}" "$URL" ) >/dev/null 2>&1; }
WAIVED() { grep -c 'supersede guard waived' "$T/say.txt"; }

# ── §C1: park-moved-on is waived, the rebuild runs this tick ──────────────
RESET; TERM
[ "$(WAIVED)" = 1 ] && grep -q 'the lead BLOCK on cbbc3c279734 outlasted the review fix rounds (2/2) and the block gate refuses its re-review — supersede guard waived (park-moved-on)' "$T/say.txt" && ok || bad "C1 one waiver line: $(cat "$T/say.txt")"
grep -q 'SUPERSEDE DECLINED' "$T/say.txt" && bad "C1 no decline: $(grep DECLINED "$T/say.txt")" || ok
[ "$(grep -c '^enqueue TP-9' "$T/enq.txt")" = 1 ] && grep -q '^close ' "$T/enq.txt" && ok || bad "C1 the PR is closed and one rebuild is enqueued: $(cat "$T/enq.txt")"
[ "$(REC | jq -r '(.rebuild_jobs // []) | length')" = 1 ] && [ "$(REC | jq -r '.review_replans')" = 1 ] && ok || bad "C1 one job, review_replans=1: $(REC | jq -c '{rebuild_jobs,review_replans}')"
grep -q 're-plan 1 of 1 enqueued' "$T/say.txt" && ok || bad "C1 the re-plan was bought on this tick"
grep -q 'retried next tick' "$T/say.txt" && bad "C1 no 'retried next tick' line" || ok
# head-not-reapproved (the conductor's HEAD_MOVED hand-off) takes the same waiver.
RESET; jq -c '.fixrounds_review = 1' <<<"$(REC)" > "$T/r.json" && b11_br_rec "$T" "$(cat "$T/r.json")"
TERM head-not-reapproved
[ "$(WAIVED)" = 1 ] && [ "$(grep -c '^enqueue TP-9' "$T/enq.txt")" = 1 ] && ok || bad "C1 head-not-reapproved at its cap (1/1) rebuilds on this tick: $(cat "$T/say.txt")"

# ── §C2: the verdict branch ───────────────────────────────────────────────
RESET; printf 0 > "$T/judged.rc"; printf 'o/r#9\tBLOCKED_HUMAN\t1\t%s\t%s\t-\thead-not-reapproved\t%s\n' "$CB" "$CB" "$URL" > "$T/rows.tsv"
TERM
grep -q 'supersede guard waived (verdict)' "$T/say.txt" && [ "$(WAIVED)" = 1 ] && ok || bad "C2 the verdict decline is waived: $(cat "$T/say.txt")"
[ "$(grep -c '^enqueue TP-9' "$T/enq.txt")" = 1 ] && [ "$(n bdm)" = 0 ] && ok || bad "C2 one rebuild, no decline mark"

# ── §C3: the rebuild cap is used ──────────────────────────────────────────
RESET; jq -c '.rebuilds = 3 | .rebuild_jobs = [{id:"a"},{id:"b"},{id:"c"}]' <<<"$(REC)" > "$T/r.json" && b11_br_rec "$T" "$(cat "$T/r.json")"
TERM
[ "$(n abandon)" = 1 ] && [ "$(n alerts)" = 1 ] && [ "$(REC | jq -r .outcome)" = ABANDONED ] && ok || bad "C3 ABANDONED and one page (abandon $(n abandon), alerts $(n alerts), outcome $(REC | jq -r .outcome))"
[ "$(grep -c '^enqueue' "$T/enq.txt")" = 0 ] && ok || bad "C3 no rebuild at the cap"

# ── §C4: the negatives keep the decline ───────────────────────────────────
neg() { # neg <label> <expected decline kind> [reason]
  GUARD "${3:-review-changes-requested}"; local rc=$?
  [ "$rc" = 1 ] && grep -q "SUPERSEDE DECLINED ($2)" "$T/say.txt" && [ "$(WAIVED)" = 0 ] && ok || bad "C4$1 the $2 decline stands (rc $rc): $(cat "$T/say.txt")"; }
RESET; jq -c '.fixrounds_review = 1' <<<"$(REC)" > "$T/r.json" && b11_br_rec "$T" "$(cat "$T/r.json")"; neg a park-moved-on
RESET; printf '%s\n' "$NOTES" > "$T/note.txt"; ( export B11_X=1; GUARD head-not-reapproved ) ; grep -q 'SUPERSEDE DECLINED (park-moved-on)' "$T/say.txt" && [ "$(WAIVED)" = 0 ] && ok || bad "C4b a BLOCK with no ALWAYS-BLOCK line is not waived: $(cat "$T/say.txt")"
RESET; printf '%s\tMERGE\tlead\t8\n' "$CB" > "$T/vd.tsv"; neg c park-moved-on
RESET; printf 0 > "$T/judged.rc"; printf '%s\tMERGE\tlead\t8\n' "$CB" > "$T/vd.tsv"; neg c2 verdict
RESET; printf 2 > "$T/vd.rc"; neg d park-moved-on
RESET; jq -c '.fixrounds_review = 0' <<<"$(REC)" > "$T/r.json" && b11_br_rec "$T" "$(cat "$T/r.json")"; neg e park-moved-on conflict-unresolvable
RESET; printf '%s\tBLOCK\tlead\t7\n' "$NEW" > "$T/vd.tsv"; neg f park-moved-on
RESET; ( export BR_CAPPED_BLOCK_WAIVE=0; neg g park-moved-on )
RESET; : > "$T/vd.tsv"; neg h park-moved-on
RESET; printf '%s\tBLOCK\tbox\t7\n' "$CB" > "$T/vd.tsv"; neg h2 park-moved-on

# ── §C5: the stall bound ──────────────────────────────────────────────────
# The fake pager: bin/lane-alert.sh logs one line per page to pages.txt.
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/pages.txt"\n' "$T" > "$T/bh/bin/lane-alert.sh"; chmod +x "$T/bh/bin/lane-alert.sh"
# The kill switch at 0 is the old path: the PR is never closed by the stall
# bound (lead review of #11181 at dbc40c53, [BLOCK data-loss]).
RESET
for tick in 1 2 3; do : > "$T/say.txt"; ( export BR_CAPPED_BLOCK_WAIVE=0; TERM ); cp "$T/say.txt" "$T/tick$tick.txt"; done
for tick in 1 2 3; do grep -q 'retried next tick' "$T/tick$tick.txt" && ok || bad "C5 tick $tick: the old retry line: $(cat "$T/tick$tick.txt")"; done
grep -q 'refused on 2 ticks in a row on cbbc3c279734 (park-moved-on), and the capped-BLOCK waiver does not cover it — paged, the PR stays open' "$T/tick2.txt" && ok || bad "C5 tick 2: the page line: $(cat "$T/tick2.txt")"
grep -q 'ABANDONED' "$T/tick2.txt" "$T/tick3.txt" && bad "C5 no ABANDONED line" || ok
[ "$(n abandon)" = 0 ] && [ "$(n alerts)" = 0 ] && [ "$(REC | jq -r '.outcome // ""')" != ABANDONED ] && [ "$(grep -c '^enqueue\|^close' "$T/enq.txt")" = 0 ] && ok || bad "C5 never ABANDONED, nothing closed (abandon $(n abandon), outcome $(REC | jq -r .outcome), enq $(cat "$T/enq.txt"))"
[ "$(n pages)" = 1 ] && grep -q 'replan-stall-tproj-tproj-TP-9-cbbc3c27-park-moved-on' "$T/pages.txt" && ok || bad "C5 one page over 3 ticks: $(cat "$T/pages.txt")"
STALL() { ( . "$T/br-drv.sh"; BR_SUP_LAST_KIND="$1"; BR_SUP_LAST_HEAD="$2"; brcb_stall tproj tproj-TP-9 9 review-changes-requested "$URL" - TP-9 ); }
for k in hold settle-window verdict-unreadable head-unreadable; do
  RESET; STALL "$k" "$CB"; STALL "$k" "$CB"; RC=$?
  [ "$RC" = 1 ] && [ "$(n abandon)" = 0 ] && [ "$(REC | jq -r '.replan_stall // "none"')" = none ] && ok || bad "C5 $k is not counted (rc $RC, abandon $(n abandon))"
done
RESET; STALL park-moved-on "$CB"; STALL park-moved-on "$NEW"; RC=$?
[ "$RC" = 1 ] && [ "$(REC | jq -c .replan_stall)" = "{\"head\":\"$NEW\",\"kind\":\"park-moved-on\",\"n\":1}" ] && [ "$(n abandon)" = 0 ] && ok || bad "C5e a new head starts again: $(REC | jq -c .replan_stall)"
RESET; STALL park-moved-on "$CB"; STALL verdict "$CB"; RC=$?
[ "$RC" = 1 ] && [ "$(REC | jq -r .replan_stall.n)" = 1 ] && ok || bad "C5e a new kind starts again"

# §C5a: the bound closes only what the waiver covers.
RESET; STALL verdict "$CB"; STALL verdict "$CB"; RC=$?
[ "$RC" = 0 ] && [ "$(n abandon)" = 1 ] && [ "$(n pages)" = 0 ] && grep -q 'refused on 2 ticks in a row on cbbc3c279734 (verdict) — ABANDONED' "$T/say.txt" && ok || bad "C5a a capped ALWAYS-BLOCK lead BLOCK: ABANDONED on tick 2 (rc $RC, abandon $(n abandon)): $(cat "$T/say.txt")"
stall_keep() { # stall_keep <label> <kind> — 3 ticks, one page, no ABANDONED
  STALL "$2" "$CB"; STALL "$2" "$CB"; STALL "$2" "$CB"; local rc=$?
  [ "$rc" = 1 ] && [ "$(n abandon)" = 0 ] && [ "$(REC | jq -r '.outcome // ""')" != ABANDONED ] && [ "$(n pages)" = 1 ] && ok \
    || bad "C5a $1: no ABANDONED, one page (rc $rc, abandon $(n abandon), pages $(n pages)): $(cat "$T/say.txt")"; }
RESET; printf '%s\tMERGE\tlead\t8\n' "$CB" > "$T/vd.tsv"; stall_keep "a lead MERGE row" verdict
RESET; printf '%s\n' "$NOTES" > "$T/note.txt"; stall_keep "a NOTE-only lead BLOCK" verdict
RESET; jq -c '.fixrounds_review = 1' <<<"$(REC)" > "$T/r.json" && b11_br_rec "$T" "$(cat "$T/r.json")"; stall_keep "review rounds not spent" park-moved-on
RESET; : > "$T/vd.tsv"; stall_keep "a conductor row moved on, no BLOCK" park-moved-on

# ── §C6: queue-dequeued is not declined green-at-head ─────────────────────
RESET; printf green > "$T/ci.txt"; printf 0 > "$T/judged.rc"; : > "$T/vd.tsv"
printf 'o/r#9\tBLOCKED_HUMAN\t1\t%s\t%s\t-\tqueue-dequeued: checks (x)\t%s\n' "$CB" "$CB" "$URL" > "$T/rows.tsv"
GUARD queue-dequeued; RC=$?
[ "$RC" = 0 ] && ! grep -q green-at-head "$T/say.txt" && ok || bad "C6 a queue-dequeued park on a green head passes the guard (rc $RC): $(cat "$T/say.txt")"
: > "$T/say.txt"; GUARD red-twice; RC=$?
[ "$RC" = 1 ] && grep -q 'SUPERSEDE DECLINED (green-at-head)' "$T/say.txt" && ok || bad "C6 red-twice on a green head still declines (rc $RC)"

# ── §C7: the knob ─────────────────────────────────────────────────────────
grep -q '"default": 2' "$REPO/catalog/lanes.d/blocked-resolver.knobs.d/BR_REPLAN_STALL_TICKS.json" && ok || bad "C7 the row default is 2"
RESET; ( unset BR_REPLAN_STALL_TICKS; STALL verdict "$CB"; STALL verdict "$CB" )
[ "$(n abandon)" = 1 ] && ok || bad "C7 no knob: ABANDONED on tick 2"
RESET; ( export BR_REPLAN_STALL_TICKS=3; STALL verdict "$CB"; STALL verdict "$CB" ); A2=$(n abandon)
( export BR_REPLAN_STALL_TICKS=3; STALL verdict "$CB" )
[ "$A2" = 0 ] && [ "$(n abandon)" = 1 ] && ok || bad "C7 BR_REPLAN_STALL_TICKS=3: ABANDONED on tick 3 (after 2: $A2, after 3: $(n abandon))"

# ── §C5f: br_cap_notes' floor answer is one ticket's ──────────────────────
# A stale BR_CAPN_FLOOR=1 from the ticket before must not stand in for the
# ALWAYS-BLOCK read of this ticket: br_one resets it.
awk '/^br_one\(\) \{/ {p=1} p {n++} p && n <= 15 && /^  BR_CAPN_FLOOR=0$/ {f=1} END {exit !f}' "$REPO/bin/blocked-resolver.sh" && ok || bad "C5f br_one sets BR_CAPN_FLOOR=0 before it dispatches"
RESET; printf '%s\n' "$NOTES" > "$T/note.txt"
( . "$T/br-drv.sh"; BR_CAPN_FLOOR=1; eval "$(grep -m1 '^  BR_CAPN_FLOOR=0$' "$REPO/bin/blocked-resolver.sh")"; br_supersede_guard tproj tproj-TP-9 9 review-changes-requested "$URL" ) >/dev/null 2>&1; RC=$?
[ "$RC" = 1 ] && [ "$(WAIVED)" = 0 ] && ok || bad "C5f after br_one's reset a NOTE-only BLOCK is not waived on the last ticket's floor answer (rc $RC): $(cat "$T/say.txt")"
: > "$T/say.txt"; ( . "$T/br-drv.sh"; BR_CAPN_FLOOR=1; br_supersede_guard tproj tproj-TP-9 9 review-changes-requested "$URL" ) >/dev/null 2>&1
[ "$(WAIVED)" = 1 ] && ok || bad "C5f control: the floor answer of this call does waive"

[ "$(grep -c . "$T/vendor.txt")" = 0 ] && ok || bad "Z vendor calls: $(cat "$T/vendor.txt")"
echo "br-capped-block.bh-11152: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
