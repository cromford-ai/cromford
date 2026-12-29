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

`GET tickets/<id>` adds two things:

- `assignee.role` and `assignee.name`, when the assignee is a live agent member.
- `assignTrigger: true`, when the project has a live builder agent.

`bin/triage-gate.sh <project> --buildable <id>` reads them from the ticket that it
already fetched. It is the last check, after the client turn, the verdict and the
newest comment.

| Ticket | Answer |
|---|---|
| Assigned to an agent with the role `builder` | `OK` |
| Not assigned, or assigned to a person, a reviewer, a researcher or an unknown agent | `BLOCKED not-assigned-to-builder` |
| The project has no live builder agent | `OK`, as before |

What still works for a ticket with that answer:

- Triage reads it. `bin/lib/rt/shards.sh` keeps a changed ticket in the tick, and every start refuses it through `bin/lib/assign-gate.sh`: the launch (`bin/run-build.sh`) writes no queue row, and `bin/fly-dispatch.sh` and `bin/fly-pool.sh` skip a queued job and take the next one. The job stays in the queue until the assign. The refusal asks only about the assignee (`bin/triage-gate.sh <project> --assigned <id>`), so a harness comment, a client turn or a verdict does not hide it. A running build is not stopped by a reassign; one that needs a second pool machine waits in the queue until a builder agent has the ticket again.
- A build that is already done posts its close-out (`bin/board-closeout.sh`), for example when a person took the ticket over.

An assign moves `lastActivityAt`, so the next tick sees it.

If the newest comment on the ticket is by a lane, the answer is
`BLOCKED newest-comment-system`, also for a ticket assigned to a builder. Add a
comment after the assign, for example `@builder please start`.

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

- `/t/<KEY>?project=<project>`: the assignee chip shows the kind, the id, the name and the role. A builder is green. If the project has a builder agent and the ticket is not assigned to one, a note next to ASSIGN says that no build starts yet.
- `/board/<project>/members`: an agent row shows its role as text. It has no role select and no REVOKE button.

## Where it lives

- `worker/jobs/src/lib/hosted-board-agents.js`: the row, the sync, the mention and the wake. No new table: agents are rows of `hosted_board_members`.
- Tests: `worker/jobs/test/hosted-board-agents.bh-8921.test.js`, `tests/hosted-board-agents.bh-8921-test.sh`, `console-ui/tests/board-agent-members.bh-8921.test.js`.
