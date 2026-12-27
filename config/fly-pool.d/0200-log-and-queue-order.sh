STAMP() { date -u '+%Y-%m-%d %H:%M:%SZ'; }
say() { echo "$(STAMP) [pool/$P] $*" >> "$LOG"; }
# --- BH-7505: the pool tick of a project placed fly -------------------------
# With lane_placement.fly-pool.<project> = fly the hub enqueues ONE lane_runs
# row for bin/fly-pool-project.sh and does no row work here (rc 0 = handled).
# A fallback, a take-back, a backoff and a rollback return rc 1 with the project
# lease held, so a Fly run and this tick never run together. On a lane-run
# machine (POOL_ON_MACHINE=1) the gate stands aside. With no row, or without
# the lib, this is today's tick: pp_gate costs one jq read on a fresh settings
# cache. The lease is released by the EXIT traps below (pp_release).
# shellcheck source=bin/lib/pool-placement.sh
. "$HARNESS/bin/lib/pool-placement.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-placement.sh" 2>/dev/null || true
if command -v pp_gate >/dev/null 2>&1 && pp_gate "$P"; then exit 0; fi
# The lease this tick may now hold goes at any exit; both traps below carry it too.
trap 'command -v pp_release >/dev/null 2>&1 && pp_release; true' EXIT
# BH-7107: the stall alert and the in-flight HOLD cancel. A tree without the
# lib has neither, and a tick with no token exits silently, as before.
# shellcheck source=bin/lib/pool-stall.sh
. "$HARNESS/bin/lib/pool-stall.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-stall.sh" 2>/dev/null || true
# BH-7382: the under-use alert (queued work, free slots, few building).
# shellcheck source=bin/lib/pool-underuse.sh
. "$HARNESS/bin/lib/pool-underuse.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-underuse.sh" 2>/dev/null || true
# BH-11869: a queued row whose ticket is closed leaves the queue.
# shellcheck source=bin/lib/pool-closed-ticket.sh
. "$HARNESS/bin/lib/pool-closed-ticket.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-closed-ticket.sh" 2>/dev/null || true
# BH-8318: the guest size and memory of a pool machine (rows vm_size, vm_memory_mb).
# shellcheck source=bin/lib/pool-vm-size.sh
. "$HARNESS/bin/lib/pool-vm-size.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-vm-size.sh" 2>/dev/null || true
# BH-8640: the rootfs size of a pool machine (row rootfs_gb; 0 = the Fly default).
# shellcheck source=bin/lib/pool-rootfs.sh
. "$HARNESS/bin/lib/pool-rootfs.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-rootfs.sh" 2>/dev/null || true
# BH-7382: release a claimed fly row that no hub file and no live machine owns.
# shellcheck source=bin/lib/pool-orphan-rows.sh
. "$HARNESS/bin/lib/pool-orphan-rows.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-orphan-rows.sh" 2>/dev/null || true
[ "$FLY_TOKEN_SRC" = FLY_API_TOKEN ] && say "using the org FLY_API_TOKEN: $TV is not set"
if [ -z "$FLY_ACCESS_TOKEN" ]; then
  command -v pool_stall_no_token >/dev/null 2>&1 && pool_stall_no_token "$TV" \
    "$(ls "$HARNESS/state/build-queue/$P"/*.json 2>/dev/null | grep -cv '\.failed\.json$')" \
    "$(ls "$HARNESS/state/fly-pool/$P"/*.json 2>/dev/null | grep -c .)"
  exit 0
