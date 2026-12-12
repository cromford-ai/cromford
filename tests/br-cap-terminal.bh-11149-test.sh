#!/bin/bash
# tests/br-cap-terminal.bh-11149-test.sh — BH-11149: a PR at the review fix cap
# with a standing ALWAYS-BLOCK finding gets a terminal (a re-plan really
# queued, or ABANDONED after a bounded hold), and every terminal or park on
# this path posts one PR comment.
#
# THE INCIDENT (2026-11-30, project-6 #4031). The re-plan at the cap logged
# "not bought this tick" 211 times: the lead's BLOCK on the head, the very
# finding that sent the ticket to the re-plan, made br_supersede_guard decline
# the close every tick. Nothing ended the hold and nothing told the PR.
#
#   C1a-e br_supersede_guard (REAL): a lead BLOCK on a head whose review fix
#         rounds are spent no longer keeps the PR; 1/2 rounds, a pushed new
#         head, a ci-red park and a refunded round still decline
#   C2    the re-plan is bought: one `replan-queued <job>` comment with the job
#         and the last verify reason; the next tick posts nothing new
#   C3    a build is already in flight: one `replan-queued` comment, no abandon
#   C4    held, nothing in flight: tick 1 one `parked-held` comment, no
#         abandon; past BR_CAP_REPLAN_HOLD_SECS one br_abandon with the hold
#         line; tick 3 nothing more
#   C5    a HOLD on the ticket (BR_HOLD_PARKED=1): `parked-hold` once, never
#         abandoned. C6 an open sibling PR: `parked-sibling` once, never abandoned
#   C7    the cap still holds: no fix round is started on any path
#   C8    brct_adopt_note: a `round-failed` comment once per round; none for
#         a round with no verify reason
#   C9    brnn_note: one `parked-nothing-new` comment at the park, none below it
#   C10   bdm_skip clears a decline mark on a cap-spent head; keeps it below the cap
#   K1    BR_PATH_PR_COMMENTS=0: no comment call, one WOULD line
#   Z     no vendor call, no review dismissal
# Run: HARNESS_TEST_SANDBOX=1 bash tests/br-cap-terminal.bh-11149-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: br-cap-terminal.bh-11149: $1"; }
command -v jq >/dev/null || { echo "FAIL: jq missing"; exit 1; }
. "$DIR/tests/lib/br-9437.sh" || exit 1
FRAG="$DIR/bin/blocked-resolver.d/bh-11149-cap-terminal.sh"
[ -r "$FRAG" ] && ok || bad "C0 $FRAG is missing"
for k in BR_CAP_REPLAN_HOLD_SECS BR_PATH_PR_COMMENTS; do
  [ -r "$DIR/catalog/lanes.d/blocked-resolver.knobs.d/$k.json" ] && ok || bad "C0 the knob row $k is missing"
done

bl9_extract "$DIR" "$T" br_supersede_guard br_sup_write br_cap_key br_rkey br_file br_load br_save br_record \
  br_set_outcome br_set_field br_num br_json_edit br_slug_of_url br_has_field_value br_fix_cap br_pr_comment \
  br_job_for_enq || exit 1
