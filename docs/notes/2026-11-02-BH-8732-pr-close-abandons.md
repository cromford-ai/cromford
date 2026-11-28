# BH-8732: a PR closed unmerged moves its ticket to abandoned (lifecycle 2/6)

Doc: EVENTS

## What changed

- PR close hook, `worker/jobs/src/lib/pr-close-lifecycle.js`. A PR record
  write that applies `state: closed` moves the PR's ticket to `abandoned`
  (actor `pr-records`, reason `PR #<n> closed unmerged (<source>)`). Both
  writers call it: `PUT /api/pr-records` (the answer adds `lifecycle`) and the
  GitHub webhook writer `recordPrRecord`. The hook never throws; the record
  write stands either way.
- The hook skips: a non-ticket branch (`batch/`, `hotfix/`, `-local`), no
  queue row, a key in two projects, another open or merged PR of the same
  ticket, a train member (a train merged in the window names `#<n>` on its
  `Harness-Train:` line), a phase other than none, `pr_open` or `ejected`, a
  stale replay, and a write that does not change the stored state
  (`unchanged`: an `issue_comment` webhook or a read-through refresh of a PR
  that closed days ago re-applies `closed` with a newer `at`). The stored
  state is read in the same batch, before the upsert.
- Reopen undo. A write that applies `state: open` moves `abandoned -> pr_open`
  only when the newest event is the hook's own abandon of the same PR. This
  undoes the close/reopen CI kick of `bin/lib/mc/rebase.sh`.
- `merged` and `closed` need a merged PR. `POST /api/lifecycle/transition`
  (now one function, `lifecycleMove`) answers 409 `no_merged_pr` unless `pr`
  names a `pr_records` row with state `merged` on a `batch/` train branch or
  on a branch that names the ticket the way the merge conductor does
  (`mc_ticket_of_branch`: the last path segment is `<key>` or starts with
  `<key>-`, so `fix/<key>-...` and `ticket/<key>-mac` count).
- New edges: `"" -> abandoned`, `pr_open -> building`, `ejected -> building`
  (owner `resolver` only: the rebuild-fresh of a PR the conductor ejected to
  BLOCKED_HUMAN), `abandoned -> pr_open` (owner `pr-records` only). New actor `reconcile` (owns `triaged`,
  `abandoned`, `closed`). `building` is also owned by `resolver`.
- Resolver, `bin/lib/br/record.sh`. `br_row_closed` with stage `abandoned`
  sends `abandoned` (actor `resolver`, the detail as the reason, the PR number
  from the url). `br_rebuild_fresh` sends `building` before it closes the PR,
  so the close hook does not abandon a ticket that is being rebuilt. Both
  always return 0.
- One-time backfill, `bin/lifecycle-backfill.sh <project> [--apply]
  [--fixture <dir>] [--limit <n>] [--pr-limit <n>]`. Dry run by default. One
  audit row per run in `ledgers` (kind `lifecycle_backfill`).
- The per-key `gh pr list` reads at most `--pr-limit` PRs (else the knob row,
  else 200). `head:` is a prefix search, so `ticket/bh-1` also finds
  `ticket/bh-10` and the rest. If the raw answer is full, the list is not
  complete: the key gets `keep pr_list_truncated`, and no abandon, close or
  triage. An open PR in the answer still gives `keep pr_open`.
- Indexes `idx_build_queue_ticket_key`, `idx_pr_records_head_ref_repo` and
  `idx_pr_records_number`
  (schema.d `202611020312-bh-8732-lifecycle-pr-close.sql`).

## Knobs (settings rows)

- `lifecycle.pr_close.enabled` (1). Any other value turns the hook off.
- `lifecycle.pr_close.train_window_min` (1440).
- `lifecycle.pr_close.train_limit` (50).
- `lifecycle.backfill.issue_limit` (500).
- `lifecycle.backfill.pr_limit` (200, whole number 1..1000).

## Operator order for the backfill

1. Run `bin/lifecycle-backfill.sh cromford` (dry run). Read every line.
   The summary line ends with `pr_truncated=<n>`. If n is above 0, run the dry
   run again with a higher `--pr-limit` (at most 1000) until n is 0.
2. If the lines are correct, run it again with `--apply`.
3. Do steps 1 and 2 for `project-6-os`.
4. Do steps 1 and 2 for each other GitHub-issue project. An in-app board
   prints `skip` and writes an audit row with status `skipped`.

## Residual races

- The close/reopen CI kick makes a ticket `abandoned` for some seconds. The
  Tackler cron (BH-8736) can act inside that window.
- If the webhook lands first, the resolver's own `abandoned` call gets 409
  `current == to` and is silent. The ledger then has the hook's reason, not
  the resolver's detail.
- If `br_close_pr` fails after the resolver moved the ticket to `building`
  (for example rc 3, an external author's PR is parked), the ticket stays
  `building` and no build runs. The lifecycle-stuck read reports it after
  `lifecycle.stuck.building_min`.
- A train member's close can arrive before the train PR's `merged` record.
  The hook then abandons a ticket whose work merged. The backfill reads the
  `pr_merged` ledger for this case; the hook does not.
