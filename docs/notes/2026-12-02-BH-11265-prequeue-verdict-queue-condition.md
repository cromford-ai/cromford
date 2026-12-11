# BH-11265: no default-queue entry without a pre-queue verdict

Doc: MERGIFY, MERGE-CONDUCTOR

## What changed

- `config/mergify/repos/cromford.conf` sets
  `default_status_check=prequeue-verdict`. `.mergify.yml` carries the render:
  `check-success = prequeue-verdict` in the `default` queue's
  `queue_conditions` only. Mergify now refuses a head with no
  `prequeue-verdict` = success, whatever actor adds `merge-queue`. The hotfix,
  solo and flake-fix queues keep their rules. This is the BH-5441 flip
  (docs/MERGIFY.md section 2.2).
- New conductor hook `pq_unverdicted` (`bin/merge-conductor.d/bh-11265-prequeue-unverdicted.sh`),
  called from fragment 1700 (`config/merge-conductor.d/`) after
  `mc_nhv_unqueue`. On a repo whose conf has the key, a head with
  `merge-queue`, no `queued`/`checking`/`fix-main-red`/solo/flake-fix label and
  no `prequeue-verdict` status loses the label once per (PR, head), with one PR
  comment that names the missing step. The READY arm then runs `pq_gate`,
  publishes the status and adds the label back.
- `lr_ci_required` (`bin/lead-review.sh`) skips `prequeue-verdict`, as it skips
  `lead-verdict`: the name is a commit status, never a check run, so without
  the skip the lead review's CI-green skip never fired.
- Knob `MC_PREQUEUE_UNVERDICTED` (settings row
  `lane.merge-conductor[.<project>].mc_prequeue_unverdicted`, default 1,
  0 = off).

## Why

PR #10027 was queued 7 times from a person's `merge-queue` label, and its head
never passed the pre-queue gate. The default queue asked for no pre-queue
result.

## The Mac path

A path that adds `merge-queue` itself must first publish the commit status
`prequeue-verdict` = `success` on the head, beside its `lead-verdict` or
`harness-verdict` success. A head without it is not lost: the hook takes the
label off once with one comment, and the conductor gates and re-queues it.

## How to check it

- `grep PQ_UNVERDICTED logs/merge-conductor.log`
- `gh api repos/example-org/cromford/commits/<head>/status --jq '.statuses[]|select(.context=="prequeue-verdict")|.state'`
  on a queued head prints `success`.
- Tests: `tests/mc/prequeue-unverdicted.bh-11265-test.sh`,
  `tests/mergify-prequeue-verdict.bh-11265-test.sh`.

## Rollback

- Hook only: `lane.merge-conductor.mc_prequeue_unverdicted=0`.
- Queue condition: delete the conf line, edit `.mergify.yml` to match, run
  `bin/mergify-template.sh --check`, then `bin/mergify-sync.sh apply
  example-org/cromford`.

Plan: `.harness/specs/BH-11265/plan.md`.
