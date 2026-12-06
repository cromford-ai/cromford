# BH-11451 (slice C2 of #7923), slice C0: the issue-state ledger on the tracker contract

Built 2026-12-05 on branch `ticket/bh-11451`, base main 37698820.

## What changed

- `bin/issue-state-ledger.sh` picks each project's adapter with `tracker_kind` and `tracker_context` (`bin/lib/tracker.sh`). It no longer reads fleet.conf column 4 (`board_prefix`).
- github-issues projects page every issue through the new adapter helper `trk_gh_issues_since_page <since> <page>` in `bin/lib/tracker/github-issues.sh`. The request is the same path, in the same query order, as before, so the ETag cache key does not change.
- linear projects read `tracker_list --state all --since <watermark>`. The list is scoped to the project's build label (`TRK_LINEAR_LABEL`, else `ai-build`) and is at most 10 pages of 100. Rows are taken in `updatedAt` order.
- The Linear row key is `<project>#<number of the identifier>`: `CRO-12` writes `<project>#12`. This is the key `closedIssueKey` in `console-ui/functions/api/dash/kanban/pipeline.js` builds for a card. An identifier with no `-<number>` writes no row and logs `SKIPROW`; the watermark may pass it.
- A linear project with no tracker context (no `LINEAR_API_KEY`, a bad team row) logs `SKIP <p> no tracker context (<word>)`. It is never read from GitHub.
- board and jira projects are skipped. A Jira project can read several project keys, and `ABC-12` and `XYZ-12` would share one `<project>#12` row.
- The final log line adds `skiprows=<n>` at the end.
- `bin/issue-state-ledger.sh` leaves `tests/fixtures/tracker-direct-allowlist.txt` and `tests/fixtures/gh-reason-allowlist.tsv`.

## Assumption

- The GitHub arm keeps its own all-issues request (moved into the seam). `tracker_list` on GitHub is scoped to the `ai-build` label and stops at 200 rows with no sort order, so it would drop issues whose label was removed.

## Tests

- New `tests/issue-state-ledger-tracker-test.sh` (L1-L11, A1-A3, R1), against the C0 Linear stub `tests/lib/linear-stub.bh-7923.sh`.
- `tests/issue-state-ledger.bh-938-test.sh`: the setup copies the tracker seam. No case changed.

## Left for later slices of #11451

- C1 board snapshot readers: `bin/tickets-snapshot-push.sh`, `bin/stale-owed-tickets.sh`, `bin/board-invariants.sh`, `bin/reopen-metrics.sh`.
- C2 GitHub list and thread readers: `bin/lib/utilization/section-tickets.sh`, `bin/lib/stuck-work/facts-ticket.sh`, `bin/readiness-report.sh`, `bin/lib/dequeue-watch/gather.sh`, `bin/orphan-reconcile.sh`, `bin/pipeline-health.sh`.
- C3 comment writers and fly-pool ticket reads: `bin/lib/autoenqueue.sh`, `bin/lib/live-probes.sh`, `bin/hub-probe.sh`, `bin/staff/watchman-collect.sh`, `bin/fly-pool.sh`.
