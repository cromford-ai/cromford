#!/bin/bash
# tests/mc-noreq-wait.bh-11635-test.sh — BH-11635: a "Waiting for queue
# conditions to match" check with NO queue request for this head is not a
# Mergify hold, and the restamp holds end and say why.
#
# THE DEFECT (hub log, 2026-12-10). On a repo that queues by label, Mergify
# posts the neutral queue-conditions check on every PR it evaluated. The gate
# read it as a hold, so a READY PR with a stale schema stamp never got its
# restamp rebase: `LAND_SKIP mergify-queue ... no restamp rebase` for 139 ticks
# (#10524), 137 ticks (#11391). The label could not go on before the restamp.
#
# WHAT IT PINS:
#   R1-R8  mc_mergify_req_holds and mc_rebase_gate: a wait-only check list with
#          no request label, no `asked` tick mark and no autoenqueue ledger row
#          is not a hold (one REBASE_NOREQ_UNHELD line per (PR, head), the
#          `norequnheld` mark). A label, a ledger row (project-6 #2300), an
#          unreadable ledger, a running batch, the tick's `asked` mark and the
#          knob at 0 keep the hold. Knob 0: today's LAND_SKIP line byte for byte.
#   S1-S2  the production arm mc_pq_restamp_rebase spawns in the same tick
#          (PQ_RESTAMP_REBASE_SPAWNED), and the REAL hub mc_rebase pushes
#          (PUSH_NOREQ_UNHELD, no SKIP_PUSH). A label or ledger row that
#          appeared at the push, or no mark: SKIP_PUSH.
#   P1-P3  the pool meta says mergify:"noreq"; the REAL rebase_job_run pushes on
#          `noreq` while Mergify only waits, and skips on a running batch.
#   G1-G5  mc_pq_restamp_stuck: one RESTAMP_STUCK alert after 6 h of
#          prequeue-restamp on one head, alert only.
#   F1-F4  the `restamp failed earlier` hold names the failure reason, ends
#          after MC_RESTAMP_FAIL_RETRY_TICKS ticks, ends on a new main stamp,
#          and stays for ever with the knob at 0.
#   V1     no GitHub call left the stub; no ledger call left the stub.
#
# HOW. The conductor lib in a scratch harness (scratch_install_closure). gh_rest
# answers check runs from fixture files; job_ledger_get and mc_pr_view are local
# stubs; mc_alert writes to a fixture file. The F part uses real git (a local
# origin) and the real hold-push lib, as tests/prequeue-restamp.bh-6842-test.sh.
# 0 network calls.
#
# Run: HARNESS_TEST_SANDBOX=1 bash tests/mc-noreq-wait.bh-11635-test.sh   (exit 0 = pass)
set -uo pipefail
. "$(dirname "$0")/lib/scratch.sh" || exit 1
DIR=$(cd "$(dirname "$0")/.." && pwd)
PASS=0; FAIL=0
ok()  { PASS=$((PASS+1)); }
bad() { FAIL=$((FAIL+1)); echo "FAIL: mc-noreq-wait: $1"; }
command -v jq    >/dev/null || { echo "jq missing — skipping"; exit 0; }
command -v git   >/dev/null || { echo "git missing — skipping"; exit 0; }
command -v flock >/dev/null || { echo "flock missing — skipping"; exit 0; }
command -v python3 >/dev/null || { echo "python3 missing — skipping"; exit 0; }
unset GH_TOKEN GITHUB_TOKEN
FRAG="$DIR/bin/merge-conductor.d/bh-9243-restamp-rebase.sh"
STUCK="$DIR/bin/merge-conductor.d/bh-11635-restamp-stuck.sh"
[ -f "$DIR/bin/lib/mc-dirty-rebase.sh" ] && [ -f "$DIR/bin/lib/mc-prequeue.d/restamp.sh" ] || exit 1   # impact: bin/lib/mc-dirty-rebase.sh bin/lib/mc/rebase.sh bin/lib/rebase-job.sh bin/lib/mc-prequeue.d/restamp.sh bin/merge-conductor.d/bh-9243-restamp-rebase.sh bin/merge-conductor.d/bh-11635-restamp-stuck.sh

H1=$(printf '1%.0s' $(seq 40)); H2=$(printf '2%.0s' $(seq 40)); H3=$(printf '3%.0s' $(seq 40))
SLUG=example-org/noreq-os
FX="$T/fx"

export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.email t@example.com
git config --global user.name  t
git config --global init.defaultBranch main
git config --global commit.gpgsign false
git config --global protocol.file.allow always
git config --global advice.detachedHead false

export HARNESS="$T/h"
mkdir -p "$T/h/logs" "$T/h/state" "$T/h/env" "$T/h/tmp" "$T/fakebin" "$T/wt" "$T/tmp" "$T/tick" \
         "$FX/checks" "$FX/ledger" "$FX/labels"
