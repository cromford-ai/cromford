# shellcheck shell=bash
# bin/merge-conductor.d/bh-9694-prequeue-main-red.sh - A PRE-QUEUE RED WHOSE
# SUITES ARE ALL RED ON MAIN TOO WAITS FOR MAIN, IT DOES NOT BLOCK ON A HUMAN
# (BH-9694, C2 of #9427). Sourced by bin/merge-conductor.sh (the BH-7453
# fragment block). It only defines functions.
#
# WHY. pr_worker's READY arm moved the row to BLOCKED_HUMAN on every pre-queue
# `red`. When the same suites are red on the main tip itself, the PR is not the
# cause: a person read a block that only main's fix could clear. Now the row
# stays READY in a main-red wait (ready-why kind `main-red`, which
# bin/lib/drain-doctor.sh and the BH-10201 queue return already read as "it
# goes back when main is green"), and each suite goes to the main-red lane once.
#
# THE CALL SITE is the `red)` arm of the pre-queue gate in pr_worker
# (config/merge-conductor.d/3500-the-pre-queue-gate-bh-4545-a-head-that-f.txt):
#   mc_pq_main_red_wait && { mc_ready_why ... main-red "$MC_PQMR_WHY"; return 0; }
#   [ -n "$MC_PQMR_CAP" ] && PQ_RSN="$PQ_RSN; $MC_PQMR_CAP"
# The gate's cache key holds PQ_MAIN, so a new main tip gets a new verdict: a
# green one enqueues, the same red waits again, a red main does not share
# blocks as before.
#
# mc_pq_main_red_wait - with KEY HEAD SLUG PQ_MAIN PQ_SUITES in scope.
# rc 0 = WAIT (MC_PQMR_WHY says why), rc 1 = go on (today's BLOCKED_HUMAN;
# MC_PQMR_CAP is set when the cap is why). Cheapest first:
#   1 knob MC_PREQUEUE_MAIN_RED_WAIT 0: go on.
#   2 KEY, HEAD or SLUG empty, a slug that is not HARNESS_REPO (only the
#     harness repo has the prime's evidence), PQ_MAIN not 40 hex, PQ_SUITES
#     empty, or no BH-9919 reader _mc_mrs_red: go on.
#   3 R = _mc_mrs_red PQ_MAIN (state/selection-gate/baseline + prime.tsv). A
#     PQ suite not in R: go on (the PR is the cause of that one).
#   4 The cap: the distinct main tips this (PR, head) waited on (`pqmrwait`
#     marks). At MC_PREQUEUE_MAIN_RED_WAIT_MAX (0 = no cap) a new tip goes on
#     with MC_PQMR_CAP set and one PREQUEUE_MAIN_RED_CAP line per (PR, head).
#     Else one mark and one PREQUEUE_MAIN_RED_WAIT line per (PR, head, main).
#   5 The hand-off: each suite, once per (repo, suite, main), to
#     `bin/jobs-client.sh suite-quarantine-put` (the BH-9697 row; the hub's
#     bin/flaky-tier.sh files one repair ticket a row). The mark is written
#     only after rc 0; a failure logs one PREQUEUE_MAIN_RED_HANDOFF_FAILED line
#     per (repo, suite, main) and is retried next tick. It never changes the
#     wait.
#
# Knobs (lane merge-conductor, per project): MC_PREQUEUE_MAIN_RED_WAIT (1 on,
# 0 off), MC_PREQUEUE_MAIN_RED_WAIT_MAX (main tips, default 12, 0 = no cap).
# Tests: tests/mc-prequeue-main-red.bh-9694-test.sh.

# _mc_pqmr_knob <ENV> <fallback> - lane.merge-conductor[.<p>].<env>, else the
# env var, else the fallback; not a whole number reads as the fallback.
_mc_pqmr_knob() {
  local v=""
  if command -v lane_knob >/dev/null 2>&1; then v=$(lane_knob merge-conductor "$1" "${P:-}" 2>/dev/null); fi
  [ -n "$v" ] || v="${!1:-}"
  case "$v" in ''|*[!0-9]*) v="$2" ;; esac
  printf '%s' "$v"
}

