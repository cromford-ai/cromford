# BH-11462 — a hub row for an old head outlived its head on the Fly lane

## Cause

With `conductor_workers_on_fly` on, the hub does not run `pr_worker` for a PR.
It enqueues one `merge-conductor-pr` lane_runs row, and a machine runs
`bin/merge-conductor-pr.sh` for that PR.

1. The lane `merge-conductor-pr` has no manifest in `catalog/lane-run-inputs.d/`.
   `lri_fetch` and `lri_checkpoint` (bin/lib/lane-run-inputs.sh) return early.
   A machine run reads no hub row and writes no row back.
2. The hub reads the machine result only through the `PROF mc-pr` line, and
   only for rc 5 (deferred), 7 (failed), 8 (stale queued) and 9 (READY with
   nothing deferred). A done row with `state=HEAD_MOVED|WAIT_REVIEW|RED_TWICE
   ... deferred=-` matches none of them. `mc_fly_arm` enqueued the key again
   and logged `enqueued merge-conductor-pr <key> — no local worker this tick`.
   It never read the hub row.
3. So `pr_worker` did not run on the hub for that PR. `rebase_consume` and
   `mc_stuck_check` / `stuck_rekick` live in `pr_worker`, so the hub row, its
   finished rebase job and its stuck clock were not read again.
4. `rebase_consume` reads only the job file of the head the list shows now. A
   done job (rc 3) of the row's old head was never read once the head moved.

## Evidence (lane_runs rows, read from the jobs worker on 2026-12-05)

- #10775: key `91b5fac86fda` done rc 0 at 13:19, 13:20, 13:22, 13:26, 13:28Z
  with `PROF mc-pr state=HEAD_MOVED reason=reviewed-fc6d4346-head-91b5fac8
  deferred=-`; 14:02Z `state=HEAD_MOVED ... deferred=-`; 14:45Z `state=READY
  ... deferred=prequeuegroup`. Before that, key `e93b5b18b9fa` at 12:04, 12:12,
  13:03Z HEAD_MOVED and 13:17Z RED_TWICE, all `deferred=-`. The hub row stayed
  `REBASING fc6d4346` from 12:03:14Z.
- #11181: keys `f67df917b14f` (13:26, 13:28Z), `463b4bdf959c` (5 rows,
  13:38-13:50Z) and `3d6232eb9a74` (4 rows, 13:59-14:09Z), all `state=HEAD_MOVED
  reason=reviewed-d746e702-head-<new> deferred=-`; 15:03Z `state=WAIT_REVIEW
  ... deferred=-`. The hub row stayed `BLOCKED_HUMAN prequeue-red ... main
  daf7f1e7e8cf` for the old head.

The hub conductor log is not on the build box. It was not read for this note.

## Fix

- `mc_fly_hub_reread` (bin/lib/mc/fly-workers.sh) runs before the enqueue in
  `mc_fly_arm`. It answers with one `fallback=<word>` line, and the PR runs on
  the hub this tick:
  - `fallback=row-head-stale`: the row head is set, not `-`, and is not the
    list head (prefix compare, either way). The hub run rewrites the row for
    the new head, so this repeats only while the row head stays stale.
  - `fallback=stuck-past-ttl`: the row is on the list head and past
    `mc_ttl <STATE>`. Once per (PR, head, state, since), through the attempt
    `flystuck <slug>#<pr> <head> <STATE> <since>`.
- `rebase_consume_moved` (bin/lib/mc/rebase.sh) records `rebasedone <key> <old>`
  for a done job of the row's old head and logs one line. It does not apply
  `rebase_result` to the gone head. The classifier then writes the row for the
  new head in the same `pr_worker` run, so the row leaves REBASING.
- Knob `MC_FLY_HUB_REREAD` (default 1; 0 = today's behaviour).

Tests: `tests/conductor-fly-head-stale.bh-11462-test.sh`,
`tests/mc-rebase-consume-moved.bh-11462-test.sh`.
