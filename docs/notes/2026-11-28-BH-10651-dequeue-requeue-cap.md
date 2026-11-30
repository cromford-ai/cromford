# BH-10651: dequeue-watch requeue cap, backoff and dead-letter

Doc: CUSTODY

## What changed

- dequeue-watch requeues one PR at most `DEQUEUE_WATCH_REQUEUE_MAX` times (default 3), counted across heads.
- Two requeues of one PR are at least `DEQUEUE_WATCH_REQUEUE_BACKOFF_S` apart (default 600 s). The first requeue does not wait.
- The dequeue after the last requeue does not requeue. It:
  1. sets the ticket's custody row to `state=ejected`, `next_action=dead_letter`;
  2. sends ONE critical alert, id `dequeue-dead:<slug>#<n>`;
  3. sets the dequeue-watch action row to `hold`, `done`, note `dead-letter: <n> requeues spent`.
- A later dequeue of a dead-lettered PR sets its action row `done` with the note `dead-letter (already)`. It sends no alert, writes no custody row and does not requeue.
- The new code is `bin/lib/dequeue-watch/requeue-cap.sh` (`dqw_rq_gate`, `dqw_rq_spend`, `dqw_rq_dead`, `dqw_rq_deadletter`). `bin/lib/dequeue-watch/act.sh` sources it and calls it from `dqw_act`, `_dqw_requeue` and `dqw_mainred_recheck`.
- The custody vocabulary (`CUSTODY_ACTIONS`, `worker/jobs/src/routes/custody.js`) has the new word `dead_letter`: no automatic action.

## Where the count lives

The count is a token in `ticket_custody.last_evidence` of the PR's ticket row (the ticket key comes from the head branch, `ticket/<p>-<n>[-r<k>]`). There is no new table and no new column.

    dqw-requeue pr=<num> n=<int> head=<sha40> at=<epoch>[ dead-letter]

The count is per PR. A token for another PR number of the same ticket counts as no token: a new PR on the ticket starts at 0, and another PR's dead-letter does not stop it.

Each requeue is one `custody claim <P> <KEY> dequeue-watch in_queue wait --pr <n> --lease-s 1`. The count is written BEFORE the requeue. A count that is not written is no requeue (action row `failed`, note `requeue count could not be written (rc N)`). The lease is 1 s: the row keeps the count, not a hold, so a person's claim is never refused by dequeue-watch.

## The decision (dqw_rq_gate)

| Row | Result |
|---|---|
| `DEQUEUE_WATCH_REQUEUE_MAX=0` | requeue, no custody read or write (the behaviour before this change) |
| head branch is not a ticket branch (`mac/...`) | requeue, not bounded, log `no ticket branch, requeue cap not applied` |
| custody read fails | nothing this tick (outcome `unread`) |
| another lane holds the row on a live lease | nothing this tick (outcome `deferred`) |
| no row, a settled row, a row with no token, or a token of another PR | requeue, count 1 |
| token n < MAX, inside the backoff | nothing this tick (outcome `deferred`, log `requeue backoff (<n> of <MAX>)`) |
| token n < MAX, past the backoff | requeue, count n+1 |
| token n >= MAX | dead-letter and the one alert |
| `dead_letter`, same head, or new head with no standing verdict | `dead-letter (already)` |
| `dead_letter`, new head with a standing lead MERGE or MERGE-WITH-NOTES | requeue, count starts at 1 (log `cleared by lead MERGE`) |
| `dead_letter` with no token of this PR (a person dropped it) | requeue, count starts at 1 |
| token ends ` dead-letter`, `next_action` is not `dead_letter` (a person set another word) | requeue, count starts at 1 (log `cleared by a custody write`) |

Failure paths. A dead-letter write that fails: action row `failed`, no alert; the next dequeue tries again. A dead-letter that is written but whose alert fails: action row `failed` (`dead-letter written, alert not sent`), so the watchdog pages the head. A requeue whose count is written but whose Mergify call fails: the count stays spent, the action row is `failed`.

A deferral claims no action row, so the next tick tries again. If it lasts past `DEQUEUE_WATCH_UNOWNED_MIN`, the watchdog pages.

In observe mode (`DEQUEUE_WATCH_ACT=0`) the gate is read, nothing is written, and the log says `WOULD_REQUEUE` or `WOULD_DEAD_LETTER`.

The main-red path: the `main-red-wait` row note is now `verdict=<WORD> ticket=<KEY>`. `dqw_mainred_recheck` reads `ticket=` and runs the same gate. A row written before this change has no `ticket=`: it requeues without the bound, and the log says `no ticket in the row note, requeue cap not applied`.

## Knobs

| Knob | Default | Settings row | 0 means |
|---|---|---|---|
| `DEQUEUE_WATCH_REQUEUE_MAX` | 3 | `lane.dequeue-watch.dequeue_watch_requeue_max` | no bound (kill switch) |
| `DEQUEUE_WATCH_REQUEUE_BACKOFF_S` | 600 | `lane.dequeue-watch.dequeue_watch_requeue_backoff_s` | no wait |

A value that is not a whole number in range uses the default and sends one warn `dqw-knob:<NAME>`.

Turn the bound off: `bin/harness-ctl.sh set dequeue-watch DEQUEUE_WATCH_REQUEUE_MAX 0`.

## How a person clears a dead-letter

Run, on the hub:

    bin/jobs-client.sh custody claim <project> <KEY> operator ejected wait --lease-s 1 --evidence "dqw cleared by a person"

The claim sets `next_action=wait`. That alone clears it, even if the evidence text keeps the old token. The next dequeue of the PR requeues it, and the count starts at 1.

## Known interactions

- The custodian (BH-9554 C1) is not built. When it is, it must treat `dead_letter` as no action.
- A later lane that writes custody evidence on the same ticket drops the token, and the count goes back to 0. That lane must keep the token, or this bound resets.
- A rebuild branch (`ticket/bh-77-r2`) uses the same custody row as `ticket/bh-77`.
- The worker change (`dead_letter` in `CUSTODY_ACTIONS`) must deploy before the first dead-letter write is accepted. Until then a dead-letter write is a 400: the action row is `failed`, no alert is sent, no requeue happens, and the watchdog pages the head.
