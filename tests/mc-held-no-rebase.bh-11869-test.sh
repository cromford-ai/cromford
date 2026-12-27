#!/bin/bash
# tests/mc-held-no-rebase.bh-11869-test.sh — BH-11869 fault 3: the conductor
# does not rebase a PR for a hold that a rebase cannot fix.
#
# 2026-12-24: #11855 was DIRTY and held for an iron-law hit. mc_classify answers
# NEEDS_REBASE for a DIRTY PR before it looks at the hold, so the PR got a rebase
# every 30 minutes and no ruling. #11850 and #11845 waited in the Mergify queue:
# each rebase ended `SKIP_PUSH mergify-queue` and the next one started.
#
#   Part B  bin/merge-conductor.sh whole, one DIRTY PR:
#     H1  an iron-law hold on its head: BLOCKED_HUMAN iron-law, no spawn; and
#         br_reason_of maps the stored reason to `iron-law`, so the resolver
#         owns the row
#     H2  near misses still rebase: no row; the hold is on an older head; a
#         diff-unread hold; a binary-only `not scanned` hold; status clear;
#         an ACCEPT for this head; the knob at 0; the ledger does not answer
#         (one log line)
#     H3  the ACCEPT cannot be read: held
#   Part A  the conductor lib, real functions, stubbed REST:
#     M1  mc_rebase writes the `skippush` mark when it drops its push
#     M2  a mark 10 min or 5 h old, Mergify holds: rc 1, no spawn, one
#         LAND_SKIP line in two ticks
#     M3  near misses go on: a mark 7 h old, a new head, Mergify released the
#         PR, the knob at 0, a mark that is not a number
#
# The ledger rows and the marks are written by their real writers
# (mc_merge_verdict_put, ila_put, mc_rebase). 0 network calls: git remote is
# local, gh and curl are stubs, a spawn is a trace line.
# hub-load: part B drives the conductor's NEEDS_REBASE arm whole; the hold is one call line in pr_worker.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-held-no-rebase.bh-11869-test.sh
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: $1"; }
for c in jq git flock; do command -v "$c" >/dev/null || { echo "$c missing — skipping"; exit 0; }; done
unset GH_TOKEN GITHUB_TOKEN MC_IRONLAW_DIRTY_HOLD MC_SKIPPUSH_RETRY_S
FRAG="$DIR/bin/merge-conductor.d/bh-11869-ironlaw-dirty-hold.sh"
[ -f "$FRAG" ] || bad "setup: bin/merge-conductor.d/bh-11869-ironlaw-dirty-hold.sh does not exist"

# The file-backed jobs ledger both parts share: the client's own function
# names, contract and rcs; $LEDGER/outage-<kind> makes every
# read of that kind an outage.
export LEDGER="$T/ledger"; mkdir -p "$LEDGER"
cat > "$T/ledger.sh" <<'EOF'
_lf() { printf '%s/%s__%s' "$LEDGER" "$1" "$(printf '%s' "$2" | tr '/#@: ' '_____')"; }
job_ledger_put() { jq -nc --arg s "$3" --arg d "${4:-}" '{status:$s,detail:$d}' > "$(_lf "$1" "$2")"; }
job_ledger_claim() { local f; f=$(_lf "$1" "$2"); [ -e "$f" ] && return 3; jq -nc --arg s "$3" --arg d "${6:-}" '{status:$s,detail:$d}' > "$f"; }
job_ledger_row() { if [ -e "$LEDGER/outage-$1" ]; then return 1; fi; cat "$(_lf "$1" "$2")" 2>/dev/null || return 2; }
job_ledger_get() { local r; r=$(job_ledger_row "$@") || return $?; jq -r .status <<<"$r"; }
EOF

