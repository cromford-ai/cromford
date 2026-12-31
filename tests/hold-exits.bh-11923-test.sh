#!/bin/bash
# hub-load: drives the whole bin/merge-conductor.sh; a way out is proved only when the real reader lets the PR go
# tests/hold-exits.bh-11923-test.sh — a hold comment names only the ways out
# that exist (BH-11923 scope 5).
#
# WHY. #11867 was told that a lead MERGE clears an iron-law hold. No code reads
# a MERGE that way, so the PR waited with a cleared-looking instruction.
#
# One case per way out, for every kind mc_hold_comment_clears answers for. Tick
# 1 of the whole conductor holds the PR and posts the comment. Then the case does
# what the comment says, and nothing else. The next tick, through the same real
# reader, must put the PR in the queue.
#
#   K1  every kind has a case (the kinds come from the function itself)
#   K2  every word of a kind's text belongs to a way out that a case uses, so a
#       new way out with no case is red
#   K3  the tick 1 comment holds the way out, word for word
#   N   what is NOT a way out: a lead MERGE for an iron-law hold; RESUME on the
#       ticket for a HOLD that stands on the PR; the same head after a failed
#       merge batch
# Run from anywhere: HARNESS_TEST_SANDBOX=1 bash tests/hold-exits.bh-11923-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
. "$(dirname "$0")/lib/bh-11923-rig.sh" || exit 1
vpf_export || exit 1
REPO=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: hold-exits.bh-11923: $1"; }
eq()  { if [ "$2" = "$3" ]; then ok; else bad "$1: want [$3], got [$2] $(why)"; fi; }
why() { printf '(row %s %s; log: %s)' "$(row_state)" "$(row_why)" "$(grep -vE 'tick |DEFER' "$CLOG" | tail -4 | cut -c22-330 | tr '\n' '|')"; }
command -v jq >/dev/null || { echo "jq missing"; exit 1; }
unset MC_LEAD_ENQUEUE MC_SAME_HEAD_RULE MC_IRONLAW_CATALOG_SKIP MC_HOLD_COMMENT MC_QC_EXEMPT QC_OK P JOB_ID JOB_PHASE_ID

RIG_FRAGS="bh-7785-migration-hold.sh bh-4157-ironlaw-accept.sh" rig_build || exit 1
# The real fences, not the rig's stubs: they are the readers under test.
rm "$RIG/bin/lib/ticket-ownership.sh" "$RIG/bin/lib/pr-dep-gate.sh"
for f in bin/lib/ticket-ownership.sh bin/lib/pr-dep-gate.sh bin/lib/hold.sh bin/lib/hotfix-lib.sh; do
  scratch_install_closure "$f" "$RIG" >/dev/null || { echo "FAIL: closure of $f"; exit 1; }
done
printf 'DATA_LANE_APP_BASE=http://app.test\nMIGRATION_TOKEN=fixture-token\n' > "$RIG/env/mgfy.env"

# ---- the fixture verbs --------------------------------------------------------
start()  { rig_case "$1"; echo onlabel > "$FX/mergify"; settings lead_pr_authors the-lead; echo 'Closes #77' > "$FX/body"
           echo '{"number":77,"state":"open","title":"t","body":"","labels":[{"name":"ai-build"}]}' > "$FX/issue-77.json"; }
settings() { jq -nc '$ARGS.positional | [_nwise(2)] | map({(.[0]): .[1]}) | add' --args "$@" > "$FX/settings.json"; }
lead()   { start "$1"; settings lead_pr_authors operator; }
say()    { jq -nc '$ARGS.positional | to_entries | map({id:(.key + 1), body:.value, user:{login:"a-person", type:"User"}, author_association:"OWNER", created_at:"2026-12-27T1\(.key):00:00Z", updated_at:"2026-12-27T1\(.key):00:00Z"})' --args "$@"; }
newhead() { echo "$RH2" > "$FX/head"; echo "$RH2" > "$C/h/builds/pool-mgfy-MG-31-202612270001/reviewed-sha"; }
lib()    { _rig_run -- bash -c '. "$HARNESS/bin/jobs-client.sh" >/dev/null 2>&1; . "$HARNESS/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1; . "$HARNESS/bin/lib/ironlaw-carry.sh" >/dev/null 2>&1; '"$1" _ "${@:2}" >> "$C/lib.out" 2>&1; }
SQL='[{"filename":"scripts/migrations/900-a.sql","status":"added","sha":"0123456789012345678901234567890123456789"}]'
MODEL="claude-""opus-9"   # built from parts: this file must not hit the scan itself

