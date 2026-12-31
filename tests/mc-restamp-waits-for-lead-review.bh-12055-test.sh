#!/bin/bash
# tests/mc-restamp-waits-for-lead-review.bh-12055-test.sh — BH-12055: the merge
# conductor merges no main into a head that a live lead review is reading.
# hub-load: W1 drives bin/merge-conductor.sh whole, because the claim is that one tick spawns nothing.
#
# THE DEFECT (PR #12031). The restamp rebase of a stale schema stamp ran 57
# minutes into a lead review of the same head. The head moved, and the review
# ended `superseded` after 69 minutes.
#
# WHAT IT PINS:
#   W1       bin/merge-conductor.sh whole, with fragments 9243, 9823, 12055: a
#            live review holds the restamp and the row stays READY; a dead lease
#            lets the next tick spawn it.
#   A1-A6    mc_pq_restamp_rebase with a live review, after the verdict, with a
#            dead lease, with an unreadable answer, with the switch off, and
#            the 6 h RESTAMP_STUCK alert.
#   D1-D17   mc_lead_live_hold, the decision table of the plan, on the real
#            mc_ovh_lead_pending and the real vd_standing.
#   K1-K7    the knobs, the lease row and the clock.
#   L1-L3    land_rebase_arm holds the same way; a needs-rebase never asks.
#
# The clock is fixed: the jobs worker's `as_of` is part of its answer, and
# mc_now is pinned. GitHub and the jobs worker are local stubs: 0 network calls.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-restamp-waits-for-lead-review.bh-12055-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-restamp-waits-for-lead-review: $1"; }
command -v jq    >/dev/null || { echo "jq missing — skipping";    exit 0; }
command -v git   >/dev/null || { echo "git missing — skipping";   exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }
F_LIVE="$DIR/bin/merge-conductor.d/bh-12055-lead-live.sh"
F_OVH="$DIR/bin/merge-conductor.d/bh-9823-one-verdict.sh"
F_RESTAMP="$DIR/bin/merge-conductor.d/bh-9243-restamp-rebase.sh"
F_STUCK="$DIR/bin/merge-conductor.d/bh-11635-restamp-stuck.sh"
[ -f "$DIR/bin/lib/mc/rebase.sh" ] && [ -f "$DIR/bin/merge-conductor.sh" ] || exit 1   # impact: bin/lib/mc/rebase.sh bin/merge-conductor.sh

NOW=1791194400   # 2026-10-05T10:00:00Z, the worker's clock in every answer
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }
# lr_row <repo> <num> <head> <status> <created-ago> <updated-ago> <beat-ago|-> <reset-ago|->
#   one row in the shape GET /api/lead-reviews answers (SELECT * of the table).
lr_row() {
  local beat="" reset=""
  [ "$7" = - ] || beat=$(iso $((NOW - $7)))
  [ "$8" = - ] || reset=$(iso $((NOW - $8)))
  jq -nc --arg r "$1" --argjson n "$2" --arg h "$3" --arg s "$4" --arg c "$(iso $((NOW - $5)))" \
    --arg u "$(iso $((NOW - $6)))" --arg b "$beat" --arg x "$reset" \
    '{id:("lr-fixture-" + ($n|tostring)), repo:$r, pr:$n, head_sha:$h, status:$s, created_at:$c, updated_at:$u,
      heartbeat_at:(if $b == "" then null else $b end), reset_at:(if $x == "" then null else $x end)}'
}
# lr_answer <row> — the whole answer, with the worker's clock.
lr_answer() { printf '%s\n' "$1" | jq -sc --arg t "$(iso "$NOW")" '{requests: ., truncated: false, as_of: $t}'; }

