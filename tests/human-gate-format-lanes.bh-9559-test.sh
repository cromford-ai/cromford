#!/bin/bash
# tests/human-gate-format-lanes.bh-9559-test.sh — BH-9581 (BH-9559 part B
# section 1): the conductor, Tackler and needs-human asks write human gates and
# carry the 5-field block, and the three release seams. The jobs worker is REAL
# (tests/lib/human-gate-harness.sh): a human_gates row here is a row the route
# wrote.
#
#   L1  conductor: mc_transition into BLOCKED_HUMAN migration-gated writes one
#       row (conductor, migration-gated, irreversible, open, key PR-<n>) and the
#       page text of merge-conductor.sh's own mc_budget_check line carries the
#       5 fields
#   L2  NEEDS_HUMAN_VERDICT: one row, reason nhv
#   L3  the 5 BLOCKED_HUMAN reasons: one row each, with its class
#   L4  near misses (review-block, conflict-unresolvable, contested:…,
#       provenanceX, WAIT_CI, a same-state refresh): no row; leaving the gated
#       state removes the page note
#   L5  human_gate.format.enabled=0: no row, the page is today's text
#   L6  a re-ask on the same reason with no state change between (the
#       upsert dedupe): one row, re-asked. A re-park AFTER the PR left the
#       park: the old row is closed and one new open row exists (BH-9581
#       review: a stale gate never stays open, and a new park is asked anew)
#   L7  Tackler ask: the card text holds the 5 fields and the reply line, at
#       most 900 chars, one row lane tackler
#   L8  Tackler, flag 0: the card text is today's _ub_ask_text
#   L9  needs-human-hold.sh step 8: the alert holds the 5 fields; one row lane
#       needs-human
#   L10 needs-human, flag 0 or no key prefix: today's line
#   R1  hg_release conductor (reply or console), with "applied it" or the
#       gate's own recommended text, for all six asked reasons: rc 0 and ONE
#       keyed conductor run (MC_ONLY_PR=<slug>#<n>, a PATH-fake
#       bin/merge-conductor.sh) per answer; no label, no verdict, no GitHub
#       call; one merge-conductor.log line released=recheck (BH-9581 r2: the
#       conductor's own re-check is its release path; no answer forces a park)
#   R1b MC_KEYED_WAKE=0: rc 6, 0 runs, released=no; R1c a second answer
#       inside MC_KEYED_WAKE_MIN_S: rc 6, 0 new runs
#   R2  hg_release tackler (console): unblock-reply.sh gate-answer <p> <KEY> 1 <email>
#   R3  hg_release needs-human (console) `done: applied the key`: rc 0, ONE
#       POST to repos/<slug>/issues/<n>/comments whose first line is
#       `HUMAN-STEP-DONE: applied the key` and that carries
#       `<!-- hg-done:g-<id> -->`; the gate row is closed; the posted comment,
#       read back as our App's, lifts the pause (hold_classify) and is the
#       next build's evidence (nh_release_evidence)
#   R3c the same through the thread (HG_ANSWERED_BY=reply), `HUMAN-STEP-DONE:`
#   R3d the thread already has a person's done over the marker: 0 POST, closed
#   R3b `1` (the recommended text), `done`, `done:`, `I am done`, `not done: x`:
#       rc 6, 0 POST, stderr names `done:`
#   R3e HG_ANSWERED_BY=default with `done: x`: rc 4, 0 POST; no HG_ANSWERER: rc 4
#   R3f the POST fails: rc 1, the row stays open; an unreadable thread: rc 1,
#       0 POST; a board with no thread (a product board): rc 5
#   L11 a conductor gate closes when the park ends: leaving BLOCKED_HUMAN, or
#       MERGED, moves the open row to answered (answered_by NULL); a re-park on
#       the same reason keeps its row open
#   L12 the close does not depend on the note file (BH-9581 refute review):
#       a park whose note file is gone (the 14-day GC) still closes on MERGED;
#       a close the worker does not answer leaves a close-pending file, and the
#       next tick's mc_handoff_gc sends it again; a park that holds keeps its
#       note file fresh, so the GC keeps it; a same-state re-reason off a gated
#       reason closes the gate
#   R4  an irreversible reason answered by default: rc 4, 0 calls, 3 lanes
#   R5  the default answer (case and space variants) or hold: rc 0, 0 calls
#   R6  no HG_ANSWERED_BY: rc 4
# Run from anywhere (exit 0 = pass).
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/human-gate-harness.sh" || exit 1
. "$(dirname "$0")/lib/fixture-harness.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
done_() { echo "human-gate-format-lanes: $PASS passed, $FAIL failed"; [ "$FAIL" = 0 ]; exit $?; }

hgh_setup bin/needs-human-hold.sh bin/lib/hold.sh bin/lib/needs-human.sh bin/lib/gh-app-auth.sh \
  bin/lib/lane-switch.sh bin/lib/preplan-lib.sh bin/lib/needs-human/step-done.sh \
  bin/lib/unblock/card.sh bin/lib/unblock/act.sh; rc=$?
[ "$rc" = 3 ] && { echo "human-gate-format-lanes: SKIPPED, no jq or no node:sqlite"; exit 0; }
[ "$rc" = 0 ] || { bad "setup failed"; done_; }
LABELS=('Question: ' 'Recommended answer: ' 'Reasons: ' 'Default: ' 'Deadline (UTC): ')
has5() { local l; for l in "${LABELS[@]}"; do grep -qF "$l" "$1" 2>/dev/null || return 1; done; }
rows() { sql "SELECT count(*) FROM human_gates WHERE repo='$1' AND key='$2'"; }
B=9581 # fixed (D48): each run has its own scratch DB

