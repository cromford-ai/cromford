# Delivery numbers: one row per build, ticket to merge, and the branch sweep (BH-11921)

Doc: DORA

- `bin/metrics-collect.sh` records a build one time. The seen files were cut to
  2,000 lines, so each hourly run recorded the older build folders again. Now the
  row itself is the record (`mc_load_ids`), and the seen files are never cut.
- The first run after the deploy rotates `logs/metrics.csv` one time. The old
  file stays as `state/metrics-collect/archive/metrics-pre-bh-11921.csv.gz`, and
  the unique rows stay in the CSV. If the disk is full, the CSV is unchanged and
  one `metrics-collect:rotate` alert names the free space.
- Effect on a reader: `bin/reopen-metrics.sh` counts rows of this CSV. Its
  denominator falls to the true count, so its reopen rate rises.
- `GET /api/metrics/dora?ticket_to_merge=1` and `bin/dora-digest.sh` report
  ticket created to merge per project: p50, p90 and the sample size. The rules
  are in docs/DORA.md.
- The digest has a cron line: hub, daily at 07:00Z.
- `bin/dora-digest.sh --print` writes nothing. Before, it wrote `state/dora/` and
  its libs wrote caches and logs.
- `bin/ticket-branch-sweep.sh` is a new hub lane, daily at 05:50Z. It deletes a
  `ticket/<key>-rN` branch when the ticket is closed, no open PR has the branch
  as head or base, and no PR of it merged in the last 14 days. It ships in
  dry-run. Knobs: `ticket_branch_sweep.dry_run`, `.merged_keep_days`,
  `.reads_max`, `.deletes_max`.

Operator steps:

1. Make sure the hub has free space for the archive (at most the size of
   `logs/metrics.csv`).
2. Read the first `would-delete` lines in `logs/ticket-branch-sweep.log`.
3. If they are correct, set the settings row `ticket_branch_sweep.dry_run` to 0.

To restore a deleted branch, push the sha that its `deleted` line names.
