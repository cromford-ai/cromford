#!/bin/bash
# hub-load: Part 2 drives the whole bin/merge-conductor.sh; the hint is written by the block-gate fragment of the tick, not by one library function
# tests/lead-unpinned-hint.bh-11815-test.sh — BH-11815 (C1 of #11601): when the
# merge conductor leaves a cleared lead PR on a Mergify repo for the lead, the
# hold comment, the ready-why note (kind lead-unpinned) and the log line name
# the next step, bin/lead-enqueue.sh <owner/repo> <n> <head40>.
#
# Part 1 (U1-U6) sources the REAL bin/lib/mc-hold-comment.sh from the repo and
# calls mc_lead_enqueue_hint, mc_hold_comment_clears and _hc_body.
# Part 2 (C1-C4) drives the WHOLE bin/merge-conductor.sh (the render of
# config/merge-conductor.d/3700-block-gate.txt) in a scratch tree, with the lead
# fence answered from a fixture file (the shape of Part 2 of
# tests/conductor-hold-comment-sites.bh-3456-test.sh).
# Run from anywhere; exit 0 = all pass.
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
command -v jq >/dev/null || { echo "jq missing — skipping"; exit 0; }
LIB="$DIR/bin/lib/mc-hold-comment.sh"
FRAG="$DIR/config/merge-conductor.d/3700-block-gate.txt"
[ -r "$LIB" ] || { echo "FAIL: bin/lib/mc-hold-comment.sh does not exist"; exit 1; }
[ -r "$FRAG" ] || { echo "FAIL: config/merge-conductor.d/3700-block-gate.txt does not exist"; exit 1; }

SLUG=example-org/mgfy-os
H1=$(printf 'a%.0s' $(seq 40))
U="https://github.com/$SLUG/pull"
TR="$T/trace"
PH='bin/lead-enqueue.sh <owner/repo> <n> <head40>'

