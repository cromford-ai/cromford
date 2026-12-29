# BH-11925: the deploy train's revert is a library, and it only observes

Doc: MERGE-CONDUCTOR, OPERATOR-SETUP

State: built, `observe-only` for every project. No real revert has run through
this code. This is the first slice. The live check after a deploy, the coverage
table and the monthly drill are the next slice.

## What changes for an operator

- **The deploy train stops its own automatic revert when the seed row applies.**
  The settings row `deploy_watch.mode` = `observe` covers every project. Before,
  `DEPLOY_ROLLBACK=on` opened a revert PR after a failed verify. Now the train
  records the revert that it would open, and sends one warn alert.
- `DEPLOY_ROLLBACK=off` keeps its path: it alerts and opens nothing.
- The revert now works on a true merge commit. Before, `git revert` ran without
  `-m 1`, and each such revert failed.
- A revert PR gets the two hotfix labels and one review request.

## The mode row

`deploy_watch.mode.<project>` wins over `deploy_watch.mode`.

| row | result after a failed verify |
|---|---|
| `off` | one log line |
| `observe` | one ledger row, one log line, one warn alert |
| `act`, ready | a revert PR |
| `act`, not ready | the same as `observe`; the log names the missing part |
| no row at all | a revert PR, as before this change |
| no answer, or a bad value | the same as `observe` |

`act` is ready when the ledger row `deploy_watch/<project>` shows a live check
and a signed-in check that worked, and `revert_drill/fleet` is `green` and not
older than `deploy_watch.drill_max_age_d` (40 days). No lane writes these two
rows yet, so no `act` row can act today.

Do not delete the mode rows to get the old revert back. The next schema apply adds
the `observe` row again. The no-row case is only for the time before the first apply.

## Read what it would do

- Ledger kind `deploy_revert`, key `<project>@<sha>`, status `observed`. The
  detail has the rule, the shas it would revert, the batch and the migration
  verdict.
- `logs/deploy-train.log`: the line `WOULD REVERT (observe)`.

## What act mode does

1. It reads the migration files between the served commit and the target. If the
   version endpoint gives no usable sha, it starts from the last `verified` deploy
   row of the project. It reads `deploy_watch.verified_rows` rows (1000). It
   starts before the oldest merge of the batch in all cases. If no
   start is known, the verdict is `unproven`.
2. If a migration is not proven additive, it opens no PR and makes a deploy stop.
3. Else it picks the merges. `single`: the batch has one merge. `only-runtime`:
   one merge changes a runtime file. `batch`: all other cases.
4. It opens one PR from `rollback/<minute>`. The code goes back. The migration
   files stay. The database does not change.
5. The ticket of each reverted merge gets the reason, opens again and gets the
   `ai-build` label. A merge with no build dir gets its ticket from its PR
   (GitHub Issues projects only).

## Clear a deploy stop

A deploy stop has three parts: the ledger row `deploy_stop/<project>`, a marker on
the project's box, and a `merges` pause. The pause ends after
`deploy_watch.stop_ttl_s` (7 days at most). The train's stop does not end by
itself.

1. Write the PR with the fix. The pause holds this PR too.
2. On the project's box, run `bin/deploy-stop.sh clear <project> "<reason>"`.

The command ends all three parts. A pause that another person made stays. The
same sha is not stopped again.

## Limits

- Only the hub and the lead's Mac hold the lead token. A revert PR opened on a
  project box gets no review request, and the alert says so. No project moves to
  `act` before the next slice fixes this.
- When the queue is empty, the train departs on the head of main alone. The batch
  then has one merge, although production can be more than one merge behind.
  The migration check still reads the full range from the served commit, or from the
  last verified deploy. The pick sees only that merge.
- `additive` means that the endpoint can apply the SQL and that the old code still
  works after it. The list: `CREATE TABLE`, an index that is not unique, a nullable
  or defaulted `ADD COLUMN`, `ENABLE ROW LEVEL SECURITY` and `ADD VALUE`. All
  other statements are `non-additive`. A unique index or a `REVOKE` on a new
  table is thus `non-additive` too, although it is safe.
- The error watch (Sentry) is not built.
