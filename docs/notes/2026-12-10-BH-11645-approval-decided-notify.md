# BH-11645 — the board's `approval.decided` notify (BH-9887 scope 3)

Doc: MERGE-CONDUCTOR

## The defect

BH-9900 takes the client's answer from the product board with a poll: the
conductor fragment asks the jobs worker once per withheld head per
`client_approval_board.poll_s`. The board's notify call, the second trigger
that BH-9887 scope 3 names, did not exist. A client approval waited for the
next poll.

## The change

1. Jobs worker, `POST /webhooks/board` (`worker/jobs/src/routes/board-webhooks.js`,
   BH-10421) accepts `change: "approval.decided"`. That change writes one wake
   row of kind `client-approval` (not `issue`), key = `ticket_key`, event
   `board.approval.decided`. Every other check of the receiver stays: the HMAC
   over `<delivery>.<raw body>`, the max age, `actor_kind` human, the route
   row, and the delivery dedupe in one batch. Every other change still writes
   kind `issue`.
2. Hub, `bin/wake-loop.sh`. The armed hub claims every repo's
   `client-approval` rows. Every box acks the row. No box starts a triage from
   it, and it is never an `unknown kind`.
3. Hub, wake class `client-approval` (`bin/lib/wake-class-client-approval.sh`,
   armed by default; `flags/wake-lanes-off` disarms it). It launches
   `bin/client-approval-notify.sh <project> <ticket_key>` once per pair per
   drain, cooled per pair (`ca-notify-<project>-<key>`, `WAKE_COOLDOWN_S`), at
   most `WAKE_CLIENT_APPROVAL_MAX` per drain.
4. Hub, `bin/client-approval-notify.sh`. It reads the C0 switch row
   `client_approval_board.<owner>.<name>` first (not `on`: one log line,
   nothing asked). It finds the open C0 markers of that ticket (ticket id equal
   with case ignored, no `close`, status `done|sent`, take not terminal) and
   runs `bin/client-approval-take.sh` with `CA_TAKE_NOTIFY=1` for at most
   `client_approval_board.notify_max_heads` of them, newest first.
5. `bin/client-approval-take.sh` with `CA_TAKE_NOTIFY=1` ignores `poll_s` for
   that one run. The lock, the terminal takes, `absent_recheck_s`, the worker
   request, the publish and the hold comment do not change.

The box still asserts nothing. The notify only makes the box ask the worker
sooner. The worker reads the board itself before it writes a row (BH-9900). A
lost notify costs nothing: the conductor poll still runs.

## The board contract

The board sends the BH-10421 delivery with the new change word:

- Headers: `X-Board-Delivery: <id>` (a resend carries the same id) and
  `X-Board-Signature: sha256=<hex HMAC-SHA256 of "<X-Board-Delivery>.<raw body>">`
  keyed on `BOARD_WEBHOOK_SECRET`.
- Body: `{"board": "<board>", "ticket_key": "<the ticket id of the C0 approval
  request>", "change": "approval.decided", "sent_at": "<ISO time>",
  "actor_kind": "human"}`.
- `ticket_key` must be the id the C0 request posted to
  `tickets/<id>/approval-requests` (the marker's `ticket_id`), and must match
  `^[A-Za-z0-9._-]{1,48}$`.

## Knobs

| Knob | Default | Where |
|---|---|---|
| `WAKE_CLIENT_APPROVAL_MAX` (row `lane.wake-loop.wake_client_approval_max`) | 5 launches per drain, 0 = none | `catalog/lanes.d/wake-loop.knobs.d/WAKE_CLIENT_APPROVAL_MAX.json` |
| `client_approval_board.notify_max_heads` | 3 heads per notify | `worker/jobs/schema.d/202612110003-bh-11645-client-approval-notify-seed.sql`, fallback `CA_NOTIFY_MAX_HEADS_DEFAULT` |
| `WAKE_COOLDOWN_S` | 120 s per (project, key) | the wake loop's existing cooldown |

## Operator step

The route row `webhook_route.board.<board>` and the worker secret
`BOARD_WEBHOOK_SECRET` already exist for BH-10421. The board (TK-805) must
send the change word `approval.decided` when a client approves or holds.

## Probe

On the hub, after a board approval:

```bash
grep 'client-approval notify' /root/harness/logs/wake-loop.log | tail -3
grep 'notify ' /root/harness/logs/client-approval.log | tail -3
```

`launched` and `asked N of M` are STARTED only. The answer is the take
script's existing `approved` or `hold` line, written after the worker answer.

## Tests

- `worker/jobs/test/board-webhook-approval.bh-11645.test.js` (A1-A7)
- `tests/wake-loop-client-approval.bh-11645-test.sh` (S1-S8, mutants M1-M3)
- `tests/client-approval-notify.bh-11645-test.sh` (N1-N12, D1, mutants M1-M3)