# ============================================================================
# W1. bin/merge-conductor.sh whole (runs first: it needs the real git)
# ============================================================================
part_w() {
  # shellcheck source=tests/lib/gh-list-bridge.sh
  . "$DIR/tests/lib/gh-list-bridge.sh" || { bad "W0 gh-list-bridge did not load"; return; }
  # shellcheck source=tests/lib/verdict-fixture.sh
  . "$DIR/tests/lib/verdict-fixture.sh" || { bad "W0 verdict-fixture did not load"; return; }
  vpf_export || { bad "W0 vpf_export failed"; return; }
  local B="$T/w" SLUG=example-org/demo-os NUM=41 S MA MB HOK MCD ROWS MCLOG REC MGFY_YML s f
  local U="https://github.com/$SLUG/pull" K
  K="$SLUG#$NUM"
  export GIT_CONFIG_GLOBAL="$B/gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$B"
  git config --global user.email t@example.com
  git config --global user.name  t
  git config --global init.defaultBranch main
  git config --global commit.gpgsign false
  git config --global protocol.file.allow always
  git config --global "url.$B/origin.git.insteadOf" "https://x-access-token@github.com/$SLUG.git"
  git config --global "url.$B/origin.git.insteadOf" "https://github.com/$SLUG.git" --add
  # The scratch origin is a bare clone of the seed: main is MB, and the PR head
  # HOK is a branch that merges with it cleanly.
  S="$B/seed"; git init -q "$S"
  printf 'one\ntwo\n' > "$S/x.txt"; git -C "$S" add -A; git -C "$S" commit -qm A; MA=$(git -C "$S" rev-parse HEAD)
  git -C "$S" checkout -q -b ticket/bh-20; echo y > "$S/y.txt"; git -C "$S" add -A; git -C "$S" commit -qm hok
  HOK=$(git -C "$S" rev-parse HEAD)
  git -C "$S" checkout -q main; printf 'one\nmain\n' > "$S/x.txt"; git -C "$S" commit -qam B; MB=$(git -C "$S" rev-parse HEAD)
  [ "$MA" != "$MB" ] && git clone -q --bare "$S" "$B/origin.git" \
    && git -C "$B/origin.git" update-ref refs/pull/41/head "$HOK" || { bad "W0 the scratch origin failed"; return; }

  export HARNESS="$B/h"
  mkdir -p "$B/h/bin/lib" "$B/h/logs" "$B/h/state" "$B/h/flags" "$B/h/locks" "$B/h/builds" \
           "$B/h/env" "$B/h/tmp" "$B/fakebin" "$B/repos"
  cat > "$B/h/bin/lib/ticket-ownership.sh" <<'EOF'
to_lane_hold() { return 1; }
to_lane_lead_fence() { TO_LEAD_CLEARED=0; return 1; }
to_lead_merge_hold() { return 1; }
EOF
  cat > "$B/h/bin/lib/block-gate.sh" <<'EOF'
bg_enforce() { return 0; }
bg_scan_read() { return 0; }
bg_scan() { return 0; }
bg_why() { :; }
bg_reason() { :; }
bg_refuse() { return 0; }
EOF
  : > "$B/h/bin/lib/pr-snapshot.sh"
  scratch_install_closure bin/merge-conductor.sh "$B/h" >/dev/null || { bad "W0 closure install failed"; return; }
  scratch_install_closure bin/jobs-client.sh "$B/h" >/dev/null || { bad "W0 closure install failed"; return; }
  scratch_rm "$B/h/bin/lib/gh-limit-logger.sh"
  mkdir -p "$B/h/bin/merge-conductor.d"
  # The closure installer does not follow the driver's directory glob.
  for f in "$F_RESTAMP" "$F_OVH" "$F_LIVE"; do [ -f "$f" ] && cp "$f" "$B/h/bin/merge-conductor.d/"; done
  # Sorted after every bh-* fragment, so it wins: the prequeue answer is a stale
  # stamp, and the spawn only writes a trace.
  cat > "$B/h/bin/merge-conductor.d/zz-12055-fixture.sh" <<EOF
pq_gate() {
  PQ_VERDICT=rebase; PQ_MAIN="$MB"; PQ_SUITES=""; PQ_PATH=""; PQ_RESTAMP_LAND=1
  PQ_WHY="fixture: stale schema stamp"
  echo rebase
}
mc_rebase_spawn() { printf '%s\n' "\$*" >> "$B/spawns"; return 0; }
mc_rebase_job_ref() { printf 'fixture-job'; }
EOF
  cp "$DIR/bin/fleet-conf.sh" "$B/h/bin/" || { bad "W0 fleet-conf copy"; return; }
  cp "$DIR/tests/lib/rest-emit.sh" "$B/fakebin/restpr" && chmod +x "$B/fakebin/restpr" || { bad "W0 restpr"; return; }
  for s in agent-call beat deploy-request pre-arm-guards codegraph-ensure lane-alert; do
    printf '#!/bin/bash\nexit 0\n' > "$B/h/bin/$s.sh"; chmod +x "$B/h/bin/$s.sh"
  done
  printf 'demo %s - - 2 box-demo\n' "$SLUG" > "$B/h/fleet.conf"; export FLEET_CONF="$B/h/fleet.conf"
  : > "$B/h/env/global.env"
  REC="$B/h/builds/pool-demo-BH-20-202610050001"; mkdir -p "$REC"
  MGFY_YML=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
  MCD="$B/h/state/merge-conductor"; ROWS="$MCD/pr-state.tsv"; MCLOG="$B/h/logs/merge-conductor.log"
  cat > "$B/fakebin/gh" <<EOF
#!/bin/bash
N=$NUM; HD=$HOK; MN=$MB
CR='{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-10-05T01:00:00Z"}'
case "\$*" in
  *"auth token"*) echo faketoken-fixture ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *"api -i -X GET repos/$SLUG/commits/main"|*"api -i -X GET repos/$SLUG/commits/main "*) restpr --raw 200 "{\"sha\":\"\$MN\"}" ;;
  *"api -i -X GET repos/$SLUG/compare/"*) restpr --raw 200 '{"status":"ahead","ahead_by":1}' ;;
  *"api -i -X GET repos/$SLUG/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/contents/.mergify.yml"*) restpr --raw 200 '{"content":"$MGFY_YML"}' ;;
  *"actions/runs?head_sha="*) restpr --raw 200 '{"workflow_runs":[{"id":1,"name":"CI","status":"completed","conclusion":"success","run_started_at":"2026-10-05T01:00:00Z"}]}' ;;
  *"check-runs?check_name="*) restpr --raw 200 "{\"check_runs\":[\$CR]}" ;;
  *"api -i -X GET repos/"*"/commits/"*"/check-runs"*) restpr --raw 200 "{\"total_count\":1,\"check_runs\":[\$CR]}" ;;
  *"api -i -X POST repos/"*"/issues/"*"/comments"*) restpr --raw 201 '{"id":1}' ;;
  *"api -i -X GET repos/"*"/issues/"*"/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls -f state="*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/\$N"*"v3.diff"*) restpr --diff ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/\$N"*) restpr OPEN "\$HD" ticket/bh-20 main "" MERGEABLE CLEAN operator "" "Closes #20" ;;
  *"api repos/$SLUG -q .id"*) echo 1 ;;
  *"pr list -R $SLUG --state open"*)
    printf '[{"number":%s,"url":"$U/%s","headRefOid":"%s","headRefName":"ticket/bh-20","baseRefName":"main","isDraft":false,"mergeStateStatus":"CLEAN","mergeable":"MERGEABLE","state":"OPEN","isInMergeQueue":false,"labels":[]}]\n' "\$N" "\$N" "\$HD" ;;
