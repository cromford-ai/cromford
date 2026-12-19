# BH-10987 — the impact-lane flip behind one settings row (rest of BH-9424)

Date: 2026-11-30. Part of #9424. Slice C0 (#10977) shipped the report and the
`PARTITION-SCOPES` line. This change ships the flip, dark.

## What changed

- `config/mergify/repos/cromford.conf` says `queue_mode=parallel`. No
  other key changed: `batch_size=3`, `max_parallel_checks=6`,
  `scope_default_capacity=1` and `batch_max_wait_time=2 min` are as before.
- The settings row `queue_partition.lanes` (`off`|`on`) is the switch. It is
  seeded `off`. No row, an outage or an unknown value reads as `off`.
- `bin/mergify-template.sh` reads env `MERGIFY_QUEUE_LANES`. A parallel conf
  renders the lanes (`merge_queue.mode: parallel`, manual scopes) only with
  `on`. With `off` or unset, it renders the serial file byte for byte.
  `--check` with the env unset accepts the off render or the on render and
  prints `(lanes off)` or `(lanes on)`.
- `bin/mergify-sync.sh` exports `MERGIFY_QUEUE_LANES` from the row
  (`qp_lanes`). A preset env wins.
- The conductor (`qp_enqueue_step`) treats a parallel conf as parallel only
  when the row is `on`. With the row off, the fail-closed hold never fires, so
  a missing `MERGIFY_CI_KEY` cannot stop the queue.
  Since BH-8978 (#11481) the live `.mergify.yml` decides first: when it has a
  `merge_queue:` key, its `mode:` sets the queue mode, and the row decides only
  when the file has no such key. So with a parallel live file, the row
  `queue_partition.lanes=off` does not stop the fail-closed hold (BH-11805).
- The per-lane red fallback (`bin/lib/queue-lane-red.sh`). On an effective
  parallel queue, a scoped PR whose scope is a red lane goes to the serial
  lane (`all_scopes`). The PARTITION line says
  `lane=serial reason=lane red (<lane> <pct>% of <n>)`. `LANE_RED` alerts once
  per lane per UTC day (dedup line `lanered <slug> <cksum> <day>` in
  `$MC_ATTEMPTS`, mark-then-send).
  A lane is red when more than `QP_LANE_RED_PCT` (40) percent of its enqueued
  heads in the last `QP_LANE_RED_WINDOW_H` (24) hours have a
  `FAILED_BATCH_RECORDED` line, and it has at least `QP_LANE_RED_MIN` (3)
  heads.

## Measurement

Source: the last 150 `Merge pull request` commits on origin/main since
2026-11-23, each run through the first stages of `qp_impact` (the file cap,
then `QP_SERIAL_RE_DEFAULT`). 48 of 150 (32%) went serial before the impact
map. The top 5 serial causes:

| # | Cause | Merges |
|---|---|---|
| 1 | too-many-files (> 25) | 22 |
| 2 | `bin/lib/mc/*` (classify.sh 5, queue.sh 3, other 5) | 13 |
| 3 | `bin/lead-*` | 4 |
| 4 | `config/mergify/repos/project-3.conf` (another repo's conf) | 2 |
| 5 | `bin/merge-conductor.d/*`, `.github/workflows/*`, `bin/lib/jobs/*` | 2 each |

Not measured here: the `full:` share (`bin/test-impact.sh select` ran over 5
minutes for one PR on the build box). The hub number is step 3 below.

The reduction in this change:
- `^config/mergify/` in `QP_SERIAL_RE_DEFAULT` is now
  `^config/mergify/(template\.yml|repos/cromford\.conf)$`. Another repo's
  conf cannot change this repo's render, so it no longer forces the serial
  lane. If the hub has a `queue_partition.serial_re` row, that row wins and
  this fallback has no effect there.
- `QP_MAX_FILES` is a knob (default 25, unchanged). It is the operator lever
  for cause 1 after the hub report.

## Flip checklist

1. Mint `MERGIFY_CI_KEY` on the hub (docs/MERGIFY.md section 6, "Parallel lanes").
2. Run the PUT probe: one `qp_upload` on a real open PR head. Expect `HTTP 2xx`.
3. Run `bin/queue-lanes-report.sh --last 7d`. If the serial share is over 50%,
   tune `queue_partition.serial_re` or `QP_MAX_FILES` from its reasons first.
4. Set the settings row `queue_partition.lanes=on`.
5. Run `bin/mergify-sync.sh apply example-org/cromford`. It opens the PR
   that writes the parallel `.mergify.yml`.
6. Merge that PR.
7. Watch for `PARTITION … scopes uploaded` lines in `logs/merge-conductor.log`.

Between step 4 and step 6 the daily `mergify-sync` check alerts `DRIFT` once.
That alert is expected. CI's `mergify-template.sh --check` stays green on both
sides of the flip.

## Rollback

Two cases. Find the cause first.

### The key is fine (a planned rollback)

1. Set `queue_partition.lanes=off`.
2. Run `bin/mergify-sync.sh apply example-org/cromford`. It opens the PR
   that writes the serial `.mergify.yml`.
3. Merge that PR. The conductor queues it as usual, because a PR with a good
   key gets its scopes. The queue is serial after that merge.

### The key is the cause

The key is removed, malformed or refused. The signs are a `LANES_HELD` line in
`logs/mergify-sync.log`, or `scopes not uploaded on <head> (MERGIFY_CI_KEY not
set)`, `(MERGIFY_CI_KEY is malformed)` or `(HTTP 401)` / `(HTTP 403)` lines in
`logs/merge-conductor.log`.

`queue_partition.lanes=off` alone does not free a parallel queue: the conductor
holds every PR, the sync PR too. Use option A or option B.

Option A, restore the key:

1. Mint a key (docs/MERGIFY.md section 6, "Parallel lanes").
2. Set `MERGIFY_CI_KEY=<key>` in `global.env` in the harness env dir on the hub
   (`/etc/harness/env/`, resolved by `bin/lib/env-path.sh`).
3. Wait 1 conductor tick.
4. Run `bin/queue-scopes-evidence.sh cromford`. Expect `newest=ok`.

Option B, go serial by hand:

1. Run `bin/jobs-client.sh setting-set queue_partition.lanes off`.
2. Run `bin/mergify-sync.sh apply example-org/cromford`. It prints
   `PR_CREATED <url>`, on the branch `harness/mergify-sync-<8 hex>`.
3. Merge that PR by hand: `gh pr merge <n> -R example-org/cromford --merge`.
   The conductor holds it, so it never queues it. If branch protection refuses
   the merge, a person with admin rights must merge it.
4. Expect `PARTITION … the queue is serial, enqueue proceeds` lines in
   `logs/merge-conductor.log` after the merge.

## Notes for operators

- `bin/queue-scopes-evidence.sh` prints the conf's `queue_mode=parallel` after
  this change. That line reads the conf as written, not the row.
- The red fallback runs only with the row on, at most once per tick per slug
  (memo in `$MC_TICK_DIR`). It reads the conductor log and its rotation.
- Flip day: the first 24 h window after step 4 holds serial-era heads. A red
  serial batch of 3 marks each member's lane, so more lanes than real can read
  red for up to `QP_LANE_RED_WINDOW_H`. Their PRs go to the serial lane (the
  behavior of today) and each lane alerts `LANE_RED` once. Expect these alerts
  on the flip day.
- A red lane recovers by time, not by rate: its PRs log no `PARTITION-SCOPES`
  line while it is red, so the rate falls as its old heads leave the window.
- A jobs-worker outage reads the row as `off` (the safe side for the queue).
  With the row `on`, a PR enqueued during an outage of more than 60 s gets the
  label with no scope upload. Keep the outage window in mind at step 4. Do
  not run `bin/mergify-sync.sh apply` by hand during an outage: it reads `off`
  and opens a rollback PR.
- A held PR writes 1 `… the queue is parallel, not labelled` line in
  `logs/merge-conductor.log` per (PR, head, reason) per UTC day (BH-11805,
  dedup row `qphold <slug>#<n> <head12> <cksum> <day>` in `$MC_ATTEMPTS`).
  `qp_enqueue_step` still holds the PR on every tick.