bl9_tripwire "$T" || exit 1
H="$T/h"; mkdir -p "$H/bin" "$H/state/blocked-resolver" "$H/state/build-notes"
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/alerts.txt"\nexit 0\n' "$T" > "$H/bin/lane-alert.sh"
chmod +x "$H/bin/lane-alert.sh"
HEAD=$(printf 'c%.0s' {1..40})
OTHER=$(printf 'd%.0s' {1..40})
URL=https://github.com/o/r/pull/9
cat > "$T/drv.sh" <<EOF
set -u
PATH="$T/fakebin:\$PATH"
H="$H"; ST="$H/state/blocked-resolver"; NOTES="$H/state/build-notes"; LOG="$T/say.txt"; OBSERVE="\${OBSERVE:-0}"
BR_HOLD_PARKED=0
STAMP() { echo 2026-11-30T12:00:00Z; }
say() { printf '%s\n' "\$*" >> "\$LOG"; }
mc_slug_of_url() { printf '%s' "\${1#https://github.com/}" | sed 's#/pull/.*##'; }
mc_num_of_url() { grep -oE '[0-9]+\$' <<<"\$1"; }
br_pr_field() { cat "$T/prhead" 2>/dev/null || printf '%s' "$HEAD"; }
br_ladder_class() { case "\$1" in ci-red) echo ci-red ;; *) echo review ;; esac; }
br_judged_head() { return 1; }
br_is_sha() { [[ "\${1:-}" =~ ^[0-9a-f]{40}\$ ]]; }
br_sup_decline() { printf '%s\n' "\$7" >> "$T/decl.txt"; }
vd_standing() { printf 'BLOCK\tlead\t7\t2026-11-30T10:00:00Z\t-\tlead\n'; return 0; }
vd_clear_word() { return 1; }
to_merge_hold() { return 1; }
br_is_external() { return 1; }
br_event() { printf '%s\n' "\$*" >> "$T/events.txt"; }
gh_rest_comment() { printf '%s %s\n' "\$1" "\$2" >> "$T/gh.txt"; cat "\$3" >> "$T/bodies.txt"; return 0; }
job_ledger_put() { return 0; }
bn_put() { return 0; }
bn_used() { printf none; }
br_jobs_count() { printf '%s' "\${1:-}" | jq -r '(.rebuild_jobs // null) | if . == null then "null" else (length|tostring) end' 2>/dev/null; }
br_abandon() { printf '%s\n' "\$*" >> "$T/abandon.txt"; br_set_outcome "\$1" "\$2" ABANDONED; }
br_fix_round() { echo x >> "$T/rounds.txt"; }
br_fix_remote() { echo x >> "$T/rounds.txt"; }
queue_row() { echo x >> "$T/qrow.txt"; printf 'queued\t2026-11-30T10:00:00Z\t-\t-\t-'; }
br_pool_routed() { return 0; }
# The rebuild rung. \$T/buy: a job is bought. \$T/holdp: a HOLD (BR_HOLD_PARKED=1).
br_rebuild_fresh() { printf '%s\n' "\$*" >> "$T/rebuild.txt"
  say "\$1/\$2 [\$3]: SUPERSEDE DECLINED (settle-window) fixture: 900s of the 1800s window left"
  [ -e "$T/holdp" ] && BR_HOLD_PARKED=1
  [ -e "$T/buy" ] || return 0
  br_json_edit "\$1" "\$(br_cap_key "\$1" "\$2" "\$6")" '.rebuild_jobs = ((.rebuild_jobs // []) + [{id:("job-" + ((.rebuild_jobs // []) | length | tostring))}]) | .rebuilds = ((.rebuilds // 0) + 1)'; }
br_rebuild_inflight() { [ -e "$T/qdown" ] && return 2; [ -e "$T/inflight" ] || return 1; printf 'queued\t2026-11-30T10:00:00Z\t-\t-\t-'; }
bopg_open_pr_gate() { [ -e "$T/sibling" ] && { say "open PR #12 (ticket/tp-9-r4) for TP-9"; return 1; }; return 0; }
. "$DIR/bin/lib/comment-mark.sh"
. "$T/fns.sh"
for f in "$DIR"/bin/blocked-resolver.d/bh-9437-*.sh "$DIR"/bin/blocked-resolver.d/bh-9029-decline-mark.sh \\
         "$DIR"/bin/blocked-resolver.d/bh-10248-nothing-new-park.sh "$DIR"/bin/blocked-resolver.d/bh-11149-*.sh \\
         "$DIR"/bin/blocked-resolver.d/bh-11152-fix-family.sh; do
  [ -r "\$f" ] && . "\$f"
