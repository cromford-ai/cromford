#!/bin/bash
# tests/br-fix-family.bh-11152-test.sh — conflict fix rounds and review fix
# rounds have separate counts (BH-11152 item 2). On project-4 #2542 two conflict
# rounds spent `fix=2/2` and the review BLOCK after them got no round at all.
# Drives the real br_record, br_fix_round (its cap check, in observe mode),
# br_head_reset and the ladder-rung lines of br_one, with
# bin/blocked-resolver.d/bh-11152-fix-family.sh sourced.
#   §F1 2 conflict rounds -> the review family reads 0; a review round runs
#   §F2 2 review rounds -> the conflict family reads 0; the review cap is reached
#   §F3 a record from before BH-11152 (no field) -> every family reads the total
#   §F4 a head reset -> both 0
#   §F5 br_fix_cap is unchanged for 5 reasons (out of scope: the limits)
#   §F6 the ladder rung of br_one reads the family count
#   §Z  0 vendor calls
# Run: bash tests/br-fix-family.bh-11152-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: br-fix-family.bh-11152: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
. "$REPO/tests/lib/bh-11152.sh" || exit 1
[ -r "$REPO/bin/blocked-resolver.d/bh-11152-fix-family.sh" ] && ok || bad "P0 the fix-family fragment is missing"
b11_br_drv "$REPO" "$T" || exit 1
URL=https://github.com/o/r/pull/9
HEAD=cbbc3c279734cbbc3c279734cbbc3c279734cbbc
REC() { cat "$T/bh/state/blocked-resolver/tproj/tproj-TP-9.json"; }
RESET() { scratch_rm "$T/bh/state/blocked-resolver/tproj" 2>/dev/null; : > "$T/say.txt"
  b11_br_rec "$T" '{"project":"tproj","rkey":"tproj-TP-9","fixrounds":0,"attempts":[]}'; }
ROUND() { ( . "$T/br-drv.sh"; br_record tproj tproj-TP-9 fix-round "$1" "a round" fixrounds "$URL" "$HEAD" ); }
USED() { ( . "$T/br-drv.sh"; st=$(br_load tproj tproj-TP-9); brff_used "$st" "$1" "$(br_num "$st" fixrounds)" ); }
# The cap check of the real br_fix_round, in observe mode: "WOULD run" or "already ran".
CAPCHK() { : > "$T/say.txt"; ( . "$T/br-drv.sh"; OBSERVE=1; br_fix_terminal() { say "TERMINAL $*"; }; br_fix_round tproj 9 "$1" "$URL" - TP-9 ) >/dev/null 2>&1; cat "$T/say.txt"; }

# ── §F1 ───────────────────────────────────────────────────────────────────
RESET; ROUND conflict-unresolvable; ROUND conflict-unresolvable
[ "$(REC | jq -r .fixrounds)" = 2 ] && ok || bad "F1 the total still counts every round: $(REC | jq -c .)"
[ "$(USED review-changes-requested)" = 0 ] && ok || bad "F1 the review family reads 0 after 2 conflict rounds: $(USED review-changes-requested)"
[ "$(USED conflict-unresolvable)" = 2 ] && ok || bad "F1 the conflict family reads 2"
OUT=$(CAPCHK review-changes-requested)
case "$OUT" in *"WOULD run a fix round"*) ok ;; *) bad "F1 a review round runs after 2 conflict rounds (0 of 2): $OUT" ;; esac
case "$OUT" in *"already ran"*) bad "F1 the review round is not refused" ;; *) ok ;; esac
OUT=$(CAPCHK head-not-reapproved)
case "$OUT" in *"WOULD run a fix round"*) ok ;; *) bad "F1 a head-not-reapproved round runs after 2 conflict rounds: $OUT" ;; esac

# ── §F2 ───────────────────────────────────────────────────────────────────
RESET; ROUND review-changes-requested; ROUND head-not-reapproved
[ "$(REC | jq -r .fixrounds_review)" = 2 ] && [ "$(REC | jq -r .fixrounds)" = 2 ] && ok || bad "F2 two review rounds: $(REC | jq -c '{fixrounds,fixrounds_review}')"
[ "$(USED conflict-unresolvable)" = 0 ] && ok || bad "F2 the conflict family is unchanged by review rounds"
OUT=$(CAPCHK review-changes-requested)
case "$OUT" in *"the fix round already ran 2 time(s) of 2"*TERMINAL*) ok ;; *) bad "F2 the review cap is reached: $OUT" ;; esac
OUT=$(CAPCHK conflict-unresolvable)
case "$OUT" in *"WOULD run a fix round"*) ok ;; *) bad "F2 a conflict round still runs: $OUT" ;; esac