# ---- one function per case ----------------------------------------------------
c_ticket()   { start ticket; say HOLD > "$FX/comments-77.json"; tk 1; say HOLD RESUME > "$FX/comments-77.json"; tk 2; }
c_ticketpr() { start ticketpr; say HOLD > "$FX/comments.json"; tk 1
               say RESUME > "$FX/comments-77.json"; tk n; say HOLD RESUME > "$FX/comments.json"; tk 2; }
# The PR's own gate answers alone on a box with no ticket-ownership lib.
c_pr()       { start pr; rm "$C/h/bin/lib/ticket-ownership.sh"; say HOLD > "$FX/comments.json"; tk 1 MC_MERGE_BUDGET=0; say HOLD RESUME > "$FX/comments.json"; tk 2 MC_MERGE_BUDGET=0; }
c_label()    { start label; echo hold > "$FX/labels"; tk 1 MC_MERGE_BUDGET=0; : > "$FX/labels"; tk 2 MC_MERGE_BUDGET=0; }
c_lead()     { lead "lead$1"; echo "$1" > "$FX/vsource"; echo none > "$FX/verdict"; tk 1; echo MERGE > "$FX/verdict"; tk 2; }
c_lmtick()   { lead lmtick; echo silent > "$FX/mergify"; tk 1; echo answers > "$FX/mergify"; tk 2; }
c_lmtool()   { lead lmtool; rig_rows '{"lane.merge-conductor.mc_lead_enqueue":"0"}'; tk 1; rig_tool > "$C/tool.rc"; tk 2; }
c_lmhead()   { lead lmhead; echo "dqwculprit $RKEY $RH1" >> "$A"; tk 1; rig_tool > "$C/tool.rc"; tk n; newhead; tk 2; }
c_dep()      { start dep; echo 'Depends on #77' >> "$FX/body"; tk 1; echo '{"number":77,"state":"closed","title":"t","body":"","labels":[]}' > "$FX/issue-77.json"; tk 2; }
# An outside author's PR has no conductor row, so its hotfix gate is this comment's only sender.
c_hotfix()   { start hotfix; echo contractor > "$FX/login"; echo hotfix > "$FX/labels"; echo "$SQL" > "$FX/files.json"; tk 1
               say "<!-- hotfix-migrate-proof fp=$(jq -r '.[] | "\(.filename) \(.sha)"' "$FX/files.json" | sha256sum | cut -c1-64) decision=applied -->" > "$FX/comments.json"; tk 2; }
c_tight()    { start tight; lib 'review_tighten_set "$1" on fixture' "$RSLUG"; tk 1; lib 'review_tighten_set "$1" off fixture' "$RSLUG"; tk 2; }
c_prov()     { start prov; echo none > "$FX/verdict"; echo 'judge provenance: fallback runner wrote this verdict' > "$C/h/builds/pool-mgfy-MG-31-202612270001/pipeline.log"
               tk 1 MC_REREVIEW_BUDGET=0
               printf 'read\nVERDICT: APPROVE\n' > "$C/review.out"
               lib 'mkdir -p "$MC_RR_DIR"; mc_rr_write "$(mc_rr_file "$1" 31 "$2")" done 0 1 2 APPROVE "$2" "$2" "$3"' "$RSLUG" "$RH1" "$C/review.out"; tk 2 MC_REREVIEW_BUDGET=0; }
hit()        { start "$1"; printf '+++ b/src/agent.ts\n+const model = "%s";\n' "$MODEL" > "$FX/diff"; }
c_ilhead()   { hit ilhead; tk 1; tk n; rm "$FX/diff"; newhead; tk 2; }
c_ilaccept() { hit ilaccept; tk 1; lib 'ila_put "$1" "$2" resolver "a fixture string"' "$RURL" "$RH1"; tk 2; }
c_mig()      { start mig; settings lead_pr_authors the-lead mc_migration_hold.globs.mgfy 'scripts/migrations/*.sql' mc_migration_hold.cache_s 0
               echo "$SQL" > "$FX/files.json"; echo '{"applied":[]}' > "$FX/applied.json"; tk 1; echo '{"applied":[{"filename":"900-a.sql"}]}' > "$FX/applied.json"; tk 2; }

# ---- the ways out: kind, case, the words of the comment --------------------------
TOOL='run `bin/lead-enqueue.sh <owner/repo> <n> <head40>` on the hub'
EXITS=$(cat <<EOF
ticket-hold|ticket|RESUME on the ticket
ticket-hold|ticketpr|RESUME on this PR when the HOLD is on this PR
pr-hold|pr|RESUME on this PR
hold-label|label|remove the hold label
lead|leadlead|a lead
lead|leadhuman|human MERGE on this head
lead-mergify|lmtick|the conductor queues this head on a later tick while the lead MERGE stands
lead-mergify|lmtool|$TOOL
lead-mergify|lmhead|a new head with a lead MERGE when this head failed in the merge queue
dep-hold|dep|the named dependency closes
hotfix|hotfix|the hotfix migration proof
tightened|tight|the repo's review-tighten park is lifted
provenance|prov|a claude head-bound re-review of this head
iron-law|ilhead|a new head without the flagged lines
iron-law|ilaccept|an adjudicated ACCEPT on this head
migration|mig|the named migrations applied in production, then the conductor re-checks on its next pass
EOF
)

