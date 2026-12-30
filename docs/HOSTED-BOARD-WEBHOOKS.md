# Hosted board webhooks

BH-8923 (wave 6 of BH-7913). The hosted board ([HOSTED-BOARD.md](HOSTED-BOARD.md))
sends signed webhooks out when a ticket changes. It also reads GitHub
`pull_request` deliveries and links a PR to a ticket when the PR names the
ticket key.

## Outgoing webhooks

### Manage a subscription

On a box that holds `HARNESS_SECRET` and `JOBS_URL`:

```bash
bin/jobs-client.sh hosted-board-webhook add <project> <https url> [events,csv]
bin/jobs-client.sh hosted-board-webhook list <project>
bin/jobs-client.sh hosted-board-webhook test <project> <id>
bin/jobs-client.sh hosted-board-webhook deliveries <project> <id> [limit]
bin/jobs-client.sh hosted-board-webhook revoke <project> <id>
```

1. `add` prints `added <id>` and the signing secret, once. Nothing else keeps
   the secret. Store it in the receiver.
2. The events default to `*` (all). `*` cannot sit beside another name.
3. The URL must be `https`, with no user info, no IP literal and no
   `localhost` host. Else rc 1 with the reason.
4. A project has at most `hosted_board.webhooks_per_project_max` (20) live
   subscriptions. Over the cap: rc 9. `list` shows every live subscription,
   then the newest revoked ones (at most the same number).
5. `test` sends one signed `ping` now. It is never retried and never alerted.
   If the receiver does not answer in time, it prints `failed`.
6. `revoke` stops the subscription and cancels its pending deliveries.

rc: 0 done, 2 usage or not found, 9 conflict, 1 anything else.

The routes are `/api/hosted-board-webhooks/p/<project>[/<id>/revoke|test|deliveries]`
and, for the hub lane, `POST /api/hosted-board-webhooks/drain` and
`POST /api/hosted-board-webhooks/dead-alerted` `{ids}`
(`worker/jobs/src/routes/hosted-board-webhooks.js`). Only `HARNESS_SECRET`
opens them. A hosted-board token never does. `deliveries` answers at most
`hosted_board.deliveries_list_max` (100) rows, newest first, with no payload.

### Events

| Event | When | `data` |
|---|---|---|
| `created` | a ticket is created | `{key}` |
| `commented` | a comment is added | `{commentId}` |
| `moved` | the status changes | `{from, to}` |
| `turned` | `waitingOn` changes | `{from, to}` |
| `assigned` | the assignee changes | `{kind, id}` |
| `pr_linked` | a PR names the ticket (see below) | `{pr, number, action, keyword}` |
| `ping` | `test` only | |

### The request

`POST <url>`, body JSON:

```json
{"id":"<delivery id>","event":"moved","project":"<project>","ticketId":"<id>",
 "ticketKey":"ACME-12","at":"<ISO time>","data":{"from":"todo","to":"in_progress"}}
```

Headers:

| Header | Value |
|---|---|
| `X-Hosted-Board-Delivery` | the delivery id, `<webhook id>:<event id>` |
| `X-Hosted-Board-Event` | the event name |
| `X-Hosted-Board-Timestamp` | Unix seconds of the send |
| `X-Hosted-Board-Signature` | `sha256=<hex>` |
| `Content-Type` | `application/json` |

### Verify a delivery (the receiver's recipe)

1. Read the raw request body as bytes. Do not parse and re-serialize it first.
2. Read `X-Hosted-Board-Timestamp`. If it is more than 300 seconds from your
   clock, refuse the request.
3. Compute HMAC-SHA256 with the subscription secret as the key, over the
   string `<timestamp>.<delivery id>.<raw body>`. The delivery id is the
   `X-Hosted-Board-Delivery` header.
4. Write the result as lowercase hex.
5. Compare it, in constant time, with the hex after `sha256=` in
   `X-Hosted-Board-Signature`. If they differ, refuse the request.
6. Dedupe on `X-Hosted-Board-Delivery`. The same delivery can arrive more than
   once (see "Retries").
7. Answer 2xx.

Node example:

```js
import { createHmac, timingSafeEqual } from 'node:crypto';
function verifies(secret, headers, raw, nowS = Math.floor(Date.now() / 1000)) {
  const ts = headers['x-hosted-board-timestamp'];
  const id = headers['x-hosted-board-delivery'];
  const sig = String(headers['x-hosted-board-signature'] || '');
  if (!sig.startsWith('sha256=') || Math.abs(nowS - Number(ts)) > 300) return false;
  const want = createHmac('sha256', secret).update(`${ts}.${id}.${raw}`).digest('hex');
  const got = sig.slice('sha256='.length);
  return got.length === want.length && timingSafeEqual(Buffer.from(got), Buffer.from(want));
}
```

`worker/jobs/test/hosted-board-webhooks.bh-8923.test.js` (W1) runs this recipe
against a real send.

### Retries, dead and the alert

- Only a 2xx is delivered. A 3xx (redirects are not followed), 4xx, 5xx, a
  network error or a timeout (`hosted_board.webhook_timeout_ms`, 10 s) is a
  failure.
- After failure n (1 to 5) the next try is `base x factor^(n-1)` seconds
  later: 60, 240, 960, 3840, 15360 s with the seeded rows.
