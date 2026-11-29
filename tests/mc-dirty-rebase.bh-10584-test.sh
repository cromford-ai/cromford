#!/bin/bash
# tests/mc-dirty-rebase.bh-10584-test.sh — BH-9438 item 6 (BH-10584): a DIRTY
# PR that Mergify only waits on gets the conductor rebase, and its push is not
# dropped.
#
# WHAT IT PINS (the project-6 #2300 shape: a `@mergifyio queue` request that
# waits for its queue conditions, no label, on a PR that conflicts with main;
# the gate logged `LAND_SKIP mergify-queue … no needs-rebase rebase` on every
# head, 271 times in the ticket's window):
#   D1-D3  DIRTY + one "Waiting for queue conditions to match" check, no label:
#          mc_rebase_gate answers rc 0, writes no LAND_SKIP, logs one
#          REBASE_DIRTY_UNHELD line per (PR, head) and the `dirtyunheld` mark.
#   D4-D10 every other shape keeps the hold: a `checking` or `queued` label, a
#          running batch beside the wait, an embarked batch, the knob at 0, a
#          BEHIND PR (the BH-8035 premise), a check read that fails.
#   E1     the production arm: eject_rebase_arm on the D1 shape reaches the
#          detached spawn (stubbed to a trace line).
#   P1-P4  the push-time reads: the pool row meta says `mergify:"dirty"`, the
#          REAL rebase_job_run pushes on `dirty` while Mergify still only waits
#          and skips when a running batch appeared, and the hub's
#          mc_dirty_push_ok needs both the mark and a fresh wait-only read.
#   H1     the REAL hub mc_rebase (fake git, the BH-8021 seams): mark + wait
#          only -> pushed, one PUSH_DIRTY_UNHELD line; no mark -> SKIP_PUSH.
#   V1     no GitHub call: every REST call went to the stub.
#
# HOW. The conductor lib is sourced in a scratch harness (scratch_install_closure).
# gh_rest answers check runs from fixture files; any other path is recorded as
# unexpected and fails. 0 network calls.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-dirty-rebase.bh-10584-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-dirty-rebase: $1"; }
command -v jq  >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git >/dev/null || { echo "git missing — skipping"; exit 0; }
unset GH_TOKEN GITHUB_TOKEN

H1=$(printf '1%.0s' $(seq 40)); H2=$(printf '2%.0s' $(seq 40))
SLUG=example-org/dirty-os
FX="$T/fx"

export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email t@example.com
git config --global user.name  t
git config --global init.defaultBranch main
git config --global commit.gpgsign false
git config --global protocol.file.allow always
git config --global advice.detachedHead false

export HARNESS="$T/h"
mkdir -p "$T/h/logs" "$T/h/state" "$T/h/env" "$T/h/tmp" "$T/fakebin" "$T/wt" "$T/tmp" "$FX/checks"
scratch_install_closure bin/lib/merge-conductor-lib.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lib/mc-dirty-rebase.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lib/rebase-job.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
rm -f "$T/h/bin/test-select.sh"
. "$DIR/tests/lib/hold-fixture.sh" || exit 1
hold_fixture_gh "$T/fakebin" || exit 1
export PATH="$T/fakebin:$PATH" REBASE_WT_DIR="$T/wt"

# shellcheck source=/dev/null
. "$T/h/bin/lib/merge-conductor-lib.sh"; mc_init
declare -F mc_rebase_gate >/dev/null || { echo "mc_rebase_gate did not load"; exit 1; }

# ---- the seams --------------------------------------------------------------
# gh_rest: check runs from FX/checks/<sha8>.json (absent = none; a file `fail`
# = rc 75). Any other path is a call the test did not plan: recorded, rc 75.
gh_rest() {
  local path="$2"
  case "$path" in
    */check-runs)
      echo "$path" >> "$FX/rest.log"
      local sha="${path%/check-runs}"; sha="${sha##*/}"
      [ -e "$FX/checks/fail" ] && { GH_REST_STATUS=502; return 75; }
      GH_REST_STATUS=200
      if [ -f "$FX/checks/${sha:0:8}.json" ]; then cat "$FX/checks/${sha:0:8}.json"; else echo '{"check_runs":[]}'; fi ;;
    *) echo "$*" >> "$FX/unexpected"; return 75 ;;
  esac
}
setting_get() { return 2; }
mc_rebase_mig_lane() { return 1; }
mc_pool_rebase_enabled() { return 1; }
mc_transition() { printf '%s\t%s\n' "$1" "$2" >> "$FX/transitions"; }
mc_rebase_spawn() { printf '%s\n' "$*" >> "$FX/spawns"; return 0; }
mc_rebase_job_ref() { printf 'job'; }
mc_queue_provider() { printf 'mergify'; }
queue_put() { printf '%s\t%s\n' "$2" "$6" >> "$FX/queue"; printf 'queued'; }