clears() { env -u H -u MC_H HARNESS="$RIG" bash -c '. "$1" || exit 9; mc_hold_comment_clears "$2"' _ "$REPO/bin/lib/mc-hold-comment.sh" "$1"; }
KINDS=$(env -u H -u MC_H HARNESS="$RIG" bash -c '. "$1" || exit 9; declare -f mc_hold_comment_clears' _ "$REPO/bin/lib/mc-hold-comment.sh" | sed -nE 's/^ +([a-z][a-z-]*)\)$/\1/p')
[ "$(grep -c . <<<"$KINDS")" -ge 11 ] && ok || bad "K1 the kinds could not be read from mc_hold_comment_clears ($KINDS)"
for k in $KINDS; do
  grep -q "^$k|" <<<"$EXITS" && ok || bad "K1 kind $k has no case: write one that uses each way out it names"
  rest=$(clears "$k")
  while IFS='|' read -r _ _ w; do rest=${rest//"$w"/}; done < <(grep "^$k|" <<<"$EXITS" | awk -F'|' '{print length($3) "\t" $0}' | sort -rn | cut -f2-)
  rest=$(tr -c 'A-Za-z0-9' ' ' <<<"$rest" | tr -s ' ' '\n' | grep -vxE '|or' | paste -sd' ' -)
  [ -z "$rest" ] && ok || bad "K2 $k: no case uses these words of its text: $rest"
done
while IFS='|' read -r k _; do grep -qxF "$k" <<<"$KINDS" && ok || bad "K1 a case for $k, which is not a kind"; done <<<"$EXITS"
rig_group "K1 and K2"

for c in ticket ticketpr pr label "lead lead" "lead human" lmtick lmtool lmhead dep hotfix tight prov ilhead ilaccept mig; do rig_go "c_${c%% *}" ${c#"${c%% *}"}; done; wait
rig_group "the ticks"

# in_queue <n> — after tick <n> the PR is in the queue: Mergify confirmed the row, or (a gate of the
# self-enqueue) the queue command went out.
in_queue() { [ "$(cat "$C/$1.state")" = QUEUED ] || grep -qx 'CMD @mergifyio queue' "$C/$1.calls"; }
while IFS='|' read -r k c w; do
  use "$c"
  note=$(grep "^NOTE .*bh-hold-comment:$k -->" "$C/1.calls")
  eq "$k/$c tick 1: one comment, of this kind" "$(grep -c '^NOTE .*bh-hold-comment:' "$C/1.calls") $(grep -c . <<<"$note")" "1 1"
  [[ $note == *"What clears it:"*"$w"* ]] && ok || bad "K3 $k/$c: the comment does not say [$w]: $note"
  if [ "$c" != lmtick ] && in_queue 1; then bad "$k/$c tick 1: a held PR is in the queue"; else ok; fi
  [ "$(cat "$C/1.state")" != QUEUED ] && ok || bad "$k/$c tick 1: the row says QUEUED"
  in_queue 2 && ok || bad "$k/$c: [$w] did not clear the hold $(why)"
done <<<"$EXITS"
rig_group "the ways out"

use ticketpr; in_queue n && bad "N RESUME on the ticket cleared a HOLD that stands on the PR" || ok
use ilhead;   in_queue n && bad "N a lead MERGE cleared an iron-law hold" || ok
eq "N the lead MERGE did stand on that head" "$(cat "$FX/verdict")" MERGE
use lmhead;   in_queue n && bad "N a head that failed in the merge queue was queued again" || ok
eq "N the tool refuses that head" "$(cat "$C/tool.rc") $(grep -c 'gate=culprit' "$C/tool.out")" "3 1"
use lmtool;   eq "the tool queued the PR by hand" "$(cat "$C/tool.rc")" 0
[[ $(grep '^NOTE' "$C/1.calls") != *"the conductor queues this head"* ]] && ok || bad "MC_LEAD_ENQUEUE=0: the comment says that the conductor queues the head"
rig_group "what is not a way out"

U=$(cat "$T"/case-*/fx/unknown); [ -z "$U" ] || bad "a call no stub knows: $U"
echo "hold-exits.bh-11923: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