# ══ L1-L6 the conductor ═══════════════════════════════════════════════════════
# The conductor libs in their own scratch root; their jobs client is the real one.
fx_mc_harness "$DIR" "$T/mc" >/dev/null || { bad "setup: fx_mc_harness"; done_; }
( cd "$DIR" && scratch_install_closure bin/lib/human-gate.sh "$T/mc/h" ) >/dev/null || { bad "setup: human-gate.sh"; done_; }
PAGE_LINE=$(grep -E '^[[:space:]]*mc_budget_check "\$KEY" "\$STATE" "\$SINCE" "\$URL" ' "$DIR/bin/merge-conductor.sh")
[ "$(grep -c . <<<"$PAGE_LINE")" = 1 ] && ok || bad "L1: merge-conductor.sh has no single mc_budget_check page line: [$PAGE_LINE]"
grep -q 'mc_human_gate_note "\$KEY"' <<<"$PAGE_LINE" && ok || bad "L1: the page line does not append mc_human_gate_note"
# mc <bash...> — run in a subshell with the conductor libs loaded.
mc() {
  ( export HARNESS="$T/mc/h" HG_JOBS_CLIENT="$H/bin/jobs-client.sh"
    # shellcheck source=/dev/null
    . "$T/mc/h/bin/lib/merge-conductor-lib.sh" && mc_init >/dev/null 2>&1
    eval "$1" ) 2>>"$T/mc.err"
}
# park <key> <state> <why> — mc_transition, as every park site calls it.
park() { mc "mc_transition '$1' '$2' '$3' h${B}aaaa h${B}aaaa https://github.com/${1%#*}/pull/${1##*#} APPROVE CLEAN - >/dev/null"; }
# page <key> <state> <why> — the page of merge-conductor.sh's own line, over budget.
page() {
  rm -f "$T/mc/h/logs/ALERTS.log"
  mc "KEY='$1' STATE='$2' WHY='$3' URL=https://github.com/${1%#*}/pull/${1##*#} VERDICT=APPROVE CIWORD=green MSTATE=CLEAN MODE=live
      SINCE=\$(( \$(date -u +%s) - 400000 ))
      mc_row_put \"\$KEY\" \"\$STATE\" \"\$SINCE\" h h - \"\$WHY\" \"\$URL\"
      $PAGE_LINE"
  cat "$T/mc/h/logs/ALERTS.log" 2>/dev/null > "$T/page.txt"
}
S=example-org/demo-$B
park "$S#41" BLOCKED_HUMAN "migration-gated: the head adds scripts/migrations/0042.sql"
[ "$(sql "SELECT lane, reason, gate_class, status FROM human_gates WHERE repo='$S' AND key='PR-41'")" = $'conductor\tmigration-gated\tirreversible\topen' ] && ok \
  || bad "L1: the row is [$(sql "SELECT lane, reason, gate_class, status FROM human_gates WHERE repo='$S' AND key='PR-41'")] $(tail -3 "$T/mc.err")"
page "$S#41" BLOCKED_HUMAN "migration-gated: the head adds scripts/migrations/0042.sql"
has5 "$T/page.txt" && ok || bad "L1: the page lacks the 5 fields: [$(cat "$T/page.txt")]"
grep -qF "migration-gated: the head adds scripts/migrations/0042.sql (verdict=APPROVE ci=green mergeState=CLEAN mode=live) | Question: PR #41 ($S) is parked: migration-gated." "$T/page.txt" \
  && ok || bad "L1: the page text is not today's detail plus the block: [$(cat "$T/page.txt")]"
grep -q 'Default: keep the PR parked; Deadline (UTC): ' "$T/page.txt" && ok || bad "L1: the page block lacks the default or the deadline"

park "$S#42" NEEDS_HUMAN_VERDICT "lead verdict held for a person"
[ "$(sql "SELECT lane, reason, gate_class FROM human_gates WHERE repo='$S' AND key='PR-42'")" = $'conductor\tnhv\tdefaultable' ] && ok || bad "L2: the nhv row is wrong"

declare -A WANT=([provenance]=irreversible [tightened]=defaultable [migration-gated]=irreversible
                 [verdict-contradiction]=defaultable [hotfix-migration-hold]=irreversible)
n=50
for r in "${!WANT[@]}"; do
  n=$((n + 1)); park "$S#$n" BLOCKED_HUMAN "$r: detail $n"
  [ "$(sql "SELECT reason, gate_class FROM human_gates WHERE repo='$S' AND key='PR-$n'")" = "$r"$'\t'"${WANT[$r]}" ] && ok || bad "L3: $r wrote [$(sql "SELECT reason, gate_class FROM human_gates WHERE repo='$S' AND key='PR-$n'")]"
done

n=70
for w in "review-block" "conflict-unresolvable" "contested:migration-gated" "provenanceX: near" "iron-law (2 hit(s))" "no-verdict: none"; do
  n=$((n + 1)); park "$S#$n" BLOCKED_HUMAN "$w"
  [ "$(rows "$S" "PR-$n")" = 0 ] && ok || bad "L4: BLOCKED_HUMAN '$w' wrote a row"