part_b() {
  # shellcheck source=tests/lib/gh-list-bridge.sh
  . "$DIR/tests/lib/gh-list-bridge.sh" || { bad "B0 gh-list-bridge did not load"; return; }
  # shellcheck source=tests/lib/verdict-fixture.sh
  . "$DIR/tests/lib/verdict-fixture.sh" && vpf_export || { bad "B0 verdict-fixture did not load"; return; }
  local B="$T/b" SLUG=example-org/demo-os NUM=41 S HD MA MB OLD MCD ROWS MCLOG REC YML s
  local U="https://github.com/$SLUG/pull"
  export GIT_CONFIG_GLOBAL="$B/gitconfig" GIT_CONFIG_NOSYSTEM=1
  mkdir -p "$B"
  git config --global user.email t@example.com; git config --global user.name t
  git config --global init.defaultBranch main; git config --global commit.gpgsign false
  git config --global protocol.file.allow always
  git config --global "url.$B/origin.git.insteadOf" "https://x-access-token@github.com/$SLUG.git"
  git config --global "url.$B/origin.git.insteadOf" "https://github.com/$SLUG.git" --add
  S="$B/seed"; git init -q --bare "$B/origin.git"; git init -q "$S"
  printf 'one\n' > "$S/x.txt"; git -C "$S" add -A; git -C "$S" commit -qm A; MA=$(git -C "$S" rev-parse HEAD)
  printf 'one\npr\n' > "$S/x.txt"; git -C "$S" commit -qam pr; HD=$(git -C "$S" rev-parse HEAD)
  git -C "$S" reset -q --hard "$MA"; printf 'one\nmain\n' > "$S/x.txt"; git -C "$S" commit -qam B; MB=$(git -C "$S" rev-parse HEAD)
  OLD=$MA
  git -C "$S" push -q "$B/origin.git" "$MB:refs/heads/main" "$HD:refs/pull/41/head" || { bad "B0 seed push failed"; return; }

  export HARNESS="$B/h"
  mkdir -p "$B/h/bin/lib" "$B/h/logs" "$B/h/state" "$B/h/flags" "$B/h/locks" "$B/h/builds" "$B/h/env" "$B/h/tmp" "$B/fakebin" "$B/repos"
  cat > "$B/h/bin/lib/ticket-ownership.sh" <<'EOF'
to_lane_hold() { return 1; }
to_lane_lead_fence() { TO_LEAD_CLEARED=0; return 1; }
to_lead_merge_hold() { return 1; }
EOF
  : > "$B/h/bin/lib/pr-snapshot.sh"
  for s in bin/merge-conductor.sh bin/jobs-client.sh bin/fleet-conf.sh bin/lib/ironlaw-carry.sh; do
    scratch_install_closure "$s" "$B/h" >/dev/null || { bad "B0 closure install of $s failed"; return; }
  done
  [ -e "$B/h/bin/lib/gh-limit-logger.sh" ] && scratch_rm "$B/h/bin/lib/gh-limit-logger.sh"
  mkdir -p "$B/h/bin/merge-conductor.d"
  # Only the fragment under test rides along; the fixture fragment sorts last.
  [ -f "$FRAG" ] && cp "$FRAG" "$B/h/bin/merge-conductor.d/"
  {
    cat "$T/ledger.sh"
    printf 'mc_rebase_spawn() { printf "%%s\\n" "$*" >> "%s/spawns"; return 0; }\n' "$B"
    printf 'mc_rebase_job_ref() { printf fixture-job; }\n'
  } > "$B/h/bin/merge-conductor.d/zz-11869-fixture.sh"
  cp "$DIR/tests/lib/rest-emit.sh" "$B/fakebin/restpr" && chmod +x "$B/fakebin/restpr" || { bad "B0 restpr"; return; }
  for s in agent-call beat deploy-request pre-arm-guards codegraph-ensure lane-alert; do printf '#!/bin/bash\nexit 0\n' > "$B/h/bin/$s.sh"; chmod +x "$B/h/bin/$s.sh"; done
  printf 'demo %s - - 2 box-demo\n' "$SLUG" > "$B/h/fleet.conf"; export FLEET_CONF="$B/h/fleet.conf"
  : > "$B/h/env/global.env"
  REC="$B/h/builds/pool-demo-BH-20-202612240001"; mkdir -p "$REC"
  YML=$(printf 'queue_rules:\n  - name: default\n    merge_method: squash\n' | base64 | tr -d '\n')
  MCD="$B/h/state/merge-conductor"; ROWS="$MCD/pr-state.tsv"; MCLOG="$B/h/logs/merge-conductor.log"
  cat > "$B/fakebin/gh" <<EOF
#!/bin/bash
N=$NUM; HD=$HD; MN=$MB
case "\$*" in
  *"auth token"*) echo faketoken-fixture ;;
  *"api rate_limit"*) echo '{"resources":{"core":{"remaining":5000,"limit":5000,"reset":2000000000},"graphql":{"remaining":5000,"limit":5000,"reset":2000000000}}}' ;;
  *"api -i -X GET repos/$SLUG/commits/main"|*"api -i -X GET repos/$SLUG/commits/main "*) restpr --raw 200 "{\"sha\":\"\$MN\"}" ;;
  *"api -i -X GET repos/$SLUG/compare/"*) restpr --raw 200 '{"status":"diverged","ahead_by":1,"behind_by":1}' ;;
  *"api -i -X GET repos/$SLUG/rulesets"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/contents/.mergify.yml"*) restpr --raw 200 '{"content":"$YML"}' ;;
  *"actions/runs?head_sha="*) restpr --raw 200 '{"workflow_runs":[{"id":1,"name":"CI","status":"completed","conclusion":"success","run_started_at":"2026-12-24T01:00:00Z"}]}' ;;
  *"api -i -X GET repos/"*"/check-runs"*) restpr --raw 200 '{"total_count":1,"check_runs":[{"name":"Build + Unit tests","status":"completed","conclusion":"success","started_at":"2026-12-24T01:00:00Z"}]}' ;;
  *"api -i -X GET repos/"*"/issues/"*"/comments"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls -f state="*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/"*"/pulls/"*"/files"*) restpr --raw 200 '[]' ;;
  *"api -i -X GET repos/$SLUG/pulls/\$N"*) restpr OPEN "\$HD" ticket/bh-20 main "" CONFLICTING DIRTY operator "" "Closes #20" ;;
  *"api repos/$SLUG -q .id"*) echo 1 ;;
  *"pr list -R $SLUG --state open"*)
    printf '[{"number":%s,"url":"$U/%s","headRefOid":"%s","headRefName":"ticket/bh-20","baseRefName":"main","isDraft":false,"mergeStateStatus":"DIRTY","mergeable":"CONFLICTING","state":"OPEN","isInMergeQueue":false,"labels":[]}]\n' "\$N" "\$N" "\$HD" ;;
