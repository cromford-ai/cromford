# BH-9424 slice C0: the merge queue lanes report

The merge queue is serial today (`queue_mode=serial`). Before the flip to impact lanes
(slice C1), we measure what the lanes would give. This slice adds two log lines and one
read-only report. It changes no queue behavior, no settings row and no conf.

## The two new log lines

1. `logs/merge-conductor.log`, written by `qp_enqueue_step` (`bin/lib/queue-partition.sh`)
   right after the PARTITION decision line, for a scoped PR only:

   ```
   PARTITION-SCOPES <slug>#<n>@<head12> <name>,<name>,…
   ```

   The names come from the payload `qp_scopes_json` builds, so the log and the upload are
   the same. A serial PR writes no names line. The decision line
   (`PARTITION <slug>#<n>@<head12> lane=… scopes=<k> reason=<why>`) does not change.
   `bin/queue-scopes-evidence.sh` reads only the result lines (`PARTITION <slug>#<n>: …`)
   and does not match the new line.

2. `logs/ci-batch-ledger.log`, written by `bin/ci-batch-ledger.sh` after each 2xx PUT of a
   batch run:

   ```
   batch run=<id> attempt=<n> conclusion=<c> started=<iso> completed=<iso> wall_s=<n|null>
   ```

   A failed PUT (retried next tick) and `--dry-run` write no batch line. A re-run writes a
   new line; the report keeps the last line per run id.

## The report

```
usage: queue-lanes-report.sh [--last <N>d] [--top <K>] [--slug <owner/name>]
                             [--log <file>] [--ledger-log <file>] [--conf <file>]
```

Defaults: `--last 7d`, `--top 5`, `--slug $HARNESS_REPO` (`bin/lib/deployment.sh`), the
conductor log `$H/logs/merge-conductor.log` (after `merge-conductor.log.1` when it is
readable), the ledger log `$H/logs/ci-batch-ledger.log`, and the conf
`$H/config/mergify/repos/cromford.conf` (`batch_size=`, `max_parallel_checks=`).
It reads files only, writes only a temp dir it removes, and makes no network call.

On the hub:

```
bin/queue-lanes-report.sh --last 7d
```

From a checkout, on the fixtures (this output is from the build box):

```
$ NOW=$(date -u -d 2026-11-03T12:00:00Z +%s) bin/queue-lanes-report.sh \
    --log tests/fixtures/queue-lanes.bh-9424/merge-conductor.log \
    --ledger-log tests/fixtures/queue-lanes.bh-9424/ci-batch-ledger.log \
    --conf config/mergify/repos/cromford.conf --last 3650d
queue lanes report: example-org/cromford, last 3650d (since 2016-11-05 12:00:00Z), batch_size=3 max_parallel_checks=6
day	prs	lanes	serial_prs	serial_share_pct	prs_per_lane	batches_serial	batches_lanes	unnamed
2026-10-20	1	1	1	100	serial:1	1	1	0
2026-11-01	5	3	2	40	p101:2,p103:1,serial:2	2	3	0
2026-11-02	4	2	1	25	p301:3,serial:1	2	2	0
2026-11-03	2	1	0	0	p401:2,serial:0	1	1	2
total	12	7	4	33	-	6	7	2
serial reasons (top 5):
2	.mergify.yml
1	.github/old.yml
1	infra change
ceiling: batches=5 median_wall_s=2000 batch_size=3 max_parallel_checks=6 median_lanes=1 serial_prs_per_day=129 lanes_prs_per_day=129 no_wall=1
```

### Columns

- `day`: the UTC date of the decision line. A PR counts once per day, as its LAST decision
  that day (a re-enqueue on a new head replaces the earlier one).
- `lanes`: the distinct partitions (`qp_partition`, the same union-find the conductor
  uses), plus 1 when any PR is on the serial lane (`all_scopes`).
- `serial_share_pct`: serial PRs × 100 / PRs, rounded.
- `prs_per_lane`: `p<id>:<n>` per partition, then `serial:<n>`.
- `batches_serial`: ceil(prs / batch_size), the one stream of today.
- `batches_lanes`: ceil(serial_prs / batch_size) plus ceil(n / batch_size) per partition.
- `unnamed`: scoped decisions with no names line (logged before this slice). They share one
  `_unnamed` lane, so lanes are under-counted, never over-counted.
- `total`: sums over the window (`lanes` is lane-days).
- `serial reasons (top K)`: the reasons that sent the most PRs to the serial lane.
  `serial path (<p>)` counts by `<p>`, `full: <why>` by `<why>`.
- `ceiling:` from the last batch line per run id in the window, with conclusion success or
  failure and a numeric `wall_s` (cancelled and `null` lines are left out; `no_wall` counts
  the `null` ones). `serial_prs_per_day = floor(86400 / median_wall_s) × batch_size`, and
  `lanes_prs_per_day = serial_prs_per_day × min(median_lanes, max_parallel_checks)`. With no
  usable batch line it prints `ceiling: not measured (…)`, never 0.

Exit codes: 0 the conductor log was read (an empty window prints
`no PARTITION decisions for <slug> in the last <N>d`); 2 the conductor log or the conf is not
readable, or the conf has no `batch_size=` / `max_parallel_checks=`; 64 a bad flag.

## What reads this next

Slice C1 runs `bin/queue-lanes-report.sh --last 7d` on the hub. It uses the
`serial reasons` list before it tunes `queue_partition.serial_re`, and the `ceiling:` line
before the flip. The `ceiling:` line is also the measurement for the "Merge conductor"
CEILING in `docs/scale/ENVELOPES.md`. The batch lines start when this slice deploys to the
hub, so the ceiling is `not measured` until the first recorded batch run after that.

Suite: `tests/queue-lanes.bh-9424-test.sh`.
