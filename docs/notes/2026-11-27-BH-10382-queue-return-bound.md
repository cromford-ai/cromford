BH-10382: a bound on a PR that keeps leaving the merge queue

Doc: MERGE-CONDUCTOR

Refs #10382 (the rest of #10201). Hotfix.

## The defect

BH-10201 (PR #10232) put each leave of the merge queue on record in one
jobs-ledger row (kind `queue_return`, key `<slug>#<num>`). `mc_qr_owe`
rewrote that row on each leave and kept only the told heads. Nothing counted
the leaves. A PR that the conductor arms put back, and that left again, had no
bound and no alert. The 4th, 10th or 100th leave wrote the same `owed` row.

## What changed

`mc_qr_owe` in `bin/merge-conductor.d/bh-10201-queue-return.sh` now counts
the leaves in the row detail and checks a bound on each leave.

| Leave status | Counted | Why |
|---|---|---|
| `owed` (head-moved, conflict, unknown, other) | yes | the conductor arms bring it back; nothing else watches the count |
| `ladder` (checks, batch-red, timeout) | no | the ejection ladder has its own caps; a batch victim (BH-9253) did not make the red |
| `released` (a person, a review) | no | a person's act |

| Rule | Knob (default) | Fires on |
|---|---|---|
| head | `MC_QUEUE_RETURN_MAX` (3) | the 4th counted leave of one head |
| window | `MC_QUEUE_RETURN_DAY_MAX` (9) in `MC_QUEUE_RETURN_WINDOW_H` (24) hours | the 10th counted leave of one PR in the window, across heads |

On a rule that fires:

1. The row is written with status `gave-up` and the told mark (`gave_up[]`
   for the head, `gave_up_at` for the window).
2. Only when that write returns 0: ONE critical alert `QUEUE_RETURN_GAVE_UP`
   with the PR url, the rule and its numbers, every recorded reason, and the
   one action (a lead reads the reasons; set `hold` on the PR to stop it).
3. One log line `QUEUE_RETURN_GAVE_UP <key> <h8> <gave-up-head|gave-up-day>`.

A write that fails sends no alert and logs `QUEUE_RETURN_GAVE_UP <key> NOT
recorded`. A head already told, or a window already told, stays `gave-up` and
sends nothing. When both rules are over on one leave, the head rule answers
and the window is marked told with it: one alert, not two.

A `gave-up` row leaves the view of `mc_qr_pass` (it reads `owed` rows only),
so it gets no lead or stale alert. The critical alert covers it. A later leave
of a new head that is under the bound writes `owed` again.

## The row detail

New fields, beside the BH-10201 fields:

- `heads`: `{<sha>: {n, reasons[]}}`. `reasons` are `<cause>@<left_at>`, the
  newest `MC_QUEUE_RETURN_MAX + 1` kept.
- `leaves`: `[{h, cause, at}]`, `h` is 12 characters. Pruned to the window on
  each write, the newest `MC_QUEUE_RETURN_DAY_MAX + 1` kept.
- `gave_up`: the heads a gave-up alert named. `gave_up_at`: epoch s of the
  last window alert.

A row written before this change has no counts, so the count starts at 0. The
first tick after the deploy sends 0 gave-up alerts. A detail that does not
parse also starts the count again; it never fails the leave.

## What this does not do

- It never puts a PR in the queue. The re-entry arm (`ec_requeue_gate`) and
  the READY arm (lead fence, block gate, client gate) own the requeue. A
  requeue from this fragment would go round those gates.
- No `wait-rebase` word: `eject_rebase_arm` (`bin/lib/mc/rebase.sh`) buys one
  rebase per ejected head, and a failed rebase parks `BLOCKED_HUMAN` for
  `bin/blocked-resolver.sh`.
- No `review` word: a moved head goes `WAIT_CI`, then a head-bound review
  (BH-9026 `mc_fly_rereview_request`).
- The push guard keeps its fail-open read of the PR list (BH-10201).

## Off switches

- Settings row `lane.merge-conductor.mc_queue_return_max = 0`: no head rule.
- Settings row `lane.merge-conductor.mc_queue_return_day_max = 0`: no window rule.
- Settings row `lane.merge-conductor.mc_queue_return = 0`: no row, no count, no pass.

## Verified by

`tests/mc/queue-return-bound.bh-10382-test.sh`: the count (W1-W7), the bound
and its negatives (B1-B12), the `mc_qr_bound` table (D1-D11), the knob files
(K1), and the real `bin/merge-conductor.sh` tick over a stub gh and a fake
ledger worker (T1: 4 leaves of one head, 1 critical alert). 0 vendor calls.
