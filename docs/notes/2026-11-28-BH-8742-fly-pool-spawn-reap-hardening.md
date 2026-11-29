# BH-8742: fly-pool spawn and reap hardening

Date: 2026-11-28.

Ticket #8742 merges #7696, #8493 and #8698, and the open part of #8792
(comment 6565721794). All code is in `config/fly-pool.d/`; `bin/fly-pool.sh`
is the render.

## What changed

1. Cost row on every reap arm. The row, record, ssh and dead-machine arms in
   `3400-pool-listing-and-reap.sh` each call `pool_fly_cost_row` on the line
   above `push_pool_cost_rows "$LOCAL" "pool-$P-$MID"`. Three arms used the
   spelling `pool_fly_cost_row || true` with `"pool-${P}-${MID}"` to keep the
   suite pins on the ssh arm only, so a lost bill on those arms failed no
   suite. `tests/fly-cost-row.bh-3989-test.sh` B3a/B3c/B3d now pin all four,
   and `tests/fly-pool-reap-record.bh-7429-test.sh` A13 checks that the record
   path's `cost.csv` holds the machine's Fly row.
2. Failed `machine run` detail. The old line
   `machine run FAILED for <KEY> — job stays queued :: <last stderr line>` is
   unchanged. A second line follows it:
   `machine run error detail for <KEY>: rc=<rc> class=<class> live=<n> :: <head>`.
   `<head>` is the start of stderr (all lines joined, redacted, then cut to
   `POOL_RUN_ERR_CHARS`, 300). `<class>` is capacity, quota, api or other
   (`fly_run_fail_class`). `live` is the count of machine records in
   `state/fly-pool/<p>/` (dotfiles excluded). `bin/pool-tick-summary.sh` reads
   only the FAILED line, so a failure is not counted twice.
3. Repeated capacity or quota failures alert. A capacity or quota failure adds
   one line to `state/pool-marks/<p>/_run-fails.tsv`. When one class reaches
   `POOL_RUN_FAIL_ALERT_N` (3) lines in `POOL_RUN_FAIL_WINDOW_S` (600 s), one
   ALERTS line is written with id `pool-fly-run-<class>-<project>`, at most
   once per class per window (stamp `_run-fails.<class>.alerted`, written
   before the send). The tsv is pruned to the window on every write.
4. `timeout -k` on the pool's GitHub reads. `pool_rest_read` and `hold__gh`
   run `timeout -k <n> <limit> gh ...` (`POOL_GH_READ_KILL_AFTER_S`, 5) when
   `timeout -k 1 5 true` exits 0 on the box. Other callers of `hold__gh` keep
   their argv.
5. Transient harness-sync retry. After the boot wait (#8824), a sync that
   fails with rate-limited, connection-reset or timeout is retried with a
   doubling backoff (`POOL_SYNC_RETRY_BASE_S`, 5 s) up to
   `POOL_SYNC_RETRY_TRIES` (3) tries in all. Each retry logs
   `<mid>: harness sync try <n> of <max> failed (<class>) — retry for <KEY> in <d>s :: <reason>`.
   The FAILED line, the one streak fail and the destroy path are unchanged.
6. Spawn walk rotation. A tick budget stop writes the row it left undecided
   to `state/pool-marks/<p>/_walk-start` and logs
   `tick budget stop: the next walk starts at <file>`. The next walk starts its
   ordinary rows at that row (`pool_walk_rotate`). Hotfix, RB/RR/LR/CP/OG/FXR
   and dispatched rows stay first. A walk with no budget stop removes the
   marker. `POOL_WALK_ROTATE=0` restores the old order.

## New state files (box-local, `pool-marks` class)

- `state/pool-marks/<p>/_run-fails.tsv`: `<epoch>\t<class>`, pruned to the window.
- `state/pool-marks/<p>/_run-fails.<class>.alerted`: epoch of the last alert.
- `state/pool-marks/<p>/_run-fails.lock`: the flock for the two files above.
- `state/pool-marks/<p>/_walk-start`: one file name, overwritten or removed each tick.

## New knobs (`catalog/lanes.d/fly-pool.knobs.d/`)

`POOL_GH_READ_KILL_AFTER_S` (5), `POOL_RUN_ERR_CHARS` (300),
`POOL_RUN_FAIL_ALERT_N` (3), `POOL_RUN_FAIL_WINDOW_S` (600),
`POOL_RUN_FAIL_LOCK_WAIT_S` (5), `POOL_SYNC_RETRY_TRIES` (3),
`POOL_SYNC_RETRY_BASE_S` (5), `POOL_WALK_ROTATE` (1).

Tests: `tests/fly-pool-spawn-reap.bh-8742-test.sh`.