- The 6th failure (`hosted_board.webhook_max_retries` + 1) marks the delivery
  `dead`. The hub lane `bin/hosted-board-deliver.sh` writes one alert line,
  id `hosted-board-webhook-dead-<delivery id>`, then confirms it
  (`alerted_at`). Each drain names a dead delivery until it is confirmed, so a
  lost answer loses no alert.
- The lane drains every minute, at most `hosted_board.webhook_drain_max` (50)
  rows a drain. A drain claims a row for `hosted_board.webhook_claim_s`
  (120 s) and sends the rows in waves of `hosted_board.webhook_send_parallel`
  (6). A wave that cannot end inside the claim does not start. Its rows go out
  after the claim ends. A send that never returns is sent again after that. So delivery is
  at least once: dedupe on the delivery id.
- The lane waits `HOSTED_BOARD_WEBHOOK_TIMEOUT_S` (130 s) for the drain's
  answer. Keep it above `hosted_board.webhook_claim_s`.
- A revoked subscription's pending rows are cancelled and never sent.
- Delivery rows are deleted after `retention.hosted_board_deliveries.days`
  (30) by the hourly retention lane.

Off: `bin/harness-ctl.sh off hosted-board-deliver`. This also stops the waiting
ticket moves of the inbound PR link (steps 3 and 6 of "What happens"). They run
when the lane is on again.

## Inbound PR link

A GitHub `pull_request` delivery to `POST /webhooks/github` for a repo whose
project is hosted (fleet.conf column 4 is `/api/hosted-board/<project>`) is read
for ticket keys.

### Keywords

A line in the PR title or body: `<keyword> <KEY>[, <KEY>...]`, with an
optional `:` after the keyword. Case does not matter.

| Keyword | Links | Moves the ticket |
|---|---|---|
| `Fixes`, `Fixed`, `Closes`, `Closed` | yes | yes |
| `Refs` | yes | no |

- A key is `<PREFIX>-<n>`, n from 1. `Fixes acme-12` reads as `ACME-12`.
- Not read: `Closes #12`, a URL, `Prefixes ACME-12`, `ACME-12x`, `ACME-0`, a key
  in a fenced code block, a key in an HTML comment.
- A key of another project, a key with no ticket and an archived ticket are
  ignored.
- Only a hosted ticket (`source = 'hosted'`) is linked. A mirrored ticket key
  is ignored like a key with no ticket: no comment, no event, no move (A12).
  The tracker owns a mirrored ticket, so the link writes nothing to it. After an
  adopt the ticket is hosted, and a PR links it.
- At most `hosted_board.pr_link_keys_max` (10) keys a PR.

### What happens

| PR action | Comment | Event | Move |
|---|---|---|---|
| opened, reopened, ready for review, edited while open | `PR: <url>`, once (`Refs`: `Refs PR <owner/repo>#<n>`) | `pr_linked` | to `review` (or `in_progress` when the review probe holds) |
| closed and merged | none | `pr_linked` | to `done` |
| closed, not merged | none | none | none |

1. The worker writes the comment and the event. It never moves a ticket.
   The `Refs` comment holds no PR URL, because `bin/merged-ticket-advance.sh`
   moves a ticket on a comment that holds one.
2. For a moving keyword it writes one wake, kind `hosted-board-pr`.
3. The hub wake loop runs `bin/hosted-board-pr-link.sh <project> <KEY> <n> <opened|merged>`
   (at most `WAKE_HOSTED_BOARD_PR_MAX` (10) a drain). A move over the cap waits
   in `state/hosted-board-pr-deferred/`, and the delivery lane makes it on its
   next run. With the cap at 0 no move is made or queued. If the open and the merge
   of one PR are in the same drain, it runs the merge only.
4. That script runs `bin/board-closeout.sh` in pr-link mode. The close-out is
   the only mover.
5. Each (repo, PR, opened or merged, KEY) is processed once. A redelivery, a
   new delivery id for the same action, or an edit after the open writes
   nothing. An edit from `Refs` to `Fixes` is new: it moves the ticket.
6. If production is red at the merge, the move waits in
   `state/hosted-board-pr-deferred/` on the hub. The delivery lane tries it
   every minute, and it runs after the next green deploy.
7. A close-out that fails, or whose move is refused or times out, writes one alert line, id
   `hosted-board-pr-<project>-<KEY>-<n>-<action>`. No retry.
8. If the database write of a link fails, the worker tries it once more. If that
   fails too, it logs one warning and the link is lost until GitHub sends
   another matching delivery (redeliver it, or edit the PR while it is open).

## Where it lives

- Schema and knob rows: `worker/jobs/schema.d/202612250705-bh-8923-hosted-board-webhooks.sql`.
- Send, sign, drain: `worker/jobs/src/lib/hosted-board-webhooks.js`.
- Routes: `worker/jobs/src/routes/hosted-board-webhooks.js`.
- PR link: `worker/jobs/src/lib/hosted-board-pr-link.js`, `bin/lib/wake-class-hosted-board-pr.sh`,
  `bin/hosted-board-pr-link.sh`.
- Drain lane: `bin/hosted-board-deliver.sh`, `cron/lanes/790-hosted-board-deliver.cron`.
- Operator verb: `bin/jobs-client.d/bh-8923-hosted-board-webhook.sh`.
- Retention: `worker/jobs/src/routes/retention.d/bh-8923-hosted-board-deliveries.js`.