esac
exit 0
EOF
  chmod +x "$B/fakebin/gh"
  cat > "$B/fakebin/curl" <<EOF
#!/bin/bash
URL="\${!#}"; M=GET
while [ \$# -gt 0 ]; do case "\$1" in -X) M="\$2"; shift 2 ;; *) shift ;; esac; done
case "\$M \$URL" in
  "PUT "*) printf '{"ok":true}\n200\n' ;;
  "GET "*/api/verdicts\?*) printf '{"standing":null}\n200\n' ;;
  "GET "*/api/lead-reviews\?*) cat "$B/lr.json"; printf '\n200\n' ;;
  *) printf '{"error":"not found"}\n404\n' ;;
esac
EOF
  chmod +x "$B/fakebin/curl"
  mkdir -p "$MCD"; : > "$ROWS"
  echo "PR_CREATED $U/$NUM" > "$REC/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$REC/review.md"
  echo "$HOK" > "$REC/reviewed-sha"; : > "$REC/pipeline.log"
  touch "$B/h/flags/merge-conductor-actions" "$B/h/flags/merge-conductor-merge"
  wtick() {
    ( cd "$B" && env PATH="$B/fakebin:$PATH" HARNESS="$B/h" HARNESS_SECRET=x JOBS_URL=http://worker.test GH_TOKEN=pat-fixture \
      MC_REPOS="$B/repos" MC_MERGE_BUDGET=5 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 \
      MC_MAIN_RED_DETECT=0 MC_DETACHED_REBASE=0 PR_DEP_GATE_TICKET=0 bash "$B/h/bin/merge-conductor.sh" >/dev/null 2>"$B/tick.err" ) \
      || { echo "tick rc=$? stderr:"; tail -5 "$B/tick.err"; }
  }
  wstate() { awk -F'\t' -v k="$K" '$1==k {print $2}' "$ROWS"; }
  wspawns() { if [ -f "$B/spawns" ]; then grep -c . "$B/spawns"; else echo 0; fi; }

  # Tick 1: a review that was requested 57 minutes ago and beat 166 s ago.
  lr_answer "$(lr_row "$SLUG" "$NUM" "$HOK" running 3420 166 166 -)" > "$B/lr.json"
  wtick
  [ "$(wspawns)" = 0 ] && ok || bad "W1 a live lead review must hold the restamp (spawns $(wspawns); log: $(grep -F "$K" "$MCLOG" 2>/dev/null | tail -4))"
  [ "$(wstate)" = READY ] && ok || bad "W1 the row must stay READY, got '$(wstate)'"
  grep -q "waits for the lead review (running request lr-fixture-41, 166s since its last beat)" "$MCLOG" 2>/dev/null && ok \
    || bad "W1 the log must name the review (log: $(grep -F "$K" "$MCLOG" 2>/dev/null | tail -4))"
  # Tick 2: the reviewer died.
  lr_answer "$(lr_row "$SLUG" "$NUM" "$HOK" running 3420 901 901 -)" > "$B/lr.json"
  wtick
  [ "$(wspawns)" = 1 ] && ok || bad "W1 tick 2: a dead lease must let the restamp spawn (spawns $(wspawns); log: $(grep -F "$K" "$MCLOG" 2>/dev/null | tail -4))"
  [ "$(wstate)" = REBASING ] && ok || bad "W1 tick 2: the row must go REBASING, got '$(wstate)'"
  unset GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM HARNESS FLEET_CONF
}
part_w

