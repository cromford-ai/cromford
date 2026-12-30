# Hosted board

The jobs worker (`worker/jobs`) can serve the Board API for a project that has
no product board of its own. The API is the contract in
[BOARD-API-CONTRACT.md](BOARD-API-CONTRACT.md). The harness lanes read it through
the existing in-app board path, the same way they read any app's board.

Wave 1 of BH-7913 (BH-8918) added the API, its tokens, and a name guard. Wave 2
(BH-8919) added the Mission Control screens: see "Screens" below. Wave 5
(BH-8922) copies a connected tracker into the board: see "Mirror a connected
tracker" below.

## Connect a project: the three rows

| Where | Row | Value |
|---|---|---|
| `fleet.conf` column 4 | the board prefix | `/api/hosted-board/<project>` |
| settings | `tracker_adapter.<project>` | `board` |
| `env/<project>.env` | `<P>_API_BASE` and `<P>_INTERNAL_API_TOKEN` | the jobs worker origin, and the token from the command below |

`<P>` is the project name in capitals, with `-` written as `_`. It must be letters
and underscores only (BOARD-API-CONTRACT.md, "Authentication").

A project whose tickets live in a connected tracker does not need these three
rows to show its board. Turn on the mirror instead. The three rows come after an
adopt.

## Mirror a connected tracker

A connected tracker is one that `docs/connecting-a-board.md` sets up. The lane
`board-intake` copies its tickets and comments into the hosted board, and sends
the comments, moves and turns that people make there. The mirror is off for each
project until you turn it on.

1. Make sure that the connection works: `bin/connection-probe.sh <project>`.
2. Turn on the mirror:

   ```bash
   bin/jobs-client.sh setting-set tracker_mirror.<project> 1
   ```

3. Wait for the next tick (10 minutes at most), or run
   `bin/hosted-board-intake.sh <project>` on the box that owns the project.
4. Read the last line for the project in `logs/board-intake.log` on that box.
   `ok=1` is a good tick. `left=<n>` is the number of tickets that the next ticks
   read.
5. Open KANBAN, then BOARDS, then OPEN BOARD of the project.

| `tracker_mirror.<project>` | Meaning |
|---|---|
| no row, or any other value | off. No tracker call. The copied tickets stay readable. Writes answer 409. Open writes wait. |
| `1` | on |
| `adopted` | over. The adopt action writes it. Do not set it by hand. A later change of the row does not start the mirror again: a tick answers 409 `adopted`. While the row is not `adopted`, NEW TICKET answers 409, so set it back to `adopted`. |

What a tick does:

- It copies the tickets that the harness reads, which are the tickets with the
  build label. The first copy takes the open tickets, later ticks take each
  change. The tracker owns every field of a mirrored ticket.
- A key is the tracker's own key. For a tracker that has numbers only, it is the
  board prefix and the number.
- A status is found in this order: the project's own status map reversed, then the
  usual names (To Do, In Progress, In Review, Done), then open is `todo` and
  closed is `done`. The ticket page also shows the tracker's own status name.
- A ticket or a comment that is deleted in the tracker keeps its copy.
- An internal comment of the tracker is internal on the board, so members do not
  see it.
- It makes no webhook delivery and no board event.

The lane runs on the box that owns the project, because the tracker credentials
are there. One tick holds a lease on the board row, so two ticks never overlap.
Three failed ticks in a row send one alert, `board-intake-<project>`. The first
good tick closes it. The board shows the last error.

These start no tick, and the log line says why: `no_key_prefix` (set
`ticket_key_prefix` in the project registry), `has_hosted_tickets` (the board has
tickets of its own), `source_changed` (the board is a mirror of another tracker),
`board_archived`. The board screen does not show them.

### Writes on a mirrored ticket

A comment, a move or a turn is recorded, then sent. The route answers 202 with
the unchanged ticket and `write: {id, verb, status: "pending"}`. The lane makes
one call to the tracker, reads the ticket again and stores what it read. The
ticket on the board changes only then.

| State | Meaning | Next |
|---|---|---|
| `pending` | not sent | the wake starts the lane; the 10-minute tick is the fallback |
| `sending` | the call started | if the lane stopped here, the next tick reads the ticket and never calls again |
| `sent` | the tracker took it | the next tick reads the ticket again |
| `done` | read back | deleted after 90 days |
| `failed` | not done, with a reason | send it again from the ticket page; that is a new write |

A comment starts with the line `<name> wrote on the board:`, because the tracker
shows the harness account as the author. The triage gate reads that line, so the
comment starts triage as a comment of a person does
(`bin/lib/board-relay.sh`).

HOLD, RESUME and ABANDON typed on the board do nothing for a mirrored ticket.
Write them in the tracker. A hidden tag (`<!-- … -->`) is sent as text, `< !-- … -->`.

On GitHub a comment is posted only as the harness App. If the App cannot post in
the repository, the write is `failed` with "the harness App cannot post in this
repository", and nothing is posted. A move does not need the App.

These answer 409 with a reason, and record nothing:

- any assign;
- a turn, when the tracker has no turn field or the project has not set one;
- a move to a status that the tracker does not have (a tracker with only open and
  closed takes `todo` and `closed`);
- an internal comment, because it would be public in the tracker;
- a move or a turn while one of the same kind is open on the ticket (`write_pending`);
- any write while the mirror is off, or on a ticket of another source;
- NEW TICKET, until the project is adopted. Create the ticket in the tracker.

A write with no `Idempotency-Key` is 400 `idempotency_key`.

### Adopt

Adopt makes the board the owner of the tickets and ends the mirror. It is one
way. The tracker is not changed. Each ticket keeps its external id and URL in the
database; the board no longer shows the link.

