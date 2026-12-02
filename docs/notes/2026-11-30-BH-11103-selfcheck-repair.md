# BH-11103 (C0): the lead lane repairs a refused self-check body

## What changed

Gates 7 and 8 of the lead-review worklist (`bin/lib/lead-gates.d/75-self-check.sh`,
`78-body-lint.sh`) run the pre-review self-check (`bin/lib/pr-self-check.sh`).
Before BH-11103 a refusal had one action: `lgsc_hold` posted a comment and held
the head until `PR_SELF_CHECK_MAX_WAIT_MIN` (30 minutes).

Now a refusal first goes to `lgsc_repair` (`bin/lib/lead-gates-selfcheck.sh`):

1. `pbr_build` (`bin/lib/psc-body-repair.sh`) reads the plan the PR diff carries:
   the first `.harness/specs/*/plan.md` in `base...head`, with `git show <head>:<path>`.
2. If a refusal is repairable, it appends the missing text after the body.
3. The lane PATCHes `repos/<slug>/pulls/<n>` `body` one time.
4. The self-check runs again on the new body in the same tick.
5. If the new body passes, the job is requested on this tick and no refusal comment posts.
   If a refusal stays, `lgsc_hold` holds and comments as before, and names only what is left.

## What the lane repairs

| Rule | Text appended | Source in the plan |
|---|---|---|
| `body-why` | `## Why` | the plan's `## Why` section, else the first paragraph under its first `## Scope...` heading (3 or more words) |
| `body-acceptance` | `## Acceptance tests` | the plan's `## Acceptance tests` section (3 or more words) |
| `test-ownership` | `## Test changes` with `TEST-CHANGE:` lines | `psc_test_change_section <plan> ""`, only when it names every refused path with a premise |

## What the lane never repairs

`closes-not-met`, `evidence-head`, `plan-files`, `foreign-commits`,
`body-live-probe`, `plan-validate` and every other rule. A record cannot
supply a judgement: a "Files outside the plan" reason or a live probe must come
from the author. A PR with no plan in its diff is never edited.

## Markers

- In the body: the appended text sits between
  `<!-- psc-body-repair head=<40hex> -->` and `<!-- /psc-body-repair -->`.
  A body that holds a block for the same head is not repaired again.
- In `state/lead-review-enqueue/selfcheck-<slug_>-<n>-<h12>`: line 1 stays the
  first-sight epoch (the fallback clock). New lines `repaired <cksum>` (after a
  2xx) and `repair-failed <cksum>` (after a failed PATCH, with one log line).
  The lane tries one PATCH per (PR, head, body cksum), never more.

## The fallback

The lead review request fires at the `PR_SELF_CHECK_MAX_WAIT_MIN` deadline in
every hold shape. `tests/selfcheck-fallback.bh-11103-test.sh` proves it (F1-F9).
F6 found a defect: a marker whose first line was not a number stopped the tick
under `set -u`, so no request fired. `lgsc_hold` now fails open on it.

## Where the libs are sourced

Attempt 1 sourced `bin/lib/psc-body-repair.sh` at the top of
`lead-gates-selfcheck.sh`, and that file sourced `pr-self-check.sh` at its top.
A caller that defined a stub `psc_check` first lost the stub
(`tests/pr-self-check-validate.bh-7072-test.sh` H2 went red). Two rules now:

1. `lead-gates-selfcheck.sh` does not source `psc-body-repair.sh` at load time.
   `lgsc_repair` sources it on its first call.
2. `psc-body-repair.sh` has no top-level source. `pbr_build` sources
   `pr-self-check.sh` in its own body, only when `_psc_section` or
   `psc_test_change_section` is not defined. `lgsc_repair` calls `pbr_build`
   only in `$( ... )`, so that source never replaces a caller's function.

Test R15a-d pins both rules.

## The knob

`PR_SELF_CHECK_REPAIR` (lead-review lane, row
`catalog/lanes.d/lead-review.knobs.d/PR_SELF_CHECK_REPAIR.json`, default 1).
Set 0 to stop the repair: the refusal is commented and held as before.

## Tests

- `tests/selfcheck-repair.bh-11103-test.sh` (R1-R15)
- `tests/selfcheck-fallback.bh-11103-test.sh` (F1-F9)
- fixture layer `tests/lib/lead-gates-fixture.bh-11103.sh` (PATCH pulls/<n>)
