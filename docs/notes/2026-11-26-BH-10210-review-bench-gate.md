# Review-bench gate on review route writes (BH-10224, BH-10210.5)

The review-bench lane (`bin/review-bench.sh`, see
`docs/notes/2026-11-26-BH-10210-review-bench.md`) measures a model on a review
lane. This note covers the gate that stops a review route from moving to a
model that has no bench result.

## The rule

`PUT /api/model-routes` (`worker/jobs/src/routes/model-routes.js`) calls
`reviewBenchGate` (`worker/jobs/src/lib/review-bench-gate.js`) after the ladder
and price checks and before the version checks.

1. If the settings row `review_bench.gate.enabled` is not `1`, the gate is off.
2. The gate applies only to a role whose name starts with one of the
   space-separated prefixes in `review_bench.gate.role_prefixes`. Other roles
   (`build.execute`, `stage.review`, `triage`) pass with no read.
3. A model is new when its rung position in the EFFECTIVE ladder
   (`resolveModelLadder`: the project override, else the hub) is empty or names
   another model. A `confirm` of an unchanged ladder, or a project override
   equal to the hub ladder, has no new model and passes.
4. For each new model, the gate reads one row:
   `SELECT 1 FROM review_bench_results WHERE model=?1 AND complete=1 AND run_at >= ?2 LIMIT 1`.
   `?2` is now minus `review_bench.gate.fresh_days` days. The model id must
   match exactly. The index `idx_review_bench_results_model_run_at` serves it.
5. If every new model has a row, the write passes.
6. Else, if the body has a non-empty `bench_override_reason` (trimmed), the
   write passes. Every audit row in `model_route_changes` gets the reason
   `bench-override: <text>`, joined with the body `reason`, cut to 512
   characters.
7. Else the answer is HTTP 422 and nothing is written.

`POST /api/model-routes/reset` and `POST /api/model-routes/remove` are not gated.

## Knobs (settings rows)

Seeded by `worker/jobs/schema.d/202612190120-bh-10224-review-bench-results.sql`
with `INSERT OR IGNORE`. Each code literal is the fallback of its row.

| Row | Default | Meaning |
|---|---|---|
| `review_bench.gate.enabled` | `1` | `0` turns the gate off. |
| `review_bench.gate.role_prefixes` | `build.review review. review- lead` | Roles the gate applies to. |
| `review_bench.gate.fresh_days` | `30` | Age limit of a bench result. |
| `review_bench.gate.lane_map` | `lead=review-intent review-=review-intent` | `<role prefix>=<bench lane>` pairs. They give the `--lane` of the 422 command. A role that is `review.trivial` or `review-intent` keeps its name. A role with no match gets `review.trivial`. |
| `review_bench.results.get_limit_default` | `50` | GET rows with no `limit`. |
| `review_bench.results.get_limit_max` | `200` | Most GET rows. |
| `review_bench.results.post_rows_max` | `20` | Most rows in one POST. |
| `retention.review_bench_results.days` | `180` | Retention window. `0` = off. |

Box knob: `REVIEW_BENCH_POST_ROWS` (default 20) in
`catalog/lanes.d/review-bench.knobs.d/REVIEW_BENCH_POST_ROWS.json`. Keep it at or under
`post_rows_max`.

## The 422 body

```json
{
  "error": "no review-bench result in the last 30 days for <model>",
  "models": ["<model>"],
  "command": "bin/review-bench.sh --model <model>@<runner> --lane <bench lane>",
  "hint": "run the command, or send bench_override_reason to pass with a recorded reason"
}
```

## The override

Add the field `bench_override_reason` to the PUT body:

```json
{ "role": "review.trivial", "ladder": [...], "bench_override_reason": "owner ok: incident 2026-12-01" }
```

The plain `reason` field never opens the gate. A reason of only spaces is
refused (422). Callers that PUT routes (`bin/runner-routes-seed.sh --apply`,
`bin/model-watch-approve.sh`) get a 422 on a review role with a new model.
They must run the bench first or send the override.

## How an operator records a result

1. Run the command from the 422 body on a box with the jobs client:
   `bin/review-bench.sh --model <model>@<runner> --lane <bench lane>`.
2. The run writes `state/review-bench/<UTC date>.json`. Then
   `rb_post_results` (`bin/lib/review-bench-post.sh`) POSTs one row per
   (model, runner, lane) to `POST /api/review-bench/results` (bearer).
3. Read the last line:
   - `review-bench: recorded <n> result row(s) on the jobs worker`: the row is stored.
   - `review-bench: result not recorded on the jobs worker (HTTP <code>)`: rc 5. Fix the cause and run again.
   - `review-bench: result not recorded on the jobs worker (not configured)`: the box has no jobs client, `JOBS_URL` or `HARNESS_SECRET`.
4. A `--case` run posts `complete=0`. The gate counts only `complete=1` rows,
   so run the whole case set.
5. Check the row: `GET /api/review-bench/results?model=<model>&limit=5`.
6. Send the PUT again.

A re-post of the same run is a no-op (`ON CONFLICT(run_id, model, runner, lane) DO NOTHING`).

## Retention

Rule `review_bench_results.age` (`worker/jobs/src/routes/retention.d/bh-10224-review-bench.js`)
deletes rows with `inserted_at` older than `retention.review_bench_results.days`.
It runs in the existing retention sweep, which owns `retention.dry_run` and the
`retention_runs` audit row.