1. Set the row `hosted_board.adopt_enabled` to `1`.
2. On `/board/<project>`, press ADOPT and confirm. Only the operator can. Or send
   `POST /api/hosted-board/<project>/adopt` with an operator token.
3. Set the connection settings that the answer lists (`remaining`). They are the
   rows of "Connect a project" that are not set. Until then the triage and build
   lanes still read the tracker. WHAT IS LEFT TO SET shows the list again, while
   the row of step 1 is `1`.
4. When the list is empty, set `hosted_board.adopt_enabled` back to `0`.

A 409 changes nothing and says why:

| `error` | Meaning |
|---|---|
| `adopt_disabled` | the row of step 1 is not `1` |
| `not_mirrored` | the project was never mirrored |
| `mid_tick` | a tick is running; `until` is the end of its lease |
| `writes_open` | a write is not finished. Turn the mirror on and let the lane send it |
| `first_copy` | the first copy is not complete, so tickets would be missing |

A second adopt answers 200 with `already: true`.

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
| `POST /adopt` | 200 `{adopted, tickets, remaining}`. The operator only. See "Adopt" |

A mirrored ticket is one whose `source` is not `hosted`. Its comment, move and
turn routes answer 202 with a recorded write, or 409 `{"error", "reason"}`: see
"Writes on a mirrored ticket". A 409 stores no Idempotency-Key answer, no event
and no change. The system token and the operator token get the same answers.
`GET /tickets/{id}` of a mirrored ticket also has `externalStatus` and `writes`
(`[{id, verb, status, error, createdAt}]`, newest first). `GET /boards` of a
mirrored project also has `mirror: {source, state, lastOkAt, error}`.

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
| `/board/<project>` | Reads `GET boards`, then the first page of `GET boards/<b>/tickets`. A dense sortable table: STATUS, KEY, TITLE, ASSIGNEE, TURN, VERDICT, SOURCE, AGE. SOURCE links to the ticket in its tracker. A mirrored board has a line with its source, its last copy and its last error, and the ADOPT button for the operator. Filters for status, turn, source and a text find. NEW TICKET opens a modal (title, description, type, priority, parent, depends on). LOAD MORE reads the next page. The sort and filters cover the loaded rows only, and a line says so when more pages wait. No board: an empty state names the token command. |
| `/t/<KEY>?project=<project>` | For a hosted project, the ticket page shows the thread, a comment composer, MOVE, SET TURN and ASSIGN (person or agent) or UNASSIGN. A mirrored ticket shows the tracker's own status and each write that is waiting or failed, with REFRESH. A refused write shows its reason next to the control. Every key in the board list links here. |
| `/kanban` | A hosted project's pane reads the hosted route, not the tickets snapshot. Its OPEN BOARD button goes to `/board/<project>`. |

A project is hosted when its connection adapter is `board` and its
`board_api_prefix` starts with `/api/hosted-board/`, or when its mirror is on or
adopted (`console-ui/src/lib/hosted-board.js` `isHostedProject`). Any other project keeps the screens it had.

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
| `tracker_mirror.<project>` [off] | the mirror switch |
| `hosted_board.adopt_enabled` [0] | the adopt switch |
| `hosted_board.intake_lease_s` [300] | seconds a tick holds the board; each stored ticket extends it |
| `hosted_board.intake_overlap_s` [60] | seconds that two lists overlap |
| `hosted_board.intake_stale_hours` [24] | an open ticket that was not read for this long is read again |
| `hosted_board.intake_stale_reads_max` [10] | such reads in one tick |
| `hosted_board.tracker_writes_shown` [10] | writes on the ticket page |
| `hosted_board.tracker_error_max_chars` [300] | stored length of a tracker error |
| `retention.hosted_board_tracker_writes.days` [90] | days a finished write is kept |
| `lane.board-intake.board_intake_reads_max` [60] | tickets read in one tick |
| `lane.board-intake.board_intake_list_max` [1000] | rows of one list, for a tracker whose list is paged by the harness |
| `lane.board-intake.board_intake_apply_max_bytes` [100000] | size of one request that stores a ticket |
| `lane.board-intake.board_intake_alert_after` [3] | failed ticks in a row before the alert |
| `lane.board-intake.board_intake_gh_timeout_s` [30] | time limit of one REST request to the code host |

The hourly retention lane (`bin/d1-retention.sh`, `POST /api/retention/run`)
deletes events, Idempotency-Key rows and finished writes past their window. An
open write is never deleted.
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
- Mirror (BH-8922, wave 5): the lane `bin/hosted-board-intake.sh` with
  `bin/lib/hosted-board-intake.sh`, its cron line
  `cron/lanes/791-board-intake.cron`, its wake `bin/lib/wake-class-board-intake.sh`
  and its registry entry `catalog/lanes.d/board-intake.json`. The gated tick
  routes `POST /api/hosted-board-intake/<project>/{begin,diff,apply,write,end}`
  and the adopt route: `worker/jobs/src/routes/hosted-board-intake.js`. SQL and
  rules: `worker/jobs/src/lib/hosted-board-intake.js`. What each tracker can do:
  `worker/jobs/src/lib/tracker-mirror-sources.js`. Schema:
  `worker/jobs/schema.d/202612292241-bh-8922-hosted-board-intake.sql` and
  `worker/jobs/src/lib/core.d/bh-8922-hosted-board-intake.js`. Screen parts:
  `console-ui/src/screens/board/intake.js`. Off for a box:
  `flags/lane-off-board-intake`.
- Product names are checked by the name guard (`bin/name-guard.py`, see
  [PRODUCT-BOARD-PROVENANCE.md](PRODUCT-BOARD-PROVENANCE.md)).
