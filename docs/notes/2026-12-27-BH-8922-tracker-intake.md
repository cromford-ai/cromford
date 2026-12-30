# BH-8922: a connected tracker in the hosted board (BH-7913 wave 5 of 6)

Doc: HOSTED-BOARD, connecting-a-board

## What changed

- The lane `board-intake` runs every 10 minutes on each box, and on a wake. It
  copies the tickets and comments of a project's connected tracker (GitHub
  Issues, Jira or Linear) into the hosted board. It is off for each project until
  the settings row `tracker_mirror.<project>` is `1`.
- A comment, a move or a Jira turn on a mirrored ticket is one row in the new
  table `hosted_board_tracker_writes`. The lane makes one tracker call for it,
  reads the ticket again and stores that. The 409 `mirrored` guard of BH-8919
  stays for assign, for a turn that the tracker cannot take, and while the mirror
  is off.
- The console shows a mirrored project from KANBAN: its source, a link to the
  tracker, its waiting and failed writes, and ADOPT for the operator. Adopt is one
  way and needs the row `hosted_board.adopt_enabled` = `1`.
- The tracker contract: each comment of `tracker_read` has the vendor's `id`, and
  a comment with none fails the read. New verb `tracker_turn` (Jira only).
- A GitHub contract suite, `tests/contract/tracker-github.bh-8922.contract-test.sh`,
  runs in `vendor-contract.yml` with the run's own read-only token.

## Choices a reviewer should know

- The lane runs on the box that owns the project, not on the hub, because the
  tracker credentials are there.
- A write whose outcome is not known is `failed` and is never sent again. A second
  comment on a client's ticket is worse than a second click.
- The lease in D1, not the lock file, stops two ticks. Each statement that stores
  tracker data is conditional on it, so a late tick writes nothing after an adopt.
- A project with tickets of its own cannot start a mirror, because two owners of
  one number range would clash.
- An empty tracker cannot be adopted: it gives no watermark, and an adopt needs one.
- Adopt stays one-way when the switch row is set back to `1`: `begin` also reads if
  the board owns a ticket with an external id, and answers 409 `adopted`.
- A stale ticket that can no longer be read uses one of the
  `hosted_board.intake_stale_reads_max` places on each tick.
- `docs/connecting-a-board.md` has no "Not yet" item that this ticket finished. The
  Linear key and the Jira readiness check were done before it.
