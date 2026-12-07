# BH-11525 (slice C1 of #11451): the board snapshot readers on the tracker board adapter

Built 2026-12-06 on branch `ticket/bh-11525-r2`, base main 56c60ece4.

## What changed

Four hub lanes read the product board through the tracker seam now, not
through their own `curl`:

- `bin/tickets-snapshot-push.sh` (the per-board subshell)
- `bin/stale-owed-tickets.sh` (`so_board`)
- `bin/board-invariants.sh` (the project loop)
- `bin/reopen-metrics.sh` (`board_conn`, `snapshot` and the arm decision)

`/boards` goes through `trk_board_boards_raw` and `/boards/<id>/tickets`
through `trk_board_tickets_raw` (`bin/lib/tracker/board.sh`). The board prefix
(fleet.conf column 4) goes through `tracker_board_prefix`
(`bin/lib/tracker.sh`).

## What did not change

- Each script keeps its own base and token resolution: fleet.conf `prod` and
  `bin/internal-token-for.sh` (reopen-metrics keeps its named env vars for the
  original four). The script hands them to the adapter as context
  (`TRK_BOARD_BASE`, `TRK_BOARD_TOKEN`), as `bin/lib/flow-agent/collect.sh`
  does. `tracker_context` is not used: it would take the base from the env
  file and alert where these lanes skip quietly today.
- The timeouts are the values each call sent before: 20 s for `/boards`, 30 s
  for a ticket list. Each call passes its value through `TRK_BOARD_MAX_TIME`.
- No snapshot, entry or CSV format changes. The jq programs are the same.

## Behavior changes

- A board call now always uses `curl -sS -f`. An HTTP error is a curl failure.
- `stale-owed-tickets.sh`: a failed ticket list logs
  `<p>: ticket list failed — skipped` and writes `entry: null`. Before, the
  error body was read as an empty list and gave `count: 0`, a false
  "nothing is stale".
- With no seam on the box (no `bin/lib/tracker.sh` or `tracker/board.sh`),
  tickets-snapshot, stale-owed and board-invariants skip the board, as with
  no token. stale-owed and board-invariants log
  `<p>: no board prefix or tracker seam — skipped`.
- `reopen-metrics.sh` with a readable registry and no seam writes
  `[reopen-metrics] tracker seam (bin/lib/tracker.sh) missing — every project
  is UNMEASURED this run` and exits 1. A missing seam must never send a board
  project to the GitHub arm. With no registry, the original four do not read
  the prefix, and `snapshot` fails on its own ("snapshot failed").
- A board id that is not one path segment (`a/b`) is refused by the adapter,
  so no ticket list is read for it.

## The allowlist

`tests/fixtures/tracker-direct-allowlist.txt` loses
`bin/board-invariants.sh`, `bin/stale-owed-tickets.sh` and
`bin/tickets-snapshot-push.sh`. `bin/reopen-metrics.sh` stays, with a reason
line: its GitHub issue-events read (`gh_events_page`) and the
`gh issue events unreadable` alert text are not on the seam. No C1, C2 or C3
slice names that read.

## Tests

`tests/board-snapshot-readers.bh-11525-test.sh` drives the four real scripts
against a curl and a gh stub (T1a-T1d, T2a-T2d, T3a-T3c, T4a-T4d, R1).
`tests/watchdog-url-hub-lanes.bh-3321-test.sh` and
`tests/bh-1956-fleet-derive-test.sh` copy the tracker seam into their hand-built
trees (setup only).
