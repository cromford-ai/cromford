# Hosted board agents (BH-8921)

Wave 4 of BH-7913. A hosted product board (see [HOSTED-BOARD.md](HOSTED-BOARD.md)
and [HOSTED-BOARD-MEMBERS.md](HOSTED-BOARD-MEMBERS.md)) can have members of kind
`agent`. If a ticket is assigned to a builder agent, a build can start.

## Turn it on for a project

Write one settings row. There is no other switch, and no project gets an agent
without its row.

```bash
curl -s -X PUT "$JOBS_URL/api/settings" -H "Authorization: Bearer $HARNESS_SECRET" \
  -H 'content-type: application/json' \
  -d '{"key":"hosted_board_agents.<project>","value":"[{\"id\":\"builder\",\"role\":\"builder\",\"name\":\"Builder\"}]"}'
```

| Field | Rule |
|---|---|
| `id` | The handle. `^[a-z0-9][a-z0-9-]{0,31}$`, unique in the row. |
| `role` | `builder`, `reviewer` or `researcher`. |
| `name` | Optional. The fallback is the id. `System` and `Harness` are refused. |

- The value limit of a settings row is 256 characters. That is about 3 to 5 agents, less with long names.
- To turn it off, set the value to `[]`. The agent members are then revoked.
- A row that is not valid is not applied. The members stay as they are, and the worker logs `hosted-board: settings row hosted_board_agents.<project> is not valid`.

The worker makes the members equal to the row on the next ticket read, members
read or comment with an `@`. Each change writes one `hosted_board_events` row
(`agent_set` or `agent_revoked`, actor `settings`).

An agent member has no session and no invite, and its role is not in
`ROLE_RULES`. So it opens nothing. `members/<id>/role` and `members/<id>/revoke`
answer 409 `managed_by_settings` for it.

## The build trigger

`GET tickets/<id>` adds four things:

- `assignee.role` and `assignee.name`, when the assignee is a live agent member.
- `assignTrigger: true`, when the project has a live builder agent.
- `buildRequestedAt`, the time of the newest assign, when a person made it and the ticket is with that builder agent (BH-12021). A person is the operator token (the console) or a person member. The lane token is not, so a lane cannot start its own build. The time comes from `hosted_board_events`, so it goes away after the retention of that table (180 days).
- `agentsError: true`, when a read of the agents or the member sync failed. The ticket read still answers 200, and the worker logs one line. With no failure the field is absent. `GET members` and a comment with an `@` still fail when the sync fails.

`bin/triage-gate.sh <project> --buildable <id>` reads them from the ticket that it
already fetched. It is the last check, after the client turn, the verdict and the
newest comment.

| Ticket | Answer |
|---|---|
| Assigned to an agent with the role `builder` | `OK` |
| Not assigned, or assigned to a person, a reviewer, a researcher or an unknown agent | `BLOCKED not-assigned-to-builder` |
| The project has no live builder agent | `OK`, as before |
| The newest comment is by a lane, and no person assigned a builder after it | `BLOCKED newest-comment-system` |
| The newest comment is by a lane, and a person assigned a builder after it | `OK` |
| `agentsError` with no `assignTrigger` | `BLOCKED unreadable` with `--buildable-strict`, else `OK` |

What still works for a ticket with that answer:

- Triage reads it. `bin/lib/rt/shards.sh` keeps a changed ticket in the tick, and every start refuses it: the launch (`bin/run-build.sh`) writes no queue row, and `bin/fly-dispatch.sh` and `bin/fly-pool.sh` skip a queued job and take the next one. The job stays in the queue until the assign. The launch and the pool ask only about the assignee (`bin/lib/assign-gate.sh`, `bin/triage-gate.sh <project> --assigned <id>`), so a harness comment, a client turn or a verdict does not hide it. A running build is not stopped by a reassign; one that needs a second pool machine waits in the queue until a builder agent has the ticket again.
- A build that is already done posts its close-out (`bin/board-closeout.sh`), for example when a person took the ticket over.

An assign moves `lastActivityAt`, so the next tick sees it. The self-write check
(`bin/gate-selfwrite.py`) and the signal digest (`bin/triage-signal.py`) read
`buildRequestedAt` too, so an assign by a person after a lane comment is a change
and an assign by a lane is not.

One assign starts one round: the comment that the lane writes is newer than the
assign, and the gate then answers `BLOCKED newest-comment-system` again. Times are
compared to the second. If the assign and the lane comment have the same second,
the lane comment counts. Assign the ticket again.

## The dispatcher queue

`bin/fly-dispatch.sh` asks `--buildable-strict` about each queued job
(`bin/lib/dispatch-court.sh`). It skips a job with any `BLOCKED` answer and asks
the next one. The job stays in the queue. An answer it could not read is a go.
If only the `Blocked by` read fails, the gate still makes its other checks, and
answers `BLOCKED unreadable` only when none of them blocks.
This applies to every in-app board, not only to hosted boards.

- A tick reads each ticket at most once.
- A tick reads at most `FLY_DISPATCH_COURT_READS` tickets per project. Settings row: `lane.fly-dispatch.fly_dispatch_court_reads`, default 10.
- A tick that stops at the limit writes the last key to `state/fly/<project>.court`. The next tick starts after it. So N jobs are asked within ceil(N / limit) ticks. A pick or a full pass removes the file.
- Hotfix jobs are asked first in every tick. A refused hotfix job uses one read each time, so keep the limit above the number of hotfix jobs that wait.
- Log lines in `logs/fly-dispatch.log`: `client-court, skipping <KEY> (<why>)` and `client-court: stopped at the limit after <n> ticket reads`.

## Mentions

A comment with `@<handle>` of a live agent writes one row to `wakes`, in the same
batch as the comment: kind `issue`, key = the ticket id, event `nudge:mention`,
minute `nudge:mention:<comment id>`. The wake loop then starts a triage tick for
that ticket.

- One comment is one wake, with any number of mentions. The unique index of `wakes` holds that.
- A comment by the lane token does not wake, so a lane cannot wake itself.
- `ann@builder`, `@builder.io` and `@builders` are not mentions of `builder`.
- A project with no row in `projects` for its board prefix gets no wake.

A mention does not assign the ticket.

## Screens

- `/t/<KEY>?project=<project>`: the assignee chip shows the kind, the id, the name and the role. A builder is green. If the project has a builder agent and the ticket is not assigned to one, a note next to ASSIGN says that no build starts yet. If a builder has the ticket, the newest comment is by a lane and no person assigned a builder after it, the note asks for a comment.
- `/board/<project>/members`: an agent row shows its role as text. It has no role select and no REVOKE button.

## Where it lives

- `worker/jobs/src/lib/hosted-board-agents.js`: the row, the sync, the mention and the wake. No new table: agents are rows of `hosted_board_members`.
- Tests: `worker/jobs/test/hosted-board-agents.bh-8921.test.js`, `tests/hosted-board-agents.bh-8921-test.sh`, `console-ui/tests/board-agent-members.bh-8921.test.js`. For BH-12021: `worker/jobs/test/hosted-board-assign.bh-12021.test.js`, `tests/hosted-board-assign.bh-12021-test.sh`, `tests/fly-dispatch-court.bh-12021-test.sh`, `console-ui/tests/board-assign-note.bh-12021.test.js`.