# ── §F3 ───────────────────────────────────────────────────────────────────
b11_br_rec "$T" '{"project":"tproj","rkey":"tproj-TP-9","fixrounds":2,"attempts":[]}'
[ "$(USED review-changes-requested)" = 2 ] && [ "$(USED conflict-unresolvable)" = 2 ] && ok || bad "F3 no field: the single count, each family reads the total"
b11_br_rec "$T" '{"project":"tproj","rkey":"tproj-TP-9","fixrounds":1,"fixrounds_review":3,"attempts":[]}'
[ "$(USED conflict-unresolvable)" = 0 ] && [ "$(USED red-twice)" = 0 ] && ok || bad "F3 total < review: floor 0"

# ── §F4 ───────────────────────────────────────────────────────────────────
RESET; ROUND review-changes-requested; ROUND conflict-unresolvable
( . "$T/br-drv.sh"; br_head_reset tproj tproj-TP-9 review-changes-requested "$URL" "$HEAD" 0000000000000000000000000000000000000001 ) >/dev/null
[ "$(REC | jq -r .fixrounds)" = 0 ] && [ "$(REC | jq -r .fixrounds_review)" = 0 ] && ok || bad "F4 a head reset sets both to 0: $(REC | jq -c '{fixrounds,fixrounds_review}')"
grep -q '.fixrounds_review = 0' "$REPO/bin/blocked-resolver.d/bh-8339-pr-record.sh" && ok || bad "F4 the PR reset sets .fixrounds_review = 0 too"

# ── §F5 ───────────────────────────────────────────────────────────────────
CAPS=$( . "$T/br-drv.sh"; st='{"fixrounds":2,"fixrounds_review":2}'
  for r in review-changes-requested queue-dequeued conflict-unresolvable head-not-reapproved red-twice; do printf '%s ' "$(br_fix_cap "$st" "$r" tproj)"; done
  printf '%s' "$(br_fix_cap '{"conflict_lines":10}' conflict-unresolvable tproj)" )
[ "$CAPS" = "2 1 1 1 1 2" ] && ok || bad "F5 br_fix_cap unchanged (review 2, queue-dequeued 1, shape 1, small 2): $CAPS"

# A merged-tree-red reason reads the TOTAL: mtr_fix_cap (BH-11225) builds its
# cap on the total, so earlier review rounds must not buy it more rounds.
MTR=$( . "$T/br-drv.sh"; . "$REPO/bin/blocked-resolver.d/bh-11225-merged-tree-red.sh"; st='{"fixrounds":3,"fixrounds_review":2}'
  for r in prequeue-red merged-tree-red; do used=$(brff_used "$st" "$r" 3); cap=$(br_fix_cap "$st" "$r" tproj); printf '%s/%s/%s ' "$used" "$cap" "$((cap - used))"; done
  printf '%s' "$(brff_used "$st" conflict-unresolvable 3)" )
[ "$MTR" = "3/5/2 3/5/2 1" ] && ok || bad "F5 prequeue-red and merged-tree-red read the total (3 used, cap 5, BR_MTR_HEAD_ATTEMPTS=2 left); conflict still 1: $MTR"

# ── §F6: the ladder rung lines of br_one, as they ship ────────────────────
grep -E '^    lfix=\$\(br_num "\$st" fixrounds\)|^    action=\$\(br_ladder_rung "\$class"' "$REPO/bin/blocked-resolver.sh" > "$T/rung.sh"
[ "$(grep -c . "$T/rung.sh")" = 2 ] && ok || bad "F6 the two rung lines are in bin/blocked-resolver.sh"
RUNG=$( . "$T/br-drv.sh"; st='{"fixrounds":2,"fixrounds_review":0,"mechanicals":1}'; class=review-blocked; reason=head-not-reapproved; . "$T/rung.sh"; printf '%s %s' "$action" "$lfix" )
[ "$RUNG" = "fix-round 0" ] && ok || bad "F6 2 conflict rounds, then head-not-reapproved: the rung is fix-round at 0: $RUNG"
RUNG=$( . "$T/br-drv.sh"; st='{"fixrounds":2,"fixrounds_review":1,"mechanicals":1}'; class=review-blocked; reason=head-not-reapproved; . "$T/rung.sh"; printf '%s %s' "$action" "$lfix" )
[ "$RUNG" = "rebuild-fresh 1" ] && ok || bad "F6 the review family at its cap: rebuild-fresh: $RUNG"

[ "$(grep -c . "$T/vendor.txt")" = 0 ] && ok || bad "Z vendor calls: $(cat "$T/vendor.txt")"
echo "br-fix-family.bh-11152: PASS=$PASS FAIL=$FAIL"
[ "$FAIL" = 0 ]
