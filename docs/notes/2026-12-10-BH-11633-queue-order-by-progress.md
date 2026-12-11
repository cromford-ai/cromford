# BH-11633: pool queue order by progress

Date: 2026-12-10.

Doc: BUILD-CONCURRENCY

Ticket #11633, slice C0: item 6 of #11583 ("A key with progress keeps its slot
before a new key starts"). The code is in `config/fly-pool.d/0200-log-and-queue-order.sh`.
`bin/fly-pool.sh` is the render (`bin/render-split.sh --write`).

## The rule

`hotfix_first` sets the pool walk order. It prints:

1. hotfix rows,
2. merge-unblock rows (RB/RR/LR/CP/OG/FXR),
3. dispatched keys (`state/dispatch-now/<p>/<KEY>`),
4. keys with progress, in input (age) order,
5. new keys, through `pur_order` and `pool_walk_rotate` as before.

The spawn walk spends its budget in this order. It stops at the first
non-hotfix row when the budget is spent. So a key with progress takes a free
slot before a new key.

## The fact it reads

A key with progress is an ordinary row whose job file has `.stage == "execute"`.
`pool_stage_reoffer` (fragment 3300) writes that meta after `PLANNED stage=plan`
or `CAPPED stage=<not plan>`. `queue_row_job_file` (`bin/lib/queue-row-job.sh`)
copies it into the job file. A `CAPPED stage=plan` re-offer, a death requeue
and a first enqueue have no `stage`, so they stay new keys. A row in groups 1-3
prints once, in its own group.

A `grep` prefilter skips rows that do not hold the string. `jq -e` decides.
A malformed job file or a missing `jq` counts as no progress.

## No knob

The order is not a limit, rate, threshold, price, timeout or cap (BH-7945), so
it has no settings row. Rollback is a revert of one fragment hunk.

Round 1 added `catalog/lanes.d/fly-pool.knobs.d/POOL_PROGRESS_FIRST.json` and
stopped at the pre-push gate on `tests/headbound-outcome-test.sh`. That suite
does not read the walk order. It sources `bin/lib/main-red-gate.sh`, which
composes the git-ignored `catalog/lanes.json` again when a `catalog/lanes.d/`
file changes. On the build box that compose is slow on main too. This slice
adds no `catalog/lanes.d/` file.

## Callers

Both callers take the new order with no change: the reused-machine pick
(`NJLIST=$(hotfix_first $NJLIST)`, fragment 3300) and the spawn walk
(`for JF in $(hotfix_first ...)`, fragment 3900).

## Not changed

- The worker's unkeyed claim rank (`worker/jobs/src/routes/queue.js`): every
  caller sends a key, so the pool walk order decides.
- `bin/fly-dispatch.sh`: `pool_stage_reoffer` runs only in the pool reap, so a
  fly1 row has no `stage`.

## Not built in this slice

Slice 2c of #11618 (gate run row, account lease renewal, lens skip, watchdog
alert) and item 3 (call guard) go to the next child ticket.

## Test

`tests/pool-queue-order-progress.bh-11633-test.sh`: D0-D16 (decision rule,
near misses, groups, rotation), K2 (no jq), R1 (writer to reader), W1-W3 (the
real `bin/fly-pool.sh` tick with one free slot).
