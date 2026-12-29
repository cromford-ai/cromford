# BH-8921: agent members on the hosted product board

Doc: HOSTED-BOARD-AGENTS

## Change

- The settings row `hosted_board_agents.<project>` lists the agents of a hosted board (builder, reviewer, researcher). The worker makes the `hosted_board_members` rows equal to it. No row means no agents.
- `bin/triage-gate.sh --buildable` answers `BLOCKED not-assigned-to-builder` for a ticket that is not assigned to a builder agent, only in a project that has one. It makes no new call.
- `bin/lib/rt/shards.sh` keeps a board unit with that one reason, so triage still reads the ticket. `bin/board-closeout.sh` still closes out a finished build.
- A mention of a live agent in a comment writes one wake, once per comment id.
- An assign now moves `lastActivityAt`.
- The ticket page shows an assignee chip with the agent role.

No schema change. Until an operator writes a row, no project changes.