# ============================================================================
# Part 1 — the helper, the clears row and the body, from the real lib.
# ============================================================================
(
  PASS=0; FAIL=0
  H="$T/u"; mkdir -p "$H/state"
  unset HARNESS MC_H
  # shellcheck source=bin/lib/mc-hold-comment.sh
  . "$LIB" || { echo "FAIL: the lib refused to source with H set"; exit 1; }
  command -v mc_lead_enqueue_hint >/dev/null 2>&1 || { echo "FAIL: U0 mc_lead_enqueue_hint is not defined"; exit 1; }

  # U1 — a parseable key and a 40-hex head fill the command.
  out=$(mc_lead_enqueue_hint "$SLUG#31" "$H1"); rc=$?
  [ "$rc" = 0 ] && [ "$(printf '%s\n' "$out" | grep -c .)" = 1 ] \
    && [[ $out == *"bin/lead-enqueue.sh $SLUG 31 $H1"* ]] && [[ $out == *"--dry-run"* ]] && ok \
    || bad "U1 filled hint (rc=$rc, out=$out)"
  HU=$(printf 'A%.0s' $(seq 40)); HL=$(printf 'a%.0s' $(seq 40))
  out=$(mc_lead_enqueue_hint "$SLUG#31" "$HU")
  [[ $out == *"bin/lead-enqueue.sh $SLUG 31 $HL "* ]] && ok || bad "U1 an upper-case head prints lower case (out=$out)"

  # U2 — every near miss prints the placeholder form, never a partial fill.
  for c in "$SLUG|$H1" "$SLUG#3x|$H1" "#31|$H1" "a/b/c#1|$H1" "$SLUG#31|${H1:0:12}" "$SLUG#31|" "$SLUG#|$H1" "$SLUG#31|$(printf 'g%.0s' $(seq 40))"; do
    k=${c%%|*}; h=${c#*|}
    out=$(mc_lead_enqueue_hint "$k" "$h"); rc=$?
    [ "$rc" = 0 ] && [[ $out == *"$PH"* ]] && [[ $out != *"$SLUG 31"* ]] && ok \
      || bad "U2 placeholder for key='$k' head='$h' (rc=$rc, out=$out)"
  done
  out=$(mc_lead_enqueue_hint); rc=$?
  [ "$rc" = 0 ] && [[ $out == *"$PH"* ]] && ok || bad "U2 no args: placeholder, rc 0 (rc=$rc, out=$out)"

  # U3 — dots, underscores and dashes in the slug fill.
  H3=0123456789abcdef0123456789abcdef01234567
  out=$(mc_lead_enqueue_hint "org.x/repo_y-1#7" "$H3")
  [[ $out == *"bin/lead-enqueue.sh org.x/repo_y-1 7 $H3"* ]] && ok || bad "U3 org.x/repo_y-1#7 fills (out=$out)"

  # U4 — no read, no write: the state dir stays empty.
  E="$T/empty"; mkdir -p "$E"
  ( MC_STATE_DIR="$E"; cd "$E" && mc_lead_enqueue_hint "$SLUG#31" "$H1" >/dev/null )
  [ -z "$(ls -A "$E")" ] && ok || bad "U4 the hint wrote a file ($(ls -A "$E"))"

  # U5 — the clears row names the tool, one line, no em dash.
  cl=$(mc_hold_comment_clears lead-mergify); rc=$?
  [ "$rc" = 0 ] && [ "$(printf '%s\n' "$cl" | grep -c .)" = 1 ] && [[ $cl == *"bin/lead-enqueue.sh"* ]] \
    && [[ $cl != *"—"* ]] && ok || bad "U5 clears row (rc=$rc, out=$cl)"

  # U6 — the posted body keeps the whole filled command and the marker.
  reason="lead PR cleared but a Mergify label cannot be pinned to this head; left for the lead; $(mc_lead_enqueue_hint "$SLUG#31" "$H1")"
  body=$(_hc_body lead-mergify "$reason" "$cl")
  [[ $body == *"<!-- bh-hold-comment:lead-mergify -->"* ]] && [[ $body == *"bin/lead-enqueue.sh $SLUG 31 $H1"* ]] \
    && [[ $body == *"--dry-run"* ]] && [[ $body != *"—"* ]] && ok || bad "U6 body keeps the command (body=$body)"

  echo "lead-unpinned-hint: part 1 $PASS passed; $FAIL failed"
  exit "$FAIL"
)
P1=$?
[ "$P1" = 0 ] || FAIL=$((FAIL+P1))

# ============================================================================
# Part 2 — the WHOLE bin/merge-conductor.sh in a scratch tree.
# ============================================================================
# shellcheck source=tests/lib/gh-list-bridge.sh
. "$DIR/tests/lib/gh-list-bridge.sh" || exit 1
# shellcheck source=tests/lib/verdict-fixture.sh
. "$(dirname "$0")/lib/verdict-fixture.sh" || exit 1
vpf_export || exit 1
export HARNESS="$T/h"; FX="$T/cfx"
mkdir -p "$T/h/bin/lib/mc" "$T/h/bin/lib/jobs" "$T/h/logs" "$T/h/state" "$T/h/flags" "$T/h/locks" "$T/h/builds" "$T/h/env" "$T/h/tmp" "$T/fakebin" "$FX"
# scratch-closure-allow: the same hand-built conductor tree as tests/conductor-hold-comment-sites.bh-3456-test.sh Part 2; scratch_install_closure would also bring gh-app-auth.sh, lane-gate.sh and the real ticket-ownership.sh, which change the token, gate and fence paths this suite answers from fixtures
cp "$DIR/bin/lib/gh-pr-list.sh" "$DIR/bin/lib/merge-conductor-lib.sh" "$DIR/bin/lib/gh-rest.sh" "$DIR/bin/lib/gh-rest-var.sh" \
   "$DIR/bin/lib/gh-repo-token.sh" "$DIR/bin/lib/autoenqueue.sh" "$DIR/bin/lib/hold.sh" "$LIB" "$T/h/bin/lib/"
cp "$DIR"/bin/lib/mc/*.sh "$T/h/bin/lib/mc/"; cp "$DIR"/bin/lib/jobs/*.sh "$T/h/bin/lib/jobs/"
mkdir -p "$T/h/bin/lib/tracker"; cp "$DIR/bin/lib/tracker.sh" "$T/h/bin/lib/"; cp "$DIR/bin/lib/tracker/github-issues.sh" "$DIR/bin/lib/tracker/gh-thread.sh" "$T/h/bin/lib/tracker/"
cp "$DIR/bin/merge-conductor.sh" "$DIR/bin/fleet-conf.sh" "$DIR/bin/jobs-client.sh" "$T/h/bin/"
cp "$T/h/bin/lib/mc-hold-comment.sh" "$T/lib-real.sh"
# The lead fence answered from a fixture: lead-cleared = TO_LEAD_CLEARED=1, rc 1.
cat > "$T/h/bin/lib/ticket-ownership.sh" <<EOF
to_lane_hold() { [ -f "$FX/held" ]; }
to_lane_lead_fence() { TO_LEAD_CLEARED=0; [ -f "$FX/lead-cleared" ] && TO_LEAD_CLEARED=1
  [ -f "$FX/lead-rc" ] && return "\$(cat "$FX/lead-rc")"; return 1; }
EOF
cat > "$T/h/bin/lib/pr-dep-gate.sh" <<'EOF'
pdg_hold() { return 1; }
EOF
printf 'mgfy %s - - 2 box-m\n' "$SLUG" > "$T/h/fleet.conf"; export FLEET_CONF="$T/h/fleet.conf"
: > "$T/h/env/global.env"
printf '#!/bin/bash\nexit 0\n' > "$T/fakebin/flock"; chmod +x "$T/fakebin/flock"
for s in agent-call beat deploy-request pre-arm-guards codegraph-ensure; do printf '#!/bin/bash\nexit 0\n' > "$T/h/bin/$s.sh"; chmod +x "$T/h/bin/$s.sh"; done
REC="$T/h/builds/pool-mgfy-MG-31-202609120001"; mkdir -p "$REC"
MGFY_YML=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
cat > "$T/list.json" <<J
[{"number":31,"url":"$U/31","headRefOid":"$H1","headRefName":"ticket/mg-31","baseRefName":"main","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","state":"OPEN","isInMergeQueue":false,"labels":[]}]
J
cp "$DIR/tests/lib/rest-emit.sh" "$T/fakebin/restpr"; chmod +x "$T/fakebin/restpr"
cat > "$T/fakebin/gh" <<EOF
#!/bin/bash
case "\$*" in
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *"api -i -X GET repos/$SLUG/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/contents/.mergify.yml"*) restpr --raw 200 '{"content":"$MGFY_YML"}' ;;
  *"actions/runs?head_sha="*) restpr --raw 200 '{"workflow_runs":[{"id":1,"name":"CI","status":"completed","conclusion":"success","run_started_at":"2026-09-29T10:00:00Z"}]}' ;;
  *"check-runs?check_name="*) restpr --raw 200 '{"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-09-23T10:00:00Z"}]}' ;;
  *"api -i -X GET repos/"*"/commits/"*"/check-runs"*) restpr --raw 200 '{"total_count":1,"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-09-23T10:00:00Z"}]}' ;;
  *"api -i -X POST repos/$SLUG/issues/31/comments -F body=@"*)
    for a in "\$@"; do case "\$a" in body=@*) { cat "\${a#body=@}"; echo; } >> "$T/c-bodies.txt" ;; esac; done
    restpr --raw 201 '{"id":1}' ;;
  *"api -i -X POST repos/$SLUG/issues/31/comments -f body=@mergifyio queue"*) printf '%s\n' "\$*" >> "$T/c-posts.txt"; restpr --raw 201 '{"id":901}' ;;
  *"api -X POST repos/"*"/issues/"*"/comments"*) printf '%s\n' "\$*" >> "$T/c-cond-cmds.txt" ;;
  *"api -X POST repos/"*"/issues/"*"/labels"*|*"api -i -X POST repos/"*"/issues/"*"/labels"*) printf '%s\n' "\$*" >> "$T/c-labels.txt" ;;
  *"pr merge"*) printf '%s\n' "\$*" >> "$T/c-merges.txt"; exit 0 ;;
  *"/pulls/"*"/merge"|*"/pulls/"*"/merge "*) printf '%s\n' "\$*" >> "$T/c-merges.txt"; restpr --raw 200 '{"merged":true}' ;;
  *"api -i -X POST repos/"*"/issues/"*"/comments"*) restpr --raw 201 '{"id":1}' ;;
  *"api -i -X GET repos/$SLUG/issues/31/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/issues/"*) restpr --raw 200 '{"state":"open"}' ;;
  *"api -i -X GET repos/$SLUG/pulls/31"*"v3.diff"*) restpr --diff ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/31"*) restpr OPEN "$H1" ticket/mg-31 main "" MERGEABLE CLEAN operator "" "" ;;
  *"api -i -X GET repos/"*"/pulls -f state="*) restpr --raw 200 '[]' ;;
  *"api repos/$SLUG -q .id"*) echo 1 ;;
  *"pr list -R $SLUG --state open"*) cat "$T/list.json" ;;
  *"pr list"*"--state closed"*) : ;;
esac
exit 0
EOF
chmod +x "$T/fakebin/gh"
cat > "$T/fakebin/curl" <<EOF
#!/bin/bash
URL="\${!#}"; M=GET
while [ \$# -gt 0 ]; do case "\$1" in -X) M="\$2"; shift 2 ;; *) shift ;; esac; done
case "\$M \$URL" in
  "PUT "*) printf '{"ok":true}\n200\n' ;;
  "GET "*/api/verdicts\?*) printf '{"standing":null}\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
