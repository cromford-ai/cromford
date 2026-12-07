# BH-11461: a test helper in the diff no longer forces the serial lane

Doc: MERGIFY, MERGE-CONDUCTOR

## Problem

`qp_impact` (bin/lib/queue-partition.sh) decides the merge-queue lane of a PR.
It asks a PLAIN `bin/test-impact.sh select --why`. In a plain select every
`tests/lib/` path is infra (`ti_infra_re`), so a PR that changes one helper got
`lane=serial reason=full: infra change (tests/lib/<x>)`. 12 of 43 lane
decisions on 2026-12-03..05 had this reason (for example #11252, 4 files, for
`tests/lib/migration-lane.bh-8704.sh`).

## Rule

When the plain answer is `full: infra change (tests/lib/...)` and the knob is
on, `qp_impact` asks the BATCH select (`TI_BATCH_SELECT=1`, BH-6371) one more
time. The batch select places a helper through its helper closure. The PR takes
`lane=scoped` only when all of these are true:

1. No changed path is under `.github/` or is `.mergify.yml`.
2. No changed path has an `escalate` or `infra` row in
   `catalog/ci-batch-escalate.d/` (`tests/lib/scratch.sh`, `catalog/test-tiers.tsv`
   and the other selection and queue config). A rules lib that cannot be sourced
   keeps the PR serial.
3. The batch select exits 0, prints rows, and has no `full` row (an unmapped
   helper or an unknown-reach path keeps the PR serial).

The scopes are the non-always suites of the batch rows (the helper's reader
suites, closure included) plus one area scope per changed helper: the helper
path itself. One `PARTITION-NARROW <helper> suites=<n>` line goes to the
conductor log. Every other case keeps the plain answer, word for word.

Only the LANE decision changes. `bin/test-impact.sh`, `bin/ci-plan.sh` and the
batch test selection are not edited. A catalog data file with a specific map
row was already scoped on main (BH-7027); the suite pins that (N11).

## Knob and rollback

`QP_INFRA_NARROW`, settings row `lane.merge-conductor.qp_infra_narrow`, default
1 (on). `0` or `off` turns it off; any other value is on. To roll back, set the
row to 0. The fragment is
`catalog/lanes.d/merge-conductor.knobs.d/QP_INFRA_NARROW.json`.

## Combine with PR #11465 (BH-11464, direct-reach lane mode)

#11465 adds one line after the `full` check in `qp_impact`. This change only
edits the `full` check and sets `rows` to the batch rows. The PR that merges
second resolves one hunk and keeps both lines.

## QP_MAX_FILES measurement

Source: first-parent merge commits of `Merge pull request` on origin/main
(116e25528), 2026-11-22..2026-12-06, files = `git diff --name-only M^1 M`.
Merged PRs are the proxy for queued PRs. The GitHub API was not reachable from
the build box (HTTP 403), so the count is from local git history.

- 355 merged PRs in 14 days.
- over 25 files: 43 PRs (12.1%)
- over 40 files: 14 PRs (3.9%)
- over 60 files: 5 PRs (1.4%)

Recommendation: set `lane.merge-conductor.qp_max_files` to 40. That moves 29
PRs in 14 days (8.2%) out of the `too-many-files` serial reason; the 14 PRs
over 40 files stay serial. This change does not edit the settings row.

Tests: tests/queue-partition-infra-narrow.bh-11461-test.sh