done
n=$((n + 1)); park "$S#$n" WAIT_CI "migration-gated"
[ "$(rows "$S" "PR-$n")" = 0 ] && ok || bad "L4: WAIT_CI wrote a row"
# A same-state refresh re-reasoned onto a gated reason is not a state change.
n=$((n + 1)); park "$S#$n" BLOCKED_HUMAN "review-block"; park "$S#$n" BLOCKED_HUMAN "migration-gated"
[ "$(rows "$S" "PR-$n")" = 0 ] && ok || bad "L4: a same-state refresh wrote a row"
# Leaving the gated state removes the page note.
park "$S#41" WAIT_CI "checks pending"
page "$S#41" WAIT_CI "checks pending"
grep -q 'Question: ' "$T/page.txt" && bad "L4: the note survived the state change: [$(cat "$T/page.txt")]" || ok

setrow human_gate.format.enabled 0
park "$S#90" BLOCKED_HUMAN "migration-gated: off"
[ "$(rows "$S" PR-90)" = 0 ] && ok || bad "L5: flag 0 wrote a row"
page "$S#90" BLOCKED_HUMAN "migration-gated: off"
grep -qF "in BLOCKED_HUMAN: migration-gated: off (verdict=APPROVE ci=green mergeState=CLEAN mode=live) — https://github.com/$S/pull/90" "$T/page.txt" \
  && ok || bad "L5: flag 0 page is not today's text: [$(cat "$T/page.txt")]"
setrow human_gate.format.enabled 1

park "$S#41" BLOCKED_HUMAN "migration-gated: again"
[ "$(sql "SELECT group_concat(status, ',') FROM (SELECT status FROM human_gates WHERE repo='$S' AND key='PR-41' ORDER BY id)")" = "answered,open" ] && ok \
  || bad "L6: a re-park after leaving the park is not [closed row, new open row]: [$(sql "SELECT id, status, answer FROM human_gates WHERE repo='$S' AND key='PR-41'")]"
mc "mc_human_gate_ask '$S#97' BLOCKED_HUMAN 'migration-gated: L6' h https://github.com/$S/pull/97"
mc "mc_human_gate_ask '$S#97' BLOCKED_HUMAN 'migration-gated: L6 again' h https://github.com/$S/pull/97"
[ "$(sql "SELECT count(*), max(asked_again_at IS NOT NULL), max(status) FROM human_gates WHERE repo='$S' AND key='PR-97'")" = $'1\t1\topen' ] && ok \
  || bad "L6: a re-ask on the same reason is not one re-asked open row: [$(sql "SELECT count(*), max(asked_again_at IS NOT NULL), max(status) FROM human_gates WHERE repo='$S' AND key='PR-97'")]"

# ══ L7-L8 the Tackler card ════════════════════════════════════════════════════
setrow unblock.project.cromford.mode act
dec() { # dec <ticket> <question>
  jq -nc --arg k "$1" --arg q "$2" --arg dk "$(printf 'bh-9581 %s %s' "$1" "$(hgh_seq)" | sha256sum | cut -d' ' -f1)" '{decision_key: $dk,
    project: "cromford", repo: "example-org/cromford", subject_kind: "build", subject: "cromford:\($k)",
    pr: 9201, head: "0123456789abcdef0123456789abcdef01234567", rule_id: "U14-ASK", class: "triage-launch", cites: ["G1"],
    action: {name: "ask", args: {key: $k, question: $q, age_min: "30"}}}'
}
ask() { # ask <decision> -> outcome|detail; the card text in $T/card.txt
  : > "$T/alert.log"
  ( export UNBLOCK_ACT=1
    lifecycle_transition() { return 0; }
    . "$H/bin/lib/unblock/card.sh"; . "$H/bin/lib/unblock/act.sh"
    ub_act "$1" >/dev/null
    printf '%s|%s' "$UB_ACT_OUTCOME" "$UB_ACT_DETAIL" ) 2>>"$T/ub.err"
  sed 's/^--critical --severity critical --id unblock-u-[0-9a-f]* unblock //' "$T/alert.log" > "$T/card.txt"
}
K7="BH-$((B + 7))"
OUT=$(ask "$(dec "$K7" "Does the rep set the fee per client?")")
[ "${OUT%%|*}" = escalated ] && ok || bad "L7: outcome [$OUT] $(tail -3 "$T/ub.err")"
has5 "$T/card.txt" && ok || bad "L7: the card lacks the 5 fields: [$(cat "$T/card.txt")]"
grep -qE 'Reply `Tackler u-[0-9a-f]{6} 1` to plan it again, or `Tackler u-[0-9a-f]{6} hold` to keep it parked\.' "$T/card.txt" && ok || bad "L7: no reply line"
grep -q '^Default: hold: keep it parked$' "$T/card.txt" && ok || bad "L7: the default is not hold"
[ "$(sql "SELECT lane, reason, gate_class, status FROM human_gates WHERE repo='cromford' AND key='$K7'")" = $'tackler\ttackler\tdefaultable\topen' ] && ok || bad "L7: the row is wrong"
K7b="BH-$((B + 17))"
ask "$(dec "$K7b" "$(printf 'long question %.0s' {1..120})")" >/dev/null
[ "$(wc -c < "$T/card.txt")" -le 902 ] && has5 "$T/card.txt" && grep -q 'Tackler u-' "$T/card.txt" && ok || bad "L7: a long card is $(wc -c < "$T/card.txt") chars or lost a field"

setrow human_gate.format.enabled 0
K8="BH-$((B + 8))"
ask "$(dec "$K8" "Flag off?")" >/dev/null
grep -qE "^Tackler u-[0-9a-f]{6}: cromford $K8 has been plan_blocked for 30 min\. The plan asked: Flag off\?\. Answer on the issue thread, then reply" "$T/card.txt" \
  && ok || bad "L8: flag 0 card is not today's text: [$(cat "$T/card.txt")]"