esac
exit 0
EOF
  chmod +x "$B/fakebin/gh"
  printf '#!/bin/bash\nprintf "{\\"error\\":\\"not found\\"}\\n404\\n"\n' > "$B/fakebin/curl"; chmod +x "$B/fakebin/curl"
  # The real writers, in the scratch harness, on the file ledger.
  wr() { ( . "$B/h/bin/lib/merge-conductor-lib.sh"; mc_init; . "$B/h/bin/lib/ironlaw-carry.sh"; . "$T/ledger.sh"; "$@" ) >/dev/null 2>&1; }
  breset() {
    local f
    for f in "$B/tick.err" "$B/spawns" "$MCD" "$B/h/tmp/conductor" "$MCLOG" "$LEDGER"; do [ -e "$f" ] && scratch_rm "$f"; done
    mkdir -p "$MCD" "$LEDGER"; : > "$ROWS"
    echo "PR_CREATED $U/$NUM" > "$REC/RESULT"; printf 'findings\nTIER: 2\nVERDICT: APPROVE\n' > "$REC/review.md"
    echo "$HD" > "$REC/reviewed-sha"; : > "$REC/pipeline.log"
    touch "$B/h/flags/merge-conductor-actions" "$B/h/flags/merge-conductor-merge"
  }
  btick() {
    ( cd "$B" && env PATH="$B/fakebin:$PATH" HARNESS="$B/h" HARNESS_SECRET=x-fixture JOBS_URL=http://worker.test GH_TOKEN=pat-fixture \
      MC_REPOS="$B/repos" MC_MERGE_BUDGET=5 MC_ENQUEUE_SETTLE=0 MC_MERGE_SETTLE=0 MC_MERGIFY_SETTLE=0 MC_MERGIFY_WAIT_S=0 MC_QUEUE_TTL=0 \
      MC_MAIN_RED_DETECT=0 MC_MERGE_TREE=0 PR_DEP_GATE_TICKET=0 "$@" bash "$B/h/bin/merge-conductor.sh" >/dev/null 2>"$B/tick.err" ) \
      || { echo "tick rc=$? stderr:"; tail -5 "$B/tick.err"; }
  }
  local K="$SLUG#$NUM" HIT="iron-law: 1 hit(s) on this head: src/a.ts (window.confirm()"
  bstate() { awk -F'\t' -v k="$K" '$1==k {print $2}' "$ROWS"; }
  bwhy() { grep -F "$K" "$ROWS" | tr '\t' '\n' | grep -m1 -E 'iron-law'; }
  bspawns() { if [ -f "$B/spawns" ]; then grep -c . "$B/spawns"; else echo 0; fi; }
  tailk() { grep -F "$K" "$MCLOG" 2>/dev/null | tail -4; }

  # H2a first: with no ledger row the DIRTY PR gets its rebase. If this fails
  # the fixture is wrong and H1 would pass for the wrong reason.
  breset; btick
  [ "$(bspawns)" = 1 ] && [ "$(bstate)" = REBASING ] && ok || bad "H2 no row: a DIRTY PR must get its rebase (spawns $(bspawns), state '$(bstate)'): $(tailk)"

  breset; wr mc_merge_verdict_put "$K" "$HD" hold "$HIT"
  btick
  [ "$(bspawns)" = 0 ] && ok || bad "H1: THE BUG: no rebase for a PR held for an iron-law hit on its head: $(tailk)"
  [ "$(bstate)" = BLOCKED_HUMAN ] && ok || bad "H1: the row is parked for the resolver, got '$(bstate)': $(tailk)"
  hrow=$(grep -F "$K" "$ROWS")
  [[ "$hrow" == *'iron-law (1 hit(s) on this head: src/a.ts'* ]] && ok || bad "H1: the row names the hit: $hrow"
  [ "$( . "$DIR/bin/lib/br/ladder.sh" >/dev/null 2>&1; br_reason_of "$(bwhy)")" = iron-law ] && ok || bad "H1: the resolver must read the reason as iron-law (got '$(bwhy)')"
  btick
  [ "$(bspawns)" = 0 ] && [ "$(bstate)" = BLOCKED_HUMAN ] && ok || bad "H1 tick 2: still held, no rebase ($(bspawns), $(bstate))"

  near() { # near <name> [ENV=V] — the fixture is set; the rebase must run
    local n="$1"; shift; btick "$@"
    [ "$(bspawns)" = 1 ] && [ "$(bstate)" = REBASING ] && ok || bad "H2 $n: the rebase must run (spawns $(bspawns), state '$(bstate)'): $(tailk)"
  }
  breset; wr mc_merge_verdict_put "$K" "$OLD" hold "$HIT"; near "hold on an older head"
  breset; wr mc_merge_verdict_put "$K" "$HD" hold "diff-unread: the diff read was UNVERIFIABLE (HTTP 406), iron-law scan NOT run"; near "diff-unread"
  breset; wr mc_merge_verdict_put "$K" "$HD" hold "iron-law: 2 file(s) not scanned (no text in the local diff)"; near "binary only"
  breset; wr mc_merge_verdict_put "$K" "$HD" clear "iron-law scan clean"; near "clear"
  breset; wr mc_merge_verdict_put "$K" "$HD" hold "$HIT"; wr ila_put "$U/$NUM" "$HD" fixture accepted
  [ "$(find "$LEDGER" -name 'ironlaw-head-accept__*' | grep -c .)" = 1 ] && ok || bad "H2 accept setup: ila_put must write the row"
  near "an ACCEPT for this head"
  breset; wr mc_merge_verdict_put "$K" "$HD" hold "$HIT"; near "knob 0" MC_IRONLAW_DIRTY_HOLD=0
  breset; wr mc_merge_verdict_put "$K" "$HD" hold "$HIT"; : > "$LEDGER/outage-mc-merge-verdict"; near "ledger outage"
  [ "$(grep -c "$K iron-law dirty hold: the ledger did not answer" "$MCLOG")" = 1 ] && ok || bad "H2 outage: one line says the ledger did not answer: $(tailk)"

  breset; wr mc_merge_verdict_put "$K" "$HD" hold "$HIT"; : > "$LEDGER/outage-ironlaw-head-accept"
  btick
  [ "$(bspawns)" = 0 ] && [ "$(bstate)" = BLOCKED_HUMAN ] && ok || bad "H3: an unreadable ACCEPT keeps the hold (spawns $(bspawns), '$(bstate)')"
}
# In a subshell: the gh bridge, the git config and HARNESS end with it.
( part_b; echo "$PASS $FAIL" > "$T/b.n" )
read -r PASS FAIL < "$T/b.n"

