# Stages run while they make progress (BH-11583)

Doc: FLY-POOL, CHECKPOINTS

## Why

A pool round ended at a fixed time (the machine soft cap, the split execute
budget, the 6 h claim release) while it followed its plan. A pre-PR gate that
could not run ended the build `BUILD_DEFERRED`, and the next round bought a
new PLAN, a new EXECUTE and each review lens again for a tree that was
complete.

## Slice 1: the stall rule

The machine soft cap is a stall window. `bin/lib/stage-progress.sh` keeps a
ledger of milestones per round (`milestones.tsv`, `MILESTONE` stage events).
A round ends `CAPPED` only after `lane.fly-pool.<project>.pool_machine_soft_cap_s`
seconds of work with no real milestone. A work tree change is weak evidence
(`lane.fly-pool.<project>.pool_machine_work_only_s`). Suites:
`tests/stage-progress.bh-11583-test.sh`,
`tests/queue-claim-live-build.bh-11583-test.sh`.

## Slice 2a: the gate-only retry

### Machine (bin/lib/prepr-verify.sh, bin/lib/pool-stage.sh)

The pre-PR gate or the rebase typecheck could not run after its retries
(`run_build.verify.cnr_retries`). On a pool machine (`BUILDER_EXEC=1`)
`ps_gate_handoff` checkpoints and pushes the branch, publishes the plan and
writes `brief.md` with two lines:

    - cap-signature: stage=gate cap=<cap_s> tree=<40-hex> progress=none
    - gate-retry: step=<s> cause=<c> tree=<40-hex> work=<w> files=<done>/<total> lenses=<l>

`work` is the first 16 hex of the patch id of `git diff $BASE...HEAD`, the
branch's own work. It does not change when only the base moved. `files` is the count of completed test files on the `HARNESS_STALL:` line of
the suite record (`0/unknown` when the run gave none). `lenses` is the list of
review lenses that this machine recorded as approved for exactly that tree
(`$BUILD/lens-pass.tsv`, written by `bin/lib/rb/review.sh` after its own
verdict read), or `none`. The RESULT is `CAPPED stage=gate after=<n>s`, exit 3,
with one `BOX FAULT` alert. Off the pool, or when the tree is not on origin,
the build ends `BUILD_DEFERRED` as before. It is never a pass.

### Hub (config/fly-pool.d/3360-bh-9778-cap-forward.sh)

A `gate` round always goes forward: `cap_brief` starts with

    cap-forward: gate tree=<40-hex> lenses=<l>

and the next machine adopts the published plan (no PLAN call) and skips
EXECUTE when its adopted head has that tree (`pcf_handover_due`). The review
lenses run again on that machine: the lens artifacts are not on it.

The round's row in `state/pool-cap-sigs/<project>/<KEY>.cap-sigs` gets an 8th
field, the completed files, and a 9th, the work id (the tree when the line
gave none). A gate try has no new progress when the gate try before it had
the same work id and it completed no more test files. A base that moved is
not progress. After
`lane.fly-pool.<project>.pool_gate_retry_max` such tries in a row (knob
`POOL_GATE_RETRY_MAX`, fallback 2, range 1..5) the key is parked:

- the queue row is closed FAILED with the reason `gate-retry park: … step=<s> cause=<c>`;
- nothing is requeued, and `br_from_queue` does not rebuild that reason;
- one alert (`GATE-RETRY PARK`) names the step, the cause, the tree and the files.

A park is a record of could-not-run. It is not a review finding and not a
pass. A person requeues the ticket after the cause is fixed.

### The call guard key: not built

A gate-only retry makes 0 execute calls, so it does not meet the call guard.
A count of the execute run per start tree of a resumed branch is not built:
`bin/lib/call-guard.sh` is pinned against origin/main
(`tests/triage-repeat-refused.bh-9818-test.sh` V2) and a change needs the
owner's approval.

Suite: `tests/gate-only-retry.bh-11583-test.sh`.