scratch_install_closure bin/lib/merge-conductor-lib.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lib/mc-dirty-rebase.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lib/rebase-job.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
scratch_install_closure bin/lib/autoenqueue.sh "$T/h" >/dev/null || { echo "closure install failed"; exit 1; }
rm -f "$T/h/bin/test-select.sh"
. "$DIR/tests/lib/hold-fixture.sh" || exit 1
hold_fixture_gh "$T/fakebin" || exit 1
export PATH="$T/fakebin:$PATH" REBASE_WT_DIR="$T/wt"

# shellcheck source=/dev/null
. "$T/h/bin/lib/merge-conductor-lib.sh"; mc_init
declare -F mc_rebase_gate >/dev/null || { echo "mc_rebase_gate did not load"; exit 1; }
# The autoenqueue lib (the `asked` tick mark and the file ledger, real writers).
# shellcheck source=/dev/null
. "$T/h/bin/lib/autoenqueue.sh" || { echo "autoenqueue.sh did not load"; exit 1; }
# shellcheck source=/dev/null
. "$T/h/bin/lib/mc-dirty-rebase.sh" || { echo "mc-dirty-rebase.sh did not load"; exit 1; }
# shellcheck source=bin/merge-conductor.d/bh-9243-restamp-rebase.sh
[ -f "$FRAG" ] && . "$FRAG"
# shellcheck source=bin/merge-conductor.d/bh-11635-restamp-stuck.sh
[ -f "$STUCK" ] && . "$STUCK"
export MC_TICK_DIR="$T/tick"