# ============================================================================
# PART A. the conductor lib
# ============================================================================
H1=$(printf '1%.0s' $(seq 40)); H2=$(printf '2%.0s' $(seq 40)); NEWH=$(printf '9%.0s' $(seq 40))
SLUG=example-org/dirty-os; FX="$T/fx"
export HARNESS="$T/h"
mkdir -p "$T/h/logs" "$T/h/state" "$T/h/env" "$T/h/tmp" "$T/fakebin" "$T/repos" "$FX/checks"
scratch_install_closure bin/lib/merge-conductor-lib.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lib/mc-dirty-rebase.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
[ -f "$DIR/bin/lib/mc/rebase.sh" ] || exit 1   # impact: the module under test
# shellcheck source=/dev/null
. "$T/h/bin/lib/merge-conductor-lib.sh"; mc_init
gh_rest() {
  case "$2" in
    */check-runs) local s="${2%/check-runs}"; s="${s##*/}"; GH_REST_STATUS=200
      if [ -f "$FX/checks/${s:0:8}.json" ]; then cat "$FX/checks/${s:0:8}.json"; else echo '{"check_runs":[]}'; fi ;;
    *) echo "$*" >> "$FX/unexpected"; return 75 ;;
  esac
}
setting_get() { return 2; }
mc_rebase_mig_lane() { return 1; }
mc_pool_rebase_enabled() { return 1; }
mc_transition() { :; }
mc_rebase_spawn() { printf '%s\n' "$*" >> "$FX/spawns"; return 0; }
mc_rebase_job_ref() { printf 'job'; }
mc_queue_provider() { printf 'mergify'; }
T0=1766577600; CLOCK=$T0
mc_now() { printf '%s\n' "$CLOCK"; }
LOG="$MC_LOG"
n() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
check() { # check <sha> <status|conclusion|title>...
  local sha="$1"; shift
  printf '%s\n' "$@" | jq -Rnc '[inputs | split("|") | {name:"Mergify Merge Queue", status:.[0],
    conclusion:(if .[1]=="" then null else .[1] end), output:{title:.[2]}}] | {check_runs:.}' > "$FX/checks/${sha:0:8}.json"
}
reset() { : > "$LOG"; : > "$MC_ATTEMPTS"; rm -f "$FX/spawns" "$FX/checks/${H1:0:8}.json" "$FX/checks/${H2:0:8}.json"; CLOCK=$T0; }
rowvars() { # rowvars <num> <head>
  P=dirty SLUG="$SLUG" NUM="$1" KEY="$SLUG#$1" HEAD="$2" BR="ticket/dr-$1" URL="https://github.com/$SLUG/pull/$1"
  MSTATE=DIRTY MGABLE=CONFLICTING RAWLBL="" ACTIONS=1 MERGES=1 PROVIDER=mergify REC=- REVIEWED="$2" VERDICT=APPROVE
}
WAIT='in_progress||Waiting for queue conditions to match'
mkdir -p "$T/fakegit"
cat > "$T/fakegit/git" <<EOF
#!/bin/bash
A="\$*"
case "\$A" in
  *" clone "*|clone*) for d; do :; done; mkdir -p "\$d/.git"; exit 0 ;;
  *rev-parse*) if [ -s "$T/merged" ]; then echo $NEWH; else echo $H1; fi; exit 0 ;;
  *" merge -q "*) echo merged > "$T/merged"; exit 0 ;;
