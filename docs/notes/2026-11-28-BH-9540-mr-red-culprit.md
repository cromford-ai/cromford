# 2026-11-28 BH-9540: Mr Red lever 1 (culprit) and lever 5 (main-side)

Ticket #9540 (BH-9532.1), child 2 of 5 of #9532. It fills the seam
`bin/staff/mr-red.d/10-culprit.sh` and adds `bin/lib/mr-red-map.sh`.

## What changed

A failed merge-queue batch (class `failed-batch`, from
`bin/staff/mr-red-collect.d/10-drafts.sh`) of a repo in
`staff.mr-red.culprit_repos` now gets lever `culprit` at level `act`. Other
repos and classes stay observe rows.

The lever has three stages. Each stage is one `mr_red_actions` row, and the
stage is in the approach, so each stage has its own `action_key`:

| Stage | Where | Approach | What it does |
|---|---|---|---|
| A | hub tick | `proof:<n>` | `mrr_dispatch culprit <payload>`: one lane-run row of lane `mr-red`. Row `dispatched`. No GitHub write. |
| B | pool, `bin/staff/mr-red.sh work` | (same row) | Reads the draft, its failed job logs and the members' file lists (REST, read only). Maps each failing suite to members. Runs the proof. PATCHes the proof row with the verdict. No GitHub write. |
| C | hub tick | `verdict:<v>:<try>` | The GitHub writes: the culprit comment, the requeue of the innocent members, and for `main-side` one hotfix issue. |

`mrr_culprit_approach` picks the stage from the rows of the fingerprint
(one `GET /api/mr-red/actions?fingerprint=&lever=culprit&limit=20`, index
`ix_mr_red_actions_fp`): a done verdict row replays; a proof row with a
verdict other than `unproven` gives `verdict:<v>:<t>` (t = 1 + failed or stale
verdict rows, at most `verdict_tries`); a proof in flight (younger than
`proof_stale_min`) replays; else `proof:<n+1>`, at most `proof_tries`. Spent
tries replay the newest row and log one line.

## Decision tables

1. Log parse (`mrm_failing_suites`). A suite is `--- tests/<x>.sh rc=<n>`
   with n != 0, `FAIL tests/<x>.sh (rc <n>)`, a column-0 `not ok` whose YAML
   block has a `location: '.../worker/...test.js'` line, or vitest
   `FAIL <path>.test.ts`. Not a suite: `rc=0`, `FAIL:` assertion lines,
   nested lines, workflow echoes, `ok ... FAILS`, `# Subtest`, `##[error]`
   aggregates. A cancelled check run's log is never read.
2. Culprit signal (`mrm_signal_rows`). The `TI_BATCH_SELECT=1
   bin/test-impact.sh select --changed <member files> --why --map-only` rows
   whose first column is exactly the suite and whose kind is `self`, `reads`
   or `named`. `always`, `source`, `full`, `closure`, `learned` and
   `regression` are not a signal. One or more members with a signal = those
   candidates. Zero = every member is a candidate. A member whose file list
   passed `gh_page_max` pages, or whose select timed out, is `unknown`: it is
   proved beside the mapped candidates (or through the zero-candidate rule).
   Head binding (r10): stage B fetches `refs/pull/<draft>/head` and requires
   it to be the draft head the batch CI ran on. A member whose live head is
   an ancestor of that draft head is bound to it (`heads`). A member whose
   head moved after the batch is `head_moved`: not proved, not requeued. A
   bound member is proved at its pinned head, not at `refs/pull/<n>/head`.
