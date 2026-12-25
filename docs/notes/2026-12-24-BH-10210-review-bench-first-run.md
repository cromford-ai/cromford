# BH-10210 review bench: the first real run (BH-10225)

Doc: PROMPT-EVALS, TRUST-PROGRAM

2 models on each of 2 review lanes. No route was changed. The owner makes any
route write.

**The `review.trivial` recall below is a judge defect, not a model result.** Read
"The judge defect" before you use that lane's numbers.

## The run

- Date: 2026-12-24, 21:45Z to 23:49Z.
- Box: `pool-cromford-d8d97e65f7ded8`, a pool worker, not the hub.
- Commit: `d5395afa6531fe29504f7d3b2171022955ce41c4`.
- Cases: 67 per model and lane. 34 defect, 33 clean.
- Calls: 268 paid calls, one at a time. The final run of each lane made 0 calls
  and reused 134 cells.
- Cost: 6.02 USD, the sum of `cost_usd` over the 268 `reviewbench` rows of the
  box's cost log, smoke calls included. The calls ran on a subscription, so this
  is the catalog price, not an invoice. A session restart at about 23:43Z stopped
  1 call. That call has no cost row, so its cost is not in the sum.
- "Next cheaper" is the highest-priced claude model strictly under the current
  one, by input plus output price.

```
export REVIEW_BENCH_FIXTURES=<checkout>/catalog/fixtures/review-bench
bin/review-bench.sh --model claude-haiku-4-5-20251001@claude --model claude-haiku-5-5@claude --lane review.trivial --case <name> ...   # all 67 names
bin/review-bench.sh --model claude-sonnet-5-6@claude --model claude-haiku-4-5-20251001@claude --lane review-intent
```

Set `REVIEW_BENCH_FIXTURES`. Without it the CLI reads the deployed harness, which
held only the 2 sample cases on this box.

## Results, as the shipped judge scored them

| Lane | Model | Recall | False-BLOCK rate | Precision | F1 | USD per review | Seconds per review | Timeouts | Null cells |
|---|---|---|---|---|---|---|---|---|---|
| review.trivial | claude-haiku-4-5-20251001 (current) | 0 (judge defect) | 0.0690 | 0 | null | 0.020592 | 27.2 | 0 | 4 |
| review.trivial | claude-haiku-5-5 | 0 (judge defect) | 0.1212 | 0 | null | 0.001975 | 13.0 | 0 | 0 |
| review-intent | claude-sonnet-5-6 (current) | 0.9412 | 0.0606 | 0.9412 | 0.9412 | 0.037105 | 9.6 | 0 | 0 |
| review-intent | claude-haiku-4-5-20251001 | 0.7353 | 0.0303 | 0.9615 | 0.8333 | 0.030209 | 36.4 | 0 | 0 |

```
criterion: claude-haiku-5-5@claude vs claude-haiku-4-5-20251001@claude lane=review.trivial: not recommended (false_block_rate 0.1212 over 0.069)
criterion: claude-haiku-4-5-20251001@claude vs claude-sonnet-5-6@claude lane=review-intent: not recommended (recall 0.7353 under 0.9412 - 2 pts)
```

## The judge defect

`rb_judge` (`bin/lib/review-bench-judge.sh`) does not accept the output format
that the live `review.trivial` prompt asks for.

1. The prompt asks for "numbered findings". The models write
   `1. [BLOCK model-id] ...`. The judge accepts only spaces, `*` and `-` before
   the tag. Every correct catch scores as a miss.
2. `claude-haiku-4-5-20251001` wrote `**VERDICT:** APPROVE` in 4 clean cases. The
   judge reads no verdict. The live parser (`bin/lib/verdict-parse.sh`) reads
   APPROVE.

All 268 stored answers were graded again offline, with 0 calls. The scratch judge
reads the verdict with the live parser. It also accepts a list number, heading,
bold or backtick marks before the tag. `rb_score` and `rb_criterion` are
unchanged. The `review-intent` scores are identical under both judges. The
`review.trivial` scores are not:

| Lane | Model | Recall | False-BLOCK rate | Precision | F1 | Null cells |
|---|---|---|---|---|---|---|
| review.trivial, regraded | claude-haiku-4-5-20251001 (current) | 0.5882 (20 of 34) | 0.0606 (2 of 33) | 0.9091 | 0.7143 | 0 |
| review.trivial, regraded | claude-haiku-5-5 | 0.9118 (31 of 34) | 0.1212 (4 of 33) | 0.8857 | 0.8986 | 0 |

The criterion on the regraded scores is also `not recommended (false_block_rate
0.1212 over 0.0606)`.

4 of the 14 regraded misses of `claude-haiku-4-5-20251001` are block verdicts with
no accepted finding on the expected file. In 3 of them the finding had the right
class, but the file path was short or absent. The case contract requires the path.

## Recommended routes

- `review.trivial`: keep the current route. The criterion says `not recommended`
  under both judges. Point for the owner: on the regraded scores
  `claude-haiku-5-5` finds 11 more defects of 34, blocks 2 more clean cases of 33,
  and costs about one tenth. The criterion does not permit any increase in the
  false-BLOCK rate.
- `review-intent`: keep the current route. `claude-haiku-4-5-20251001` finds 7
  fewer defects of 34. It saves 19% per review and takes 3.8 times as long.

## On the jobs worker

- `review-intent`: posted at 2026-12-25T01:29:44Z. `rb_post_results` recorded the 2
  rows of the final run `20261224T234927Z-19812`, with 0 model calls.
  `GET /api/review-bench/results?model=claude-haiku-4-5-20251001` answered HTTP 200
  with 1 row: `complete` 1, `cases` 67, recall 0.7353. The same call for
  `claude-sonnet-5-6` answered 1 row with recall 0.9412.
- `review.trivial`: NOT posted. The recall of 0 is a judge defect, so the rows would
  be wrong. `GET ...?model=claude-haiku-5-5` answers 0 rows. Ticket #11877 owns this.
- The first post, from the build sandbox, answered `HTTP none` (rc 5) because the
  sandbox denied `harness-jobs`. The later post ran from the fix stage on the same
  box.
- Effect: the route gate accepts any model that has a `complete=1` row of the last
  30 days. It looks at the model, not the lane. It now accepts
  `claude-haiku-4-5-20251001` and `claude-sonnet-5-6`. It does not accept
  `claude-haiku-5-5` from this run.

`model_for` answered rc 75 in the build sandbox, so the bench used the current model
ids that the plan step read on the same day. The fix stage read both lanes again
after the run, at 2026-12-25T01:29Z. The ids are the same:
`claude-haiku-4-5-20251001` and `claude-sonnet-5-6`.

The state file is `state/review-bench/2026-12-24.json` on the box. The box is
temporary. A copy is in the build dir `cromford-BH-10225-202612242142` as
`review-bench-state-2026-12-24.json`.

## Before `review.trivial` results are posted

Ticket #11877 owns these steps.

1. Correct the 2 patterns in `rb_judge`.
2. Run the lane again with `--fresh` and no `--case`, so that the rows have
   `complete=1`. The cell fingerprint does not include the judge, so a run without
   `--fresh` reuses the wrong grades for 30 days.
3. Read the rows back from the jobs worker.

The final `review.trivial` run named all 67 cases on purpose. That marks it
`complete=0`, and the route gate counts only `complete=1` rows.

## Limits

- 33 of the 34 defect cases are seeded. 1 case is about 3 recall points.
- One sample per cell. No repeat runs, so there is no variance estimate.
- The models had no tools and no checkout. A live review has both.
- `claude-haiku-5-5` was not tested on `review-intent`.
