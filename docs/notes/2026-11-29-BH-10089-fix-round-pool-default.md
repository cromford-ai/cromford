# Fix rounds of a pool-routed project go to the Fly pool by default (BH-10089)

Doc: FLY-POOL

## Why

On 2026-11-25 the settings row `lane_placement.blocked-resolver-fix.cromford`
did not exist. Every cromford fix round ran on `box-small` under
`FIX_ROUND_RUN_MAX` 1, and the claim log said `held back: 1 of 1 running` for
hours. The row was set to `fly` by hand at 11:14Z. Every other pool project with
no row had the same default.

## The decision (`frp_placed`, `bin/lib/fix-round-pool.sh`)

| Project row | Routing | `FIX_ROUND_POOL_DEFAULT` | Fix rounds run on |
|---|---|---|---|
| `fly` (trimmed, any case) | `pool\|0` | any | the Fly pool |
| `fly` | any other | any | the box, one log line |
| `box`, `box:<name>`, `hub`, any other value | any | any | the box |
| no row | `pool\|0` | 1 | the Fly pool, log line `no placement row, pool-routed` |
| no row | any other, or unreadable | 1 | the box |
| no row | any | 0, empty, not a number | the box |
| no row, `lane_placement.blocked-resolver-fix.hub_only` set | any | any | the box |
| settings outage | any | any | the box |

A lane row or `lane_placement.default` never moves a round.

## The knobs and the seed

- `lane.fix-round-claim.FIX_ROUND_POOL_DEFAULT` (default 1). Set 0 to stop the default fleet-wide.
- `lane.fix-round-claim.FIX_ROUND_WAIT_ALERT_MIN` (default 120 minutes, 0 = off).
- Seed `worker/jobs/schema.d/*-bh-10089-blocked-resolver-fix-cromford-fly.sql`: `INSERT OR IGNORE` of the cromford row `fly`.
- `bin/load-project.sh --fly` writes `lane_placement.blocked-resolver-fix.<p>=fly` when the row is absent. It keeps an operator value.

Kill knob for one project: set `lane_placement.blocked-resolver-fix.<p>` to `box`.

## The wait alert (`frw_check`, `bin/lib/fix-round-wait.sh`)

After the claim loop of a pass that may leave rows queued, the box reads its
queued fix rows once. A project with rows queued past `FIX_ROUND_WAIT_ALERT_MIN`
gets one warn alert, id `frc-wait:<box>:<project>`:

```
<p>: <n> fix round(s) queued on <box> for more than <lim> min (oldest <age> min). Placement: <pool|box> (<why>). Run limit: FIX_ROUND_RUN_MAX=<max>, <running> running. Kill knob for the pool: lane_placement.blocked-resolver-fix.<p>=box.
```

The next pass sends no second alert (marker `state/fix-round-wait/<p>`). When no
row waits past the limit, one `--resolve` closes it. A read failure changes nothing.
A cut list (500 rows) says `500+` and resolves no alert.

## The read and its index

The wait read is `GET /api/fix-rounds?box=<box>&status=queued&limit=500`. With a
`box`, the route now sends `WHERE box=?3 AND ...`, so SQLite SEARCHes
`fix_round_jobs_box(box, status)`. The old `(?3 IS NULL OR box=?3)` form scanned
the whole table. A list with no `box` sends the old statement. Same rows, order,
limit and `truncated`. Proof: `worker/jobs/test/fix-rounds-list-box-explain.bh-10089.test.js`
(EXPLAIN at 20,000 seeded rows: `SEARCH fix_round_jobs USING INDEX fix_round_jobs_box (box=? AND status=?)`;
before the change: `SCAN fix_round_jobs`).

## Check after deploy

1. On a box that owns a pool-routed project with no row: `grep 'no placement row, pool-routed' /root/harness/logs/fix-round-claim.log`.
2. `grep 'frc-wait:' /root/harness/logs/ALERTS.log`.