done
# The suite's stubs win over the fragments' (bopg_open_pr_gate is a fragment too).
bopg_open_pr_gate() { [ -e "$T/sibling" ] && { say "open PR #12 (ticket/tp-9-r4) for TP-9"; return 1; }; return 0; }
EOF
RECF="$H/state/blocked-resolver/tproj/tproj-TP-9.json"
REC() { cat "$RECF" 2>/dev/null; }
n() { cat "$T/$1.txt" 2>/dev/null | grep -c .; }
# RESET [fixrounds] [review_fix_heads-head] [refunds]
RESET() { local f; for f in "$H/state/blocked-resolver" "$H/state/build-notes" "$T"/{say,alerts,abandon,rebuild,gh,bodies,decl,events,qrow}.txt \
    "$T/buy" "$T/inflight" "$T/sibling" "$T/holdp" "$T/prhead" "$T/qdown"; do scratch_rm "$f" 2>/dev/null; done
  mkdir -p "$H/state/blocked-resolver/tproj"
  jq -nc --arg u "$URL" --arg h "${2:-$HEAD}" --argjson n "${1:-2}" --argjson r "${3:-0}" '{project:"tproj",rkey:"tproj-TP-9",
    fixrounds:$n, fixround_refunds:$r, review_fix_heads:[$h], rebuilds:0, outcome:"", sup_pr:$u, sup_head:"'"$HEAD"'", sup_settle:false,
    verify_fail:"typecheck rc 134: FATAL ERROR: Reached heap limit",
    rebuild_jobs:[{id:"TP-9@2026-11-28~r1", enqueued_at:"2026-11-30T10:00:00Z"}],
    attempts:[{at:"2026-11-30T09:00:00Z",action:"fix-round",reason:"review-changes-requested",detail:"agent rc=0, verify rc=1 — no verified commit · verify: typecheck rc 134: FATAL ERROR",url:$u,head:$h}]}' > "$RECF"; }
GUARD() { ( . "$T/drv.sh"; br_supersede_guard tproj tproj-TP-9 9 "${1:-review-changes-requested}" "$URL" ); }
# Pinned clock: 2026-11-30T12:00:00Z (the in-flight row was enqueued 2 h before).
NOW0=1796040000
TICK() { ( . "$T/drv.sh"; BRCT_NOW="${1:-$NOW0}" BR_CAPN_FLOOR=1 brlad_review_replan tproj 9 review-changes-requested "$URL" - TP-9 ); }

# ── C1: the supersede guard at the cap ────────────────────────────────────
RESET 2; GUARD; RC=$?
[ "$RC" = 0 ] && ok || bad "C1a a lead BLOCK on a cap-spent head must not keep the PR (rc $RC, declines: $(cat "$T/decl.txt" 2>/dev/null))"
grep -q 'review fix cap' "$T/say.txt" && ok || bad "C1a the log says why the BLOCK was passed over: $(cat "$T/say.txt")"
RESET 1; GUARD; RC=$?
[ "$RC" = 1 ] && grep -qx verdict "$T/decl.txt" && ok || bad "C1b 1 of 2 rounds: the BLOCK still keeps the PR (rc $RC)"
RESET 2 "$OTHER"; GUARD; RC=$?
[ "$RC" = 1 ] && ok || bad "C1c a head not in review_fix_heads (a person pushed) still declines (rc $RC)"
RESET 2; GUARD ci-red; RC=$?
[ "$RC" = 1 ] && ok || bad "C1d a ci-red park still declines on a BLOCK (rc $RC)"
RESET 2 "$HEAD" 1; GUARD; RC=$?
[ "$RC" = 1 ] && ok || bad "C1e a refunded round raises the cap to 3: 2 rounds still decline (rc $RC)"

# ── C2: the re-plan is bought ─────────────────────────────────────────────
RESET 2; touch "$T/buy"; TICK; RC=$?
[ "$RC" = 0 ] && [ "$(n rebuild)" = 1 ] && ok || bad "C2 one rebuild, rc 0 (rc $RC, rebuild $(n rebuild))"
[ "$(n gh)" = 1 ] && ok || bad "C2 one PR comment, got $(n gh): $(cat "$T/bodies.txt" 2>/dev/null)"
grep -q '<!-- harness-br-path: replan-queued job-1 -->' "$T/bodies.txt" && ok || bad "C2 the comment marker names the job: $(cat "$T/bodies.txt")"
grep -q 'job job-1' "$T/bodies.txt" && grep -q 'typecheck rc 134' "$T/bodies.txt" && grep -q '(2 of 2)' "$T/bodies.txt" && ok \
  || bad "C2 the comment names the job key, the cap and the last verify reason: $(cat "$T/bodies.txt")"
