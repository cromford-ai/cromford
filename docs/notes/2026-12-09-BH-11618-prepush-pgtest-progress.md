# 2026-12-09 BH-11618: the pre-push gate and the throwaway Postgres follow the progress rule

Doc: OPERATING

Slice C0 of #11618 (the first half of "slice 3" of #11583). Rule: BH-11582,
"progress, not the clock": no fixed time limit stops work that follows its
plan; a run is stopped only after the stall window with no progress.

## What changed

1. `bin/lib/pg-test.sh`. The setup command (`pgt_setup`, both forms: `npm run <script>`
   and `prisma db push`) and each file of a one-file-at-a-time run
   (`pgt_run_files`) run under `sgp_run` (`bin/lib/suite-progress.sh`). The fixed
   `timeout 300` on the setup and the total budget on the serial run are gone.
   - A stopped setup or file is rc 124. The suite file gets
     `HARNESS_PG_STALL: <setup|file>: <stall text>`. That line never starts with
     `HARNESS_STALL:`, because `bin/lib/pool-stage.sh` and `bin/lib/prepr-verify.sh`
     read `HARNESS_STALL:` as the record of the whole suite.
   - A stopped `npm run` setup is a fault as before: `HARNESS_PG_SETUP: npm run <s> (rc=124)`,
     `HARNESS_FAULT: pg-setup (...)`, rc 4.
   - A stopped `prisma db push` stays evidence (rc 0, `(rc=124)` in its line).
   - A stopped file is could-not-run (`PGT_RUN_WHY` = `<file>: rc=124 (stalled: no progress)`).
     The next file still runs, because each file has its own fresh cluster.
   - With no `suite-progress.sh` next to `pg-test.sh`, the setup and the files run with no
     limit. `bin/lib/rb/gates.sh` uses the same rule for the suite.
2. `bin/prepush-gate.sh` (this repo's gate). Each component runs under `sgp_run`.
   stdout goes to `<id>.out` and stderr to `<id>.err`, as before. A stopped
   component is rc 124, could-not-run, and its `.err` ends with the
   `HARNESS_STALL:` line. `PREPUSH_GATE_TIMEOUT_S` is read only when the lib
   cannot be loaded. The components do not get `HARNESS_SGP_ROWS` or `HARNESS_SGP_LIB`.
3. `bin/lib/suite-progress.sh`. `sgp_int` reads env `HARNESS_SGP_ROWS` when
   `setting_get` gives no value. The new function `sgp_rows` prints the three resolved windows.
4. `bin/lib/rb/pr.sh` `_ppg_run`. The builder starts a checkout's `bin/prepush-gate.sh`
   with `HARNESS_SGP_LIB` and `HARNESS_SGP_ROWS`.

## The env contract (for a checkout's own gate)

| name | value | writer | reader |
|---|---|---|---|
| `HARNESS_SGP_LIB` | the absolute path of the builder's `bin/lib/suite-progress.sh` | `_ppg_run` | a checkout's gate: `. "$HARNESS_SGP_LIB"` |
| `HARNESS_SGP_ROWS` | `suite_stall_s=<n> suite_stall_cpu_s=<n> suite_stall_cpu_only_s=<n>`, resolved for the project | `sgp_rows` through `_ppg_run` | `sgp_int` |
| `HARNESS_SUITE_PROGRESS_FILE` | the side file of one `sgp_run` | `sgp_run` | the command: one line per completed step |

The windows are the existing rows `run_build.verify.suite_stall_s` (fallback 600),
`run_build.verify.suite_stall_cpu_s` (60) and `run_build.verify.suite_stall_cpu_only_s`
(1800), each with a `.<project>` override. This change adds no knob.

## Retired knob

`POOL_TEST_PG_SERIAL_BUDGET_S` (row `lane.fly-pool.<project>.pool_test_pg_serial_budget_s`,
default 1500) was a total limit. Its registry file is deleted. A D1 row with that
name is not read.

## Owed outside this repo

The project-6 components (`typecheck`, `db-apply`, `repo-scans-db`, `tenancy`,
`statements`, `affected`) live in example-org/project-6's own `bin/prepush-gate.sh`.
That gate must source `$HARNESS_SGP_LIB` when it is set and run each component
under `sgp_run`. That is a example-org/project-6 change.

## Not in this slice

Item 2 (hub park, open PR #11609), item 3 (call guard), item 6 (queue order by
progress, `docs/BUILD-CONCURRENCY.md`), item 7 (example-org/cromford-console#83)
and slice 2c (gate run row, lease renewal, lens skip, watchdog alert).
`rules/topics/23-progress-not-clock.md` is not changed here (open PR #11609 edits it).

## Tests

`tests/pg-test-progress.bh-11618-test.sh` (P1-P10) and
`tests/prepush-progress.bh-11618-test.sh` (E1-E8, G1-G8, R1-R3).
