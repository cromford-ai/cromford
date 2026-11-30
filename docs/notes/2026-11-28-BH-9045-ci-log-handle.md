# BH-9045 (C0): a CI repair round reads a verified log summary and a file handle

Doc: MERGE-CONDUCTOR

## Change

A ci-red fix round (`br_fix_round` in `bin/blocked-resolver.sh`) put the last
`CI_LOG_BYTES` of each failed job's `gh run view --log-failed` into the brief
of the build session. The new fragment
`bin/blocked-resolver.d/bh-9045-ci-log-handle.sh` (prefix `cilh_`) changes
this when the knob is on:

1. `cilh_dir` makes `<git dir of the round worktree>/ci-log/`, empty.
   `cilh_tap` (piped into both `--log-failed` reads of `br_ci_log`) keeps each
   log there as `run-<id>.log` and passes the bytes on unchanged.
2. `cilh_brief` makes one no-tools call on model route `ci.log-reader` (a copy
   of `review.trivial` rung 0). The answer is `FAILING:`, `LOCATION:` and
   `QUOTE:` lines (`catalog/prompts/ci-log-reader.md`).
3. `cilh_verify` checks each value word for word against the log files
   (`grep -F`, `LOCATION: -` allowed) and the answer shape and size.
4. The brief then carries the summary and the log file paths. On any failure
   (no route, no prompt, stamp failed, call refused or failed, empty answer,
   rejected answer) the brief is the old raw excerpt, byte for byte, and
   `logs/blocked-resolver.log` gets one line:
   `<p>/<ck>: ci-log handle fell back to the raw excerpt — <reason>`.

Dedup before spend: the resolver record gets `cilh_state=attempted` and
`cilh_fp=<sha256 of the log files>` before the call. A round with the same fp
does not call again: `ok` reuses `cilh_summary`, any other state is terminal
and gives the raw excerpt.

Cost rows: the cheap call's row note is `cilh-reader`. The round's execute
call carries `AGENT_CALL_ROW_NOTE=cilh=off|handle|raw.<why>` (C1 of BH-9045
reads it to compare cost per round and the repair success rate).

## Knobs

Settings rows (seed `worker/jobs/schema.d/202611282243-bh-9045-ci-log-handles.sql`):
`ci_log_handles.enabled` (seeded 0), `ci_log_handles.<project>.enabled` (not
seeded; it decides for its project when it reads), `summary_max_bytes` 2000,
`file_max_bytes` 2000000, `reader_input_bytes` 60000, `call_budget_usd` 0.05,
`call_timeout_s` 120. Knob off = the brief has today's bytes.

To start the pilot, an operator sets `ci_log_handles.cromford.enabled` to 1.
Kill switch: `BR_OPT_OFF=bh-9045-ci-log-handle`.

Test: `tests/br-ci-log-handle.bh-9045-test.sh`,
`worker/jobs/test/ci-log-handles-seed.bh-9045.test.js`.