esac
exit 0
EOF
chmod +x "$T/fakegit/git"
hubrebase() { # hubrebase <num> — the REAL mc_rebase of ticket/dr-<num> at H1; prints its rc
  ( mc_tmp_room() { return 0; }
    mc_git_auth() { MC_REMOTE="https://example.test/$1.git"; return 0; }
    mc_git_auth_clear() { :; }
    mc_hold_push_load() { return 0; }
    hold_push_verdict() { return 0; }
    hold_push() { echo push >> "$FX/pushes"; return 0; }
    mc_resolve_vmap_clean_merge() { return 0; }
    mc_regen_generated() { :; }
    mc_rebase_cleanup() { :; }
    mc_record_for() { return 1; }
    job_verdict_rebind() { return 0; }
    : > "$T/merged"
    PATH="$T/fakegit:$PATH" MC_REPOS="$T/repos" mc_rebase "$SLUG" dirty "ticket/dr-$1" "$H1" "https://github.com/$SLUG/pull/$1" >/dev/null; echo $? )
}
# The #11850 shape: the gate lets the rebase start (Mergify only waits), a batch
# embarks the PR while the rebase runs, and the push is dropped.
skipped() { # skipped <num> — leaves the mark the real writer writes, at T0
  reset; rowvars "$1" "$H1"; check "$H1" "$WAIT" 'in_progress||In merge queue'
  RC=$(hubrebase "$1"); check "$H1" "$WAIT"
}
gate() { mc_rebase_gate needs-rebase; }

