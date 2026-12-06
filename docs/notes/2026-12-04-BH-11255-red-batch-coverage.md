# BH-11255 (slice C0): red-batch coverage and the culprit read path

Lane: `bin/ci-batch-red-report.sh` (hub, cron `cron/lanes/730-ci-batch-red-report.cron`).
Rule lib: `bin/lib/ci-batch-red-causes.sh`. Tests: `tests/ci-batch-red-report.bh-11255-test.sh`.

## Root causes

1. Culprit `-`, cause `unknown` on every row. The tick took the batch members from
   the `#<n>` tokens on the first line of `head_commit.message`. Mergify writes
   `Merge of PR <n>` there (run 45506752486: `Merge of PR 10027`). The members are
   in the run's `display_title`, for example
   `merge queue: checking #10794 + #11236 + #11232 together on main (756d36c), stacked on #11134`.
   So each record had `prs -`, the tick wrote no `gate` line, and `cbr_classify`
   found no culprit (it needs a member PR with an eject line).
2. 168 of 500 red batches recorded. The lane ran once a day. A tick read at most
   `CI_BATCH_RED_MAX` (40) runs, greens included, oldest first, from at most 5
   pages of all `harness-ci.yml` runs (about 2 days). A red batch older than the
   list was never read, and a budget stop lost the whole day. Nothing read the
   `ci_batches` ledger to find the absent runs.

## The member rule (`cbr_members`)

The first rule that gives a PR wins. The list is unique and sorted by number.

| Source | Rule | Example | Members |
|---|---|---|---|
| `title` | `display_title` starts `merge queue: checking ` or `merge queue: merged `: the `#<n>` before the first of ` on main`, `, stacked on`, `: ` | `merge queue: checking #10794 + #11236 + #11232 together on main (756d36c), stacked on #11134` | 10794,11232,11236 |
| `message` | first line of the head commit message is exactly `Merge of PR <n>` | `Merge of PR 11195` | 11195 |
| `hash` | every `#<n>` on that first line (the BH-8048 rule) | `Merge of #21 and #22` | 21,22 |
| `none` | nothing matched | `Merge of PR 12 into main` | `-` |

Not members: the `stacked on #n` PR, a `#n` in the message body, a `#n` after `: ` in a title.

The record gets a body line `members<TAB><source>` after the header. A readable red
record with no `members` line was written before this fix, so the tick reads it
once more. If that re-read fails 3 ticks, the tick keeps the old record (its
`fail` and `gate` lines) and only adds the `members` line. It never replaces a
readable record with a bare `unread` header. The readers that read only `fail` lines (`ddm_suites`,
`bin/impact-learn.sh`) ignore the new line.

## Coverage

- Each tick makes one `GET /api/ci-batches?repo=..&since=..&limit=<CI_BATCH_RED_LEDGER_LIMIT>`.
  The merge-queue `failure` rows whose run is not in the GitHub list and that have
  no current record join the todo. Step 4 reads `actions/runs/<id>` for them first.
- The todo is red first, then green, each oldest first. A budget stop defers the
  rest, so the next tick starts at the oldest absent red run.
- The cadence is hourly at :37 (it was daily at 06:37).
- One line a tick in `logs/ci-batch-red-coverage.log`:
  `ci-batch-red-coverage: repo=<r> days=<d> ledger_red=<n|unreadable|not-configured> recorded_red=<n> absent=<k|-> read=<n> deferred=<n>`.
- `--causes` line 2: `ci-batch-red-causes-inputs: ledger_red=<n|-> eject_files=<n> gate_files=<n> baseline_shas=<n> prime_red=<n>`.

## PROBE (hub, after deploy and the drain ticks)

```bash
bin/ci-batch-red-report.sh --causes --days 7 | head -2   # line 1 red= equal to line 2 ledger_red=
tail -1 logs/ci-batch-red-coverage.log                   # absent=0 with a numeric ledger_red
```

Covered means both of these hold. The first ticks after deploy re-read about 168
old red records and about 332 absent ones, 40 a tick.

## Rest of the ticket

- C1: root grouping (wrapper catalog) and the pre-queue fast-lint result.
- C2: suite durations (`bin/ci-durations.sh post`) and the CI test value report.
