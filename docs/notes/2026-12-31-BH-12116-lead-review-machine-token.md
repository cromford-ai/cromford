# BH-12116: a pool review machine gets a token for its one review

Doc: FLY-POOL, DB-COORDINATION-SPEC

## Cause

Since BH-11972 each pool machine holds a machine token of role `build`. The
policy let a machine token claim a lead review only with an
`x-participant-token`, and no pool machine has one. So each review on a pool
machine got 403 on its claim. A fix round on a pool machine got the same 403 on
`POST /api/fix-rounds/finish`.

## Change

- **Role `lead`.** The key gives the role. An `LR-<pr>-<head8>` row gets a token
  that names one repo, one PR and one full head. Every other row gets role
  `build`. With no repo or no full head there is no token and no machine: the row
  stays queued, with one `lead-token` alert a day.
- **Policy.** `LEAD_POLICY` in `worker/jobs/src/lib/machine-token-roles.js` has
  the rows of that role. For such a token a row there replaces the `POLICY` row of
  the same route. All other routes keep their `POLICY` row.
- **Holder.** Claim and start store `machine:` and 24 hex of the token's SHA-256
  in `lead_review_requests.participant`. Heartbeat, release and result need that
  name. A reset now clears it. A second machine that sends the holder's job id
  gets 409.
- **Fix rounds.** A `build` token with the key `FXR-<id>-<ck8>` can finish and
  requeue that one round.
- **No reuse across roles.** A machine keeps the token of its first row. So a
  machine that ran an `LR-` row is destroyed, and a used machine never takes an
  `LR-` or `FXR-` row.
- **Merged or closed PR.** The pool finishes the round as `box-paused` and closes
  its row as `empty: pr-closed (PR #<n> <state>)`, with no machine
  (`bin/lib/pool-fxr-rows.sh`). If the PR state is unreadable, the machine starts
  as before.

## The calls of the two machines

The review list comes from the walk of test P16 (`builderCalls`) with
`bin/lead-review.sh` as the root. The walk found no route that is in neither the
policy nor the refused list.

| Call | Machine | Before | Now |
|---|---|---|---|
| `POST /api/lead-reviews/start` | review | 403 | own repo, PR and head |
| `POST /api/lead-reviews/:id/claim` | review | 403 | own repo, PR and head |
| `POST /api/lead-reviews/:id/heartbeat`, `release`, `result` | review | 403 | own review, held by this machine |
| `POST /api/lead-ticket-verdicts` | review | 403 | own repo, PR and head, and only the word `BLOCK` |
| `/api/review-plan` and its `context`, `ready`, `claim`, `result` | review | 403 | own PR; a list read may leave out the head |
| `GET /api/jobs/:id/transcripts`, `transcript` | review | 403 | the job of its own review |
| `POST /api/review-disprove` | review | 403 | 403: it decides merge authority |
| `GET /api/lead-protected-paths` | review | 403 | 403: it decides merge authority |
| Cost rows, transcript write, artifact, gate facts, lane wake | both | allowed | no change |
| `POST /api/fix-rounds/finish`, `requeue` | fix round | 403 | the round in its key |
| `POST /api/fix-rounds`, `claim`, `adopt` | hub only | 403 | 403 |

With `review-disprove` refused, the review still completes. Its log has
`POST /api/review-disprove failed (http 403); the run is not recorded`, so the
disprove report has no row for a review on a pool machine.

A stored ticket word is replayed onto another PR of the same ticket key (gate
52). The token names no ticket key, so it cannot store a `MERGE`. After a `MERGE`
on a pool machine the review log has `ticket verdict MERGE for <KEY> not stored`,
and a later PR with the same patch gets a full review.

## The readers of `participant`

Each review on a pool machine leaves its own holder name in
`lead_review_requests.participant`. `GET /api/participants` read every holder, so
its cost grew with the square of the reviews. It now reads only the names that it
lists (at most 200), with `idx_lead_review_requests_participant (participant,
updated_at)` (`worker/jobs/src/lib/core.d/bh-12116-lead-review-participant.js`).
The claim count reads only the running rows.

## Known limits

- A review runs the PR's host suite on the machine that holds the `lead` token.
  A review on a box has the same exposure, with the fleet bearer.
- A row that was reclaimed as stale is not held by the first machine any more.
  Its late result gets 403. The report stays in the transcript of its job.
- A fix-round row that was queued before this change has no PR URL. It starts a
  machine with no check of the PR state.

## Deploy order

1. Deploy the jobs worker.
2. Update the hub code. If the hub is first, the worker refuses the `lead` token
   and the `LR-` rows wait in the queue. Builds and fix rounds continue.

## Operator step after the merge

1. Set `lane_placement.lead-review.cromford` to `fly`. It is `hub` since
   2026-12-30.
2. Watch one review on a pool machine to its verdict. No test does this step: the
   suites make no model call and do not read GitHub.
