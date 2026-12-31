# BH-12055: a restamp waits while a lead review of the same head runs

Doc: MERGE-CONDUCTOR

## Cause

On PR #12031 the restamp rebase of a stale schema stamp ran 57 minutes after the
lead review of the same head was requested. The push moved the head. The review
ended as `superseded` after 69 minutes, and a second review was necessary.

`mc_ovh_ready_hold` (BH-9823) did not stop it. Its limit is the total age of the
request (`MC_LEAD_REVIEW_WAIT_S`, 2700 s), and that limit was over.

## Rule

`mc_rebase_gate` asks `mc_lead_live_hold` before a `restamp` or a `land` rebase.
The rebase waits while a lead review of the exact head is live and no lead or
human approval stands on that head.

- A `running` review is live while its last beat is not older than the settings
  row `lead_review_claim_stale_s` (fallback 900 s). The last beat is
  `heartbeat_at`, else `updated_at`.
- A `requested` review has no lease yet. It is live for `MC_LEAD_LIVE_QUEUED_S`
  from its last reset, else from its request.
- A standing BLOCK is not an approval, so it does not end the wait.
- If the review or the verdicts cannot be read, the rebase runs as before.

There is no `claimed` status in the table. A claim sets `running`.

| conductor path that moves a head | merges main with no conflict | decision |
|---|---|---|
| restamp rebase (gate `restamp`) | yes | waits, asks again on the next tick |
| land rebase (gate `land`) | yes | skips this landing, the next landing asks again |
| eject and NEEDS_REBASE rebases (gate `needs-rebase`) | no, a real conflict | not changed |
| stacked parent merge, `mc_restack` | no, the parent branch | not changed |
| direct restamp push (`pq_restamp`) | no merge of main | not changed |

## Knobs

| knob | default | meaning |
|---|---|---|
| `MC_LEAD_LIVE_HOLD` | 1 | 0 = off, the rebases run as before |
| `MC_LEAD_LIVE_QUEUED_S` | 21600 | how long an unclaimed request holds; 0 = never |

## What an operator sees

In `logs/merge-conductor.log`:

- `READY not merged on <head>: stale schema stamp on <head>: the restamp waits for
  the lead review (running request <id>, <age>s since its last beat); asked next
  tick`. The log has this line one time per head. The ready-why note has the
  current age.
- `LAND_SKIP lead-review: ...`, one time per PR and head.

If a review beats for more than 6 hours, the hold stays, and the `RESTAMP_STUCK`
alert (BH-11635) opens one time for that head.

## Limits

- A rebase that started before the review was requested still pushes.
- The time between the end of a review and its posted verdict is not held.
