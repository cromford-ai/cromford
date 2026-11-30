# BH-10702 (slice C0 of BH-9557): the post-merge sweeps run from cron

## Cause

BH-9557 item 9: "A failed close is retried from the custody row, with or
without a hub build record. Put `builds-merged-sweep`, `merged-build-closeout`
and `lead-stale-review-sweep` in cron as acting lanes."

The three scripts were operator-run only. Each header said "NOT a cron lane".
A ticket close that failed (403, 5xx) was `skip:close-deferred` in
`bin/merged-build-closeout.sh`, and nothing ran it again. The only automatic
close retry was `bin/merge-sweep.sh`, which reads `issue-close-owed` inside a
hub build record dir. A PR with no build record got no retry.

## Change

- New hub lane `post-merge-sweeps`: `bin/post-merge-sweeps.sh tick`, cron
  `41 * * * *` (`cron/lanes/788-post-merge-sweeps.cron`), behind
  `bin/hub-lease.sh check`.
- One tick runs, one after the other, in acting mode:
  1. `bin/builds-merged-sweep.sh --apply`
  2. `bin/merged-build-closeout.sh --apply`
  3. `bin/lead-stale-review-sweep.sh <each distinct fleet repo>`
- Each sweep keeps its own logic, caps and knobs. The lane adds a kill flag, a
  timeout, one log line and one alert per sweep kind.
- `merged-build-closeout` reads GitHub's merge fact. So the next hourly run
  retries a deferred close with no hub build record.
- A failed sweep does not stop the next one. `tick` exits 0.

## Knobs (settings rows, seeded by `worker/jobs/schema.d/202611281445-bh-10702-post-merge-sweeps.sql`)

| Row | Default | Meaning |
|---|---|---|
| `lane.post-merge-sweeps.post_merge_sweeps_builds` | 1 | 0 = the builds sweep is off |
| `lane.post-merge-sweeps.post_merge_sweeps_closeout` | 1 | 0 = the closeout sweep is off |
| `lane.post-merge-sweeps.post_merge_sweeps_stale_review` | 1 | 0 = the stale-review sweep is off |
| `lane.post-merge-sweeps.post_merge_sweeps_timeout_s` | 900 | seconds one sweep may run |

A flag value other than 0 or 1 reads as 1 and logs one line. The whole lane
stops with `bin/harness-ctl.sh off post-merge-sweeps`
(`flags/lane-off-post-merge-sweeps`).

## Alerts

A non-0 exit (124 = timeout) sends one alert, id `post-merge-sweeps-<kind>`.
The first 0 after a non-0 resolves it. A 0 after a 0 sends nothing.

## Not in this slice

BH-9557 items 3-8 and 10 need the custodian dispatch of BH-10512 (open PR
#10680), or edit merge-conductor files that open PRs #10720 and #10723 edit.
They are planned after #10680 merges. The retry "from the custody row" also
waits for that write path. In-app boards (no `merged-build-closeout` path)
are part of the same later slice.

## Verify on the hub

1. Run `bin/post-merge-sweeps.sh report`. Each kind prints its last line.
2. Read `logs/post-merge-sweeps.closeout.out` for the closeout verdicts.
3. Read `logs/merged-build-closeout.log` for the `CLOSED` and `DEFERRED` lines.