grep -q 'Question: ' "$T/card.txt" && bad "L8: flag 0 still carried the block" || ok
[ "$(rows cromford "$K8")" = 0 ] && ok || bad "L8: flag 0 wrote a row"
setrow human_gate.format.enabled 1

# ══ L9-L10 needs-human step 8 ═════════════════════════════════════════════════
printf 'bp o/r - - 2 box-bp 100.0.0.9\nnopfx o/n - - 2 box-bp 100.0.0.9\n' > "$T/fleet.conf"
printf 'Ticket keys look like BP-<issue-number>.\n' > "$H/prompts/bp.md"
mkdir -p "$T/nhbin"
cat > "$T/nhbin/gh" <<EOF
#!/bin/bash
case "\$*" in
  *"-X POST repos/o/"*"/comments"*)
    body=\$(jq -r '.body')
    jq -c --arg b "\$body" '. + [{body:\$b, created_at:"2026-11-13T00:00:00Z", user:{type:"Bot"}}]' "$T/comments.json" > "$T/c.tmp" && mv "$T/c.tmp" "$T/comments.json"
    echo '{"id":2}' ;;
  *"repos/o/"*"/comments"*) cat "$T/comments.json" ;;
  *"repos/o/"*) cat "$T/issue.json" ;;
  *) echo "unexpected gh \$*" >&2; exit 1 ;;
esac
EOF
chmod +x "$T/nhbin/gh"
nh() { # nh <project> <issue> <fp> <action>
  jq -nc --argjson n "$2" '{number:$n, state:"open", title:"a thing", body:"## Scope", labels:[{name:"ai-build"}]}' > "$T/issue.json"
  echo '[]' > "$T/comments.json"; : > "$T/alert.log"
  FLEET_CONF="$T/fleet.conf" PATH="$T/nhbin:$PATH" bash "$H/bin/needs-human-hold.sh" "$1" "$2" "$3" "$4" review >/dev/null 2>"$T/nh.err"
}
N9=$((B + 9))
nh bp "$N9" abc123 "run the vs_publish probe from the hub"; RC=$?
[ "$RC" = 0 ] && ok || bad "L9: rc $RC: $(cat "$T/nh.err")"
grep -qF "[needs-human] bp#$N9 needs a human: run the vs_publish probe from the hub — https://github.com/o/r/issues/$N9 | Question: " "$T/alert.log" \
  && ok || bad "L9: the alert is not today's line plus the block: [$(cat "$T/alert.log")]"
has5 "$T/alert.log" && ok || bad "L9: the alert lacks the 5 fields"
[ "$(grep -c . "$T/alert.log")" = 1 ] && ok || bad "L9: the alert is not one line"
[ "$(sql "SELECT lane, reason, gate_class, status FROM human_gates WHERE repo='bp' AND key='BP-$N9'")" = $'needs-human\tneeds-human\tdefaultable\topen' ] && ok || bad "L9: the row is wrong"
grep -q 'Default: keep the builds paused' "$T/alert.log" && ok || bad "L9: the default is wrong"
N10=$((B + 10))
nh nopfx "$N10" abc124 "do the thing"
[ "$(cat "$T/alert.log")" = "--project nopfx [needs-human] nopfx#$N10 needs a human: do the thing — https://github.com/o/n/issues/$N10" ] && ok \
  || bad "L10: no prefix: the alert is [$(cat "$T/alert.log")]"
setrow human_gate.format.enabled 0
nh bp "$((N10 + 1))" abc125 "flag off"
[ "$(cat "$T/alert.log")" = "--project bp [needs-human] bp#$((N10 + 1)) needs a human: flag off — https://github.com/o/r/issues/$((N10 + 1))" ] && ok \
  || bad "L10: flag 0: the alert is [$(cat "$T/alert.log")]"
setrow human_gate.format.enabled 1

# ══ L11 a conductor gate closes when the park ends ════════════════════════════
park "$S#95" BLOCKED_HUMAN "migration-gated: L11"
[ "$(sql "SELECT status FROM human_gates WHERE repo='$S' AND key='PR-95'")" = open ] && ok || bad "L11: no open row after the park"
park "$S#95" WAIT_CI "checks pending"
[ "$(sql "SELECT status, answered_by, answer FROM human_gates WHERE repo='$S' AND key='PR-95'")" = $'answered\tNULL\tclosed: the PR moved to WAIT_CI' ] && ok \
  || bad "L11: leaving BLOCKED_HUMAN left [$(sql "SELECT status, answered_by, answer FROM human_gates WHERE repo='$S' AND key='PR-95'")] $(tail -3 "$T/mc.err")"
park "$S#96" NEEDS_HUMAN_VERDICT "lead verdict held"
park "$S#96" MERGED "merged"
[ "$(sql "SELECT status FROM human_gates WHERE repo='$S' AND key='PR-96'")" = answered ] && ok || bad "L11: a merged PR kept an open gate"
# A park after the close is asked anew: PR-95 parked again has one open row.
park "$S#95" BLOCKED_HUMAN "migration-gated: L11 again"
[ "$(sql "SELECT count(*) FROM human_gates WHERE repo='$S' AND key='PR-95' AND status='open'")" = 1 ] && ok || bad "L11: a new park after the close has no open row"