# ============================================================================
# The functions, in a scratch harness
# ============================================================================
H1=$(printf '1%.0s' $(seq 40)); H2=$(printf 'a2%.0s' $(seq 20))
MAIN1=$(printf 'b%.0s' $(seq 40)); MAIN2=$(printf 'c%.0s' $(seq 40))
SLUG=example-org/mgfy-os
A="$T/a"; FX="$A/fx"
export HARNESS="$A/h"
mkdir -p "$A/h/bin/lib" "$A/h/logs" "$A/h/state" "$A/h/env" "$A/h/tmp" "$FX/set"
scratch_install_closure bin/lib/merge-conductor-lib.sh "$A/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lib/migration-hold.sh "$A/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lib/verdicts.sh "$A/h" >/dev/null || { echo "closure install failed"; exit 1; }
# shellcheck source=/dev/null
. "$A/h/bin/lib/merge-conductor-lib.sh"; mc_init
H="$A/h"
# shellcheck source=bin/lib/migration-hold.sh
. "$A/h/bin/lib/migration-hold.sh" || { echo "migration-hold did not load"; exit 1; }
# shellcheck source=bin/lib/verdicts.sh
. "$A/h/bin/lib/verdicts.sh" || { echo "verdicts did not load"; exit 1; }
for f in "$F_RESTAMP" "$F_OVH" "$F_STUCK" "$F_LIVE"; do
  # shellcheck source=/dev/null
  [ -f "$f" ] && . "$f"
done

# ---- the seams --------------------------------------------------------------
mc_now() { echo "$NOW"; }
gh_rest() { GH_REST_STATUS=200; case "$2" in */check-runs) echo '{"check_runs":[]}' ;; *) echo '[]' ;; esac; }
setting_get() { [ -e "$FX/set/fail" ] && return 1; [ -f "$FX/set/$1" ] || return 2; cat "$FX/set/$1"; }
# The jobs worker: one answer file per route; a <route>.rc file is a failed read.
_jobs_req() {
  local r
  case "$2" in /api/lead-reviews\?*) r=lr ;; /api/verdicts\?*) r=vd ;; *) return 1 ;; esac
  echo "$2" >> "$FX/$r.gets"
  [ -f "$FX/$r.rc" ] && return "$(cat "$FX/$r.rc")"
  cat "$FX/$r.json"
}
mc_pool_rebase_enabled() { return 1; }
mc_queue_provider() { printf 'mergify'; }
mc_land_needed() { return 0; }
mc_rr_state() { echo none; }
mc_count_inc() { echo "$2" >> "$FX/counts"; }
mc_transition() { printf '%s\t%s\n' "$1" "$2" >> "$FX/transitions"; }
mc_rebase_spawn() { printf '%s\n' "$*" >> "$FX/spawns"; return 0; }
mc_rebase_job_ref() { printf 'job'; }
mc_alert() { printf '%s\t%s\n' "$1" "$2" >> "$FX/alerts"; }

