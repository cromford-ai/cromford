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

## Slice 2b: the no-milestone park and the session idle stop

### Hub park after N capped rounds with no strong milestone

A key whose rounds each ended at the stall window with no strong milestone
was offered again without a bound of its own. Now the reap brings the round's
ledger (`milestones.tsv`, added to `POOL_RECORD_FILES` and to the ssh pull
list) to the hub. `pool_cap_forward` counts the round's strong milestones
(step, tests, plan, review; `work` is weak and is not counted) and writes the
count as the 10th field of the key's cap-sigs row, and the ledger's cksum as
the 11th. A round with an unknown count keeps the 7-field row.

- After `lane.fly-pool.<project>.pool_no_milestone_rounds_max` capped rounds in
  a row with a count of 0 (knob `POOL_NO_MILESTONE_ROUNDS_MAX`, fallback 2,
  0 = off), the key is parked the way the gate-retry park does it: queue row
  FAILED with `no-milestone park: …`, nothing requeued, 1 `NO-MILESTONE PARK`
  alert. A park is never a pass.
- Unknown is never zero. A round with no ledger, a ledger that is not the
  ledger's shape, a ledger with no `base` row, or the ledger of an earlier
  round of the key has the count `-`. It is offered again and it ends the run.
- A gate round is not counted (`POOL_GATE_RETRY_MAX` owns it).
- Look for `ROUND MILESTONES <KEY>: stage=… strong=…` in `logs/fly-pool.log`.

### The park marker (review note 1 of #11604)

After a gate-retry park the old rows stayed in the cap-sigs file, so the
first could-not-run after a person's requeue parked at once. Each park (both
kinds) now appends one marker row with stage `park`. It ends every run that
the park rules count, and `pcf_decide` does not read it. The round after a
requeue is try 1 again.

### The session idle stop (bin/lib/execute-no-progress.sh, context_meter)

A session of any stage that the context meter reads is stopped when it shows
no activity for a rolling window. Activity is a change of one of: the
session's context tokens, its message count, the worktree snapshot, the bytes
of the suite progress side files (`HARNESS_SUITE_PROGRESS_FILE` and each
`*.progress` in the build dir). A poll that cannot read the transcript or the
worktree is activity.

- Row `lib.execute-no-progress.session_idle_stop_s` (knob
  `SESSION_IDLE_STOP_S`, fallback 2400, 0 = off). It is a window on no
  activity, not a limit on total time.
- The floor: the effective window is never under
  max(`run_build.verify.suite_stall_s`, `run_build.verify.suite_stall_cpu_only_s`),
  each read with its project override, plus the margin row
  `lib.execute-no-progress.session_idle_floor_margin_s` (knob
  `SESSION_IDLE_FLOOR_MARGIN_S`, fallback 300, range 60..3600). A row value
  under the floor is raised to the floor, with 1 line in
  `logs/claude-cost.log`. With the fallbacks the floor is 2,100 s, so the
  default 2,400 s is the value that runs. project-6-os
  (`suite_stall_cpu_only_s` 7200) has the floor 7,500 s, and that is its
  window.
- One source for the stall rows: `setting_get` of the jobs client, the reader
  `sgp_run` uses (`sgp_int`), with the same order (project row, then fleet
  row, then fallback). When the reader is not loaded or a read ends in an
  outage, the floor is not known: the stop is OFF for that call and 1 line in
  `logs/claude-cost.log` says so. A doubt is never a stop.
- The idle check, with its worktree snapshot, runs on each N-th meter poll:
  row `lib.execute-no-progress.session_idle_check_polls` (knob
  `SESSION_IDLE_CHECK_POLLS`, fallback 4, range 1..40). Measured on a checkout
  of 16,251 tracked files with 171 changed files: 1.1 to 1.2 s per snapshot.
  With the poll of 15 s the check runs each 60 s.
- The job event of an idle stop is `SESSION_IDLE_STOP`, and the phase note
  starts with that word. It is not `BUDGET_STOP`, which the worker's retry
  rule reads as terminal.
- The stop: marker `$OUT.idle`, then TERM. agent-call ends the call rc 143 as a
  policy stop (no model escalation, no vendor failover).
- The caller: `CC()` checkpoints and calls the same stage again. A second idle
  stop in a row with the same tree and no new strong milestone returns the rc
  to the stage. The execute run uses its BH-9123 relaunch loop (rc 143).
- Not built: a session of a runner the meter does not read (not claude, or a
  lane with no context ceiling) gets no idle stop.