3. Proof (`mrm_verdict`), per suite, `proof_reruns` runs per tree. Plain main
   (`checking_base_sha`) first: red in any run = `main-red` (rc 124 =
   `main-slow`). Green main: each candidate on main + PR: red in every run =
   culprit; red and green = flaky; green = innocent; merge conflict =
   unproven. Overall: culprit and no main-red = `culprit`; main-red and no
   culprit = `main-side`; both = `mixed`; else any flaky = `flaky`; else
   `unproven`. Each run is isolated (`mrm_proof_run`): a fresh snapshot of
   the tree, `env -i` (no HARNESS, H, T, SCRATCH, token or secret), and as
   root it runs as `nobody` through setpriv. HARNESS_TEST_SANDBOX is never
   set. As root with no switch to nobody, nothing runs: the try fails with
   `proof-isolation`, never a red run (the #388 hub wipe).
4. Requeue (bound members minus culprits; `unproven` never reaches stage C).
   Skip a member with no batch head (`no-batch-head`), or whose live head is
   not its batch head (`head-moved`). Skip a member with a standing BLOCK on
   that head (`verdict-block`), or with no MERGE or MERGE-WITH-NOTES row on it,
   standing or box (`no-verdict`); an unreadable verdicts read is a failed try
   (`verdict-unreadable`). Skip a
   member that is merged (`merged-meanwhile`) or closed; whose current head
   has a dequeue-watch `requeue` row in state `claimed`, `done` or `waiting`
   (`owned-by=dequeue-watch`); whose head has a conductor `dqwculprit` mark
   (`owned-by=dequeue-watch-fixround`) or `requeued` mark
   (`owned-by=conductor`). Else `mc_requeued_record`, then
   `mc_requeue_mergify`, in a subshell that sources
   `bin/lib/merge-conductor-lib.sh` (the dequeue-watch pattern).
5. Dedupe. Culprit comment marker `<!-- mr-red:culprit <fp12> -->`, fp12 =
   `mrm_fp12 culprit <repo> #<pr> <pr-head> <suites>`, searched in the PR's
   comments (all pages up to `gh_page_max`). Main-side marker
   `<!-- mr-red:main-side <fp12> -->`, fp12 = `mrm_fp12 main-side <repo>
   <sorted main-red suites>`, searched in OPEN `hotfix` issues. A new issue
   is labelled `ai-build`,`hotfix` and carries a `[no-repro: cause-proven —
   ...]` line. At most `file_max_day` such issues per repo per UTC day:
   past that, `capped`.

Any GitHub write failure returns 1 (row `failed`); the next tick tries
`verdict:<v>:<t+1>`, and the markers and marks make the retry idempotent.
No step pushes, merges or edits a label (other than the `dequeued` label
`mc_requeue_mergify` removes itself).

## Evidence (`evidence_json` of the rows)

Proof row: `failing_suites`, `unproved_suites` (the first
`evidence_suites_max`), `unproved_count`, `unparsed`, `members`, `heads`,
`head_moved`, `base_sha`, `map`, `unknown`, `proofs`, `verdict`, `culprit` (`#N[,#M]` or
null), `culprits` (suite to PR numbers), `main_red`, `flaky`, `unproven`,
`requeue`; on an infra failure `verdict: unproven` and `why`.
`verified_red_at` is set when a red was proved. Verdict row: `failing_suites`,
`verdict`, `head_moved`, `culprit`, `culprits`, `main_red`, `comment[]`, `requeued[]`,
`issue`. BH-9532.3 reads either row.

## Knobs

`worker/jobs/schema.d/202611292233-bh-9532-1-mr-red-culprit.sql`, settings
rows only: `staff.mr-red.file_max_day` 10, `.culprit_repos`
`example-org/cromford`, `.proof_tries` 2, `.proof_reruns` 2,
`.proof_suite_timeout_s` 1200, `.proof_suites_max` 8, `.proof_stale_min` 120,
`.verdict_tries` 3, `.map_select_timeout_s` 300, `.gh_page_max` 10,
`.evidence_suites_max` 20. Each
reader's code fallback is the seed value.

## Tests

`tests/staff-mr-red-culprit.bh-9532-test.sh`. Fixtures in
`tests/fixtures/mr-red/9399/`, `9428/` and `map-cases/`. Each fixture file
names its source. The members' file lists, their heads and the select rows
are real (git history and a real batch select at the draft's base). The job
logs and the draft bodies are `source: assumed`: the execute sandbox denied
api.github.com, so they hold the line shapes the plan session recorded. The
proof runs on a synthetic `file://` remote with stand-in suites under the real
failing names. `tests/staff-mr-red-contract.bh-9532-test.sh` removes this
lever from its scratch tree, so its level-`act` cases keep testing the tick
with fixture levers.