[ "$(REC | jq -r '.cap_terminal // ""')" = replan-queued ] && ok || bad "C2 cap_terminal=replan-queued: $(REC | jq -c '{cap_terminal}')"
TICK
[ "$(n gh)" = 1 ] && ok || bad "C2 the next tick posts nothing new, got $(n gh)"
( . "$T/drv.sh"; brct_comment "$URL" replan-queued job-1 "again" )
[ "$(n gh)" = 1 ] && ok || bad "C2 the same (PR, event, id) is posted once, got $(n gh)"

# ── C3: a build is already in flight ──────────────────────────────────────
RESET 2; touch "$T/inflight"; TICK
[ "$(n gh)" = 1 ] && grep -q 'harness-br-path: replan-queued TP-9@2026-11-28~r1' "$T/bodies.txt" && ok \
  || bad "C3 one replan-queued comment with the in-flight job: $(cat "$T/bodies.txt" 2>/dev/null)"
grep -q 'already queued' "$T/bodies.txt" && ok || bad "C3 the comment says the build is already queued"
[ "$(n abandon)" = 0 ] && [ "$(REC | jq -r '.cap_terminal // ""')" = replan-queued ] && ok || bad "C3 no abandon, cap_terminal=replan-queued"
TICK "$((NOW0 + 7200))"
[ "$(n gh)" = 1 ] && [ "$(n abandon)" = 0 ] && ok || bad "C3 the next tick: nothing new (gh $(n gh), abandon $(n abandon))"

# ── C4: held, nothing in flight — parked, then abandoned ──────────────────
RESET 2; TICK "$NOW0"
[ "$(n abandon)" = 0 ] && ok || bad "C4 tick 1 does not abandon"
[ "$(n gh)" = 1 ] && grep -q 'harness-br-path: parked-held cccccccccccc' "$T/bodies.txt" && ok || bad "C4 tick 1: one parked-held comment: $(cat "$T/bodies.txt" 2>/dev/null)"
grep -q 'settle-window' "$T/bodies.txt" && grep -q '2026-11-30 13:00Z' "$T/bodies.txt" && ok \
  || bad "C4 the parked comment names the hold and the abandon time (now + 3600 s): $(cat "$T/bodies.txt")"
[ "$(REC | jq -r '.cap_hold_since // ""')" = "$NOW0" ] && [ "$(REC | jq -r '.cap_hold_head // ""')" = "$HEAD" ] && ok || bad "C4 cap_hold_since/head set: $(REC | jq -c '{cap_hold_since,cap_hold_head}')"
TICK "$((NOW0 + 1800))"
[ "$(n abandon)" = 0 ] && [ "$(n gh)" = 1 ] && ok || bad "C4 inside the window: no abandon, no new comment"
TICK "$((NOW0 + 3600))"
[ "$(n abandon)" = 1 ] && ok || bad "C4 past the window: one br_abandon, got $(n abandon)"
grep -q 'held for 3600s' "$T/abandon.txt" && grep -q 'settle-window' "$T/abandon.txt" && ok || bad "C4 the abandon why names the hold: $(cat "$T/abandon.txt")"
[ "$(REC | jq -r '.cap_terminal // ""')" = abandoned ] && ok || bad "C4 cap_terminal=abandoned"
[ "$(REC | jq -r '.review_replans // 0')" = 0 ] && ok || bad "C4 a held tick never moves review_replans (BH-9437 P4)"
TICK "$((NOW0 + 7200))"
[ "$(n abandon)" = 1 ] && [ "$(n gh)" = 1 ] && ok || bad "C4 tick 3: no second abandon, no new comment (abandon $(n abandon), gh $(n gh))"

