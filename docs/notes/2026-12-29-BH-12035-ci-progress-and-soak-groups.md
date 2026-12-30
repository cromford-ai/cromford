# BH-12035: a CI run that makes progress is not hung, and the soak runs in groups

Doc: FLAKY-TESTS

## Cause

`mc_ci_hung_check` read only the age of a run. On 2026-12-29 it cancelled run
52481341045 of PR #11997 at 10:02Z, after 97 minutes of normal work, and
started it again from zero. The PR changed 26 suites. The soak ran them in one
step that started at 08:35:06Z. 21 of the 26 were finished at the cancel, and
the slowest one took 24 minutes. The newest step change was 87 minutes old, so
a progress check alone would have moved the cancel by 3 minutes.

## Change

- The hung check reads the jobs of a run past `MC_CI_HUNG_AFTER_S` (one GET per
  such run per tick, 0 for a younger run). It cancels only when no job and no
  step started or completed in that same window. A jobs list that it cannot
  read, or a page of 100 jobs with no recent change out of more, is not a
  finding. The marks, the budget, the re-run and the page are the same.
- The soak is three parts in CI: the job `New-test soak plan`, one job
  `New-test soak (group i/n)` per group, and the step `new-test soak
  (BH-11757)` in the required lint job as the fan-in. The number of groups is
  the smaller of the changed suites and the row `ci.soak.jobs` (6). With 6
  groups, the 21 measured suites give 8 to 30 minutes per group.
- The lint job now needs the soak jobs, so it starts after them. Its `if:` runs
  it when they are skipped or red. Only a failed `ci-image` or a cancelled run
  skips it.
- `bin/ci-local.sh` runs no other job. There the step still soaks everything.

## Limits

- PR CI holds no jobs token. It uses the code fallback of `ci.soak.jobs`, as it
  does for `ci.soak.runs`. A changed row alone does not change PR CI.
- One group is one step. When nothing else in the run moves, a group that runs
  longer than `MC_CI_HUNG_AFTER_S` is still cancelled.

## Check

On the hub: `grep -E 'still makes progress|jobs not read|hung [0-9]+m' logs/merge-conductor.log`.
In CI: the `New-test soak (group i/n)` jobs of a PR that changes a test file.
Tests: `tests/mc-ci-progress.bh-12035-test.sh`, `tests/soak-groups.bh-12035-test.sh`.
