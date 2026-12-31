# BH-10593: break-it shadow results (BH-10211 scope 3)

Ticket: example-org/cromford#10593. Parent: #10211 (scope 3).

## Findings

- F1. Every `could-not-run` in `bin/lib/break-it.sh` (23 exits) wrote its cause
  only to `_bi_log`, the reviewing box's `logs/lead-review.log`. On a pool
  machine (BH-8027, `LEAD_REVIEW_EPHEMERAL=1`) that log goes with the machine.
  The verdict row (`verdicts.break_it`) holds only the word. So the 138
  `could-not-run` rows of 2026-10-18..23 carry no cause anywhere durable.
- F2. `skipped:*` results (mode off, tier low, no tier token, lib missing)
  write nothing to the verdict row. A medium/high lead row with
  `break_it IS NULL` looks the same as "break-it never ran". The tier token
  exists only when risk tier is shadow/enforce for the repo
  (`bin/lib/lead-gates.d/60-risk.sh`), so a repo with risk tier off gets
  `skipped:unclassified` on every review. This matches "no result in 1,971 lead
  reviews after 2026-10-23" but is NOT proven here (no hub logs, no D1 access
  on the build machine).
- F3. The result path is plumbed end to end: `bin/lead-review.sh` result detail
  `break-it:<word>` -> `bin/lead-review-land.sh` `--break-it` ->
  `bin/lead-verdict.sh` -> `worker/jobs/src/routes/verdicts.js`. The new suite
  proves `clean` and `failed:1` reach the land lane's flag.
- F4. The runner (`bi_exec`) needs root, `setpriv`, the user `nobody` and a
  temp dir `nobody` can reach. On the build machine (a pool machine) the probe
  printed `break-it-probe: clean (as nobody, 5s)`, so the pool image passes.
  The hub is not checked yet (operator step 1).

## Decision

This change does not guess a fix for the hub cause (A1 of the plan). It records
the cause of every `could-not-run`, adds a probe that needs no model call, and
counts results by kind every day, split by tier. The owner reads the numbers and
then decides (for example: default the tier when the risk-tier token is absent;
that changes which heads get a paid call).

## Reason slugs

Written by `_bi_cnr` / `_bi_why` to `<outdir>/break-it.why`; `_bi_done` adds
`why=<slug>` to the replay file and `break-it.meta`; `bin/lead-review.sh` puts
it on the log line and the report line
`- break-it (BH-6970): could-not-run (mode shadow; why: <slug>)`.

| slug | where | cause | paid |
|---|---|---|---|
| `no-outdir` | bi_run | cannot make `<wt>.bi` | no |
| `no-root` | bi_run | no `HARNESS`/`H` | no |
| `no-framework` | bi_run | no known test framework for the diff | no |
| `no-route` | bi_run | no `review-break-it` model route | no |
| `low-time` | bi_run | under 120 s left | no |
| `no-prompt` | bi_run | `prompts/lead-review.d/break-it.md` missing | no |
| `diff-read` | bi_run | `git diff origin/<base>...<head>` failed | no |
| `call-refused` | bi_run | agent-call rc 74..79 (nothing billed, no replay file) | no |
| `no-json` | bi_run | the answer has no parseable `{...}` with a cases array | yes |
| `bad-shape` | bi_run | the case normalizer failed | yes |
| `no-case` | bi_run | 0 usable cases (an answer with no `{...}` ends here too) | yes |
| `framework-mismatch` | bi_run | the answer names another framework | yes |
| `bad-import` | bi_run | a node import outside `node:` and `../src/` | yes |
| `write-file` | bi_run | cannot write the composed file in the out dir | yes |
| `parse-error` | bi_run | `bash -n` / `node --check` failed | yes |
| `no-setpriv` | bi_exec | `setpriv` not installed | yes |
| `no-nobody` | bi_exec | no `nobody` user | yes |
| `no-tmpdir` | bi_exec | `mktemp -d` in `$TMPDIR` failed | yes |
| `snapshot` | bi_exec | `git archive`/`tar`/`chown` of the head failed, or the test path in the head is a symlink or a directory | yes |
| `probe-failed` | bi_exec | `setpriv` cannot switch, or nobody cannot reach the snapshot | yes |
| `timeout` | bi_exec | the run hit half of the time left (rc 124/137) | yes |
| `result-count` | bi_exec | result lines do not match the case count | yes |
| `rc-nonzero` | bi_exec | no failing case but a non-zero exit | yes |
| `unrecorded` | replay | a replay file written before BH-10593 | - |

## The probe

`bin/break-it-probe.sh [<checkout>]` (default `$HARNESS`). It runs `bi_exec` on
two fixed shell cases (`true`, and `[ -r "$ROOT/tests" ]`) at HEAD of the
checkout, as nobody, in a snapshot. It prints one line:
`break-it-probe: clean (as nobody, <n>s)` rc 0, or
`break-it-probe: could-not-run why=<slug>` rc 1 (rc 2 for bad usage, no
`tests/` dir or no git HEAD). The timeout is half of the settings row
`break_it.probe_left_s` (60..3600, fallback 120 s). No model call, no write
outside its temp dir, no ALERTS line.

## The daily count

`GET /api/metrics/break-it?day=YYYY-MM-DD` (`worker/jobs/src/routes/break-it-daily.js`)
counts the `verdicts` rows with `source='lead'` created on the day:
`kinds: {clean, failed, could_not_run, none}`, `failed_cases` (sum of k),
`tiered_none` (medium/high rows with no result: the silent-lane number). One
statement, a range on `idx_verdicts_created` (proven with EXPLAIN QUERY PLAN on
20,000 seeded rows; `verdicts` is about 1M rows in 12 months, one day about 3k).
The daily digest (step 7f) merges it as `.break_it` and prints:

`Break-it on <day>: <clean> clean, <failed> failed (<cases> cases), <cnr> could-not-run; <none> lead reviews with no result (<tiered_none> medium/high).`

A 404 leaves the line out with one note. Any other failure prints
`Break-it: n/a (read failed: ...)`. It never makes the day not empty and never alerts.

## Operator steps after deploy

1. On the hub as root, run `bin/break-it-probe.sh`. If it prints
   `could-not-run why=<slug>`, that slug is the runner cause on the hub.
2. Next morning, read the `Break-it on <day>` digest line. A high
   `medium/high` count with `could-not-run` 0 means the lane is skipped before
   it runs (F2). Read the `why:` in that day's lead review reports for the
   `could-not-run` rows.
3. For the completion comment, find one real result that is not
   `could-not-run`: `SELECT break_it FROM verdicts WHERE break_it = 'clean' OR
   break_it LIKE 'failed:%' ORDER BY id DESC LIMIT 1`.
