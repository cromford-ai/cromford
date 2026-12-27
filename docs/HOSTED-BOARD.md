# Hosted board

The jobs worker (`worker/jobs`) can serve the Board API for a project that has
no product board of its own. The API is the contract in
[BOARD-API-CONTRACT.md](BOARD-API-CONTRACT.md). The harness lanes read it through
the existing in-app board path, the same way they read any app's board.

Wave 1 of BH-7913 (BH-8918) added the API, its tokens, and a name guard. Wave 2
(BH-8919) added the Mission Control screens: see "Screens" below.

## Connect a project: the three rows

| Where | Row | Value |
|---|---|---|
| `fleet.conf` column 4 | the board prefix | `/api/hosted-board/<project>` |
| settings | `tracker_adapter.<project>` | `board` |
| `env/<project>.env` | `<P>_API_BASE` and `<P>_INTERNAL_API_TOKEN` | the jobs worker origin, and the token from the command below |

`<P>` is the project name in capitals, with `-` written as `_`. It must be letters
and underscores only (BOARD-API-CONTRACT.md, "Authentication").

## Issue and revoke a token

On a box that holds `HARNESS_SECRET` and `JOBS_URL`:

```bash
bin/jobs-client.sh hosted-board-token issue <project> <KEY_PREFIX>
```

1. The command makes 32 random bytes on the box, as hex. That is the token.
2. It sends only the sha256 of the token to `POST /api/hosted-board-admin/setup`.
   The worker never holds the token.
3. The worker creates the board `product-board` (name "Product Board", the key
   prefix you gave) if it is not there, and stores the token row.
4. After a 200, the command prints one `issued <tokenId>` line, then the two env
   lines, once. Put them in `env/<project>.env`. Nothing else keeps the token.
5. Any other answer prints no token. rc 1 (or 9 for a hash that is already a
   token).

The token is a system actor for that one project. Its comments and tickets carry
the author `{userId: "system", name: "System Harness"}`, which
`bin/triage-gate.sh` reads as the harness's own write.

An operator token opens every project. It is for the console worker (wave 2):

```bash
bin/jobs-client.sh hosted-board-token issue --operator
```

To revoke a token (it stays in the table with `revoked_at` set):

```bash
bin/jobs-client.sh hosted-board-token revoke <project|*> <tokenId>
```

The two admin routes sit behind `HARNESS_SECRET`. A hosted-board token never
opens them.

## Check it

```bash
curl -s "$JOBS_URL/api/hosted-board/<project>/health"
```

It answers `{"ok":true}` after a D1 `SELECT 1`, and needs no token. A D1 error
answers 503 `{"ok":false}`. Then:

```bash
bin/board-conformance.sh <project>
```

On a hosted board, `internal.version` and `internal.migrations` are `unverified`
(the jobs worker serves no app internals). That is not a gap.

## Routes

All under `/api/hosted-board/<project>`. Every route but health needs
`Authorization: Bearer <token>`. `HARNESS_SECRET` is refused on every route. A
wrong, revoked or other-project token is 401. A path under the prefix that is not
a route is 404 `{"error":"unknown endpoint"}`.

| Route | Answer |
|---|---|
| `GET /health` | `{"ok":true}` |
| `GET /boards` | `{"boards":[{id, name, keyPrefix, capabilities:["dependencies"]}]}` |
| `GET /boards/{b}/tickets[?cursor=<id>]` | `{"tickets":[…], "nextCursor": <id or null>}`, newest `updatedAt` first |
| `POST /boards/{b}/tickets` | 201, the ticket. Body `{title, description?, priority?, type?, labels?, parentId?, dependsOn?}` |
| `GET /tickets/{id or key}` | the ticket at the top level, with `comments` oldest first. A member session gets no internal comment, and `commentCount` leaves them out ([HOSTED-BOARD-MEMBERS.md](HOSTED-BOARD-MEMBERS.md), "Internal comments") |
| `POST /tickets/{id}/comments` | 201 `{id, ticketId, createdAt}`. Body `{body, isInternal?}`. `isInternal: true` from a member session is 400 |
| `POST /tickets/{id}/move` | 200, the ticket (its `status` echoed). Body `{toStatus}` |
| `POST /tickets/{id}/turn` | 200, the ticket. Body `{to: "team" or "client"}` |
| `POST /tickets/{id}/assign` | 200, the ticket. Body `{kind: "person", "agent" or null, id}` |

A mirrored ticket (`source` is not `hosted`) refuses comments, move, turn and
assign with 409 `{"error":"mirrored","reason":"<KEY> is mirrored from <source>.
Writes to mirrored tickets are not enabled yet."}`. The check runs before the
write, so it stores no Idempotency-Key answer, no event and no change. The system
token and the operator token get the same 409. Wave 5 decides where a mirrored
write goes.

The ticket shape is the contract's, with the dependency fields (`parentId`,
`dependsOn`, `children`, `blocked`). `blocked` is true when any `dependsOn` ticket
is not `done`, or no longer resolves. `triageVerdict` is JSON `null` until a
verdict is set. This wave has no verdict writer.