LOG="$MC_LOG"
n() { if [ -f "$1" ]; then grep -c . "$1"; else echo 0; fi; }
logn() { grep -c -- "$1" "$LOG" 2>/dev/null || true; }
# check <sha> <status|conclusion|title>... — the head's Mergify check runs.
check() {
  local sha="$1"; shift
  printf '%s\n' "$@" | jq -Rnc '[inputs | split("|") | {name: "Mergify Merge Queue", status: .[0],
    conclusion: (if .[1] == "" then null else .[1] end), output: {title: .[2]}}] | {check_runs: .}' \
    > "$FX/checks/${sha:0:8}.json"
}
reset() {
  : > "$LOG"; : > "$MC_ATTEMPTS"
  rm -f "$FX/spawns" "$FX/transitions" "$FX/rest.log" "$FX/queue" "$FX"/checks/*
  unset MC_DIRTY_REBASE
}
# rowvars <num> <head> <mstate> [labels] — pr_worker's row variables.
rowvars() {
  P=dirty SLUG="$SLUG" NUM="$1" KEY="$SLUG#$1" HEAD="$2" BR="ticket/dr-$1" URL="https://github.com/$SLUG/pull/$1"
  MSTATE="$3" MGABLE=UNKNOWN RAWLBL="${4:-}" ACTIONS=1 MERGES=1 PROVIDER=mergify REC=- REVIEWED="$2" VERDICT=APPROVE
}
WAIT='in_progress||Waiting for queue conditions to match'
UNHELD() { logn "$SLUG#$1 REBASE_DIRTY_UNHELD"; }

# ============================================================================
# D1-D3 DIRTY and Mergify only waits: the gate lets the rebase run
# ============================================================================
reset; check "$H1" "$WAIT"; rowvars 1 "$H1" DIRTY
mc_rebase_gate needs-rebase; RC=$?
[ "$RC" = 0 ] && ok || bad "D1: DIRTY + a queue-conditions wait must answer rc 0, got $RC: $(tail -2 "$LOG")"
[ "$(logn "LAND_SKIP")" = 0 ] && ok || bad "D1: no LAND_SKIP line may be written: $(grep LAND_SKIP "$LOG")"
[ "$(n "$FX/rest.log")" = 2 ] && ok || bad "V1: one gate call reads the check runs twice (hold, then wait-only), got $(n "$FX/rest.log")"
mc_rebase_gate needs-rebase; RC2=$?
[ "$RC2" = 0 ] && ok || bad "D2: the second call on the same head must answer rc 0, got $RC2"
[ "$(UNHELD 1)" = 1 ] && ok || bad "D2: exactly one REBASE_DIRTY_UNHELD line per (PR, head), got $(UNHELD 1)"
[ "$(logn "$SLUG#1 REBASE_DIRTY_UNHELD ${H1:0:8} — DIRTY, and Mergify only waits on its queue conditions (\"Waiting for queue conditions to match\"), not a running batch; the conductor needs-rebase rebase runs (BH-9438 item 6)")" = 1 ] && ok \
  || bad "D2: the line must name the head, the check title and the spawn: $(grep UNHELD "$LOG")"
grep -qxF "dirtyunheld $SLUG#1 $H1" "$MC_ATTEMPTS" && ok || bad "D2: the dirtyunheld mark must exist ($(cat "$MC_ATTEMPTS"))"
# D3 a new head: a new line.
check "$H2" "$WAIT"; rowvars 1 "$H2" DIRTY
mc_rebase_gate needs-rebase; RC=$?
[ "$RC" = 0 ] && [ "$(UNHELD 1)" = 2 ] && ok || bad "D3: a new head must log a second REBASE_DIRTY_UNHELD line (rc $RC, lines $(UNHELD 1))"
# CONFLICTING (mergeable) with a lower-case title is the same shape.
reset; check "$H1" 'queued||waiting for queue conditions to match'; rowvars 11 "$H1" UNKNOWN; MGABLE=CONFLICTING
mc_rebase_gate needs-rebase; RC=$?
[ "$RC" = 0 ] && [ "$(UNHELD 11)" = 1 ] && ok || bad "D1b: CONFLICTING + a lower-case wait must answer rc 0 with one line (rc $RC)"

# ============================================================================
# D4-D10 every other shape keeps the hold
# ============================================================================
held() { # held <case> <num> — the gate must answer rc 1, one LAND_SKIP, no mark
  local c="$1" num="$2" rc
  mc_rebase_gate needs-rebase; rc=$?
  [ "$rc" = 1 ] && ok || bad "$c: the gate must hold (rc 1), got $rc: $(tail -2 "$LOG")"
  [ "$(logn "$SLUG#$num LAND_SKIP mergify-queue:")" = 1 ] && ok || bad "$c: one LAND_SKIP line: $(grep LAND "$LOG")"
  [ "$(UNHELD "$num")" = 0 ] && ok || bad "$c: no REBASE_DIRTY_UNHELD line"
  grep -q "^dirtyunheld $SLUG#$num " "$MC_ATTEMPTS" && bad "$c: no dirtyunheld mark may be written" || ok
}
reset; check "$H1" "$WAIT"; rowvars 4 "$H1" DIRTY checking;          held D4 4
reset; check "$H1" "$WAIT"; rowvars 5 "$H1" DIRTY "ticket,queued";   held D5 5
reset; check "$H1" "$WAIT" 'in_progress||In merge queue'; rowvars 6 "$H1" DIRTY; held D6 6
reset; check "$H1" 'in_progress||The pull request is embarked for merge'; rowvars 7 "$H1" DIRTY; held D7 7
reset; check "$H1" "$WAIT"; rowvars 8 "$H1" DIRTY; MC_DIRTY_REBASE=0;  held D8 8
reset; check "$H1" "$WAIT"; rowvars 9 "$H1" BEHIND;                   held D9 9
# D10 the check runs cannot be read: no spawn, no mark.
reset; : > "$FX/checks/fail"; rowvars 10 "$H1" DIRTY
mc_rebase_gate needs-rebase; RC=$?
case "$RC" in 1|2) ok ;; *) bad "D10: a failed check read must not answer rc 0 (got $RC)" ;; esac
grep -q "^dirtyunheld" "$MC_ATTEMPTS" && bad "D10: a failed read must write no mark" || ok
# The wait-only reader on its own: rc 2 on a failed read, rc 1 on no live check.
mc_mergify_waiting_only "$SLUG" "$URL" "$H1" >/dev/null; RC=$?
[ "$RC" = 2 ] && ok || bad "D10: mc_mergify_waiting_only must answer rc 2 on a failed read (got $RC)"
reset; check "$H1" 'completed|neutral|Merge queue is ready'
mc_mergify_waiting_only "$SLUG" "https://github.com/$SLUG/pull/1" "$H1" >/dev/null; RC=$?
[ "$RC" = 1 ] && ok || bad "D10b: the idle check alone is not a wait (want rc 1, got $RC)"

# ============================================================================
# E1 the production arm: eject_rebase_arm on the D1 shape spawns
# ============================================================================
reset; check "$H1" "$WAIT"; rowvars 20 "$H1" DIRTY; mc_attempt_put "ejectconflict $KEY $HEAD"
eject_rebase_arm; RC=$?
[ "$RC" = 0 ] && ok || bad "E1: the eject arm must answer rc 0 (spawned), got $RC"
[ "$(n "$FX/spawns")" = 1 ] && ok || bad "E1: exactly one spawn for a DIRTY PR Mergify only waits on ($(cat "$FX/spawns" 2>/dev/null))"
[ "$(logn "EJECT_REBASE_SPAWNED $SLUG#20 $H1")" = 1 ] && ok || bad "E1: one EJECT_REBASE_SPAWNED line: $(tail -3 "$LOG")"
[ "$(logn "LAND_SKIP")" = 0 ] && ok || bad "E1: no LAND_SKIP line"
# Control: the same arm on a running batch spawns nothing.
reset; check "$H1" 'in_progress||In merge queue'; rowvars 21 "$H1" DIRTY; mc_attempt_put "ejectconflict $KEY $HEAD"
eject_rebase_arm
[ "$(n "$FX/spawns")" = 0 ] && ok || bad "E1b: a running batch must get no spawn"

# ============================================================================
# P1 the pool row meta
# ============================================================================
reset; mc_attempt_put "dirtyunheld $SLUG#30 $H1"
[ "$(mc_pool_rebase_meta_extra "$SLUG" dirty 30 "$H1" mergify | jq -r '.mergify')" = dirty ] && ok \
  || bad "P1: with the mark the meta must carry mergify:\"dirty\" ($(mc_pool_rebase_meta_extra "$SLUG" dirty 30 "$H1" mergify))"
[ "$(mc_pool_rebase_meta_extra "$SLUG" dirty 30 "$H1" mergify | jq -r '.mergify | type')" = string ] && ok || bad "P1: dirty is a string"
[ "$(mc_pool_rebase_meta_extra "$SLUG" dirty 31 "$H1" mergify | jq -r '.mergify')" = true ] && ok \
  || bad "P1: with no mark the meta must carry mergify:true"
[ "$(mc_pool_rebase_meta_extra "$SLUG" dirty 30 "$H1" none | jq -r '.mergify // "absent"')" = absent ] && ok \
  || bad "P1: a repo with no Mergify carries no flag, mark or not"

# ============================================================================
# P2-P3 the REAL pool job on scratch git repos
# ============================================================================
PSLUG=o/dproj
PURL="https://github.com/$PSLUG/pull/9"
mkorigin() { # mkorigin <name> — origin + one branch, main moved after it
  git init -q --bare "$T/$1.git"
  git clone -q "$T/$1.git" "$T/$1.seed" 2>/dev/null
  echo a > "$T/$1.seed/a.txt"
  git -C "$T/$1.seed" add -A && git -C "$T/$1.seed" commit -qm base1
  git -C "$T/$1.seed" push -q origin main
  git -C "$T/$1.seed" checkout -q -b ticket/bh-9
  echo d > "$T/$1.seed/d.txt"
  git -C "$T/$1.seed" add -A && git -C "$T/$1.seed" commit -qm branch >/dev/null
  git -C "$T/$1.seed" push -q origin ticket/bh-9
  HEAD_SHA=$(git -C "$T/$1.seed" rev-parse HEAD)
  git -C "$T/$1.seed" checkout -q main
  echo z > "$T/$1.seed/z.txt"
  git -C "$T/$1.seed" add -A && git -C "$T/$1.seed" commit -qm main2 >/dev/null
  git -C "$T/$1.seed" push -q origin main
  rm -rf "$T/machine"
  git clone -q "file://$T/$1.git" "$T/machine" 2>/dev/null
}
RUNJOB() { # RUNJOB <mergify flag> — rebase ticket/bh-9 at $HEAD_SHA
  rm -f "$T/RESULT"
  ( # shellcheck source=/dev/null
    . "$T/h/bin/lib/rebase-job.sh"
    REBASE_JOB_MERGIFY="$1" REBASE_JOB_URL="$PURL" TMPDIR="$T/tmp" \
      rebase_job_run "$T/machine" "$PSLUG" ticket/bh-9 "$HEAD_SHA" main "$T/RESULT" "$T/h" ) >/dev/null 2>&1
}
R1() { head -1 "$T/RESULT" 2>/dev/null; }
TIP() { git -C "$T/machine" ls-remote "$1" refs/heads/ticket/bh-9 2>/dev/null | cut -f1; }

reset; mkorigin p2; check "$HEAD_SHA" "$WAIT"
RUNJOB dirty
NEW=$(TIP "$T/p2.git")
case "$(R1)" in REBASED\ *) ok ;; *) bad "P2: mergify=dirty with a wait-only check must rebase (got '$(R1)')" ;; esac
{ [ -n "$NEW" ] && [ "$NEW" != "$HEAD_SHA" ] && [ "$(R1)" = "REBASED $NEW" ]; } && ok \
  || bad "P2: the branch must move to the merged head (origin $NEW, RESULT '$(R1)')"
# Control: the same wait read under mergify=true keeps today's skip.
reset; mkorigin p2b; check "$HEAD_SHA" "$WAIT"
RUNJOB true
case "$(R1)" in "REBASE_SKIPPED mergify-queue: "*) ok ;; *) bad "P2b: mergify=true keeps the BH-8035 skip (got '$(R1)')" ;; esac
[ "$(TIP "$T/p2b.git")" = "$HEAD_SHA" ] && ok || bad "P2b: nothing pushed under mergify=true"
# P3 a running batch appeared while the job ran.
reset; mkorigin p3; check "$HEAD_SHA" "$WAIT" 'in_progress||The pull request is embarked for merge'
RUNJOB dirty
case "$(R1)" in "REBASE_SKIPPED mergify-queue: "*) ok ;; *) bad "P3: an embarked batch at the push must skip (got '$(R1)')" ;; esac
[ "$(TIP "$T/p3.git")" = "$HEAD_SHA" ] && ok || bad "P3: nothing may be pushed into a running batch"

# ============================================================================
# P4 the hub push-time read
# ============================================================================
reset; check "$H1" "$WAIT"; mc_attempt_put "dirtyunheld $SLUG#40 $H1"
mc_dirty_push_ok "$SLUG" "https://github.com/$SLUG/pull/40" "$H1"; RC=$?
[ "$RC" = 0 ] && ok || bad "P4: mark + wait only must answer rc 0, got $RC"
mc_dirty_push_ok "$SLUG" "https://github.com/$SLUG/pull/41" "$H1"; RC=$?
[ "$RC" = 1 ] && ok || bad "P4: no mark must answer rc 1, got $RC"
check "$H1" "$WAIT" 'in_progress||In merge queue'
mc_dirty_push_ok "$SLUG" "https://github.com/$SLUG/pull/40" "$H1"; RC=$?
[ "$RC" = 1 ] && ok || bad "P4: a running batch at the push must answer rc 1, got $RC"
check "$H1" "$WAIT"
MC_DIRTY_REBASE=0 mc_dirty_push_ok "$SLUG" "https://github.com/$SLUG/pull/40" "$H1"; RC=$?
[ "$RC" = 1 ] && ok || bad "P4: the knob at 0 must answer rc 1, got $RC"

# ============================================================================
# H1 the REAL hub mc_rebase: its push-time read lets the push go (BH-8021 seams)
# ============================================================================
H3=$(printf '3%.0s' $(seq 40)); NEWH=$(printf '9%.0s' $(seq 40))
mkdir -p "$T/fakegit" "$T/repos"
# The fake git: clone makes the dir, rev-parse answers the PR head first and
# the merged head after the merge (the marker file says which). The push is
# the stubbed hold_push below.
cat > "$T/fakegit/git" <<EOF
#!/bin/bash
A="\$*"
case "\$A" in
  *" clone "*|clone*) for d; do :; done; mkdir -p "\$d/.git"; exit 0 ;;
  *rev-parse*) if [ -s "$T/merged" ]; then printf '%s\n' "$NEWH"; else printf '%s\n' "$H3"; fi; exit 0 ;;
  *" merge -q "*) echo merged > "$T/merged"; exit 0 ;;
esac
exit 0
EOF
chmod +x "$T/fakegit/git"
hubrebase() { # hubrebase <num> — mc_rebase of ticket/dr-<num> at H3; prints "rc|out"
  ( mc_tmp_room() { return 0; }
    mc_git_auth() { MC_REMOTE="https://example.test/$1.git"; return 0; }
    mc_git_auth_clear() { :; }
    mc_hold_push_load() { return 0; }
    hold_push_verdict() { return 0; }
    hold_push() { printf '%s\n' "$*" >> "$FX/pushes"; return 0; }
    mc_resolve_vmap_clean_merge() { return 0; }
    mc_regen_generated() { :; }
    mc_rebase_cleanup() { :; }
    mc_record_for() { return 1; }
    job_verdict_rebind() { return 0; }
    : > "$T/merged"
    out=$(PATH="$T/fakegit:$PATH" MC_REPOS="$T/repos" mc_rebase "$SLUG" dirty "ticket/dr-$1" "$H3" "https://github.com/$SLUG/pull/$1"); rc=$?
    printf '%s|%s' "$rc" "$out" )
}
reset; : > "$FX/pushes"; check "$H3" "$WAIT"; mc_attempt_put "dirtyunheld $SLUG#50 $H3"
R=$(hubrebase 50)
[ "$R" = "0|$NEWH" ] && ok || bad "H1: with the mark and a wait-only check the hub rebase must push (got '$R': $(tail -3 "$LOG"))"
[ "$(n "$FX/pushes")" = 1 ] && ok || bad "H1: exactly one push (got $(n "$FX/pushes"))"
[ "$(logn "pull/50 rebase: PUSH_DIRTY_UNHELD")" = 1 ] && ok || bad "H1: one PUSH_DIRTY_UNHELD line: $(tail -3 "$LOG")"
# H1b no mark: today's SKIP_PUSH, nothing pushed.
reset; : > "$FX/pushes"; check "$H3" "$WAIT"
R=$(hubrebase 51)
[ "${R%%|*}" = 3 ] && [ "$(n "$FX/pushes")" = 0 ] && ok || bad "H1b: no mark must drop the result (rc 3, no push), got '$R', pushes $(n "$FX/pushes")"
[ "$(logn "pull/51 rebase: SKIP_PUSH mergify-queue:")" = 1 ] && ok || bad "H1b: one SKIP_PUSH line: $(tail -3 "$LOG")"

# ============================================================================
# V1 no GitHub call left the stub
# ============================================================================
[ ! -e "$FX/unexpected" ] && ok || bad "V1: a REST call the stub did not plan: $(cat "$FX/unexpected")"
[ -z "${GH_TOKEN:-}" ] && ok || bad "V1: GH_TOKEN must be unset"

echo "mc-dirty-rebase.bh-10584: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
