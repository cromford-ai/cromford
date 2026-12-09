# No second PLAN, one retry owner (BH-11603, items 4 and 5 of BH-11583)

Doc: FLY-POOL, AGENT_ARCHITECTURE

## Why

A key that capped after its plan and had step commits on its branch could be
offered as a plan job again. That bought a second PLAN call for work that was
already planned. Also, the stranded-ticket watch and the triage-tick reconcile
re-offered keys that the pool's progress rule had parked. Two owners retried
one failure.

## Item 4: no second PLAN

- A capping machine writes one more brief line:
  `- step commits on the branch: <n|unknown>`. `ps_cap_fire` and
  `ps_gate_handoff` (`bin/lib/pool-stage.sh`) write it after
  `- plan published for the next machine:`. The count is the
  `<KEY> step s/N` commits on `BASE..HEAD`, read from the tree after the
  checkpoint (`stp_steps`). `unknown` when the stage-progress lib is not
  loaded or the base does not resolve.
- `ppo_plan_kept` (`bin/lib/pool-plan-once.sh`) reads the newest hub build dir
  of the key that has a RESULT (`builds/pool-<p>-<KEY>-<12 digits>`). It holds
  when that RESULT is `CAPPED stage=<s>` with `s` not `plan`, the brief says
  the plan was published, and the step count is 1 or more.
- `pool_vm_job_kind` (`bin/lib/pool-vm-size.sh`) answers `execute` instead of
  `plan` when `ppo_plan_kept` holds. The job then gets `stage:"execute"` and a
  compute machine, and adopts the published plan.
- Knob `POOL_NO_SECOND_PLAN`, row `lane.fly-pool.<project>.pool_no_second_plan`,
  fallback 1. 0 restores the kind decision of BH-9065.
- The thread exception stays with the machine: the preplan adopt check
  discards a plan older than an uncited ticket comment, and that build plans in
  place. The hub reads no thread.

## Item 5: one retry owner

`bin/orphan-reconcile.sh` (both modes) does not launch or re-offer a key whose
queue row is `failed` with a pool park reason: `gate-retry park:`,
`no-milestone park:`, or any `<x> park: … parked, not requeued`. It writes one
`<stranded|reconcile>: <KEY> (issue #<n>) skip :: the pool parked it (<reason>)`
log line and puts `<KEY>:progress-parked` in `skipped=`. It reads no extra
queue row, writes no queue row, no re-offer ledger line and no NEEDS_HUMAN
marker. A RESUME or new input requeues the row through run-build, which lifts
the skip.

## Suites

`tests/pool-no-second-plan.bh-11603-test.sh`,
`tests/orphan-reconcile-progress-park.bh-11603-test.sh`.

## Not built here

Item 3 (the call guard reads progress: needs the owner's approval for a change
to `bin/lib/call-guard.sh`), the hub no-milestone park (open PR #11609),
slice 2c (gate run row), slice 3 (pre-push gate components, queue order by
progress, item 6) and item 7 (the console, example-org/cromford-console#83).