A comment never changes `status`, `waitingOn`, `triageVerdict` or `title`. A move
to the status the ticket already has writes nothing.

Every POST honours `Idempotency-Key`. The same key and the same request answer
the stored status and body, and write nothing more. The same key with another
request is 409 `{"error":"idempotency_key_reused"}`.

The list is a page: at most `hosted_board.list_page_max` rows (500). When more
wait, `nextCursor` is the last row's id. Today's lanes read the first page only.
So a board with more than 500 open tickets shows its 500 newest to triage.

## Screens

The console (Mission Control) shows a hosted board. The browser never holds a
board token.

| Screen | What it does |
|---|---|
| `/board/<project>` | Reads `GET boards`, then the first page of `GET boards/<b>/tickets`. A dense sortable table: STATUS, KEY, TITLE, ASSIGNEE, TURN, VERDICT, SOURCE, AGE. Filters for status, turn, source and a text find. NEW TICKET opens a modal (title, description, type, priority, parent, depends on). LOAD MORE reads the next page. The sort and filters cover the loaded rows only, and a line says so when more pages wait. No board: an empty state names the token command. |
| `/t/<KEY>?project=<project>` | For a hosted project, the ticket page shows the thread, a comment composer, MOVE, SET TURN and ASSIGN (person or agent) or UNASSIGN. A mirrored ticket shows its 409 reason next to the control. Every key in the board list links here. |
| `/kanban` | A hosted project's pane reads the hosted route, not the tickets snapshot. Its OPEN BOARD button goes to `/board/<project>`. |

A project is hosted when its connection adapter is `board` and its
`board_api_prefix` starts with `/api/hosted-board/` (`console-ui/src/lib/hosted-board.js`
`isHostedProject`). Any other project keeps the screens it had.

The browser calls the same-origin Pages Function
`console-ui/functions/api/hosted-board/[[path]].js`. It checks the console
session, sends only GET and POST, refuses a write from a QA session, needs an
`Idempotency-Key` on every POST, and forwards to the jobs worker with the
operator token. It never forwards the browser's cookie.

Set this Pages env var on the console Pages project, in production and in
preview:

| Var | Value |
|---|---|
| `HOSTED_BOARD_OPERATOR_TOKEN` | the token that `bin/jobs-client.sh hosted-board-token issue --operator` prints |

If the var is not set, every `/api/hosted-board/*` call answers 503
`hosted board not configured: HOSTED_BOARD_OPERATOR_TOKEN`.

## Knobs and retention

Settings rows (the code default is in brackets):

| Key | What |
|---|---|
| `hosted_board.list_page_max` [500] | rows on one list page |
| `hosted_board.title_max_chars` [300] | longest title |
| `hosted_board.description_max_chars` [20000] | longest description |
| `hosted_board.comment_max_chars` [5000] | longest comment |
| `hosted_board.depends_on_max` [50] | ids in one `dependsOn` |
| `hosted_board.create_retries` [3] | tries when two creates take one ticket number |
| `retention.hosted_board_events.days` [180] | days an event row is kept |
| `retention.hosted_board_idem.days` [180] | days an Idempotency-Key answer is kept |

The hourly retention lane (`bin/d1-retention.sh`, `POST /api/retention/run`)
deletes events and Idempotency-Key rows past their window.
`retention.dry_run` applies. Tickets and comments are never deleted. They
archive by `archived_at`.
Outgoing webhooks and the inbound PR link: [HOSTED-BOARD-WEBHOOKS.md](HOSTED-BOARD-WEBHOOKS.md).

## Where it lives

- Schema: `worker/jobs/schema.d/202611040340-bh-8918-hosted-board.sql`. The
  header names the index of each query.
- Routes: `worker/jobs/src/routes/hosted-board.js` (open, own token check) and
  `worker/jobs/src/routes/hosted-board-admin.js` (gated).
- Shared SQL, auth, knobs and shapes: `worker/jobs/src/lib/hosted-board.js`.
- Retention: `worker/jobs/src/routes/retention.d/bh-8918-hosted-board.js`.
- Token command: `bin/jobs-client.d/bh-8918-hosted-board-token.sh`.
- Screens (BH-8919): `console-ui/src/screens/Board.js`,
  `console-ui/src/screens/board/{list-view,create-modal,ticket-actions}.js`,
  `console-ui/src/lib/hosted-board.js`, the hosted pane in
  `console-ui/src/screens/Kanban.js`, and the proxy
  `console-ui/functions/api/hosted-board/[[path]].js`.
- Members, roles, invites and the member session (BH-8920, wave 3):
  [HOSTED-BOARD-MEMBERS.md](HOSTED-BOARD-MEMBERS.md).
- Seams for later waves (empty): `worker/jobs/src/routes/hosted-board-intake.js`,
  `console-ui/src/screens/board/intake.js`,
  `bin/hosted-board-intake.sh` (lane `board-intake`, no cron line).
- Product names are checked by the name guard (`bin/name-guard.py`, see
  [PRODUCT-BOARD-PROVENANCE.md](PRODUCT-BOARD-PROVENANCE.md)).