# ── C5/C6: a HOLD and an open sibling PR are never abandoned ──────────────
RESET 2; touch "$T/holdp"; TICK "$NOW0"; TICK "$((NOW0 + 7200))"
[ "$(n abandon)" = 0 ] && ok || bad "C5 a HOLD is never abandoned"
[ "$(n gh)" = 1 ] && grep -q 'harness-br-path: parked-hold cccccccccccc' "$T/bodies.txt" && ok || bad "C5 one parked-hold comment: $(cat "$T/bodies.txt" 2>/dev/null)"
RESET 2; touch "$T/sibling"; TICK "$NOW0"; TICK "$((NOW0 + 7200))"
[ "$(n abandon)" = 0 ] && ok || bad "C6 an open sibling PR is never abandoned"
[ "$(n gh)" = 1 ] && grep -q 'harness-br-path: parked-sibling cccccccccccc' "$T/bodies.txt" && ok || bad "C6 one parked-sibling comment: $(cat "$T/bodies.txt" 2>/dev/null)"

# ── C5b: an unreadable build queue is an unknown state — never abandoned ──
RESET 2; touch "$T/qdown"; TICK "$NOW0"; TICK "$((NOW0 + 7200))"
[ "$(n abandon)" = 0 ] && ok || bad "C5b an unreadable queue (inflight rc 2) is never abandoned, got $(n abandon)"
[ "$(n gh)" = 1 ] && grep -q 'harness-br-path: parked-hold cccccccccccc' "$T/bodies.txt" && ok || bad "C5b one parked-hold comment: $(cat "$T/bodies.txt" 2>/dev/null)"
grep -q 'build queue could not be read (rc 2)' "$T/say.txt" && ok || bad "C5b the log names the unreadable queue: $(cat "$T/say.txt")"

# ── C4b: a person pushed during the window — the stale head is not abandoned
RESET 2; TICK "$NOW0"; printf '%s' "$OTHER" > "$T/prhead"; TICK "$((NOW0 + 3600))"
[ "$(n abandon)" = 0 ] && ok || bad "C4b the live head moved: no abandon, got $(n abandon)"
grep -q 'not abandoned' "$T/say.txt" && ok || bad "C4b the log says why: $(cat "$T/say.txt")"
RESET 2; TICK "$NOW0"; : > "$T/prhead"; TICK "$((NOW0 + 3600))"
[ "$(n abandon)" = 0 ] && ok || bad "C4b an unreadable live head: no abandon, got $(n abandon)"

# ── C7: the cap still holds ───────────────────────────────────────────────
[ "$(n rounds)" = 0 ] && ok || bad "C7 no fix round is started on any cap path, got $(n rounds)"
RESET 2
[ "$( . "$T/drv.sh"; br_fix_cap "$(REC)" review-changes-requested tproj )" = 2 ] && ok || bad "C7 the fixture's cap is 2"

# ── C8: the hub posts a round's verify reason when it adopts it ───────────
ADOPT() { ( . "$T/drv.sh"; brct_adopt_note tproj tproj-TP-9 9 review-changes-requested "$URL" box1 ); }
RESET 2
jq -c '.attempts[-1].detail = "agent rc=0, verify rc=1 — no verified commit · verify: unit rc 1: FAIL x"' "$RECF" > "$T/r.json" && cp "$T/r.json" "$RECF"
ADOPT
[ "$(n gh)" = 1 ] && grep -q 'harness-br-path: round-failed cccccccccccc-r2' "$T/bodies.txt" && grep -q 'unit rc 1: FAIL x' "$T/bodies.txt" && ok \
  || bad "C8 one round-failed comment with the reason: $(cat "$T/bodies.txt" 2>/dev/null)"
grep -q 'fix round ran on box1: agent rc=0' "$T/say.txt" && ok || bad "C8 the adopt line is said as before: $(cat "$T/say.txt")"
ADOPT
[ "$(n gh)" = 1 ] && ok || bad "C8 a second adopt of the same round posts nothing, got $(n gh)"
RESET 2
jq -c '.attempts[-1].detail = "pushed abc1234 to ticket/tp-9"' "$RECF" > "$T/r.json" && cp "$T/r.json" "$RECF"
ADOPT
[ "$(n gh)" = 0 ] && grep -q 'fix round ran on box1: pushed abc1234' "$T/say.txt" && ok || bad "C8 a round with no verify reason: the say line only (gh $(n gh))"

