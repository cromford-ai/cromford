# BH-9925 slice C0: the hot-files lane (measure, store, console list)

Ticket: example-org/cromford#9925 (slice C0; C1 to C4 are separate builds).

## Problem

No lane reported a hot file. A hot file is a file that more than 1 in 5
merged PRs of the last 14 days changed. On project-3, `prisma/schema.prisma`
was changed by 32 of 103 merged PRs in 14 days, and 7 tickets waited 2 hours
behind 1 PR. No report named the file. `bin/conflict-hotspots.sh` counts only
merge conflicts and rebases, so a file that a stand-down serializes before it
can conflict never ranks.

## What changed

- `bin/hot-files.sh` (BH-10004) gets two additive options. `--exclude
  'glob|glob'` (knob `HOT_FILES_EXCLUDE`, default: lock files and generated
  paths; `none` is the empty list) drops paths and counts them in
  `excluded=`. `--kinds` prints `kind name changed_prs pr_merges` rows for
  files and for SQL functions. A function counts once per PR when an added
  line of a `.sql` file reads `CREATE [OR REPLACE] FUNCTION [schema.]name`.
  The share is of ALL merged PRs of the window. The default path format of
  BH-10004 is unchanged.
- A shallow clone is now measured when its first-parent history reaches past
  the window. Before, any shallow clone was rc 3. The box checkouts are
  shallow (cromford here reaches back to 2026-10-27), so the lane would
  report `shallow` every day.
- `bin/hot-files-fleet.sh`, lane `hot-files-fleet` (flag `lane-off-hot-files-fleet`), daily
  at 04:41Z on every project box. For each project the box owns, it fetches, runs the measurer with
  `--project` (so the settings rows `lib.hot-files.<project>.*` apply) and
  PUTs the list. One log line per project, one summary line, one warn
  `lane-alert` per run for the projects that did not store.
- Every limit is a knob: `HOT_FILES_TOP` (200), `HOT_FILES_TIMEOUT_S` (900),
  `HOT_FILES_FETCH_TIMEOUT_S` (300), and the route caps
  `HOT_FILES_PUT_ROWS_MAX` (500), `HOT_FILES_LIST_DEFAULT` (50),
  `HOT_FILES_LIST_MAX` (500), as settings rows `lane.hot-files-fleet.*`. The console
  asks for no limit, so the worker's default row sets the page.
- D1 `hot_files` (the current list per project, with `first_seen_day` for the
  3-day streak of C1) and `hot_file_runs` (one row per project), through
  `PUT` and `GET /api/hot-files`. An ok PUT replaces the list in one batch. A
  failed run keeps the last good list.
- Console: a HOT FILES section on `/p/<project>`, after CONFLICT HOTSPOTS.

## Live numbers (2026-11-30)

- cromford, origin/main e53c32295, 14 days: 298 merged PRs, the top
  file `bin/blocked-resolver.sh` at 24 of 298 (8%). No row is hot. The
  measurer read the shallow checkout in 1.07 s.
- project-6, 2026-11-09 to 2026-11-23 (plan session): 70 merged PRs, top file
  5 of 70 (7%), top re-created function 2 of 70. No row is hot.

## Not in this slice

The digest line and the 3-day split ticket (C1), the weekly table report
(C2), the rule section in the other project repos and their schema-split
tickets (C3), the stand-down registry list (C4).

Doc: LANES, CONSOLE
