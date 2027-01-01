# BH-12136: a failed GitHub read does not leave a good PR on `merge-verdict` = pending

Doc: MERGIFY, MERGE-CONDUCTOR

`merge-verdict` is the status that the ruleset of `bin/main-ruleset.sh` makes GitHub require on main
(BH-11957). Only a stored verdict wrote it. One failed GitHub read at that moment gave `pending`, and an
approved PR normally gets no other verdict on that head. Two verdicts stored at almost the same time could
also leave the older answer.

## What changed

1. **The same call repeats a failed read once** (`_vs_read`, `bin/lib/verdict-status.sh`). A rate limit waits
   for its own Retry-After. No answer, an empty answer and a 5xx wait 1 second. A 404, a 401, another 4xx, the
   quota reserve and a rate limit with no Retry-After are not repeated. The waits of one call together are at
   most `VS_RETRY_AFTER_MAX_S` (row `lib.verdict-status.vs_retry_after_max_s`, fallback 30, 0 = no repeat).
   If the read still fails, the post is `pending`, as before.
2. **The merge conductor works the status out again on each tick** (`mc_mv_pass`,
   `bin/merge-conductor.d/bh-12136-merge-verdict.sh`, called in fragment 5100). It covers the open, non-draft
   PRs on main of every author, on cromford only. It posts only a change. It adds no cron and no state.
   Row `lane.merge-conductor.mc_merge_verdict_max` (fallback 40, 0 = off) is the most PRs per tick.
3. **The pass also reads the standing verdict row** (`vs_merge_sync`):

| statuses of the head | standing row | `merge-verdict` |
|---|---|---|
| no success and no failure | not read | `pending` |
| success | BLOCK | `failure` |
| success | lead or human MERGE | `success` |
| success | risk-tier MERGE, or none | `success`; `pending` for a `.github/**` or `.mergify.yml` change |
| `harness-verdict` failed | any | `failure` |
| only `lead-verdict` failed | lead or human MERGE, and the head once had a `lead-verdict` success | `success` |
| only `lead-verdict` failed | risk-tier MERGE, with the same earlier success | as in the risk-tier row above |
| only `lead-verdict` failed | any other case | `failure` |
| a read failed | a read failed | nothing is posted |

A lead or risk-tier MERGE whose note carries `authority:human-required` was withheld for a human
(`bin/lead-verdict.sh`). It counts as no MERGE in this table: under a success it is the "or none" row, and
under a failed `lead-verdict` the answer is `failure`. The earlier success alone does not show this, because
the status history is per head and that success can belong to another verdict. A verdict store reads the
standing row with the same rule.

## See it

On the hub: `grep MERGE_VERDICT logs/merge-conductor.log`. `#<n> <head> <old> -> <new>` is a post that GitHub
accepted. `WOULD` is observe mode or the kill switch. `NOT posted` is a refused post. `pass:` counts the PRs
that were unread, not posted or left for a later tick. A tick with no change logs nothing.

## Limits

- Only `merge-verdict` is corrected. A stale `lead-verdict` failure stays, and Mergify still does not queue
  that head (`-check-failure=lead-verdict`).
- A draft PR and a PR on another base are skipped until they change.
- A verdict that lands between the reads and the post of the pass can be overwritten. The next tick corrects it.
- The list is one page of 100 open PRs.
- The ruleset is still not on GitHub. A repo admin must run `bin/main-ruleset.sh apply` after this ticket is
  deployed (docs/MERGIFY.md).

Test: `tests/merge-verdict-repeat.bh-12136-test.sh`.
