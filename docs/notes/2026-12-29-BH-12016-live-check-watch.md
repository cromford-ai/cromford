# BH-12016: the live check after a deploy, its table and the monthly revert drill

Doc: MERGE-CONDUCTOR, OPERATOR-SETUP

State: built, `observe-only` for every project. No real revert has run through this
code. No drill has run on the hub until the first one runs there. This is the last
slice of BH-11925. The first slice is in
[2026-12-28-BH-11925-revert-library.md](2026-12-28-BH-11925-revert-library.md).
That note says that a revert PR of a project box gets no review request. This
change ends that limit.

## What runs

- `bin/deploy-watch.sh --box`, each 5 minutes on each box. For 30 minutes after
  production serves a new sha, it loads the page and signs in with the QA account.
  A failed check gets one second try after 30 seconds. Two failures on the same
  sha are a failed deploy. The library then decides by `deploy_watch.mode`.
- `bin/deploy-revert-drill.sh`, on day 1 of each month at 05:40Z on the hub. It plays
  a bad deploy in a scratch box with the real scripts and fake vendors.
- `bin/deploy-revert-review.sh`, on the hub, inside the lead-review-land lane. It asks
  for the review of a revert PR that a project box opened.

A busy QA account, an error of the Clerk API, a missing browser or a rate limit is
`unknown`. It is never a failed deploy.

One Clerk fault does count as a failure: the Clerk API answers, but the Clerk script does
not load in the browser. The page then stays on /sign-in, the same as with a broken
deploy. In `observe` this gives one row and one alert. In `act` it can open a revert PR
for a healthy deploy. Look at the Clerk status page when a sign-in failure and no page
failure is in the row.

## Read the table

Run `bin/live-check-coverage.sh`. `bin/pipeline-health.sh` writes the same table to
`logs/pipeline-health.log` and sends one digest line per day with the missing parts.

| complete | meaning |
|---|---|
| `yes` | the page check and the sign-in check have both passed one time |
| `no` | the last column names the missing check and the env names it needs |
| `exempt` | no production site, `deploy.<project>.kind` = `none`, or a hand release (project-3) |
| `unknown` | the ledger did not answer |

If the sign-in check is `missing`, put `QA_CLERK_SECRET_KEY` and `QA_TEST_USER_ID` in the
env file of that project on its box.

## Read a failed deploy

The ledger row `deploy_watch/<project>` has the status `failed` and one decision.

| decision | meaning |
|---|---|
| `pending` | no decision yet. The next run checks and decides again. After 30 minutes one warn alert says so |
| `observed` | the mode is `observe`. The row `deploy_revert/<project>@<sha>` has the merges it would revert |
| `opened` | a revert PR is open |
| `stopped` | a migration is not proven additive. The deploys of the project are stopped |
| `conflict` | the revert does not apply. A person must act |
| `cap`, `stale` | the rollback guard refused: one is open already, or the batch is old |
| `no-baseline` | this check never passed before |
| `not-ancestor`, `too-many`, `revert-in-batch` | the batch is not safe to revert by itself |
| `off` | the mode is `off` |

A stop of the deploys ends with `bin/deploy-stop.sh clear <project> "<reason>"`.

## Which merge goes back

The rules are `single`, `qa-fail`, `only-runtime`, `batch`, in this order. `qa-fail` is
new. It applies only when the sign-in check failed and
`state/postmerge-qa-done.txt` on the box says `FAIL` for some merges of the batch, but
not for all of them.

## Move one project to act

1. Run `bin/live-check-coverage.sh`. The project must be `yes`.
2. Read the `observed` rows of the project. Make sure that each one was a bad deploy.
3. On the hub, run `bin/deploy-revert-drill.sh`. It must end with `revert drill: green`.
4. Set the settings row `deploy_watch.mode.<project>` to `act`.
5. Run `bin/live-check-coverage.sh` again. The mode column must say `act`, not
   `act, not ready`.

A project with an `act` row and no green drill in the last 40 days only observes.

## How the hub sends the review

1. The box opens the PR. It has no lead token, so the row says `review: hub`.
2. The box rings the lead-review-land lane. Without the ring, the lane runs in at most
   15 minutes.
3. The hub reads the PR, asks for one review of its live head and writes `review: sent`.
4. If the request is refused, one warn alert `revert-review-<project>-<pr>` opens. Each
   run tries again. The alert ends when the request is sent.

If the box cannot write the row, its alert has the command for a person.

## Turn it off

- The watch: `bin/harness-ctl.sh off deploy-watch`, or `flags/lane-off-deploy-watch`.
- The drill: `flags/lane-off-deploy-revert-drill`. After 40 days, no project acts.
- One project: `deploy_watch.mode.<project>` = `off`. The checks still run.

## Limits

- If a deploy also breaks the version address, the watch sees no sha and checks nothing.
  The verify step of the deploy train covers that case.
- A production fault that a deploy did not cause can look like a bad deploy. Read the
  `observed` rows before you set `act`.
- The drill uses a fake for the review service and for GitHub. The first real revert
  proves those.
- The round 1 code of BH-11925 (`fdcbd3f16`) was not reachable from the build box. These
  scripts are written from the plan, not copied from it.
- The error watch (Sentry) is not built.