# BH-11152 (lead review of 97d1798f3e3c): 2 conflict rounds, then 1 failed review round.
# The comment gives the review family's count (1 of 2), not the total (3 of 2).
RESET 2
jq -c '.fixrounds = 3 | .fixrounds_review = 1 | .attempts[-1].detail = "agent rc=0, verify rc=1 — no verified commit · verify: unit rc 1: FAIL y"' "$RECF" > "$T/r.json" && cp "$T/r.json" "$RECF"
ADOPT
[ "$(n gh)" = 1 ] && grep -q 'harness-br-path: round-failed cccccccccccc-r1' "$T/bodies.txt" && grep -q 'Fix round 1 of 2' "$T/bodies.txt" && grep -q 'another fix round can run' "$T/bodies.txt" && ok \
  || bad "C8 conflict rounds do not count in a review round comment: $(cat "$T/bodies.txt" 2>/dev/null)"

# ── C9: the nothing-new park ──────────────────────────────────────────────
RESET 2
NN() { ( . "$T/drv.sh"; BR_FIX_NOTHING_NEW_MAX=2 brnn_note tproj tproj-TP-9 9 review-changes-requested "$URL" box1 "" ); }
NN
[ "$(n gh)" = 0 ] && ok || bad "C9 below the max: no comment, got $(n gh)"
NN
[ "$(n gh)" = 1 ] && grep -q 'harness-br-path: parked-nothing-new cccccccccccc' "$T/bodies.txt" && grep -q 'A push to this PR re-opens it' "$T/bodies.txt" && ok \
  || bad "C9 at the park: one parked-nothing-new comment: $(cat "$T/bodies.txt" 2>/dev/null)"

# ── C10: a decline mark on a cap-spent head is cleared ────────────────────
MARK() { jq -c --arg u "$URL" --arg h "$HEAD" --arg l "0/$1/0/0" '.decl_mark = {url:$u, head:$h, vhead:$h, vrow:"7", vword:"BLOCK",
  kind:"verdict", reason:"review-changes-requested", ladder:$l, why:"fixture", logged:true}' "$RECF" > "$T/r.json" && cp "$T/r.json" "$RECF"; }
SKIP() { ( . "$T/drv.sh"; br_sup_alert() { :; }; bdm_skip resolver tproj 9 tproj-TP-9 review-changes-requested "$URL" "$(REC)" ); }
RESET 2; MARK 2; SKIP; RC=$?
[ "$RC" = 1 ] && [ "$(REC | jq -r 'has("decl_mark")')" = false ] && ok || bad "C10 a mark on a cap-spent head is cleared and the row runs (rc $RC)"
RESET 1; MARK 1; SKIP; RC=$?
[ "$RC" = 0 ] && [ "$(REC | jq -r 'has("decl_mark")')" = true ] && ok || bad "C10 below the cap the mark still skips the row (rc $RC)"

# ── K1: the comments knob off ─────────────────────────────────────────────
RESET 2; ( . "$T/drv.sh"; BRCT_NOW=$NOW0 BR_CAPN_FLOOR=1 BR_PATH_PR_COMMENTS=0 brlad_review_replan tproj 9 review-changes-requested "$URL" - TP-9 )
[ "$(n gh)" = 0 ] && ok || bad "K1 BR_PATH_PR_COMMENTS=0: no comment call, got $(n gh)"
[ "$(grep -c 'WOULD comment' "$T/say.txt")" = 1 ] && ok || bad "K1 one WOULD line: $(grep WOULD "$T/say.txt")"

# ── Z ─────────────────────────────────────────────────────────────────────
[ "$(bl9_vendor_calls "$T")" = 0 ] && ok || bad "Z vendor calls: $(cat "$T/vendor.txt")"
grep -q 'dismissals' "$T/gh.txt" 2>/dev/null && bad "Z no review is dismissed" || ok

echo "br-cap-terminal.bh-11149: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