# _mc_pqmr_handoff <slug> <suite> <main> <head> - one suite-quarantine-put; its rc.
_mc_pqmr_handoff() {
  local root body
  root="${H:-${HARNESS:-}}"; [ -n "$root" ] && [ -r "$root/bin/jobs-client.sh" ] || return 1
  body=$(jq -cn --arg r "$1" --arg s "$2" --arg m "$3" \
    --arg why "red on main ${3:0:12} and on PR head ${4:0:12}; prequeue main-red wait (BH-9694)" \
    '{repo: $r, suite: $s, reason: $why, main_sha_red: $m}' 2>/dev/null) && [ -n "$body" ] || return 1
  bash "$root/bin/jobs-client.sh" suite-quarantine-put "$body" >/dev/null 2>&1
}

# mc_pq_main_red_wait - rc 0 WAIT, rc 1 go on. See the header.
mc_pq_main_red_wait() {
  MC_PQMR_CAP=""; MC_PQMR_WHY=""
  # fallback 1: settings row lane.merge-conductor[.<project>].mc_prequeue_main_red_wait (catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_MAIN_RED_WAIT.json)
  [ "$(_mc_pqmr_knob MC_PREQUEUE_MAIN_RED_WAIT 1)" = 0 ] && return 1
  [ -n "${KEY:-}" ] && [ -n "${HEAD:-}" ] && [ -n "${SLUG:-}" ] || return 1
  [ "$SLUG" = "${HARNESS_REPO:-}" ] || return 1
  local main="${PQ_MAIN:-}" m12 red s n max list=""
  local -a suites=()
  [[ "$main" =~ ^[0-9a-f]{40}$ ]] || return 1
  declare -F _mc_mrs_red >/dev/null || return 1
  read -r -a suites <<<"${PQ_SUITES//,/ }"
  [ "${#suites[@]}" -gt 0 ] || return 1
  red=$(_mc_mrs_red "$main")
  [ -n "$red" ] || return 1
  for s in "${suites[@]}"; do
    grep -qxF -- "$s" <<<"$red" || return 1
    list="${list:+$list,}$s"
  done
  m12="${main:0:12}"
  if ! mc_attempt_has "pqmrwait $KEY $HEAD $main" 2>/dev/null; then
    # fallback 12: settings row lane.merge-conductor[.<project>].mc_prequeue_main_red_wait_max (catalog/lanes.d/merge-conductor.knobs.d/MC_PREQUEUE_MAIN_RED_WAIT_MAX.json)
    max=$(_mc_pqmr_knob MC_PREQUEUE_MAIN_RED_WAIT_MAX 12)
    n=$(mc_attempt_count pqmrwait "$KEY" "$HEAD")
    if [ "$max" -gt 0 ] && [ "${n:-0}" -ge "$max" ]; then
      MC_PQMR_CAP="main-red wait cap $max main tips reached"
      mc_attempt_has "pqmrcap $KEY $HEAD" 2>/dev/null \
        || { mc_attempt_put "pqmrcap $KEY $HEAD"
             mc_log "PREQUEUE_MAIN_RED_CAP $KEY ${HEAD:0:12} main=$m12 waited=$n"; }
      return 1
    fi
    mc_attempt_put "pqmrwait $KEY $HEAD $main"
    mc_log "PREQUEUE_MAIN_RED_WAIT $KEY ${HEAD:0:12} main=$m12 suites=$list"
  fi
  for s in "${suites[@]}"; do
    mc_attempt_has "pqmrhand $SLUG $s $main" 2>/dev/null && continue
    if _mc_pqmr_handoff "$SLUG" "$s" "$main" "$HEAD"; then
      mc_attempt_put "pqmrhand $SLUG $s $main"
      mc_log "PREQUEUE_MAIN_RED_HANDOFF $SLUG $s main=$m12"
    else
      mc_attempt_has "pqmrhfail $SLUG $s $main" 2>/dev/null \
        || { mc_attempt_put "pqmrhfail $SLUG $s $main"
             mc_log "PREQUEUE_MAIN_RED_HANDOFF_FAILED $SLUG $s main=$m12: suite-quarantine-put failed; retried next tick"; }
    fi
  done
  MC_PQMR_WHY="main-red wait: $list red on main $m12 too, so the PR is not the cause; the suites went to the main-red lane; it goes on when main is green"
  return 0
}