# ══ L12 the close reads the conductor's row, not the note file ═══════════════
nf() { mc "mc_human_gate_file '$1'"; }
st() { sql "SELECT group_concat(status, ',') FROM (SELECT status FROM human_gates WHERE repo='$S' AND key='PR-$1' ORDER BY id)"; }
park "$S#121" BLOCKED_HUMAN "migration-gated: L12 gc"
F121=$(nf "$S#121"); [ -e "$F121" ] && ok || bad "L12: no note file at [$F121]"
rm -f "$F121"   # what the 14-day GC did to a long park before this fix
park "$S#121" MERGED "merged"
[ "$(st 121)" = answered ] && ok || bad "L12: a park with no note file kept an open gate on MERGED: [$(st 121)] $(tail -3 "$T/mc.err")"
printf '#!/bin/bash\nexit 1\n' > "$T/jc-fail.sh"; chmod +x "$T/jc-fail.sh"
park "$S#122" BLOCKED_HUMAN "hotfix-migration-hold: L12 down"
mc "HG_JOBS_CLIENT='$T/jc-fail.sh'; mc_transition '$S#122' MERGED merged h h https://github.com/$S/pull/122 APPROVE CLEAN - >/dev/null"
F122=$(nf "$S#122")
[ "$(st 122)" = open ] && [ -s "$F122.close" ] && [ ! -e "$F122" ] && ok \
  || bad "L12: a failed close is not [open row, close-pending file, no note]: [$(st 122)] [$(ls "${F122%/*}")]"
park "$S#122" CLOSED "closed"   # a later transition with the worker back: closed by the pending file
[ "$(st 122)" = answered ] && [ ! -e "$F122.close" ] && ok || bad "L12: the next transition did not send the pending close: [$(st 122)]"
park "$S#123" BLOCKED_HUMAN "provenance: L12 retry"
mc "HG_JOBS_CLIENT='$T/jc-fail.sh'; mc_transition '$S#123' MERGED merged h h https://github.com/$S/pull/123 APPROVE CLEAN - >/dev/null"
F123=$(nf "$S#123"); touch -d '20 days ago' "$F123.close"
mc "mc_handoff_gc"
[ "$(st 123)" = answered ] && [ ! -e "$F123.close" ] && ok || bad "L12: mc_handoff_gc did not retry the pending close: [$(st 123)] [$(ls "${F123%/*}")]"
park "$S#124" BLOCKED_HUMAN "migration-gated: L12 long"
F124=$(nf "$S#124"); touch -d '20 days ago' "$F124"
park "$S#124" BLOCKED_HUMAN "migration-gated: L12 long, still"
mc "mc_handoff_gc"
[ -s "$F124" ] && [ "$(st 124)" = open ] && ok || bad "L12: a park that holds lost its note to the GC: [$(st 124)]"
park "$S#124" BLOCKED_HUMAN "review-block"
[ "$(st 124)" = answered ] && [ ! -e "$F124" ] && ok || bad "L12: a re-reason off migration-gated kept the gate: [$(st 124)]"
touch -d '20 days ago' "$T/stale-note"; cp -p "$T/stale-note" "${F124%/*}/example-org_gone_1"
mc "mc_handoff_gc"
[ ! -e "${F124%/*}/example-org_gone_1" ] && ok || bad "L12: the GC kept a 20-day note no park touches"

# ══ R1-R6 the release seams ═══════════════════════════════════════════════════
. "$H/bin/lib/human-gate.sh" || { bad "human-gate.sh does not load"; done_; }
printf '#!/bin/bash\nprintf "%%s\\n" "$*" >> "%s/ur.log"\n' "$T" > "$H/bin/unblock-reply.sh"; chmod +x "$H/bin/unblock-reply.sh"
: > "$T/ur.log"; : > "$T/gh.log"
calls() { echo "$(grep -cE 'labels|-X POST' "$T/gh.log") $(grep -c . "$T/ur.log") $(grep -c . "$T/mc-runs.log" 2>/dev/null || echo 0)"; }
REC_MG=$(grep -oE 'rec="Apply the migration to prod[^"]*"' "$DIR/bin/lib/mc/settle.sh" | sed 's/^rec="//; s/"$//')
[ -n "$REC_MG" ] && ok || bad "R1: settle.sh has no migration-gated recommended text"
grep -q 'conductor-release' <(grep -E '^[[:space:]]*rec=' "$DIR/bin/lib/mc/settle.sh") && bad "R1: a conductor question tells a person to add the conductor-release label" || ok
# The conductor the keyed wake launches: one line per run, its MC_ONLY_PR.
printf '#!/bin/bash\nprintf "%%s\\n" "$MC_ONLY_PR" >> "%s/mc-runs.log"\n' "$T" > "$H/bin/merge-conductor.sh"; chmod +x "$H/bin/merge-conductor.sh"
: > "$T/mc-runs.log"
# runs_reach <n>: wait (bounded, 10 s) for the detached runs to log n lines.
runs_reach() { local i; for i in $(seq 1 100); do [ "$(grep -c . "$T/mc-runs.log")" -ge "$1" ] && return 0; sleep 0.1; done; return 1; }
WANT=0; PRN=41
for r in migration-gated hotfix-migration-hold provenance tightened verdict-contradiction nhv; do
  for a in "applied it" "$REC_MG"; do
    for by in console reply; do
      : > "$T/gh.log"; PRN=$((PRN + 100))
      HG_ANSWERED_BY=$by HG_REASON=$r HG_GATE_ID=7 hg_release conductor example-org/demo "PR-$PRN" "$a" 2>"$T/err"; RC=$?
      WANT=$((WANT + 1))
      [ "$RC" = 0 ] && [ ! -s "$T/gh.log" ] && ok \
        || bad "R1: $r [$a] by $by: rc $RC, gh [$(cat "$T/gh.log")] $(cat "$T/err")"
    done
  done
done
runs_reach "$WANT" && [ "$(grep -c . "$T/mc-runs.log")" = "$WANT" ] && ok || bad "R1: want $WANT keyed runs, got $(grep -c . "$T/mc-runs.log")"
grep -qx "example-org/demo#141" "$T/mc-runs.log" && ok || bad "R1: no run for example-org/demo#141: [$(head -3 "$T/mc-runs.log")]"
grep -q 'human-gate answer example-org/demo#141 reason=migration-gated by=console released=recheck answer=applied it' "$H/logs/merge-conductor.log" && ok || bad "R1: no released=recheck log line"
grep -q 'label=' "$H/logs/merge-conductor.log" && bad "R1: a label was logged" || ok
# R1b: keyed wake off: no run, rc 6, the answer stays a note.
N0=$(grep -c . "$T/mc-runs.log")
MC_KEYED_WAKE=0 HG_ANSWERED_BY=console HG_REASON=migration-gated hg_release conductor example-org/demo PR-41 "applied it" 2>"$T/err"; RC=$?
[ "$RC" = 6 ] && grep -q 'no re-check launched' "$T/err" && ok || bad "R1b: rc $RC $(cat "$T/err")"
grep -q 'demo#41 reason=migration-gated by=console released=no' "$H/logs/merge-conductor.log" && ok || bad "R1b: no released=no log line"
# R1c: a second answer inside MC_KEYED_WAKE_MIN_S is deduped by kw_conductor.
HG_ANSWERED_BY=console HG_REASON=tightened hg_release conductor example-org/demo PR-42 "go" 2>"$T/err"; RC=$?
[ "$RC" = 0 ] && ok || bad "R1c: the first answer: rc $RC $(cat "$T/err")"
HG_ANSWERED_BY=console HG_REASON=tightened hg_release conductor example-org/demo PR-42 "go again" 2>"$T/err"; RC=$?
[ "$RC" = 6 ] && ok || bad "R1c: the second answer inside the window: rc $RC"
runs_reach $((N0 + 1)); sleep 0.3
[ "$(grep -c . "$T/mc-runs.log")" = $((N0 + 1)) ] && ok || bad "R1b/R1c: want $((N0 + 1)) runs, got $(grep -c . "$T/mc-runs.log")"
grep -qE 'labels|lead-verdict' "$T/gh.log" && bad "R1: a conductor answer wrote a label or a verdict: [$(cat "$T/gh.log")]" || ok
HG_ANSWERED_BY=console HG_REASON=tackler HG_ANSWERER=operator@example.com hg_release tackler cromford BH-5 1 2>"$T/err"; RC=$?
[ "$RC" = 0 ] && [ "$(cat "$T/ur.log")" = "gate-answer cromford BH-5 1 operator@example.com" ] && ok || bad "R2: rc $RC, unblock-reply got [$(cat "$T/ur.log")] $(cat "$T/err")"

# ══ R3 the needs-human release posts the tagged done ═════════════════════════
export HARNESS_SELF_APPS="cromford cromford-builders"
NH_SLUG=$("$DIR/bin/fleet-conf.sh" cromford repo)
[ -n "$NH_SLUG" ] && ok || bad "R3: fleet.conf has no repo for cromford"
MARK_AT="2026-11-20T10:00:00Z"
# thread <n> [extra comment json]... — the GitHub thread of issue <n>: the
# needs-human-hold.sh marker (as the builder App), then the extras.
thread() {
  local n="$1"; shift
  jq -nc --arg at "$MARK_AT" '[{id: 1, body: "NEEDS-HUMAN: apply the key\n<!-- nh-fp:ab12cd -->", created_at: $at,
     html_url: "https://github.com/x/1", user: {login: "cromford-builders[bot]", type: "Bot"}}]' \
    | jq -c --argjson x "[$(IFS=,; echo "$*")]" '. + $x' > "$T/thread.$n.json"
  # The fake gh answers the FIRST matching route, so a thread read again is
  # rewritten in place.
  local f; f=$(awk -F'\t' -v s="issues/$n/comments?per_page=100&page=1" '$1 == s {print $2; exit}' "$T/gh-routes.tsv" 2>/dev/null)
  if [ -n "$f" ]; then cp "$T/thread.$n.json" "$f"; else gh_route "issues/$n/comments?per_page=100&page=1" "$(cat "$T/thread.$n.json")"; fi
}
posts() { grep -c -- "-X POST repos/$NH_SLUG/issues/$1/comments" "$T/gh.log"; }
row() { sql "SELECT status, answer FROM human_gates WHERE id=$1"; }
# R3: the console answer.
K3=$((B + 300)); thread "$K3"; G3=$(gate cromford "BH-$K3" needs-human needs-human defaultable NULL)
: > "$T/gh.log"; : > "$T/gh.bodies"
HG_ANSWERED_BY=console HG_REASON=needs-human HG_ANSWERER=o@example.com HG_GATE_ID="$G3" \
  hg_release needs-human cromford "BH-$K3" "done: applied the key" 2>"$T/err"; RC=$?
[ "$RC" = 0 ] && [ "$(posts "$K3")" = 1 ] && ok || bad "R3: rc $RC, posts $(posts "$K3"), gh [$(cat "$T/gh.log")] $(cat "$T/err")"
BODY=$(tail -1 "$T/gh.bodies" | jq -r '.body')
[ "$(head -1 <<<"$BODY")" = "HUMAN-STEP-DONE: applied the key" ] && ok || bad "R3: the first line is [$(head -1 <<<"$BODY")]"
grep -qF "<!-- hg-done:g-$G3 -->" <<<"$BODY" && grep -qF "o@example.com answered gate g-$G3 through the console." <<<"$BODY" && ok || bad "R3: the body is [$BODY]"
[ "$(row "$G3")" = "answered"$'\t'"closed: HUMAN-STEP-DONE posted for o@example.com (g-$G3)" ] && ok || bad "R3: the row is [$(row "$G3")]"
# The round trip: the posted comment, as our App wrote it, lifts the pause and
# is the next build's evidence.
POSTED=$(jq -nc --arg b "$BODY" '{id: 2, body: $b, created_at: "2026-11-21T10:00:00Z", html_url: "https://github.com/x/2", user: {login: "cromford[bot]", type: "Bot"}}')
( . "$H/bin/lib/hold.sh"
  hold_classify '{"state":"open","labels":[{"name":"ai-build"}],"title":"t","body":""}' "$(jq -c --argjson p "$POSTED" '. + [$p]' "$T/thread.$K3.json")" ) > "$T/hc.out"
grep -q "^clear	lifted-by-human-step 2026-11-21T10:00:00Z" "$T/hc.out" && ok || bad "R3: hold_classify on the posted done: [$(cat "$T/hc.out")]"
# R3d: a second answer finds the done on the thread and posts nothing.
thread "$K3" "$POSTED"
G3B=$(gate cromford "BH-$K3" needs-human needs-human defaultable NULL)
: > "$T/gh.log"
HG_ANSWERED_BY=console HG_REASON=needs-human HG_ANSWERER=o@example.com HG_GATE_ID="$G3B" \
  hg_release needs-human cromford "BH-$K3" "done: applied the key again" 2>"$T/err"; RC=$?
[ "$RC" = 0 ] && [ "$(posts "$K3")" = 0 ] && [ "$(sql "SELECT status FROM human_gates WHERE id=$G3B")" = answered ] && ok \
  || bad "R3d: rc $RC, posts $(posts "$K3"), row [$(row "$G3B")] $(cat "$T/err")"
# R3d: a person's done already over the marker: 0 POST, the gate closes.
K3D=$((B + 301)); G3D=$(gate cromford "BH-$K3D" needs-human needs-human defaultable NULL)
thread "$K3D" '{"id":3,"body":"HUMAN-STEP-DONE: rotated it","created_at":"2026-11-21T00:00:00Z","html_url":"u","user":{"login":"operator","type":"User"}}'
: > "$T/gh.log"
HG_ANSWERED_BY=reply HG_REASON=needs-human HG_ANSWERER=operator@users.noreply.github.com HG_GATE_ID="$G3D" \
  hg_release needs-human cromford "BH-$K3D" "done: rotated it" 2>"$T/err"; RC=$?
[ "$RC" = 0 ] && [ "$(posts "$K3D")" = 0 ] && [ "$(sql "SELECT status FROM human_gates WHERE id=$G3D")" = answered ] && ok \
  || bad "R3d: a person's done: rc $RC, posts $(posts "$K3D"), row [$(row "$G3D")]"
# R3c: through the thread, the HUMAN-STEP-DONE: form.
K3C=$((B + 302)); thread "$K3C"; G3C=$(gate cromford "BH-$K3C" needs-human needs-human defaultable NULL)
: > "$T/gh.log"; : > "$T/gh.bodies"
HG_ANSWERED_BY=reply HG_REASON=needs-human HG_ANSWERER=ann@users.noreply.github.com HG_GATE_ID="$G3C" \
  hg_release needs-human cromford "BH-$K3C" "  Human-Step-Done : ran the migration " 2>"$T/err"; RC=$?
BODY=$(tail -1 "$T/gh.bodies" | jq -r '.body' 2>/dev/null)
[ "$RC" = 0 ] && [ "$(posts "$K3C")" = 1 ] && [ "$(head -1 <<<"$BODY")" = "HUMAN-STEP-DONE: ran the migration" ] \
  && grep -qF "through the ticket thread." <<<"$BODY" && ok || bad "R3c: rc $RC, posts $(posts "$K3C"), body [$BODY] $(cat "$T/err")"
# R3b: not a done answer: rc 6, nothing posted.
REC_NH=$(grep -oE '"Do the step, then answer done: <what you did> [^"]*"' "$DIR/bin/needs-human-hold.sh" | head -1 | tr -d '"')
[ -n "$REC_NH" ] && ok || bad "R3b: needs-human-hold.sh step 8 does not ask for a done: answer"
K3B=$((B + 303)); thread "$K3B"
: > "$T/gh.log"
for a in 1 "$REC_NH" "done" "done:" "I am done" "not done: x" "ran the probe"; do
  HG_ANSWERED_BY=console HG_REASON=needs-human HG_ANSWERER=o@example.com HG_GATE_ID=9 \
    hg_release needs-human cromford "BH-$K3B" "$a" 2>"$T/err"; RC=$?
  [ "$RC" = 6 ] && grep -q 'Gate g-9 done:' "$T/err" && ok || bad "R3b: [$a] rc $RC $(cat "$T/err")"
done
[ "$(posts "$K3B")" = 0 ] && ok || bad "R3b: a non-done answer posted: [$(cat "$T/gh.log")]"
# R3e: a default answer source or no answerer never posts.
HG_ANSWERED_BY=default HG_REASON=needs-human HG_ANSWERER=o@example.com hg_release needs-human cromford "BH-$K3B" "done: x" 2>"$T/err"; RC=$?
[ "$RC" = 4 ] && ok || bad "R3e: a default with done: x: rc $RC $(cat "$T/err")"
HG_ANSWERED_BY=console HG_REASON=needs-human HG_ANSWERER="" hg_release needs-human cromford "BH-$K3B" "done: x" 2>"$T/err"; RC=$?
[ "$RC" = 4 ] && ok || bad "R3e: no HG_ANSWERER: rc $RC $(cat "$T/err")"
[ "$(posts "$K3B")" = 0 ] && ok || bad "R3e: a refused answer posted"
# R3f: the POST fails; the thread is unreadable; there is no thread.
K3F=$((B + 304)); thread "$K3F"; G3F=$(gate cromford "BH-$K3F" needs-human needs-human defaultable NULL)
touch "$T/gh-fail-post"
HG_ANSWERED_BY=console HG_REASON=needs-human HG_ANSWERER=o@example.com HG_GATE_ID="$G3F" \
  hg_release needs-human cromford "BH-$K3F" "done: x" 2>"$T/err"; RC=$?
rm -f "$T/gh-fail-post"
[ "$RC" = 1 ] && [ "$(sql "SELECT status FROM human_gates WHERE id=$G3F")" = open ] && ok || bad "R3f: a failed POST: rc $RC, row [$(row "$G3F")]"
touch "$T/gh-fail-read"; : > "$T/gh.log"
HG_ANSWERED_BY=console HG_REASON=needs-human HG_ANSWERER=o@example.com HG_GATE_ID="$G3F" \
  hg_release needs-human cromford "BH-$K3F" "done: x" 2>"$T/err"; RC=$?
rm -f "$T/gh-fail-read"
[ "$RC" = 1 ] && [ "$(posts "$K3F")" = 0 ] && grep -q unreadable "$T/err" && ok || bad "R3f: an unreadable thread: rc $RC, posts $(posts "$K3F") $(cat "$T/err")"
PB=$(awk '!/^#/ && NF >= 4 && $4 != "-" {print $1; exit}' "$DIR/fleet.conf")  # field 4 is board_prefix
if [ -n "$PB" ]; then
  HG_ANSWERED_BY=console HG_REASON=needs-human HG_ANSWERER=o@example.com hg_release needs-human "$PB" BH-1 "done: x" 2>"$T/err"; RC=$?
  [ "$RC" = 5 ] && ok || bad "R3f: $PB (a product board): rc $RC $(cat "$T/err")"
fi
C0=$(calls)
for l in "conductor example-org/demo PR-43" "tackler cromford BH-7" "needs-human cromford BH-8"; do
  # shellcheck disable=SC2086
  HG_ANSWERED_BY=default HG_REASON=migration-gated HG_ANSWERER=x@y.z hg_release $l "1" 2>"$T/err"; RC=$?
  [ "$RC" = 4 ] && grep -q 'refused' "$T/err" && ok || bad "R4: $l: rc $RC [$(cat "$T/err")]"
  # shellcheck disable=SC2086
  HG_ANSWERED_BY=default HG_REASON=never-seeded HG_ANSWERER=x@y.z hg_release $l "1" 2>/dev/null; RC=$?
  [ "$RC" = 4 ] && ok || bad "R4: $l with an unknown reason: rc $RC"
  # shellcheck disable=SC2086
  HG_ANSWERED_BY="" HG_REASON=tackler HG_ANSWERER=x@y.z hg_release $l "1" 2>/dev/null; RC=$?
  [ "$RC" = 4 ] && ok || bad "R6: $l with no HG_ANSWERED_BY: rc $RC"
done
for a in "conductor example-org/demo PR-44|  Keep the PR parked " "tackler cromford BH-9|hold: keep it parked" "tackler cromford BH-9|2" \
         "needs-human cromford BH-10|keep the builds paused" "needs-human cromford BH-10|Keep the step on the ticket" "conductor example-org/demo PR-44|hold"; do
  # shellcheck disable=SC2086
  HG_ANSWERED_BY=default HG_REASON=tightened HG_ANSWERER=x@y.z hg_release ${a%%|*} "${a#*|}" 2>"$T/err"; RC=$?
  [ "$RC" = 0 ] && ok || bad "R5: [$a] rc $RC $(cat "$T/err")"
done
# R5b: a default answer is a no-op whatever the answer source, even with no
# HG_ANSWERED_BY (the go-live default was refused rc 4 before this check).
for a in "conductor example-org/demo PR-44|keep the PR parked" "tackler cromford BH-9|hold: keep it parked" \
         "needs-human cromford BH-10|keep the builds paused" "needs-human cromford BH-10|  Keep the step on the ticket "; do
  # shellcheck disable=SC2086
  HG_ANSWERED_BY="" HG_REASON="" hg_release ${a%%|*} "${a#*|}" 2>"$T/err"; RC=$?
  [ "$RC" = 0 ] && ok || bad "R5b: [$a] with no HG_ANSWERED_BY: rc $RC $(cat "$T/err")"
done
[ "$(calls)" = "$C0" ] && ok || bad "R4-R6: a refused or default release made a call ($C0 -> $(calls))"
done_
