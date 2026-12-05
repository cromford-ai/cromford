# BH-9027: the watchdog does not requeue a deferred row whose issue is closed

Doc: FLY-POOL, watchdog-spec

The pool reap closed a `BUILD_REFUSED SKIP_CLOSED ...` build's queue row `done` with that line as the reason. The worker's `reason_deferred` filter (`%REFUSED%`) returned the row, and the deferral sweep in `bin/jobs-watchdog.sh` requeued it: one requeue and one `QUEUE DEFERRAL REQUEUED` ALERTS line per tick, up to `JOBS_QUEUE_DEFER_MAX`. Each requeue reached the closed-issue gate again.

the operator's comment 7338883401 (2026-12-02) set the shape: keep `queue_done` and the reason format as they are, and add `skipped:issue-closed` as one new outcome on top.

## What changed

- `bin/jobs-watchdog.sh`, deferral sweep:
  - A row whose reason starts `BUILD_REFUSED SKIP_CLOSED ` ends with the reason `skipped:issue-closed <rest of the line>`. No GitHub read.
  - Any other deferral row, after the stand-down latch and before the park or requeue, gets one issue-state read when its project is a GitHub-issues project (`board_prefix` `-`) and its key is `<PREFIX>-<n>`. The read is `issue_is_closed` from `bin/lib/issue-state-lib.sh`, the same read as the build gate. A closed issue ends the row with the reason `skipped:issue-closed #<n> on <repo> — the issue is closed; not re-queued`.
  - An ended row keeps its own status (`done` stays `done`, `failed` stays `failed`). No `queue_put`, no ALERTS line. One `queue-defer-closed <project>/<key>: <reason>` LOG line.
  - A failed PATCH writes `queue-defer-closed-retry <project>/<key>: queue_done failed`. Nothing is latched or counted, and the next tick tries again.
  - The scan line adds `, N closed-issue row(s) ended skipped:issue-closed` after the call-guard clause.
- `config/fly-pool.d/3400-pool-listing-and-reap.sh` (render `bin/fly-pool.sh`), reap row close: a RESULT that starts `BUILD_REFUSED SKIP_CLOSED ` closes the row `done` with `skipped:issue-closed <rest of line 1>`, cut to 200 bytes. The RESULT file, the `reaped ...` log line and every other arm do not change.

## Unchanged (fail open)

An open issue, a failed read, `SKIP_CLOSED=0`, `flags/skip-closed-off`, a board, Jira or Linear project, and a key such as `TK-3583-r2` all take the old path. `queue_done`, the worker filter and the other `BUILD_REFUSED` words do not change.

Tests: `tests/jobs-watchdog-closed-issue.bh-9027-test.sh`, `tests/fly-pool-skip-closed-row.bh-9027-test.sh`.
