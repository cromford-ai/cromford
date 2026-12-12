# BH-11152: a queue-ejected green head and a capped review BLOCK get an owner

Doc: MERGE-CONDUCTOR

project-4 #2542 had no owner for 84 hours, then for 7.5 hours. This change closes
both gaps with state transitions only. No change calls a model.

## 1. Conductor: a green head the queue ejected for failing checks

`bin/merge-conductor.d/bh-11152-eject-handoff.sh` parks the row
`BLOCKED_HUMAN queue-dequeued: checks (<names>)` and starts
`bin/blocked-resolver.sh` for the PR (`BR_ONLY_PR`), once per (PR, head)
(`ejhfix` mark, written before the launch).

- Settle pass, first ejection: only for a Mergify `CHECKS_FAILED` dequeue
  (Mergify named this PR's own checks) on a head whose CI is green. The row
  never goes to `WAIT_CI`. Any other dequeue code (a batch-wide
  `BATCH_MAX_FAILURE_RESOLUTION_ATTEMPTS`) keeps the old `WAIT_CI` row, so the
  bystander gate of the re-entry arm still decides first.
- Open pass, after the re-entry arm: a row the arm left in `WAIT_CI` with green
  CI and a `checks` eject cause on this head (a culprit). A row the arm means
  to requeue (`MC_EJH_REQUEUE_DUE=1`: merge mode off, the prequeue gate hold,
  `REQUEUE_DEFERRED`, `REQUEUE_FAILED`, an ejection in this same tick) is left
  to it.
- Not handed off: a red head, no check names, another cause, a requeued head,
  a live batch-victim solo run, a dequeue-watch culprit (`dqwculprit`).
- `queue-dequeued*` is resolver-owned and sticky (`mc_resolver_owns`,
  `mc_handoff_owns`), and `br_reason_of` maps it to `queue-dequeued`.
- The resolver writes the record's `.dequeue` brief before the round hops to a
  box (`brqd_note`): the checks, the batch run, and an autopilot BLOCK comment
  bound to the head. `brqd_ladder` starts the park at the fix round.
- `br_supersede_guard` does not decline a `queue-dequeued` park as
  green-at-head: its head is green by definition.
- Knob: `MC_EJECT_HANDOFF` (default 1; 0 = `WAIT_CI` as before).

## 2. Resolver: separate fix-round counts

`br_record` also counts `.fixrounds_review` for `review-changes-requested` and
`head-not-reapproved`. `.fixrounds` stays the total. `br_fix_round` and the
ladder rung read the family count (`bin/blocked-resolver.d/bh-11152-fix-family.sh`):
review = `.fixrounds_review`; every other reason = total − review, floor 0.
Both ladder resets set the field to 0. The caps do not change.

## 3. Resolver: a capped ALWAYS-BLOCK rebuilds on the same tick

`brcb_waive` (`bin/blocked-resolver.d/bh-11152-capped-block.sh`) waives the
supersede guard's `park-moved-on` and lead/human BLOCK declines when the review
fix rounds are spent and the lead/human BLOCK on the head carries an
ALWAYS-BLOCK line. The rebuild runs on that tick, and at the rebuild cap the
existing `br_abandon` writes ABANDONED and pages. Knob: `BR_CAPPED_BLOCK_WAIVE`
(default 1).

`brcb_stall` bounds the "review re-plan not bought this tick" loop. The same
decline (`park-moved-on`, `verdict` or `green-at-head`) on the same head on
`BR_REPLAN_STALL_TICKS` ticks (default 2) ends ABANDONED with a page, but only
when the waiver's own conditions hold on that head (`brcb_capped`: the knob is
1, the review fix rounds are spent, an ALWAYS-BLOCK lead/human BLOCK stands).
Any other refused re-plan (a lead MERGE row, a NOTE-only BLOCK, a conductor row
that moved on, `BR_CAPPED_BLOCK_WAIVE=0`) pages once per head and decline kind,
and the PR stays open. A hold, a settle window or an unreadable read is not
counted. The queue-dequeued hand-off retries an unreadable batch-run read on
`MC_EJH_RUNS_READ_MAX` ticks (default 3), then goes on with the check names.

## 4. Conductor: HEAD_MOVED with red CI and a lead/human BLOCK

`stuck_rekick` hands a `HEAD_MOVED` row past its TTL with CI red and a
lead/human BLOCK verdict row on the head to the resolver as
`head-not-reapproved` (`mc_hb_refuse`, `mc_transition BLOCKED_HUMAN`, the
`handed to bin/blocked-resolver.sh` line). It posts no PR comment. Observe mode
writes one WOULD line. Knob: `MC_HEADMOVED_BLOCK_HANDOFF` (default 1).

## Tests

`tests/mc-eject-handoff.bh-11152-test.sh`, `tests/br-fix-family.bh-11152-test.sh`,
`tests/br-capped-block.bh-11152-test.sh` and the #2542 replay
`tests/replay-2542.bh-11152-test.sh` (shared setup `tests/lib/bh-11152.sh`).
