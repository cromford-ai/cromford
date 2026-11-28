# Human gates: review dates

owner: BH-9559.5

A `hold` label, or a `parked` label with no date, stops work on a ticket with no
end. Since BH-9581 each one gets a review date, and at that date the harness
asks again once. The harness never removes the label.

## The lane

`bin/human-gate-reask.sh` runs hourly on the hub
(`cron/lanes/782-human-gate-reask.cron`, registry
`catalog/lanes.d/human-gate-reask.json`, off switch
`flags/lane-off-human-gate-reask`). `human_gate.reask.enabled=0` stops it
before any read. Each tick:

1. For each issues-board project in `fleet.conf` with a key prefix: read the
   open issues and PRs with the label `hold`, and with the label exactly
   `parked`. A dated `parked-until-*` label is not read.
2. A new item gets one gate (lane and reason `hold` or `parked`, default
   `keep the hold`), then its first review date:
   `POST /api/human-gates/review-date` sets `review_at = now +
   human_gate.hold_review_days` (7) only when the gate has none. A marker in
   `state/human-gate-reask/<project>/` stops the next tick from asking again.
   An item that lost its label (or was closed) gets
   `POST /api/human-gates/close`: its open gate moves to `answered` with
   `answered_by` NULL and the answer `closed: <why>`, and nothing is
   released. Then its marker goes. A failed close keeps the marker for the
   next tick. A full page of 100 labelled items closes nothing that tick. At most
   `human_gate.reask_max_per_tick` new items per tick.
3. `GET /api/human-gates/reask-due` lists open hold and parked gates whose
   review date is past. For each it reads the issue first. If the label is
   gone or the issue is closed, `POST /api/human-gates/close` and no comment.
   Else one ticket comment that asks again (as the App), then
   `POST /api/human-gates/reasked`, which stamps `asked_again_at`
   and moves `review_at` one window forward. A second call in the same window
   changes nothing. A failed comment: no `/reasked`, the next tick asks again.

A person removes the label when the reason is gone; the next tick closes the
gate. The thread intake of `bin/human-gate-sweep.sh` does not read hold or
parked gates, so an `ANSWER:` comment never closes one. A console answer
`Gate g-<id> ...` keeps the gate open and moves its review date one window
(see [digest-and-replies.md](digest-and-replies.md)). HOLD and parked gates
are never defaulted ([defaults.md](defaults.md)).
