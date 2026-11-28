# BH-9557 (slice C0): dequeue-watch acts, and an unknown cause gets one solo run

Date: 2026-11-12. Ticket: example-org/cromford#9557. Slice C0 of five.

## What was wrong

- dequeue-watch shipped in observe mode (BH-3859). `DEQUEUE_WATCH_ACT` was 0 in the code fallback, the registry and the seed row. Each dequeue logged `WOULD_<ACTION>` and nothing was done.
- With act mode on, the class decided the action and the attribution did not. A dequeue whose cause was `unknown` but which named a failing suite got a fix round on the first red. An `unclassified` dequeue was always held for a person.

## What changed

1. dequeue-watch acts by default. `DEQUEUE_WATCH_ACT` is 1 in `bin/lib/dequeue-watch/act.sh`, `bin/lib/dequeue-watch/gather.sh`, the two observe-report guards of `bin/dequeue-watch.sh` and the registry. The fragment `worker/jobs/schema.d/202611280237-bh-9557-dequeue-watch-acts.sql` moves the seed row to `1` only when its actor is `seed` and its value is `0`. An operator's row keeps its value. `DEQUEUE_WATCH_ACT=0` is still observe mode, as an operator choice.
2. The cause decision. `bin/dequeue-watch.sh` passes the gathered `attribution` in the ctx. For `rule-break`, `scanner-fp`, `semantic-test` and `unclassified`:
   - `culprit`: a fix round. `unclassified` gets one too, with its hint. Before, it held.
   - `unknown` (or empty), no solo try on this head: one solo requeue. The row note is `solo run=<run_id>`.
   - `unknown`, a solo try from an earlier run: a fix round. The second red is the cause.
   - `unknown`, a solo row of the same run: nothing (already owned).
   - no `attribution` key (a direct caller): the old map.
   `textual-conflict`, `bystander`, `flake`, `stale-status` and `main-red` do not change.
3. The solo requeue (`_dqw_requeue_solo`). It writes the row note and the conductor's `batchvictim <slug>#<num> <head>` mark first, so a crash spends the try and never loops. Then it adds the repo's `solo_label=` from `config/mergify/repos/<repo>.conf` and requeues with `QR_KEEP_SOLO=1`. A repo with no `solo_label=` line gets a plain requeue, noted `no-solo-queue`. A requeue still needs a standing verdict (`MERGE` or `MERGE-WITH-NOTES`); without one the PR gets a lead-verdict request.
4. A second red on the same (PR, head, class) finds its claim refused by the solo row. dequeue-watch takes that row over for the fix round. If the fix-round bound is spent or the class is held, the takeover places the hold instead, with the critical `dqw-hold:` alert. Every note the fix round or the hold writes on that row starts with `solo-red run=<run_id>: `, so the solo evidence stays on the row. A later red on that head reads the row as already owned.
5. One kill flag per action kind: `DEQUEUE_WATCH_ACT_REQUEUE`, `_REQUEUE_SOLO`, `_FIX_ROUND`, `_LEAD_REQUEST`, `_HOLD`. Each defaults to 1 (registry and seed rows `lane.dequeue-watch.dequeue_watch_act_<kind>`). A flag at 0 stops that kind before the claim: a `KILLED_<KIND>` log line, one warn `dqw-kill:<kind>` per tick, outcome `killed`. The tick summary adds ` killed=<n>` only when n > 0.
6. Observe mode logs `WOULD_REQUEUE_SOLO` for an unknown cause; the observe report (`bin/lib/observe-report.sh`) counts it as a new bucket.
7. It never acts on a read failure. A settings outage with no cached copy on the box (`_lg_settings_state` = `none`) hides an operator's `0` rows, so `bin/dequeue-watch.sh` runs that tick in observe mode, raises one warn `dqw-settings-unread` and adds `err=settings-unread` to the summary. That tick is not an observe-report tick. A `DEQUEUE_WATCH_ACT` already in env is kept. An unknown cause with no `run_id` in the ctx is `unread` (nothing claimed): without a run id a re-read of the same dequeue would read as a second red.

## One solo try per head

The conductor's batch-victim rule (`mc_bv_solo`, BH-9253) and dequeue-watch read and write the same `batchvictim <slug>#<num> <head>` attempt mark. A head the conductor already requeued solo gets a fix round from dequeue-watch on its next red, and the reverse.

## Operator steps

- Check the hub row: `bin/harness-ctl.sh show dequeue-watch`. If `DEQUEUE_WATCH_ACT` shows an operator value of `0` (the BH-3859 plan recorded `set_by: operator-mac-session`), dequeue-watch still observes. The fragment does not overwrite an operator row. To let it act: `bin/harness-ctl.sh set dequeue-watch DEQUEUE_WATCH_ACT 1`. This build could not read the hub row (the worker did not answer from the build box).
- Stop one kind of action: `bin/harness-ctl.sh set dequeue-watch DEQUEUE_WATCH_ACT_<KIND> 0`.

## Not in this slice

C1-C4 of BH-9557 (lead BLOCK, self-check, CI red, prequeue red on main, READY deadline, red-main park, closed-unmerged, close retry, comment once). They register custodian actions in the BH-9554 C1 dispatch, which is not built. See `docs/CUSTODY.md`, "Post-PR actions (BH-9557)".

## Tests

`tests/mc/dequeue-requeue.bh-9557-test.sh` (unit cases on `dqw_act`, the schema fragment in SQLite, and the shipped lane through `tests/fixtures/dequeue-watch/requeue-solo.bh-9557.sh`). Premises changed in `tests/dequeue-watch-ship-dark.bh-3859-test.sh` (the default is act) and `tests/dequeue-watch.bh-3719-test.sh` (A2-unknown, A4). The R-SECOND-RED-* cases cover the takeover: fix round, hold on a spent bound or a held class, the note prefix, and a third red.

Premise changed in `tests/project-loops.bh-5944-test.sh` (D-dqw2 runs the dispatch with `DEQUEUE_WATCH_ACT=0`).

Carries the two `worker_catalogs` lines in `tests/custody-schema.bh-9554-test.sh` from base #9571, so shards 7 and 8 are green; the same edit on #9571 merges clean.

Repair of #9610 (2026-11-28): R-RUN-EMPTY and R-LANE-settings-unread in `tests/mc/dequeue-requeue.bh-9557-test.sh`, D1-outage in `tests/dequeue-watch-ship-dark.bh-3859-test.sh`. Premise changed in both suites: the act-by-default lane cases (R-LANE, D1) now seed a fresh, empty settings cache, because with no settings answer the lane observes.