fi
# --- the hotfix lane's two questions in this file (#368) ---------------------
# `hotfix:true` rides the queue file from bin/run-build.sh's enqueue and the
# hub's materialise, so the pool never has to ask GitHub anything: it reads the
# flag off the job. A grep rather than a jq call because it runs once per queued
# file per tick and the answer is a single literal key.
# The lane's kill flag reaches here through the same lib every other caller
# reads, so HOTFIX_LANE=0 / flags/hotfix-lane-off makes this file behave exactly
# as it did before #368 — no reordering, no exemption, no extra log field. A
# missing lib (a half-synced box) leaves the lane ON, which is only ever the
# behaviour a job file already asked for.
HOTFIX_ON=1
# shellcheck source=bin/lib/hotfix-lib.sh
[ -r "$HARNESS/bin/lib/hotfix-lib.sh" ] && . "$HARNESS/bin/lib/hotfix-lib.sh" 2>/dev/null
# BH-2523: fir_digest, the image pointer as a fly_images row.
[ -r "$HARNESS/bin/lib/fly-image-row.sh" ] && . "$HARNESS/bin/lib/fly-image-row.sh" 2>/dev/null
# BH-5001: the spawn ledger, terminal verdicts and holds as pool_* rows, read
# first while `pool_state_rows` is on. A tree without the lib reads its files.
# shellcheck source=bin/lib/pool-state-rows.sh
. "$HARNESS/bin/lib/pool-state-rows.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-state-rows.sh" 2>/dev/null || true
# BH-5006: closeout_age_out_s, pipeline-health check 4's own age ceiling, so the
# custody sweep and check 4 agree on which results are too old to chase.
# shellcheck source=bin/lib/closeout-terminal.sh
. "$HARNESS/bin/lib/closeout-terminal.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/closeout-terminal.sh" 2>/dev/null || true
# BH-5967: a stand-down that names its blocker (`After: <KEY>`) waits for it.
# A tree without the lib parks at JOBS_QUEUE_DEFER_MAX, as before.
# shellcheck source=bin/lib/deferral-after.sh
. "$HARNESS/bin/lib/deferral-after.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/deferral-after.sh" 2>/dev/null || true
# BH-6536: nh_sd_stage_lines, the ticket_stage reasons the pool tick prints.
# shellcheck source=bin/lib/needs-human.sh
. "$HARNESS/bin/lib/needs-human.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/needs-human.sh" 2>/dev/null || true
# BH-6957: pool_actor_gate, the trigger-actor check before a spawn. A tree
# without the lib spawns as before and the builder's gate decides.
# shellcheck source=bin/lib/pool-actor-gate.sh
. "$HARNESS/bin/lib/pool-actor-gate.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-actor-gate.sh" 2>/dev/null || true
# BH-10141: pool_ticket_lock_gate, the cross-harness ticket lock asked before a
# spawn, and pool_bundle_token_fp for the default-token line. A tree without the
# lib spawns as before and the builder's gate decides.
# shellcheck source=bin/lib/pool-ticket-lock.sh
. "$HARNESS/bin/lib/pool-ticket-lock.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-ticket-lock.sh" 2>/dev/null || true
command -v hotfix_lane_on >/dev/null 2>&1 && HOTFIX_ON=$(hotfix_lane_on "$HARNESS")
job_is_hot() {
  [ "$HOTFIX_ON" = 1 ] || return 1
  grep -q '"hotfix": *true' "${1:-/dev/null}" 2>/dev/null
}
# job_is_now <job.json> — an operator dispatched this key from the console
# (bin/cmd-dispatch-issue.sh writes state/dispatch-now/<p>/<KEY>).
job_is_now() {
  local k
  k=$(basename "${1:-}" .json)
  [ -n "$k" ] && [ -e "$HARNESS/state/dispatch-now/$P/$k" ]
}
# BH-7874: the unblock rank (pur_prime, pur_order) orders hotfix_first's last
# group. Missing, that group keeps its age order.
# shellcheck source=bin/lib/pool-unblock-rank.sh
. "$HARNESS/bin/lib/pool-unblock-rank.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-unblock-rank.sh" 2>/dev/null || true
# BH-7643: RB rows — the per-tick limit and the closed/merged PR check
# (pool_rb_max_per_tick, pool_rb_close_if_pr_closed). Missing, RB rows spawn
# as before: no limit, no PR read.
# shellcheck source=bin/lib/pool-rb-rows.sh
. "$HARNESS/bin/lib/pool-rb-rows.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-rb-rows.sh" 2>/dev/null || true
# BH-9094: sg_prime_relay, the selection-gate prime relay (live-machine
# refresh block). Missing, a pool gate keeps its own cold base-run cache.
# shellcheck source=bin/lib/sg-prime-relay.sh
. "$HARNESS/bin/lib/sg-prime-relay.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/sg-prime-relay.sh" 2>/dev/null || true
# The walk order: hotfix rows, merge-unblock rows, dispatched keys, keys with
# progress, then new keys, order preserved within each group — so the
# emergency takes the machine the tick can afford, a reused machine takes the
# emergency job, a dispatch goes next, and a key with progress keeps its slot
# before a new key starts (BH-11633, docs/BUILD-CONCURRENCY.md "Hotfix lane").
hotfix_first() {
  local f
  # Hotfix rows stay first: the SPAWN walk `break`s on the first non-hot row
  # once the budget is spent, so a hot row after any other row loses its cap
  # exemption (BH-7382). Then conductor rebase rows (RB-<pr>-<head8>) and
  # re-review rows (RR-<pr>-<head8>, BH-7635): each unblocks a merge and is one
  # short machine. Console preview rows (CP-<pr>-<head8>-<job>, BH-8030) go
  # with them, and so do lead-review rows (LR-<pr>-<head8>, BH-8027) and
  # fix-round rows (FXR-<id>-<ck8>, BH-8065) and onboard gate rows
  # (OG-<yyyymmddhhmmss>, BH-10544): each is
  # one short machine a merge or a hub lane waits on. Newest by age, they starved
  # behind 130 older builds in the 600 s tick budget (project-6-os, 2026-10-19).
  for f in "$@"; do job_is_hot "$f" && printf '%s\n' "$f"; done
  for f in "$@"; do case "${f##*/}" in RB-*|RR-*|LR-*|CP-*|OG-*|FXR-*-*) job_is_hot "$f" || printf '%s\n' "$f" ;; esac; done
  for f in "$@"; do case "${f##*/}" in RB-*|RR-*|LR-*|CP-*|OG-*|FXR-*-*) continue ;; esac; job_is_hot "$f" || ! job_is_now "$f" || printf '%s\n' "$f"; done
  # The rest, by unblock count when the lib is there (BH-7874), else by age.
  # Suites cut this function out alone, so pur_order is optional.
  local rest=()
  for f in "$@"; do case "${f##*/}" in RB-*|RR-*|LR-*|CP-*|OG-*|FXR-*-*) continue ;; esac; job_is_hot "$f" || job_is_now "$f" || rest+=("$f"); done
  [ "${#rest[@]}" -gt 0 ] || return 0
  # BH-11633 (#11583 item 6): keys with progress go before new keys. A key
  # with progress is a row whose job file has stage "execute": pool_stage_reoffer
  # re-offered it after a published plan. They keep their input (age) order; the
  # new keys go on through pur_order and the rotation. The grep is a cheap
  # prefilter, jq decides. An order rule, not a limit: no knob (BH-7945).
  # No jq = no row counts as progress = the old order.
  if command -v jq >/dev/null 2>&1; then
    local fresh=()
    for f in "${rest[@]}"; do
      if grep -q '"stage" *: *"execute"' "$f" 2>/dev/null && jq -e '.stage == "execute"' "$f" >/dev/null 2>&1; then
        printf '%s\n' "$f"
      else fresh+=("$f"); fi
    done
    [ "${#fresh[@]}" -gt 0 ] || return 0
    rest=("${fresh[@]}")
  fi
  # BH-8742: then rotated to the row the last budget stop left (pool_walk_rotate,
  # optional for the same reason as pur_order).
  { if [ "${#rest[@]}" -gt 1 ] && command -v pur_order >/dev/null 2>&1; then pur_order "${rest[@]}"
    else printf '%s\n' "${rest[@]}"; fi; } \
    | if command -v pool_walk_rotate >/dev/null 2>&1; then pool_walk_rotate; else cat; fi
}
# pool_walk_rotate (BH-8742, #7436 item 4): stdin = the ordinary rows in walk
# order. When $PMARKS/_walk-start names one of them (the row a tick budget
# stop left undecided, written by the spawn walk), print from that row to the
# end, then the rows before it. A slow head row then cannot use the whole
# budget on every tick. No marker, a stale name or knob POOL_WALK_ROTATE=0
# (catalog/lanes.d/fly-pool.knobs.d/POOL_WALK_ROTATE.json, fallback 1) =
# the input unchanged.
pool_walk_rotate() {
  local rows=() start="" i at=-1
  mapfile -t rows
  [ "${#rows[@]}" -gt 0 ] || return 0
  if [ "${POOL_WALK_ROTATE:-1}" != 0 ] && [ -n "${PMARKS:-}" ] && [ -s "${PMARKS:-}/_walk-start" ]; then
    start=$(head -1 "$PMARKS/_walk-start" 2>/dev/null)
    [ -n "$start" ] && for i in "${!rows[@]}"; do
      [ "${rows[$i]##*/}" = "$start" ] && { at=$i; break; }
    done
  fi
  if [ "$at" -gt 0 ]; then printf '%s\n' "${rows[@]:at}" "${rows[@]:0:at}"
  else printf '%s\n' "${rows[@]}"; fi
}
# Start the flyctl agent with fd 8 CLOSED: an agent auto-spawned by `machine
# exec` inside the locked section inherits fd 8 and holds the lock forever
# (2026-09-12: project-5 pool dark 66 min). It used to start before the lock;
# since BH-7139 the lock is taken at the top, so the agent gets `8>&-`.
# bin/fly-lock-guard.sh is the backstop.
"$FLY" agent start >/dev/null 2>&1 8>&- || true
# 2026-09-11 (project-4 TK-1566/1571/1576/1584 sat ~50m): bash `exec 8>` does not
# set FD_CLOEXEC. flyctl's agent inherited fd 8, held the pool lock after this
# tick exited, and the next tick `flock -n 8 || exit 0` skipped — RESULT sat
# unreaped. A child cannot set CLOEXEC on this process's fd; wrapping the
# flyctl exec so the agent never sees fd 8 is the same guarantee.
_FLY_BIN=$FLY
FLY=$(mktemp "${TMPDIR:-/tmp}/fly-noleak.XXXXXX") || exit 1
printf '#!/bin/bash\nexec %q "$@" 8>&-\n' "$_FLY_BIN" > "$FLY"
chmod +x "$FLY"
# $RQ is the per-tick rows queue (BH-1026.3, set ~40 lines down). Declared here
# so BOTH traps in this file can remove it without `set -u` tripping over a
# tick that never armed the flag.
RQ=""
trap 'rm -f -- "$FLY"; [ -n "${RQ:-}" ] && rm -rf -- "$RQ"; command -v pp_release >/dev/null 2>&1 && pp_release; true' EXIT
POOL="$HARNESS/state/fly-pool/$P"; PDIR="$HARNESS/state/pool/$P"
# BH-9440: the box-local throttle markers of pool_cheap_list and
# pool_after_stuck_alert (catalog/state-paths.d/9440-overlap-guard.json). They
# are not pool rows, so they do not live under state/pool/.
PMARKS="$HARNESS/state/pool-marks/$P"
mkdir -p "$POOL" "$PDIR" "$HARNESS/state/build-queue/$P"
# SPRAWL GUARD (2026-08-12): the pool must run in its OWN Fly app, never the
# persistent-builder app — that app auto-recreates machines on destroy, so pool
# spawns multiplied uncontrollably. Require flags/fly-pool-app-<P> naming a
# dedicated app; without it the pool refuses to spawn (reap still runs).
# shellcheck source=/dev/null
[ -r "$HARNESS/bin/jobs-client.sh" ] && [ -d "$HARNESS/bin/lib/jobs" ] && . "$HARNESS/bin/jobs-client.sh"
# BH-6350: the dispatch mode, read once per tick. In hotfix-only a queued job
# that dm_job_admit refuses (a plain fresh build: no hotfix, rebase, rebuild,
# death requeue or allow-list hit) is skipped and stays queued, in the spawn
# loop and in the reuse handoff alike. A tree without the lib reads normal.
DM_MODE=normal; DM_HELD=""
# shellcheck source=bin/lib/dispatch-mode.sh
. "$HARNESS/bin/lib/dispatch-mode.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/dispatch-mode.sh" 2>/dev/null || true
command -v dm_read >/dev/null 2>&1 && dm_read "$P"
# BH-6979: the scheduler's ready set (pool_spawn_decision gate 0c). Read only
# when the settings row scheduler.mode=enforce; a tree without the lib, or any
# other mode, is today's sibling-serial gate.
# shellcheck source=bin/lib/sched-gate.sh
. "$HARNESS/bin/lib/sched-gate.sh" 2>/dev/null || true
# BH-7706: the row walk decides its rows in parallel workers. Missing, the walk
# decides one row at a time, as before.
# shellcheck source=bin/lib/pool-decide.sh
. "$HARNESS/bin/lib/pool-decide.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-decide.sh" 2>/dev/null || true
# The hotfix-reserve check reads the workers' pending-hot count; a tree
# without the lib has no workers, so the count is 0.
PDC_PEND_HOT=${PDC_PEND_HOT:-0}
# The pool-result row (BH-2643): the reap reads a stopped machine's result from
# it. A tree without the lib reads nothing, and the reap is what it always was.
# shellcheck source=bin/lib/pool-result-row.sh
. "$HARNESS/bin/lib/pool-result-row.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-result-row.sh" 2>/dev/null || true
# The build record (BH-7429): the reap reads it instead of one ssh pull per
# file (POOL_RECORD_FILES is the same list as the ssh pull's).
# shellcheck source=bin/lib/pool-record.sh
. "$HARNESS/bin/lib/pool-record.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-record.sh" 2>/dev/null || true
# The Fly infra cost row (BH-4019): the live-machine reap writes one per job.
# A tree without the lib writes none, and the reap is what it always was.
# shellcheck source=bin/lib/fly-cost-row.sh
. "$HARNESS/bin/lib/fly-cost-row.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/fly-cost-row.sh" 2>/dev/null || true
# BH-7116: pb_hub_copy, the reap's plan.md copy when the machine is gone.
# shellcheck source=bin/lib/plan-blocked.sh
. "$HARNESS/bin/lib/plan-blocked.sh" 2>/dev/null || true
# BH-8733: pool_phase_set/pool_phase_get/pool_phase_reap, the ticket phase
# writes through the BH-8731 lifecycle verb. Missing, no phase is written.
# shellcheck source=bin/lib/pool-lifecycle.sh
. "$HARNESS/bin/lib/pool-lifecycle.sh" 2>/dev/null || true
# BH-8309, BH-8733: pbs_stop_check, the spawn gate for a key whose phase is
# plan_blocked, abandoned, ejected or in_queue. Missing, the gate is skipped
# and the pool spawns as before.
# shellcheck source=bin/lib/plan-blocked-stop.sh
. "$HARNESS/bin/lib/plan-blocked-stop.sh" 2>/dev/null || true
# BH-8880: dfs_stop_check, the spawn gate for a key whose newest record is a
# BUILD_DEFERRED on another key's open PR. Missing, the pool spawns as before.
# shellcheck source=bin/lib/defer-after-stop.sh
. "$HARNESS/bin/lib/defer-after-stop.sh" 2>/dev/null || true
# BH-9922: as_pr_ready, the check that a blocker's PR is green and in the merge
# queue (a waiting row then stacks on its head), and ptl_read, the board read
# before a release or an old spawn. A tree without them holds and spawns as
# before.
# shellcheck source=bin/lib/after-stack.sh
. "$HARNESS/bin/lib/after-stack.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/after-stack.sh" 2>/dev/null || true
# shellcheck source=bin/lib/pool-ticket-live.sh
. "$HARNESS/bin/lib/pool-ticket-live.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-ticket-live.sh" 2>/dev/null || true
# BH-8335: ptr_build/ptr_push, a machine's own route to the Fly test host.
# A tree without the lib ships no route, and the gate names the miss.
# shellcheck source=bin/lib/pool-testhost-route.sh
. "$HARNESS/bin/lib/pool-testhost-route.sh" 2>/dev/null \
  || . "$(dirname "${BASH_SOURCE[0]}")/lib/pool-testhost-route.sh" 2>/dev/null || true
command -v routing_sync_all >/dev/null 2>&1 && { routing_sync_all >/dev/null 2>&1 || true; }
if command -v routing_pool_app >/dev/null 2>&1; then
  POOL_APP=$(routing_pool_app "$P" 2>/dev/null) || POOL_APP=""
else
  POOL_APP=$(cat "$HARNESS/flags/fly-pool-app-$P" 2>/dev/null)
fi
if [ -n "$POOL_APP" ]; then APP="$POOL_APP"; else
  say "no dedicated pool app (flags/fly-pool-app-$P) — reap-only, refusing to spawn into persistent-builder app"; POOL_SPAWN=0
fi
QDIR="$HARNESS/state/build-queue/$P"
# ONE KNOB for "how many stand-downs before this stops being re-offered here",
# shared with bin/jobs-watchdog.sh, which sweeps the same rows from the DB
# side and must not disagree with this loop about where the cap is. Past the
# cap the row is closed `failed` and bin/blocked-resolver.sh picks it up as a
# fresh-rebuild candidate — nothing sits waiting for a person.
DEFER_MAX="${JOBS_QUEUE_DEFER_MAX:-6}"