- A limit to know: a command that the session runs directly (not through
  `sgp_run`), writes only git-ignored files and gives no progress file shows
  no activity. The session is stopped after the idle window. This is the same
  rule the suite runner has: CPU work with no result line is allowed for
  `suite_stall_cpu_only_s`, and the idle window is above it. CPU time is not
  in the fingerprint.
- The ledger is one file per build dir. The no-milestone count reads the whole
  file. A build dir that is resumed with the rows of an earlier round is not
  counted as 0, so the error is toward no park.
- A limit `pool_no_milestone_rounds_max` above `POOL_CAP_SIG_KEEP` + 1 is read
  as `POOL_CAP_SIG_KEEP` + 1.
- `CC()` deletes `$out.idle` before each call it makes, so a marker of an
  earlier call starts no checkpoint and no second call. A second call that is
  refused before a session starts (rc 74) gives the stage that rc.

Suites: `tests/no-milestone-park.bh-11583-test.sh`,
`tests/session-idle-stop.bh-11583-test.sh`.

## Slice 2c: the lens restore

The gate run row, the account lease renewal and the watchdog alert of slice 2c
are built by BH-11674 (PR #11696): see
`2026-12-11-BH-11674-slice-2c-gate-row-lease-alert.md`. This section is part H.

### The lens restore (bin/lib/pool-cap-forward.sh, bin/lib/rb/review.sh)

- Before: the next machine of a gate-only retry ran each review lens again.
  The directive named the lenses, but the artifacts were not on that machine.
- The record: `lens-pass.tsv` is file 33 of `POOL_RECORD_FILES`. The worker has
  an exact read, `GET /api/pool/records?project=&key=&machine=&build_dir=`,
  that answers the record of that machine and build dir also after the hub's
  reap stamped it (`EXACT_READ_SQL`, index `uq_pool_record_files_file`). The
  `since` read is unchanged: a reaped record is never its answer.
- The hub: when the gate forward names 1 or more lenses AND the reap read the
  round's result from the pool record, line 2 of `cap_brief` is
  `cap-record: machine=<machine-id> build=<build-dir>` (`pcf_record_line`).
  The hub removes each `cap-record:` line from a machine's brief before it
  writes the queue file, so only the hub writes that line.
- The next machine: `pcf_lens_restore` runs once before the lens loop. It
  copies a lens artifact into the build dir only when ALL of these hold:
  line 1 is the gate directive and names the lens; line 2 is the record line;
  HEAD's tree is the directive's tree; the worktree is clean; the branch has
  a diff; the record of exactly that machine and build dir is readable and
  its RESULT is `CAPPED stage=gate`; the record's `lens-pass.tsv` has the row
  `<lens> TAB <tree>`; the record holds the artifact with a body; the build
  dir has no artifact of that lens.
- No verdict is written. The review stage's resume check reads the restored
  artifact on this machine (`LENS_APPROVED`, with the level cap and the trace
  rules) and compares `review-head` with HEAD. A restored artifact that does
  not approve is not a skip: the lens runs.
- Any failed condition restores nothing, gives one `LENS RESTORE` log line with
  the reason, and the lens runs.
- The suite run before the lenses is not skipped. The gate is the part that is
  tried again.
- A build with a restored lens never merges at tier 1: the runner marker of
  the lens is on the first machine, so the judge cannot be proved here
  (`lens-restored.tsv`, read in `bin/lib/rb/pr.sh`).
- Off switch: row `lane.fly-pool.<project>.pool_lens_restore` = 0 (knob
  `POOL_LENS_RESTORE`, default 1). It needs `pool_record_read` = 1 for the
  project: with no record, the hub writes no record line.
- A limit to know: the retention rule deletes a reaped record after
  `retention.pool_record_files.reaped_days` (1 day). A retry that starts later
  finds no record and each lens runs.
- Suites: `tests/lens-restore.bh-11583-test.sh`,
  `worker/jobs/test/pool-records-exact.bh-11583.test.js`.

### Small corrections

- `rules/topics/23-progress-not-clock.md`: the idle stop works in a stage whose
  timeout is above the effective window. PLAN and the review lenses (600 to
  1,200 s) end at their timeout first.
- The `ROUND MILESTONES` log line of a round with a strong milestone reads
  `strong=<n>, count reset` (review note 3 of #11609).
- Not changed in this slice (review note 2 of #11609): an execute relaunch on
  rc 143 counts toward `EX_MAX` (`AGENT_LEDGER_MAX_ATTEMPTS`, 3). 3 idle stops
  of an execute run that made progress between them end the stage. Slice 3
  changes the count to stops with no progress.