LOG="$MC_LOG"
n() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
cnt() { if [ -f "$FX/counts" ]; then grep -cx "$1" "$FX/counts"; else echo 0; fi; }
logn() { grep -c -- "$1" "$LOG" 2>/dev/null || true; }
marks() { grep -cE "^($1) " "$MC_ATTEMPTS" 2>/dev/null || true; }
why() { cut -f3,4 "$MC_STATE_DIR/ready-why/"* 2>/dev/null | tail -1; }
# A tick is a new process: the memo is empty.
tick() { unset _MC_OVH_MEMO_K _MC_OVH_MEMO_RC _MC_OVH_MEMO_V _MC_OVH_MEMO_ROW; }
standing() { # standing <verdict> <source> | standing none
  if [ "$1" = none ]; then echo '{"standing":null}' > "$FX/vd.json"; return; fi
  jq -nc --arg v "$1" --arg s "$2" --arg t "$(iso "$NOW")" '{standing:{id:7, verdict:$v, source:$s, created_at:$t}}' > "$FX/vd.json"
}
# review <status> <created-ago> <updated-ago> <beat-ago|-> <reset-ago|-> [head]
review() { lr_answer "$(lr_row "$SLUG" 8 "${6:-$H2}" "$1" "$2" "$3" "$4" "$5")" > "$FX/lr.json"; }
# edit <jq-filter> — change the lead review answer.
edit() { jq -c "$1" "$FX/lr.json" > "$FX/x" && mv "$FX/x" "$FX/lr.json"; }
reset() {
  : > "$LOG"; : > "$MC_ATTEMPTS"
  rm -f "$FX"/spawns "$FX"/transitions "$FX"/counts "$FX"/alerts "$FX"/*.gets "$FX"/*.rc "$FX"/set/*
  scratch_rm "$MC_STATE_DIR/ready-why"
  unset MC_LEAD_LIVE_HOLD MC_LEAD_LIVE_QUEUED_S MC_PQ_RESTAMP_REBASE
  standing none; review running 3420 166 166 -; tick
}
row() {
  P=mgfy SLUG="$SLUG" NUM=8 KEY="$SLUG#8" HEAD="$H2" BR=ticket/mg-8 URL="https://github.com/$SLUG/pull/8"
  REC=- REVIEWED="$H2" VERDICT=APPROVE MSTATE=CLEAN RAWLBL="" PROVIDER=mergify MERGES=1 ACTIONS=1
  PQ_RESTAMP_LAND=1 PQ_WHY="stale schema stamp on a reviewed head"
}
restamp() { tick; row; mc_pq_restamp_rebase; }
spawns() { n "$FX/spawns"; }

# ---- A. the restamp arm -----------------------------------------------------
reset; restamp; RC=$?
[ "$RC" = 0 ] && ok || bad "A1 rc 0 (held), got $RC"
[ "$(spawns)" = 0 ] && ok || bad "A1 a live review: no spawn (got $(spawns))"
[ "$(marks 'pqrestamp|rebase')" = 0 ] && ok || bad "A1 no attempt mark ($(cat "$MC_ATTEMPTS"))"
[ "$(n "$FX/transitions")" = 0 ] && ok || bad "A1 no transition ($(cat "$FX/transitions" 2>/dev/null))"
case "$(why)" in
  "prequeue-restamp"$'\t'*"waits for the lead review (running request lr-fixture-8, 166s since its last beat)"*) ok ;;
  *) bad "A1 the ready-why must name the lead review (got '$(why)')" ;;
esac
[ "$(logn 'LAND_SKIP')" = 0 ] && ok || bad "A1 the restamp hold writes no LAND_SKIP line"
# A2 the next tick: the verdict is in, the request is done.
review done 3480 10 10 -; standing MERGE-WITH-NOTES lead; restamp
[ "$(spawns)" = 1 ] && ok || bad "A2 after the verdict the restamp spawns (got $(spawns); why '$(why)')"
restamp
[ "$(spawns)" = 1 ] && ok || bad "A2 still one spawn on the third call (got $(spawns))"
# A2b the approval stands while the request is still running.
reset; standing MERGE-WITH-NOTES lead; restamp
[ "$(spawns)" = 1 ] && ok || bad "A2b a standing lead approval: one spawn (got $(spawns))"
reset; review running 3420 901 901 -; restamp
[ "$(spawns)" = 1 ] && ok || bad "A3 a dead lease: one spawn (got $(spawns))"
reset; echo 1 > "$FX/lr.rc"; restamp
[ "$(spawns)" = 1 ] && ok || bad "A4 a failed read: one spawn (got $(spawns))"
reset; echo '<html>502</html>' > "$FX/lr.json"; restamp
[ "$(spawns)" = 1 ] && ok || bad "A4 an answer that is not JSON: one spawn (got $(spawns))"
reset; echo '{"ok":true}' > "$FX/lr.json"; restamp
[ "$(spawns)" = 1 ] && ok || bad "A4 an answer with no .requests: one spawn (got $(spawns))"
reset; MC_LEAD_LIVE_HOLD=0; restamp
[ "$(spawns)" = 1 ] && ok || bad "A5 the switch off: one spawn (got $(spawns))"
[ "$(n "$FX/lr.gets")" = 0 ] && ok || bad "A5 the switch off: no lead review read (got $(n "$FX/lr.gets"))"
reset; mc_attempt_put "pqrestampsince $SLUG#8 $H2 $((NOW - 21601))"; restamp; restamp
[ "$(grep -c RESTAMP_STUCK "$FX/alerts" 2>/dev/null)" = 1 ] && ok || bad "A6 one RESTAMP_STUCK alert over two held ticks ($(cat "$FX/alerts" 2>/dev/null))"
[ "$(spawns)" = 0 ] && ok || bad "A6 the head stays held (spawns $(spawns))"

# ---- D. the decision table --------------------------------------------------
# want <hold|go> <label> — one mc_lead_live_hold call on the fixture as it is.
want() {
  local w=1 rc; [ "$1" = hold ] && w=0
  mc_lead_live_hold "$SLUG" 8 "${WHEAD:-$H2}"; rc=$?
  [ "$rc" = "$w" ] && ok || bad "$2: want $1 (rc $w), got rc $rc"
  [ "$(n "$FX/lr.gets")" = "${WGETS:-1}" ] && ok || bad "$2: want ${WGETS:-1} lead review read(s), got $(n "$FX/lr.gets")"
}
reset; review running 600 166 166 -;                       want hold "D1 a beat 166 s ago"
reset; review running 3420 900 900 -;                      want hold "D2 a beat exactly 900 s ago"
reset; review running 600 46 - -;                          want hold "D3 no heartbeat_at, updated_at 46 s ago"
reset; review running 3420 20 20 -;                        want hold "D4 created 57 min ago, a fresh beat"
reset; review requested 600 600 - -;                       want hold "D5 requested 10 min ago"
[ "${MC_LL_WHY:-}" = "requested request lr-fixture-8, 600s since it was requested" ] && ok || bad "D5 the why text (got '${MC_LL_WHY:-}')"
reset; review requested 86400 900 - 900;                   want hold "D6 requested 24 h ago, reset 15 min ago"
reset; standing BLOCK lead;                                want hold "D7 a standing lead BLOCK is no approval"
reset; review running 600 20 20 - "${H2^^}";               want hold "D8 head_sha in upper case"
reset; review running 3420 901 901 -;                      want go "D9 a beat 901 s ago"
[ "$(n "$FX/vd.gets")" = 0 ] && ok || bad "D9 no verdict read without a live review"
reset; review requested 21601 21601 - -;                   want go "D10 requested past MC_LEAD_LIVE_QUEUED_S"
reset; review running 600 20 20 - "$H1";                   want go "D11 a review of an older head only"
for s in "done" superseded failed; do
  reset; review "$s" 600 20 20 -;                          want go "D12 a $s row in the answer"
done
for v in MERGE MERGE-WITH-NOTES; do for s in lead human; do
  reset; standing "$v" "$s";                               want go "D13 a standing $s $v"
done; done
reset; echo 1 > "$FX/lr.rc";                               want go "D14 a failed read"
reset; echo 'not json' > "$FX/lr.json";                    want go "D14 an answer that is not JSON"
reset; echo '{}' > "$FX/lr.json";                          want go "D14 an answer with no .requests"
reset; edit '.requests[0].heartbeat_at = "no-time"';       want go "D15 a beat that is not a time"
reset; edit '.requests[0] |= (.heartbeat_at = null | .updated_at = null)'; want go "D15 a running row with no beat"
reset; echo 1 > "$FX/vd.rc";                               want go "D16 the verdicts cannot be read"
# D17 the memo: a second ask of one head reads nothing; another head reads again.
reset; want hold "D17 the first head"; want hold "D17 the same head again, from the memo"
WHEAD="$H1" WGETS=2 want go "D17 a second head must not use the first head's row"
[ -z "${_MC_OVH_MEMO_ROW:-}" ] && ok || bad "D17 the row of the first head is still in the memo"

# ---- K. the knobs, the lease row and the clock ------------------------------
reset; echo 60 > "$FX/set/lead_review_claim_stale_s";      want go "K1 the settings row sets the lease (60 s, beat 166 s ago)"
reset; echo soon > "$FX/set/lead_review_claim_stale_s";    want hold "K2 a lease row that is not a number is 900"
reset; : > "$FX/set/fail";                                 want hold "K3 an unreadable lease row is 900"
reset; review requested 5 5 - -; MC_LEAD_LIVE_QUEUED_S=0;  want go "K4 MC_LEAD_LIVE_QUEUED_S=0: a request that nobody claimed never holds"
reset; review requested 600 600 - -; MC_LEAD_LIVE_QUEUED_S=x; want hold "K5 a queued limit that is not a number is 21600"
reset; edit 'del(.as_of)';                                 want hold "K6 no as_of: the conductor's own clock"
for k in MC_LEAD_LIVE_HOLD:1 MC_LEAD_LIVE_QUEUED_S:21600; do
  f="$DIR/catalog/lanes.d/merge-conductor.knobs.d/${k%%:*}.json"
  [ "$(jq -r '"\(.env):\(.default)"' "$f" 2>/dev/null)" = "$k" ] && ok || bad "K7 the registry row of ${k%%:*} must have the default ${k#*:}"
done

# ---- L. the land arm --------------------------------------------------------
# land <main-sha> — one land_rebase_arm on a WAIT_CI row.
land() {
  tick; row; MSTATE=BEHIND
  MC_LAND_REBASE=1 LAND_FIRE=1 LAND_SHA="$1" PBASE=main BASEREF=main STATE=WAIT_CI WHY="ci pending" land_rebase_arm
}
reset; land "$MAIN1"; RC=$?
[ "$RC" = 1 ] && [ "$(spawns)" = 0 ] && ok || bad "L1 a live review: rc 1 and no spawn (rc $RC, spawns $(spawns))"
[ "$(cnt landskipped)" = 1 ] && [ "$(cnt landdeferred)" = 0 ] && ok || bad "L1 counted as skipped, not deferred ($(cat "$FX/counts" 2>/dev/null))"
land "$MAIN2"
[ "$(spawns)" = 0 ] && [ "$(cnt landskipped)" = 2 ] && ok || bad "L1 the next landing asks again and holds"
[ "$(logn "$SLUG#8 LAND_SKIP lead-review: running request lr-fixture-8, 166s since its last beat on ${H2:0:8}")" = 1 ] && ok \
  || bad "L1 one LAND_SKIP lead-review line over two landings: $(grep LAND "$LOG" | tail -3)"
reset; echo '{"requests":[]}' > "$FX/lr.json"; land "$MAIN1"
[ "$(spawns)" = 1 ] && ok || bad "L2 no review: one spawn (got $(spawns): $(tail -2 "$LOG"))"
reset; review running 3420 901 901 -; land "$MAIN1"
[ "$(spawns)" = 1 ] && ok || bad "L2 a dead lease: one spawn (got $(spawns): $(tail -2 "$LOG"))"
reset; row; mc_rebase_gate needs-rebase; RC=$?
[ "$RC" = 0 ] && [ "$(n "$FX/lr.gets")" = 0 ] && ok || bad "L3 a needs-rebase never asks (rc $RC, reads $(n "$FX/lr.gets"))"

echo "mc-restamp-waits-for-lead-review.bh-12055: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
