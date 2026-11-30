# BH-10653: project-3 Mergify conf follows the live queue

Date: 2026-11-28.

## What drifted

`config/mergify/repos/project-3.conf` held batch 4, 3 batches in parallel and a 3 min wait (BH-10042, 2026-11-25).
The live `example-org/project-3` `.mergify.yml` held batch 10, parallel 6 and a 2 min wait.

- project-3 #1863 set batch 10 on 2026-11-26.
- project-3 #1788 set parallel 6.
- project-3 merged 182 PRs on 2026-11-27 with these values.

The conf is the source of truth. The next `bin/mergify-sync.sh apply` would take the live queue back to 4 and 3.
This change sets the conf to 10, 6 and 2 min.

## Why `batch_failure_attempts=3` is explicit

The conf now sets `batch_failure_attempts=3`. The render writes `batch_max_failure_resolution_attempts: 3` on the default queue only.
Mergify bisects a red batch and ejects only the culprit.
Without the line, bisect depends on the Mergify default, which can change without a diff here.

## The "one red PR ejects every sibling" line

`config/mergify/template.yml` says "A batch is all-or-nothing: one red PR ejects every sibling in it."
That is true only with bisect off (`batch_failure_attempts=0`), as cromford sets it.
It is not true for project-3, which has bisect on.
The correction is a comment in `project-3.conf`. The template is not edited: a template edit renders into every repo's `.mergify.yml` and makes drift on all of them.

## Out of scope

- `max_checks_retries` (stays 1).
- The Dependency Gate.
- The cromford queue's batch size (`cromford.conf` is not changed).

## Rollback

`batch_size=4`, `max_parallel_checks=3`, `batch_max_wait_time=3 min`, and delete `batch_failure_attempts=3`.