# ---- the seams --------------------------------------------------------------
# gh_rest: check runs from FX/checks/<sha8>.json (absent = none). Any other
# path is a call the test did not plan: recorded, rc 75.
gh_rest() {
  local path="$2"
  case "$path" in
    */check-runs)
      local sha="${path%/check-runs}"; sha="${sha##*/}"
      GH_REST_STATUS=200
      if [ -f "$FX/checks/${sha:0:8}.json" ]; then cat "$FX/checks/${sha:0:8}.json"; else echo '{"check_runs":[]}'; fi ;;
    *) echo "$*" >> "$FX/unexpected"; return 75 ;;
  esac
}
# job_ledger_get <kind> <key>: FX/ledger/<sha8> holds "<rc> <status>"; absent = a
# real miss (rc 2). Any kind but autoenqueue is unexpected.
job_ledger_get() {
  [ "$1" = autoenqueue ] || { echo "ledger $*" >> "$FX/unexpected"; return 1; }
  echo "$2" >> "$FX/ledger.log"
  local sha="${2##*@}" f rc st
  f="$FX/ledger/${sha:0:8}"
  [ -f "$f" ] || return 2
  read -r rc st < "$f"
  [ -n "${st:-}" ] && printf '%s' "$st"
  return "$rc"
}
# mc_pr_view <url> .LABELS: FX/labels/<num> (absent = no label).
mc_pr_view() {
  [ "$2" = .LABELS ] || { echo "pr_view $*" >> "$FX/unexpected"; return 75; }
  local num="${1##*/}"
  [ -f "$FX/labels/$num" ] && cat "$FX/labels/$num"
  return 0
}
setting_get() { return 2; }
mc_rebase_mig_lane() { return 1; }
mc_pool_rebase_enabled() { return 1; }
mc_transition() { printf '%s\t%s\n' "$1" "$2" >> "$FX/transitions"; }
mc_rebase_spawn() { printf '%s\n' "$*" >> "$FX/spawns"; return 0; }
mc_rebase_job_ref() { printf 'job'; }
mc_queue_provider() { printf 'mergify'; }
mc_alert() { printf 'key=%s st=%s line=%s\n' "$1" "$2" "$3" >> "$FX/alerts"; }
NOW=2000000000
mc_now() { printf '%s\n' "$NOW"; }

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
ledger() { printf '%s %s\n' "$2" "${3:-}" > "$FX/ledger/${1:0:8}"; }   # ledger <sha> <rc> [status]
reset() {
  : > "$LOG"; : > "$MC_ATTEMPTS"
  rm -f "$FX/spawns" "$FX/transitions" "$FX/alerts" "$FX/ledger.log" "$FX"/checks/* "$FX"/ledger/* "$FX"/labels/* \
        "$(_ae_file)" "$T"/tick/*
  scratch_rm "$MC_STATE_DIR/ready-why" 2>/dev/null
  unset MC_NOREQ_WAIT MC_DIRTY_REBASE MC_PQ_RESTAMP_STUCK_S MC_TICK_ID
  NOW=2000000000
}
# rowvars <num> <head> <mstate> [labels] — pr_worker's row variables.
rowvars() {
  P=noreq SLUG="$SLUG" NUM="$1" KEY="$SLUG#$1" HEAD="$2" BR="ticket/nr-$1" URL="https://github.com/$SLUG/pull/$1"
  MSTATE="$3" MGABLE=MERGEABLE RAWLBL="${4:-}" ACTIONS=1 MERGES=1 PROVIDER=mergify REC=- REVIEWED="$2" VERDICT=APPROVE
  PQ_RESTAMP_LAND=1
}
WAIT='in_progress||Waiting for queue conditions to match'
UNHELD() { logn "$SLUG#$1 REBASE_NOREQ_UNHELD"; }
# rh <num> — mc_mergify_req_holds on the row variables; prints its rc.
rh() {
  local rc
  if ! declare -F mc_mergify_req_holds >/dev/null; then echo absent; return; fi
  mc_mergify_req_holds "$SLUG" "$URL" "$HEAD" "$RAWLBL" "$P" "$KEY" >/dev/null; rc=$?
  echo "$rc"
}

# ============================================================================
# R1 the cromford #10524 shape: wait only, no label, ledger miss
# ============================================================================
reset; check "$H1" "$WAIT"; rowvars 1 "$H1" CLEAN
[ "$(rh)" = 1 ] && ok || bad "R1: mc_mergify_req_holds on a wait-only check, no label, ledger miss must answer rc 1 (not held), got $(rh)"
mc_rebase_gate restamp; RC=$?
[ "$RC" = 0 ] && ok || bad "R1: mc_rebase_gate restamp must answer rc 0, got $RC: $(tail -2 "$LOG")"
mc_rebase_gate restamp; RC2=$?
[ "$RC2" = 0 ] && ok || bad "R1: the second gate call on the same head must answer rc 0, got $RC2"
[ "$(UNHELD 1)" = 1 ] && ok || bad "R1: exactly one REBASE_NOREQ_UNHELD line per (PR, head), got $(UNHELD 1)"
[ "$(logn "$SLUG#1 REBASE_NOREQ_UNHELD ${H1:0:8} — Mergify only waits on its queue conditions (\"Waiting for queue conditions to match\") and no queue request exists for this head (no merge-queue/queued/checking label, no autoenqueue ledger row); the conductor restamp rebase runs (BH-11635)")" = 1 ] && ok \
  || bad "R1: the line must name the head, the title and the spawn: $(grep NOREQ "$LOG")"
grep -qxF "norequnheld $SLUG#1 $H1" "$MC_ATTEMPTS" && ok || bad "R1: the norequnheld mark must exist ($(cat "$MC_ATTEMPTS"))"
[ "$(logn "LAND_SKIP")" = 0 ] && ok || bad "R1: no LAND_SKIP line may be written: $(grep LAND_SKIP "$LOG")"
# A new head: a new line.
check "$H2" "$WAIT"; rowvars 1 "$H2" CLEAN
mc_rebase_gate restamp; RC=$?
[ "$RC" = 0 ] && [ "$(UNHELD 1)" = 2 ] && ok || bad "R1: a new head must log a second line (rc $RC, lines $(UNHELD 1))"
# R1b lower-case title, `queued` status, labels that are not requests.
reset; check "$H1" 'queued||waiting for queue conditions to match'; rowvars 2 "$H1" CLEAN "ticket,hotfix"
[ "$(rh)" = 1 ] && ok || bad "R1b: other labels are not a request (want rc 1, got $(rh))"
# R1c a failed send is not a request.
reset; check "$H1" "$WAIT"; rowvars 3 "$H1" CLEAN; ledger "$H1" 0 failed-2
[ "$(rh)" = 1 ] && ok || bad "R1c: a failed-2 ledger row posted nothing (want rc 1, got $(rh))"
grep -qxF "https://github.com/$SLUG/pull/3@$H1" "$FX/ledger.log" 2>/dev/null && ok || bad "R1c: the ledger key must be <url>@<head> ($(cat "$FX/ledger.log" 2>/dev/null))"

# ============================================================================
# R2-R6 every request or batch shape keeps the hold
# ============================================================================
held() { # held <case> <num> — req_holds rc 0; the gate holds, one LAND_SKIP, no mark
  local c="$1" num="$2" rc
  [ "$(rh)" = 0 ] && ok || bad "$c: mc_mergify_req_holds must hold (rc 0), got $(rh)"
  mc_rebase_gate restamp; rc=$?
  [ "$rc" = 1 ] && ok || bad "$c: the gate must hold (rc 1), got $rc: $(tail -2 "$LOG")"
  [ "$(logn "$SLUG#$num LAND_SKIP mergify-queue:")" = 1 ] && ok || bad "$c: one LAND_SKIP line: $(grep LAND "$LOG")"
  [ "$(UNHELD "$num")" = 0 ] && ok || bad "$c: no REBASE_NOREQ_UNHELD line"
  grep -q "^norequnheld $SLUG#$num " "$MC_ATTEMPTS" && bad "$c: no norequnheld mark may be written" || ok
}
reset; check "$H1" "$WAIT"; rowvars 10 "$H1" CLEAN merge-queue;        held R2 10
reset; check "$H1" "$WAIT"; rowvars 11 "$H1" CLEAN "ticket,merge-queue"; held R2c 11
reset; check "$H1" "$WAIT"; rowvars 12 "$H1" CLEAN checking;           held R2b 12
reset; check "$H1" "$WAIT"; rowvars 13 "$H1" CLEAN queued;             held R2b2 13
# R3 project-6 #2300: a comment request, the ledger row is there.
reset; check "$H1" "$WAIT"; rowvars 14 "$H1" BEHIND; ledger "$H1" 0 enqueued; held R3 14
reset; check "$H1" "$WAIT"; rowvars 15 "$H1" CLEAN;  ledger "$H1" 0 posting;  held R3b 15
reset; check "$H1" "$WAIT"; rowvars 16 "$H1" CLEAN;  ledger "$H1" 0 asked;    held R3c 16
# R4 the ledger cannot be read: fail closed.
reset; check "$H1" "$WAIT"; rowvars 17 "$H1" CLEAN;  ledger "$H1" 1;          held R4 17
# R4b the ledger cannot be read, the file ledger has a `posting` line (real writer format).
reset; check "$H1" "$WAIT"; rowvars 18 "$H1" CLEAN;  ledger "$H1" 1
mkdir -p "$(dirname "$(_ae_file)")"; printf '%s %s posting 2026-12-10T00:00:00Z\n' "$URL" "$H1" >> "$(_ae_file)"
held R4b 18
# R4c a ledger miss, but the file ledger has a line: a request.
reset; check "$H1" "$WAIT"; rowvars 19 "$H1" CLEAN
mkdir -p "$(dirname "$(_ae_file)")"; printf '%s %s enqueued 2026-12-10T00:00:00Z\n' "$URL" "$H1" >> "$(_ae_file)"
held R4c 19
# R5 a running batch beside the wait, in every request shape.
reset; check "$H1" "$WAIT" 'in_progress||In merge queue'; rowvars 20 "$H1" CLEAN;               held R5 20
reset; check "$H1" "$WAIT" 'in_progress||In merge queue'; rowvars 21 "$H1" CLEAN merge-queue;   held R5-label 21
reset; check "$H1" "$WAIT" 'in_progress||In merge queue'; rowvars 22 "$H1" CLEAN; ledger "$H1" 0 enqueued; held R5-ledger 22
reset; check "$H1" 'in_progress||In merge queue'; rowvars 23 "$H1" CLEAN;                       held R5-only 23
reset; check "$H1" 'in_progress||The pull request is embarked for merge'; rowvars 24 "$H1" CLEAN; held R5b 24
# R5c the idle check alone was never a hold: no change.
reset; check "$H1" 'completed|neutral|Merge queue is ready'; rowvars 25 "$H1" CLEAN
[ "$(rh)" = 1 ] && ok || bad "R5c: the idle check alone is not a hold (want rc 1, got $(rh))"
# R6 this tick's `asked` mark (the real ae_mark writer).
reset; check "$H1" "$WAIT"; rowvars 26 "$H1" CLEAN; export MC_TICK_ID=tick-r6
ae_mark "$P" asked "$KEY" "$HEAD"
held R6 26
unset MC_TICK_ID
# R8 a near-miss label is not the queue label.
reset; check "$H1" "$WAIT"; rowvars 27 "$H1" CLEAN merge-queue-old
[ "$(rh)" = 1 ] && ok || bad "R8: label merge-queue-old is not a request (want rc 1, got $(rh))"

# ============================================================================
# R7 the knob at 0: today's LAND_SKIP line, byte for byte
# ============================================================================
reset; check "$H1" "$WAIT"; rowvars 30 "$H1" CLEAN; export MC_NOREQ_WAIT=0
[ "$(rh)" = 0 ] && ok || bad "R7: the knob at 0 must hold (rc 0), got $(rh)"
mc_rebase_gate restamp; RC=$?
[ "$RC" = 1 ] && ok || bad "R7: the knob at 0 must hold at the gate (rc 1), got $RC"
WANT="$SLUG#30 LAND_SKIP mergify-queue: Mergify queue check \"Waiting for queue conditions to match\" on ${H1:0:8} — Mergify owns this PR, no restamp rebase (BH-8021, BH-8035)"
grep -qxF -- "$WANT" <<<"$(sed 's/^[0-9-]* [0-9:]*Z //' "$LOG")" && ok || bad "R7: the LAND_SKIP line must be today's line byte for byte: $(cat "$LOG")"
[ "$(UNHELD 30)" = 0 ] && ok || bad "R7: no REBASE_NOREQ_UNHELD line with the knob at 0"
unset MC_NOREQ_WAIT

# ============================================================================
# S1 the READY row: the restamp rebase spawns in the same tick, and the push goes
# ============================================================================
NEWH=$(printf '9%.0s' $(seq 40))
mkdir -p "$T/fakegit" "$T/repos"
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
hubrebase() { # hubrebase <num> — the REAL mc_rebase of ticket/nr-<num> at H3; prints "rc|out"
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
    out=$(PATH="$T/fakegit:$PATH" MC_REPOS="$T/repos" mc_rebase "$SLUG" noreq "ticket/nr-$1" "$H3" "https://github.com/$SLUG/pull/$1"); rc=$?
    printf '%s|%s' "$rc" "$out" )
}
reset; : > "$FX/pushes"; check "$H3" "$WAIT"; rowvars 40 "$H3" CLEAN
if declare -F mc_pq_restamp_rebase >/dev/null; then mc_pq_restamp_rebase; RC=$?; else RC=absent; fi
[ "$RC" = 0 ] && ok || bad "S1: mc_pq_restamp_rebase must act (rc 0), got $RC"
[ "$(n "$FX/spawns")" = 1 ] && ok || bad "S1: exactly one restamp rebase spawn in the same tick, got $(n "$FX/spawns"): $(tail -3 "$LOG")"
[ "$(logn "PQ_RESTAMP_REBASE_SPAWNED $SLUG#40 $H3")" = 1 ] && ok || bad "S1: one PQ_RESTAMP_REBASE_SPAWNED line: $(tail -3 "$LOG")"
grep -q "REBASING" "$FX/transitions" 2>/dev/null && ok || bad "S1: the row goes REBASING ($(cat "$FX/transitions" 2>/dev/null))"
[ "$(logn "LAND_SKIP")" = 0 ] && ok || bad "S1: no LAND_SKIP line: $(grep LAND_SKIP "$LOG")"
R=$(hubrebase 40)
[ "$R" = "0|$NEWH" ] && ok || bad "S1: the hub rebase of that head must push (got '$R': $(tail -3 "$LOG"))"
[ "$(n "$FX/pushes")" = 1 ] && ok || bad "S1: exactly one push (got $(n "$FX/pushes"))"
[ "$(logn "pull/40 rebase: PUSH_NOREQ_UNHELD")" = 1 ] && ok || bad "S1: one PUSH_NOREQ_UNHELD line: $(tail -3 "$LOG")"
[ "$(logn "SKIP_PUSH")" = 0 ] && ok || bad "S1: no SKIP_PUSH line: $(grep SKIP_PUSH "$LOG")"
# S2 a label appeared before the push: SKIP_PUSH, nothing pushed.
reset; : > "$FX/pushes"; check "$H3" "$WAIT"; mc_attempt_put "norequnheld $SLUG#41 $H3"; echo merge-queue > "$FX/labels/41"
R=$(hubrebase 41)
[ "${R%%|*}" = 3 ] && [ "$(n "$FX/pushes")" = 0 ] && ok || bad "S2: a label at the push must drop the result (rc 3, no push), got '$R'"
[ "$(logn "pull/41 rebase: SKIP_PUSH mergify-queue:")" = 1 ] && ok || bad "S2: one SKIP_PUSH line: $(tail -3 "$LOG")"
# S2b a ledger row appeared before the push.
reset; : > "$FX/pushes"; check "$H3" "$WAIT"; mc_attempt_put "norequnheld $SLUG#42 $H3"; ledger "$H3" 0 posting
R=$(hubrebase 42)
[ "${R%%|*}" = 3 ] && [ "$(n "$FX/pushes")" = 0 ] && ok || bad "S2b: a ledger row at the push must drop the result, got '$R'"
# S2c no mark: today's SKIP_PUSH.
reset; : > "$FX/pushes"; check "$H3" "$WAIT"
R=$(hubrebase 43)
[ "${R%%|*}" = 3 ] && [ "$(n "$FX/pushes")" = 0 ] && ok || bad "S2c: no mark must drop the result, got '$R'"
# S2d mark, but a running batch at the push.
reset; : > "$FX/pushes"; check "$H3" "$WAIT" 'in_progress||In merge queue'; mc_attempt_put "norequnheld $SLUG#44 $H3"
R=$(hubrebase 44)
[ "${R%%|*}" = 3 ] && [ "$(n "$FX/pushes")" = 0 ] && ok || bad "S2d: a running batch at the push must drop the result, got '$R'"

# ============================================================================
# P1 the pool row meta
# ============================================================================
reset; mc_attempt_put "norequnheld $SLUG#50 $H1"; mc_attempt_put "dirtyunheld $SLUG#51 $H1"
[ "$(mc_pool_rebase_meta_extra "$SLUG" noreq 50 "$H1" mergify | jq -r '.mergify')" = noreq ] && ok \
  || bad "P1: with the norequnheld mark the meta must carry mergify:\"noreq\" ($(mc_pool_rebase_meta_extra "$SLUG" noreq 50 "$H1" mergify))"
[ "$(mc_pool_rebase_meta_extra "$SLUG" noreq 51 "$H1" mergify | jq -r '.mergify')" = dirty ] && ok || bad "P1: the dirty mark still gives \"dirty\""
[ "$(mc_pool_rebase_meta_extra "$SLUG" noreq 52 "$H1" mergify | jq -r '.mergify')" = true ] && ok || bad "P1: no mark gives true"

# ============================================================================
# P2-P3 the REAL pool job on scratch git repos
# ============================================================================
PSLUG=o/nproj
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
RUNJOB noreq
NEW=$(TIP "$T/p2.git")
case "$(R1)" in REBASED\ *) ok ;; *) bad "P2: mergify=noreq with a wait-only check must rebase (got '$(R1)')" ;; esac
{ [ -n "$NEW" ] && [ "$NEW" != "$HEAD_SHA" ] && [ "$(R1)" = "REBASED $NEW" ]; } && ok \
  || bad "P2: the branch must move to the merged head (origin $NEW, RESULT '$(R1)')"
reset; mkorigin p3; check "$HEAD_SHA" "$WAIT" 'in_progress||In merge queue'
RUNJOB noreq
case "$(R1)" in "REBASE_SKIPPED mergify-queue: "*) ok ;; *) bad "P3: a running batch at the push must skip (got '$(R1)')" ;; esac
[ "$(TIP "$T/p3.git")" = "$HEAD_SHA" ] && ok || bad "P3: nothing may be pushed into a running batch"

# ============================================================================
# G1-G5 the 6-hour RESTAMP_STUCK alert (alert only)
# ============================================================================
stuck() { if declare -F mc_pq_restamp_stuck >/dev/null; then mc_pq_restamp_stuck "$@"; else echo absent >> "$FX/stuck-absent"; fi; }
reset; rm -f "$FX/stuck-absent"; rowvars 60 "$H1" CLEAN
stuck "$KEY" "$HEAD"
[ ! -e "$FX/stuck-absent" ] && ok || bad "G1: mc_pq_restamp_stuck does not exist"
grep -qxF "pqrestampsince $KEY $H1 $NOW" "$MC_ATTEMPTS" && ok || bad "G1: the first call writes pqrestampsince with the epoch ($(cat "$MC_ATTEMPTS"))"
[ "$(n "$FX/alerts")" = 0 ] && ok || bad "G1: no alert on the first call"
# G2 6 h + 1 s later: one alert over two calls, the row is not changed.
mc_ready_why "$KEY" "$HEAD" prequeue-restamp "stale schema stamp on ${H1:0:8}: the restamp rebase waits (mergify-queue); asked next tick"
NOW=$((2000000000 + 21601))
stuck "$KEY" "$HEAD"; stuck "$KEY" "$HEAD"
[ "$(n "$FX/alerts")" = 1 ] && ok || bad "G2: exactly one alert over two calls past 6 h, got $(n "$FX/alerts")"
grep -q "^key=$KEY st=RESTAMP_STUCK line=${H1:0:8} has waited 6h for its restamp rebase: stale schema stamp on ${H1:0:8}: the restamp rebase waits (mergify-queue)" "$FX/alerts" && ok \
  || bad "G2: the alert must name the head, the hours and the ready-why: $(cat "$FX/alerts" 2>/dev/null)"
[ "$(n "$FX/transitions")" = 0 ] && [ "$(n "$FX/spawns")" = 0 ] && ok || bad "G2: alert only: no transition, no spawn"
# G3 5 h 59 m: no alert.
reset; rowvars 61 "$H1" CLEAN; stuck "$KEY" "$HEAD"; NOW=$((2000000000 + 21540)); stuck "$KEY" "$HEAD"
[ "$(n "$FX/alerts")" = 0 ] && ok || bad "G3: 5 h 59 m must not alert"
# G4 the knob at 0: no alert.
reset; rowvars 62 "$H1" CLEAN; export MC_PQ_RESTAMP_STUCK_S=0; stuck "$KEY" "$HEAD"; NOW=$((2000000000 + 90000)); stuck "$KEY" "$HEAD"
[ "$(n "$FX/alerts")" = 0 ] && ok || bad "G4: the knob at 0 must not alert"
unset MC_PQ_RESTAMP_STUCK_S
# G5 the production arm: a held restamp row 6 h on, through mc_pq_restamp_rebase.
reset; check "$H1" "$WAIT"; rowvars 63 "$H1" CLEAN merge-queue
mc_pq_restamp_rebase; NOW=$((2000000000 + 21700)); mc_pq_restamp_rebase
[ "$(grep -c "st=RESTAMP_STUCK" "$FX/alerts" 2>/dev/null || true)" = 1 ] && ok || bad "G5: mc_pq_restamp_rebase must raise one RESTAMP_STUCK alert after 6 h: $(cat "$FX/alerts" 2>/dev/null)"
[ "$(n "$FX/spawns")" = 0 ] && ok || bad "G5: the held row is not spawned"

# ============================================================================
# V1 no GitHub or ledger call left the stubs (before the F part replaces them)
# ============================================================================
[ ! -e "$FX/unexpected" ] && ok || bad "V1: a call the stubs did not plan: $(cat "$FX/unexpected")"
[ -z "${GH_TOKEN:-}" ] && ok || bad "V1: GH_TOKEN must be unset"

# ============================================================================
# F1-F4 the `restamp failed earlier` hold (bin/lib/mc-prequeue.d/restamp.sh)
# Real git and the real hold-push lib; the conductor's real attempt store.
# ============================================================================
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export SR_NOW_EPOCH
SR_NOW_EPOCH=$(date -u -d '2026-10-15 09:00' +%s)
# shellcheck source=bin/lib/mc-prequeue.sh
. "$DIR/bin/lib/mc-prequeue.sh" || { echo "FAIL: cannot source bin/lib/mc-prequeue.sh"; exit 1; }
# shellcheck source=bin/lib/hold-push.sh
. "$DIR/bin/lib/hold-push.sh" || { echo "FAIL: cannot source bin/lib/hold-push.sh"; exit 1; }
FSLUG=o/r; FNUM=31; SD=worker/jobs/schema.d
O="$T/forigin.git"; W="$T/fwork"; CL="$T/frepos/proj"
export MC_REPOS="$T/frepos"
mc_rest_var() { printf -v "$1" '{"sha":"%s"}' "$MAINSHA"; }
gh_rest() { return 0; }
mc_git_locked() { shift; "$@"; }
mc_funnel_repo() { MC_REMOTE="$O"; MC_FUNNEL_WT="$CL"; return 0; }
mc_git_auth_clear() { return 0; }
lane_knob() { return 0; }
pq_resolve() { :; }
pq_status_gate() { :; }
hold_push_verdict() { printf 'clear\tfixture\n'; return 0; }
fseed() { # fseed <pr-fragment>... — main forks with 202610140000; main then gains 202610150259
  scratch_rm "$O" 2>/dev/null; scratch_rm "$W" 2>/dev/null; scratch_rm "$CL" 2>/dev/null
  : > "$LOG"; : > "$MC_ATTEMPTS"; rm -f "$FX/alerts"
  unset MC_RESTAMP_FAIL_RETRY_TICKS MC_TICK_ID
  git init -q --bare -b main "$O"; mkdir -p "$W/$SD"; git -C "$W" init -q -b main
  printf 'CREATE TABLE z (id INTEGER);\n' > "$W/$SD/202610140000-bh-0-z.sql"
  git -C "$W" add -A; git -C "$W" commit -qm base
  git -C "$W" checkout -qb pr
  local f; for f in "$@"; do printf 'CREATE TABLE t (id INTEGER);\n' > "$W/$SD/$f"; done
  git -C "$W" add -A; git -C "$W" commit -qm pr; HEADSHA=$(git -C "$W" rev-parse HEAD)
  git -C "$W" checkout -q main
  printf 'CREATE TABLE a (id INTEGER);\n' > "$W/$SD/202610150259-bh-1-a.sql"
  git -C "$W" add -A; git -C "$W" commit -qm main-a
  git -C "$W" push -q "$O" main pr; MAINSHA=$(git -C "$W" rev-parse main)
  mkdir -p "$MC_REPOS"; git clone -q "$O" "$CL"
  export ACTIONS=1 P=proj BR=pr KEY="$FSLUG#$FNUM" VERDICT="" REVIEWED=""
}
rs() { MC_TICK_ID="$1" pq_restamp "$FSLUG" "$FNUM" "$HEADSHA" "$MAINSHA" | tail -n 1; }   # rs <tick id>
COLL=(202610142106-bh-2-b.sql 202610150900-bh-2-b.sql)   # the restamp target name is taken: sr_apply refuses

# F1 the said answer names the failure reason.
fseed "${COLL[@]}"
A1=$(rs f1-1); A2=$(rs f1-2)
case "$A1" in "held "*) ok ;; *) bad "F1: the first tick must hold with the refusal (got '$A1')" ;; esac
REASON="${A1#held }"
case "$A2" in "held restamp failed earlier for this head and main's newest stamp 202610150259: $REASON; asked again in 11 tick(s)") ok ;;
  *) bad "F1: the said answer must carry the failure reason and the ticks left (got '$A2', reason '$REASON')" ;; esac
grep -q "^restampfailwhy $FSLUG#$FNUM $HEADSHA 202610150259 " "$MC_ATTEMPTS" && ok || bad "F1: restampfailwhy must be written ($(cat "$MC_ATTEMPTS"))"
# Through pq_gate: the ready-why text (PQ_WHY) carries the reason.
MC_TICK_ID=f1-3 pq_gate "$FSLUG" "$FNUM" "https://github.com/$FSLUG/pull/$FNUM" "$HEADSHA" main > "$T/word" 2>/dev/null   # the call-budget timer's sleep outlives the gate: keep it off the suite's stderr
grep -qF "schema restamp held: restamp failed earlier for this head and main's newest stamp 202610150259: $REASON" <<<"$PQ_WHY" && ok \
  || bad "F1: pq_gate's PQ_WHY must name the reason (got '$PQ_WHY')"

# F2 the hold ends after N ticks: the restamp runs again.
fseed "${COLL[@]}"; export MC_RESTAMP_FAIL_RETRY_TICKS=2
A1=$(rs f2-1); A2=$(rs f2-2); A2b=$(rs f2-2); A3=$(rs f2-3); A4=$(rs f2-4)
case "$A2" in *"failed earlier"*"asked again in 1 tick(s)") ok ;; *) bad "F2: tick 2 is said, 1 tick left (got '$A2')" ;; esac
case "$A2b" in *"failed earlier"*"asked again in 1 tick(s)") ok ;; *) bad "F2: a second call in the same tick counts once (got '$A2b')" ;; esac
[ "$(logn "$FSLUG#$FNUM SCHEMA_RESTAMP retry head=${HEADSHA:0:12} new=- ")" = 1 ] && ok || bad "F2: tick 3 must log one SCHEMA_RESTAMP retry line: $(grep SCHEMA_RESTAMP "$LOG")"
grep -q "SCHEMA_RESTAMP retry .*reason=held 2 ticks after: $REASON; the restamp runs again" "$LOG" && ok || bad "F2: the retry line names the count and the reason: $(grep retry "$LOG")"
[ "$(logn "SCHEMA_RESTAMP refused")" = 2 ] && ok || bad "F2: the restamp must run again on tick 3 (2 refused lines, got $(logn "SCHEMA_RESTAMP refused"))"
case "$A3" in *"failed earlier"*) bad "F2: tick 3 runs the restamp, not the said answer (got '$A3')" ;; "held "*) ok ;; *) bad "F2: tick 3 answer '$A3'" ;; esac
case "$A4" in *"failed earlier"*"asked again in 1 tick(s)") ok ;; *) bad "F2: a new failure starts a new count (tick 4 got '$A4')" ;; esac
[ "$(n "$FX/alerts")" = 2 ] && ok || bad "F2: one warn alert per failure (2), got $(n "$FX/alerts")"
# F3 a new stamp on main ends the hold.
fseed "${COLL[@]}"
A1=$(rs f3-1)
git -C "$W" checkout -q main; printf 'CREATE TABLE c (id INTEGER);\n' > "$W/$SD/202610150500-bh-3-c.sql"
git -C "$W" add -A; git -C "$W" commit -qm main-c; git -C "$W" push -q "$O" main; MAINSHA=$(git -C "$W" rev-parse main)
A2=$(rs f3-2)
case "$A2" in *"failed earlier"*) bad "F3: a new main stamp must end the said hold (got '$A2')" ;; "held "*) ok ;; *) bad "F3: answer '$A2'" ;; esac
grep -q "SCHEMA_RESTAMP refused head=${HEADSHA:0:12} new=- main=${MAINSHA:0:12} " "$LOG" && ok || bad "F3: the restamp ran against the new main: $(grep SCHEMA_RESTAMP "$LOG")"
# F4 the knob at 0: the said hold stays.
fseed "${COLL[@]}"; export MC_RESTAMP_FAIL_RETRY_TICKS=0
A1=$(rs f4-1); for i in 2 3 4 5 6; do A=$(rs "f4-$i"); done
case "$A" in *"failed earlier"*": $REASON; never asked again (MC_RESTAMP_FAIL_RETRY_TICKS=0)") ok ;; *) bad "F4: the knob at 0 keeps the said hold (got '$A')" ;; esac
[ "$(logn "SCHEMA_RESTAMP retry")" = 0 ] && ok || bad "F4: no retry with the knob at 0"
unset MC_RESTAMP_FAIL_RETRY_TICKS

echo "mc-noreq-wait.bh-11635: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