chmod +x "$T/fakebin/curl"
touch "$T/h/flags/merge-conductor-actions" "$T/h/flags/merge-conductor-merge"
TRC=0
tick() {
  : > "$TR"; : > "$T/c-posts.txt"; : > "$T/c-merges.txt"; : > "$T/c-labels.txt"; : > "$T/c-bodies.txt"; : > "$T/h/logs/merge-conductor.log"
  scratch_rm "$T/h/state/merge-conductor"; scratch_rm "$T/h/state/tier2-autoenqueue.txt"
  ( cd "$T" && env PATH="$T/fakebin:$PATH" HARNESS="$T/h" HARNESS_SECRET=x JOBS_URL=http://worker.test GH_TOKEN=pat-default \
    MC_MERGE_BUDGET=1 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 MC_MAIN_RED_DETECT=0 \
    MC_HOLD_COMMENT_TRACE="$TR" "$@" bash "$T/h/bin/merge-conductor.sh" >/dev/null 2>"$T/tick.err" ); TRC=$?
}
fixture() {
  rm -f "$FX"/*; touch "$FX/lead-cleared"
  echo "PR_CREATED $U/31" > "$REC/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$REC/review.md"
  echo "$H1" > "$REC/reviewed-sha"; : > "$REC/pipeline.log"
}
RW="$T/h/state/merge-conductor/ready-why"
CLOG="$T/h/logs/merge-conductor.log"
CMD="bin/lead-enqueue.sh $SLUG 31 $H1"
note() { cat "$RW"/* 2>/dev/null; }

fixture; tick
[ "$TRC" = 0 ] && ok || bad "C0 the tick exits 0 (rc=$TRC; err: $(tail -5 "$T/tick.err"))"
# C1 — the ready-why note: kind lead-unpinned, text names the filled command.
n=$(note)
IFS=$'\t' read -r _ nh nk nt <<<"$n"
[ "$nh" = "$H1" ] && [ "$nk" = lead-unpinned ] && [[ $nt == *"$CMD"* ]] && [[ $nt == *"left for the lead"* ]] && ok \
  || bad "C1 the ready-why note names $CMD (note: $n)"
# C2 — the kind bin/lead-enqueue.sh gate 3 reads is still lead-unpinned.
k=$( H="$T/h"; MC_H="$T/h"; MC_STATE_DIR="$T/h/state/merge-conductor"; MC_LOG="$CLOG"
     . "$T/h/bin/lib/merge-conductor-lib.sh" >/dev/null 2>&1; mc_ready_why_kind "$SLUG#31" "$H1" )
[ "$k" = lead-unpinned ] && ok || bad "C2 mc_ready_why_kind = lead-unpinned (got: '$k')"
# C3 — one lead-mergify hold-comment call, reason names the tool; the body
# posted names it; the log line names it and still ends in the PR URL.
[ "$(grep -c . "$TR")" = 1 ] && [ "$(cut -f3 "$TR")" = lead-mergify ] && [[ $(cut -f4 "$TR") == *"$CMD"* ]] && ok \
  || bad "C3 one lead-mergify trace line naming the tool (trace: $(cat "$TR"))"
grep -qF "$CMD" "$T/c-bodies.txt" && grep -qF 'bh-hold-comment:lead-mergify' "$T/c-bodies.txt" && ok \
  || bad "C3 the posted hold comment names the tool (bodies: $(cat "$T/c-bodies.txt"); log: $(tail -5 "$CLOG"))"
ll=$(grep -F 'lead PR cleared on' "$CLOG" | grep -F 'NOT enqueued' | tail -1)
[[ $ll == *"$CMD"* ]] && [[ $ll == *"left for the lead"* ]] && [[ $ll == *": $U/31" ]] && ok \
  || bad "C3 the log line names the tool and ends in the URL (line: $ll)"
# C4 — still not enqueued (BH-1606): no queue post, no label, no merge.
[ ! -s "$T/c-posts.txt" ] && [ ! -s "$T/c-labels.txt" ] && [ ! -s "$T/c-merges.txt" ] && ok \
  || bad "C4 no enqueue/label/merge (posts: $(cat "$T/c-posts.txt"); labels: $(cat "$T/c-labels.txt"); merges: $(cat "$T/c-merges.txt"))"
# C4 — the lib without mc_lead_enqueue_hint: today's text, no "next step".
{ cat "$T/lib-real.sh"; echo 'unset -f mc_lead_enqueue_hint'; } > "$T/h/bin/lib/mc-hold-comment.sh"
fixture; tick
n=$(note); IFS=$'\t' read -r _ _ nk nt <<<"$n"
[ "$nk" = lead-unpinned ] && [[ $nt == *"left for the lead" ]] && [[ $nt != *"next step"* ]] && ok \
  || bad "C4 without the helper the note is today's text (note: $n)"
cp "$T/lib-real.sh" "$T/h/bin/lib/mc-hold-comment.sh"

echo "lead-unpinned-hint: $PASS passed in part 2; $FAIL failed in all"
[ "$FAIL" -eq 0 ]
