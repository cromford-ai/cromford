# BH-12034: a lane with no snapshot publisher stays on the hub

Doc: PROJECT-LANES

## Cause

`pr-url-reconcile` and `review-rescue` were set to `fly` on 2026-10-17. A lane
with an input manifest starts on a Fly lane machine only from a snapshot that
the hub published. No line in `cron/lanes/579-lane-snapshot-publish.cron` named
the two lanes. `lri_fetch` returned 1, and `bin/lane-run-worker.sh` reported
rc 66 for every run and did not start the lane. `pl_dispatch` enqueued the runs
without a check, and its line `placed: 21 fly` looked normal.

## Can each lane run from a snapshot?

No, for both. Each lane goes back to the hub, with a `hub_only` reason.

| lane | what breaks on a machine | evidence |
|---|---|---|
| `review-rescue` | It needs the clone `/root/repos/<p>`, and a default lane machine has none. `ls-remote` in a missing directory prints nothing, so a build with a pushed branch and no PR reads as "no branch". The lane then marks it `.review-rescued`, and the write-back carries the marker. The `build-key` lock is local to the hub. | `bin/review-rescue.sh`, `rescue_one` |
| `pr-url-reconcile` | `alert()` and `valert()` append to the machine's own `logs/ALERTS.log`, which no write-back carries. The marker that says "already alerted" is carried. The hub never pages and never tries again. | `bin/pr-url-reconcile.sh`, `alert`; `catalog/lane-run-inputs.d/pr-url-reconcile.rw`, NOT CARRIED |

Before a return to Fly:

- `review-rescue` needs a clone on the machine and a build-key lock that covers the fleet.
- `pr-url-reconcile` needs its alerts on `bin/alert-line.sh`, which posts from a machine to the jobs API.
- Each one then needs a publisher (below), its `hub_only` row removed and its placement row set to `fly`.

## Change

- `catalog/lane-run-inputs.d/<lane>.publisher.txt` is the list of the lanes the
  publisher serves, one file per lane. `cron/` is not deployed to the hub root,
  so the cron file cannot be the list at run time. The suite compares the two.
- `pl_dispatch` (`bin/lib/project-lanes.sh`): a lane placed on Fly that has a
  manifest and no publisher file starts on the hub. The line says
  `no snapshot publisher`, and one warn alert `lane-no-publisher-<lane>` opens.
  The next dispatch that reads the placement and passes the check resolves it.
- `worker/jobs/schema.d/202612291045-bh-12034-lane-publisher-guard.sql`: the two
  placement rows go from `fly` to `hub`, only when the row is older than the
  fragment. Two `hub_only` rows and two knob rows.
- `POST /api/lane-runs/wait-tick` answers `input_fail`.
  `bin/lane-run-wait-alert.sh` opens one warn alert `lane-input-fail-<lane>` when
  the last 20 finished runs of a lane all ended rc 66. It resolves on the first
  finished run with another rc, or when no run finished in the window.

| settings row | default | range |
|---|---|---|
| `lane_run.input_fail_runs` | 20 | 1 to 200 |
| `lane_run.input_fail_window_s` | 7200 | 600 to 86400 |

The two lanes did no work since the move, so their load comes back to the hub
(every 10 and 30 minutes). Watch `load1` in `logs/lane-run-wait-alert.log` after
the deploy.

## Add a lane to the publisher

1. Add the manifest pair `catalog/lane-run-inputs.d/<lane>.ro` and `.rw`.
2. Add a line with `--lane <lane>` to `cron/lanes/579-lane-snapshot-publish.cron`.
3. Add `catalog/lane-run-inputs.d/<lane>.publisher.txt`.
4. Run `tests/lane-placement-needs-publisher.bh-12034-test.sh`.

## Corrections to older notes

`2026-10-15-BH-6893-review-rescue-per-project.md` and
`2026-10-15-BH-6894-pr-url-reconcile-per-project.md` call the flip to `fly` a
data change. It also needs a publisher, and the blockers above must be solved.

## Rollback

- To put a lane on Fly again: remove its `hub_only` row, set its placement row
  to `fly`, and add the publisher file. The schema fragment does not undo a row
  that is newer than 2026-12-29T10:45Z.
- To remove the check: revert the change to `pl_dispatch`.
