# BH-9694: a pre-queue red that main shares waits for main, not for a person

Doc: MERGE-CONDUCTOR

## Cause

`pr_worker`'s READY arm moved the row to BLOCKED_HUMAN on every pre-queue
`red`. When the same suites were red on the main tip too, the PR was not the
cause, and only a fix on main could clear the block.

## Change

1. The `red)` arm of the pre-queue gate
   (`config/merge-conductor.d/3500-the-pre-queue-gate-bh-4545-a-head-that-f.txt`,
   rendered into `bin/merge-conductor.sh`) asks `mc_pq_main_red_wait`
   (`bin/merge-conductor.d/bh-9694-prequeue-main-red.sh`) first.
2. When every suite of the red is red on PQ_MAIN by BH-9919's evidence
   (`_mc_mrs_red`: `state/selection-gate/baseline/<sha>/`, `prime.tsv`), the
   row stays READY with ready-why kind `main-red`. No BLOCKED_HUMAN, no
   evidence comment, no PREQUEUE_RED line.
3. Each suite goes once per (repo, suite, main) to the suite quarantine
   (`bin/jobs-client.sh suite-quarantine-put`, BH-9697). The mark is written
   only after rc 0. A failure is retried next tick.
4. The gate's cache key holds PQ_MAIN. On a new main tip a green verdict
   enqueues, the same red waits again, and a red that main does not share
   blocks as before.
5. The cap counts the distinct main tips one (PR, head) waited on. At the cap
   the row goes to BLOCKED_HUMAN, and the reason ends
   `main-red wait cap <n> main tips reached`.

Only the harness repo has the evidence, so other repos keep today's path. The
ejected-head requeue (`ec_requeue_gate`) does not change.

## Knobs

- `lane.merge-conductor[.<project>].mc_prequeue_main_red_wait`: 1 on, 0 off
  (rollback).
- `lane.merge-conductor[.<project>].mc_prequeue_main_red_wait_max`: 12 main
  tips, 0 = no cap.

## Probe

`grep -E 'PREQUEUE_MAIN_RED_(WAIT|HANDOFF|HANDOFF_FAILED|CAP)' logs/merge-conductor.log | tail`

Test: `tests/mc-prequeue-main-red.bh-9694-test.sh`.
