# cromford

The fleet build rules live in `rules/CLAUDE.md` — that file is rendered onto every
box as `~/.claude/CLAUDE.md` and is what a build in ANY repo reads. This file adds
only the thing the harness reads from a repo ROOT: the verification contract
below. Nothing here replaces or overrides `rules/CLAUDE.md`.


## Iron law: indexes and retention (BH-6730)

The fleet's iron laws live in `rules/topics/` (rendered to `rules/CLAUDE.md`). This one binds this repo's own D1 tables too (the harness-jobs lesson, #6727: tables of 25k-206k rows read 100-160M rows an hour, one correlated subquery read 1.29M rows per call, and D1 answered "overloaded" 875 times in 5 hours).

- Every new table ships with the indexes its queries need, in the same migration: name the index that serves each WHERE, JOIN, ORDER BY and GROUP BY.
- A test runs `EXPLAIN QUERY PLAN` (SQLite/D1) or `EXPLAIN` (Postgres) on seeded data at realistic volume and asserts the hot queries use an index (no full `SCAN` of a large table). A later index goes in a new additive migration (`CREATE INDEX IF NOT EXISTS`).
- No correlated subquery that re-runs per row over a large table. A poll or dashboard that recomputes an aggregate over all history gets a summary table or a short cache.
- Every growing table has a retention rule: what the rows are for, how long they keep value, and a scheduled job that deletes or archives the rest (window in a settings row, dry-run first, one audit row per run). Money and history rows are archived, never silently deleted.
- Reviews BLOCK on a new per-row correlated subquery over a large table; a missing index or retention rule is a review note that names the fix (BH-7123).

`bin/rules-pack.sh` component `index-on-create-table` refuses a diff that adds a `CREATE TABLE` with no `CREATE INDEX` on that table in the same diff (a handful-of-rows table carries `-- no-index: <table> <reason>`).

## Iron law: scalable tests (BH-7563)

The fleet rule lives in `rules/topics/14-scalable-tests.md` (rendered to `rules/CLAUDE.md`). It binds this repo's own suites too.

SCALABLE TESTS (iron law, BH-7563, 2026-10-19). If a test does not test an external service, the test must not call it. External services are auth (Clerk), mail, payments, LLMs, Composio, and any shared, rate-limited or metered service. The PR and merge-queue path must scale to any number of parallel runs and never stop because of a vendor.
1. One seam (adapter file) per vendor.
2. In test mode, the seam returns a local fake: seeded data, 0 network calls, and a throw on an unimplemented method.
3. Tests sign in through a test-only session route: test flag AND non-production AND a secret. A unit test proves 404 in production.
4. A small real-vendor contract suite (about 5 tests per vendor), 1 worker, runs on main and nightly. A PR runs it only when it changes that vendor's adapter or auth files.
5. Each test seeds its own data with unique ids. No order dependence. Parallel runs on one commit must pass.
6. A budget test asserts 0 vendor calls in the PR suite.
7. A vendor error in the contract suite is a vendor failure (skip with a reason plus an alert), never a code failure.
- PLAN must list, per vendor the code touches: the seam, the fake and the contract test.
- REVIEW tags each of these, when this diff adds it, `[BLOCK scalable-tests]`: a new PR-path test that calls a real vendor; a vendor client imported outside its seam; a test sign-in through the real provider outside the contract suite; a test-only route without the production-404 test; tests that share data or depend on order.

## Verification Contract

The FIRST fenced block is what `bin/batch-resolve.sh` runs once over a union
branch (`verify_cmd` takes its first non-comment line and `verify_union` evals it
in the union worktree). A union only ever changes files this repo declares
generated or union-mergeable — `env-templates/project.env.example`
(`.gitattributes`) and the paths in the `## Generated files` table, which since
BH-1175 is read from `docs/verification-map/index/tail.md` rather than from the
generated index it is copied into. Since BH-1247 most rows of that table (the
crontab renders, `catalog/lanes.json`, `env-templates/global.env.example`) are
git-ignored; `rules/CLAUDE.md` and `docs/PR-OWNERSHIP.md` are the committed
renders that remain. Every member already carries its own head-bound APPROVE and green
CI, and the train PR runs the full CI below in the merge queue before it lands.
So the union check is the source validation, the ten `--check`s and
the three suites that pin this lane, not the whole corpus:

```bash
HARNESS_TEST_SANDBOX=1 bin/verification-map-build.sh --check && HARNESS_TEST_SANDBOX=1 bin/lanes-build.sh --check && HARNESS_TEST_SANDBOX=1 bin/render-cron.sh --check && HARNESS_TEST_SANDBOX=1 bin/render-env-example.sh --check && HARNESS_TEST_SANDBOX=1 bin/render-rules.sh --check && HARNESS_TEST_SANDBOX=1 bin/render-doc-sections.sh --check && HARNESS_TEST_SANDBOX=1 bin/schema-build.sh --check && HARNESS_TEST_SANDBOX=1 bin/state-paths-build.sh --check && HARNESS_TEST_SANDBOX=1 bin/render-split.sh --check && HARNESS_TEST_SANDBOX=1 bin/render-ci-workflow.sh --check && HARNESS_TEST_SANDBOX=1 bash tests/verification-map-build-test.sh && HARNESS_TEST_SANDBOX=1 bash tests/verification-map-no-commit-test.sh && HARNESS_TEST_SANDBOX=1 bash tests/generated-files-train-test.sh
```

`bin/verification-map-build.sh --check` is no longer a drift check.
`docs/verification-map/README.md` is generated and git-ignored (BH-1175: it was
in 105 of the last 200 merges to main and turned main red three times in one day
through its union merge driver), so there is no committed copy to drift from.
`--check` validates what IS committed: every `docs/verification-map/entries/*.md`
parses, no two of them produce the same row, every document link resolves, and
no README is tracked in git.

`bin/lanes-build.sh`, `bin/render-cron.sh` and `bin/render-env-example.sh`
`--check` are not byte drift checks either since BH-1247 (their renders are
git-ignored): each validates the committed sources, proves the render is
deterministic, and refuses a tracked copy of the render (`--check-committed` is
the old byte comparison). They stay in the union command as the source
validation for those rows. `bin/batch-resolve.sh` regenerates the table's
paths BEFORE this command runs, so a green check means the regenerate worked.

`bin/render-rules.sh --check` IS a drift check (BH-1336), and its subject is the
first declared path that is still COMMITTED: `rules/CLAUDE.md`, the render five
box scripts copy verbatim into every `/root/.claude/CLAUDE.md`. A committed
render is the file a train would otherwise hand merge, so the table declares it
and this check is what proves the regenerate over the union actually ran — a
train that landed two siblings' renders glued together would put a file nobody
wrote on every box.

`bin/render-doc-sections.sh --check` is the second drift check (BH-5235.2). Its subject is
the second committed declared path, `docs/PR-OWNERSHIP.md`, rendered from the
section files in `docs/PR-OWNERSHIP.d/` so two PRs that each add a section add
two files instead of conflicting on one.

`bin/render-split.sh --check` is the third drift check (BH-9704). It renders
every row of every `catalog/splits.d/*.tsv` file from its fragment dir and
compares it with the committed render; its first subject is the PLAN-stage lib
`bin/lib/rb/plan.sh`, rendered from `config/rb-plan.d/`. A new split adds its
own registry file and needs no new line in the union command.

`bin/render-ci-workflow.sh --check` is the fourth drift check (BH-10228). Its
subject is `.github/workflows/harness-ci.yml`, the committed render of
`config/harness-ci/`. Its `--write` refuses (exit 4) when a merge side edited
the workflow by hand, so the train's regenerate never drops a hand edit.

`bin/schema-build.sh --check` (BH-4987, BH-6005) validates
`worker/jobs/schema.d/` and refuses the git-ignored render
`worker/jobs/schema.sql` back in git: schema.sql is not in git, so add or edit a
fragment, and every reader (the deploy, CI, the tests) composes its own.

`bin/state-paths-build.sh --check` (BH-8986) validates `catalog/state-paths.d/`
and refuses the git-ignored render `catalog/state-paths.json` back in git. A
new state/ path class is a new `catalog/state-paths.d/NNNN-<name>.json`.

`HARNESS_TEST_SANDBOX=1` is on each command on purpose: the hub runs this lane as
root next to a live `/root/harness`, and `tests/lib/scratch.sh` refuses to build a
scratch tree there without it. Without the prefix every train would be red on a
guard rather than on the code, which is the same as leaving the lane off.

The full suite is what `.github/workflows/harness-ci.yml` runs — `bash -n` on every
script, shellcheck at error severity, the verification-map generate-and-validate
step, the determinism lint, and every `tests/*.sh` in a loop:

```bash
for t in tests/*.sh tests/mc/*.sh; do bash "$t" || exit 1; done
```

PR lint now runs `bin/fast-lints.sh` (BH-3860), as two steps in the `lint` job
on ordinary PRs only. `fast always-lints` runs `bin/rules-pack.sh`, then
`--run` over the seconds-long always-suites minus the ones the rules pack
already ran, then `--assert-budget` on their timings against
`FAST_LINTS_BUDGET_S`. `share-mirror leakcheck pre-check` runs
`tests/share-publish-clean.bh-795-test.sh` only when the diff adds a file
outside `bin/share/mapping.py`'s text/font sets. Neither changes the
merge-queue batch, which still runs the whole corpus.

## Builder gate (BH-1524)

A build runs the ranked selection for its diff before it pushes, bounded:

```bash
bin/test-impact-gate.sh --base origin/main --table /tmp/gate.md
```

It ranks the selection by why each suite was picked (self > topred > reads > always >
named > source > learned > closure), shortest suite first inside a tier by the wall time
this box last recorded for it. `topred` (BH-9583) is the suites that turned the
most builds of this repo GATE_RED lately, in ranking order; look for one
`topred:` line (`docs/gates/builder-topred.md`). It runs that list until it hits its cap or its
time budget, both settings rows on the `fly-pool` lane
(`test_impact_gate_cap`, default 80; `test_impact_gate_budget_s`, default
450 s, BH-1554). Everything past either bound is named as left to CI. It is NOT every
suite the diff can reach, so check the left-to-CI list for a suite that pins
what you changed. `--table` is the PR body's gate table. The pool's
`HARNESS_SUITE_RUN` runs the same command for this repo. As root beside a live
harness it runs a snapshot of HEAD as `nobody`. A runner that cannot start, or
a gate stopped for no progress (BH-11582: no `impact-gate: done` line and no CPU
work for `run_build.verify.suite_stall_s` seconds; there is no total limit), is
recorded `HARNESS_EXIT: could-not-run`. Use
`bin/test-impact.sh select origin/main..HEAD --why` to see the reasons without
running anything.

`learned` (BH-6459) is a path edge a failed merge-queue batch taught the map
(`catalog/test-impact-learned.d/`) that the suite text does not name. A learned
`*` row stays `always`.

With `--fresh-main on` (or env `TEST_IMPACT_GATE_FRESH_MAIN=1`; default off)
the gate fetches origin's main into a private ref, merges it onto HEAD with
`git merge-tree`, and runs the run list's `always` suites on that merged tree
instead of on HEAD (BH-6459). A whole-repo ratchet can be green on HEAD and on
main and red on their merge. The pool builder turns it on through the
`fly-pool` knob `TEST_IMPACT_GATE_FRESH_MAIN` (default 1). Look for
`impact-gate: fresh main <sha12>: ran X of M whole-repo suite(s) on HEAD merged
with it`, and the `(fresh main <sha8>)` tag in `--table`. If main is already in
HEAD, the merge conflicts, the fetch fails or the runner is `plan` or `remote`,
the gate prints one `impact-gate: fresh-main: off (<why>)` line and runs those
suites on HEAD as before. `--fresh-ref <ref>` uses a local ref and does not
fetch.

On the `local` and `isolated` runners the gate also asks the suite ledger
(`bin/suite-reuse.sh plan --class builder`, BH-5354.1) which selected suites,
fast tier excepted, already passed at the same input fingerprint. It does not
re-run those. It prints `impact-gate: reused <suite> from <run_id> (<d>s)` for
each, then `impact-gate: reused R of N selected suites from the suite ledger
(~Ss not re-run)` after the summary line, tags them `(reused <run_id>)` in
`--table`, and records what it ran. A ledger it cannot reach, no credential or
a dirty tree prints `suite-reuse: off (<why>)`, and then every suite runs. That
is not a failure. `SUITE_REUSE=off` turns it off. CI does not trust builder
greens (BH-5354 I1), so a builder reuse never skips a merge-queue suite.

## Fly test host cert (BH-5210)

Never run `flyctl ssh issue` directly. On 2026-10-05 a hand issue with
`--overwrite`, into an unbounded redirect, looped for 44 hours and wrote 596 GB. Get a test-host cert with `bin/issue-testhost-cert.sh [--key PATH]
[--force]`, which runs the remote gate's bounded issue path
(`docs/REMOTE-GATE.md`, "Issuing a cert by hand").

## Iron law: schema and hot files (BH-9925)

The fleet rule lives in `rules/topics/19-schema-and-hot-files.md` (rendered to `rules/CLAUDE.md`). It binds this repo too: its D1 schema fragments, its catalogs and its generated files.
The plan gate (`bin/lib/plan-tables-looked.sh`, knob `PLAN_TABLES_LOOKED_AT_ENFORCE`) refuses a plan that adds a table with no `## Tables looked at` list.

SCHEMA AND HOT FILES (iron law, BH-9925, 2026-11-23). Parallel builds collide on hot files, and each build adds a table because a new table cannot break what exists. These rules keep files apart and the schema small.
HOT FILES:
- A hot file is a file that more than 1 in 5 merged PRs changed in the last 14 days. Split a hot file by area, or generate it from one small file per change.
- The database schema is a folder with one file per area, not one file. Schema reference docs, route lists and other aggregate pages are generated by a script. Nobody edits them by hand, and CI fails a hand edit.
- Change logs and migrations are one file per change, in a folder.
- Do not move the schema or other build inputs into database records to stop collisions. They must travel in the same commit as the code that uses them, and each parallel build needs its own copy.
- A split of a hot file conflicts once with every open PR that touches it. Merge the split when few PRs are open, not during a wave.
- A split schema has no `misc` or `other` file. Each area file holds about 25 models at most.
- A function that must cover every table (erase a company, erase a user, run retention) reads a registry table with one row per table. A build adds a row. It does not rewrite the function.
TABLES:
- Before a plan adds a table, it lists the existing tables that it looked at for the same kind of fact, and says in 1 line each why none fits. A plan with a new table and no such list is not ready.
- Prefer a column or a type value on an existing table over a new table for the same kind of fact (a log line, a note, a message, a run, a setting, a draft, a queue item).
- Before a plan adds a column to a table that has more than 40 columns, it says which area the column belongs to. If that area has 5 or more columns on the table, the plan moves them to an area table first, or files a ticket for it.
- A new table ships with its first writer and its first reader in the same slice. A table with no reader in the UI or a job is not done.
- A table that is empty 30 days after its release gets a decision: switch the feature on, or remove the table and its code.
- Use one audit table for every feature. Do not create an audit table for one feature. If the shared audit table lacks a field, add the field.
- An audit row outlives the record it describes. Do not cascade a delete from a record to its audit rows. Keep the record id and a label in the audit row.
- Use one once-ledger for "this was already sent, charged or processed": a key, a kind, the subject id and a timestamp, with a unique index on kind and key. Do not create a dedup table or a spend ledger for one feature.
- Do not add a "sent at" guard column to an entity table. Write a row to the once-ledger.
- Use the shared run log for cron and sync runs.
- A setting is a row, not a column. Store each setting as a row: a key, a value, a scope and who changed it. Use one shared settings table with a scope column. Do not create a settings table for one feature. A configuration table with more than 40 columns moves to rows before it gets a new setting.
- Do not add a set of columns to an entity table for each workflow step. Store each step as a row.
- If a new table replaces an old one, the same ticket moves every read and write to the new table and removes the old one. If it cannot, it names the ticket that does.
- Do not add a one-to-one side table to avoid a column change on the parent. Add the column, or move a whole area of columns to an area table.
- Do not clone a table to get around a migration gate that allows only additive changes. A constraint change, a column type change or a table removal goes through the project's contract-change lane (BH-9929), with a backup, a review and a named order of steps.
- Prefer a lookup table or a validated text column over a CHECK list for a set of values that grows.
JOBS AND INDEXES:
- A retention job deletes for real after its first reviewed dry run. The dry-run switch is a settings row, and its default after release is off.
- Do not add an index that is a left prefix of an existing index on the same table. Do not add a single-column index on a status, flag or boolean column. Each index names the query it serves.
- A scheduled job reports how many rows it read and wrote.
TESTS:
- A slice with a new table has two acceptance tests. One reaches the writer from an existing entry point. One reads the row back on a screen.
- A retention test seeds old rows, runs the job, and asserts that the rows are gone.
- If a feature has a new table, the proof after release is one real row in production that a user or a real event made. A seed row, a test row or a probe row is not that proof. The completion comment states "built and deployed, not yet exercised" until that row exists.
PLAN: a plan that adds a table or a model carries a `## Tables looked at` section: one line per existing table it looked at, and why none fits. It names the area file each new model goes in. A plan that adds no table may write `- none: this plan adds no table`. bin/plan-gate.sh refuses a plan that adds a table with no such list.
REVIEW: `[BLOCK schema-shape]` for a plan or a PR that adds a model or a table with no `Tables looked at` list, or with no reader in the UI or a job. A new single-file aggregate (one schema file, a route list or a reference page that every build edits by hand) is a `[NOTE]`.