skipped 50
[ "$RC" = 3 ] && [ "$(grep -c 'SKIP_PUSH mergify-queue' "$LOG")" = 1 ] && ok || bad "M1 setup: the push must be dropped (rc $RC): $(tail -2 "$LOG")"
grep -qxF "skippush $SLUG#50 $H1 $T0" "$MC_ATTEMPTS" && ok || bad "M1: mc_rebase must write the skippush mark ($(cat "$MC_ATTEMPTS"))"

for age in 600 18000; do
  skipped 51; CLOCK=$((T0 + age)); gate; RC=$?
  [ "$RC" = 1 ] && [ "${MC_RBG_WHY:-}" = mergify-queue ] && ok || bad "M2 ${age}s: a recent dropped push must hold the rebase (rc $RC, why '${MC_RBG_WHY:-}')"
  gate
  [ "$(grep -c "$SLUG#51 LAND_SKIP mergify-queue" "$LOG")" = 1 ] && ok || bad "M2 ${age}s: one LAND_SKIP line in two ticks: $(grep LAND_SKIP "$LOG")"
done
skipped 52; CLOCK=$((T0 + 600)); mc_attempt_put "ejectconflict $KEY $HEAD"; eject_rebase_arm
[ "$(n "$FX/spawns")" = 0 ] && ok || bad "M2: the eject arm must start no second rebase ($(cat "$FX/spawns" 2>/dev/null))"

goes() { gate; RC=$?; [ "$RC" = 0 ] && ok || bad "M3 $1: the rebase must run (rc $RC): $(tail -2 "$LOG")"; }
skipped 60; CLOCK=$((T0 + 25200)); goes "a mark 7 h old"
skipped 61; CLOCK=$((T0 + 600)); rowvars 61 "$H2"; check "$H2" "$WAIT"; goes "a new head"
skipped 62; CLOCK=$((T0 + 600)); check "$H1" 'completed|neutral|Merge queue is ready'; goes "Mergify released it"
skipped 63; CLOCK=$((T0 + 600)); MC_SKIPPUSH_RETRY_S=0; goes "knob 0"; unset MC_SKIPPUSH_RETRY_S
reset; rowvars 64 "$H1"; check "$H1" "$WAIT"; mc_attempt_put "skippush $KEY $HEAD soon"; goes "a mark that is not a time"
[ ! -e "$FX/unexpected" ] && [ ! -e "$FX/pushes" ] && ok || bad "V: an unplanned REST call or a push: $(cat "$FX/unexpected" "$FX/pushes" 2>/dev/null)"

echo "mc-held-no-rebase.bh-11869-test: $PASS pass, $FAIL fail"
[ "$FAIL" -eq 0 ]
