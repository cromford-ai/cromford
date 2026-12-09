# BH-11584: the triage tick finishes its close-out work

Date: 2026-12-08. Evidence: `box-project-6-os-1`, project project-6-os.

## What was wrong

One triage tick took 24 minutes (`TICK-STEPS total=1433.5 pr_state=858.4 shard_prepare=312.2`) and closed nothing out.

1. **The `pr_state` step read no PR.** `state/project-6-os.prstates` was empty and the log has no `prstates refresh` line. The time was `_tsh_fp_builds` (`bin/lib/triage-shards-lib.sh`). For each unit key it resolved the key of every build dir of the project, with about 8 forks per dir. The box had 2,319 such dirs: 29 s per key. `triage_prstates_refresh` asks once per key, and each prepare worker asks 2 to 4 times more.
2. **The prepare step had a fixed limit.** `TRIAGE_SHARD_PREP_TIMEOUT_S` (300 s) stopped a whole batch. 16 workers that were all moving (4 CPUs, 29 s per scan) were stopped on each tick, so `dispatched 0 shards` repeated for days.
3. **One close-out per result dir.** project-6-os had 732 un-commented result dirs (524 `PLANNED`, 116 `CAPPED`); the sweep reads 30 a tick.
4. **The close-out alert came back every 6 hours per key** (the fleet default `ALERT_REMINDER_S`): 21 lines for TK-4098 in 7 days.
5. **65 lifecycle rows stayed in `pr_open` (30) and `in_queue` (35)** for PRs that ended in November, before the PR close hook existed.

## What changed

| Part | Change |
|---|---|
| `_tsh_fp_builds` | A dir whose name has no `-<key>` followed by the end or a non-digit is dropped with no fork. `triage_shard_key` still decides each dir that is left. Same output. On the box: 16 keys in 16 s (before: 29 s per key). |
| Prepare step | `triage_prepare_pool`: no limit on total time. The workers still running are stopped only after `TRIAGE_PREPARE_STALL_S` with no progress (no worker ended, none started). A free slot is filled at once. |
| Ticket that stalls | `triage_prepare_stall_judge` decides whose stall it is. A stopped ticket gets a stall record only when at least 1 other ticket of the tick has a prepare answer, the stopped tickets are at most `TRIAGE_PREPARE_BLAME_MAX` (2), and they are fewer than the answered ones. 2 records: one warn (`prepare-stall:<project>:<KEY>`), then not started for `TRIAGE_PREPARE_STALL_SKIP_S`. Else one log line `prepare stalled for N of M tickets … no ticket is blamed`. |
| What the pool does not fix | Workers that all start together and all need more than the stall window are still all stopped. That was the shape of the incident. The scan filter in `_tsh_fp_builds` fixes the incident; the pool removes the limit on total time. |
| Results sweep | `rt_supersede_older_results`: an un-commented dir whose own first RESULT word is `PLANNED` or `CAPPED` gets `COMMENTED` = `superseded (BH-11584): …` when its ticket has another un-commented dir. Those two words are build steps and owe no close-out. No other word is marked. No file time is read. A ticket with only `PLANNED` / `CAPPED` dirs keeps the one with the highest name stamp. |
| Close-out alert | `closeout_overdue_note` passes `CLOSEOUT_OVERDUE_REMIND_S` as `ALERT_REMINDER_S`: one line per key per day. |
| Stale lifecycle rows | `bin/lifecycle-stale-close.sh <project> [--apply]`, dry run by default. |

## Settings

| Env (row) | Fallback | Meaning |
|---|---|---|
| `TRIAGE_PREPARE_STALL_S` (`lane.run-triage[.<project>].triage_prepare_stall_s`) | 300 | seconds with no prepare progress before the running workers are stopped; 0 = never |
| `TRIAGE_PREPARE_STALL_SKIP_S` (`lane.run-triage[.<project>].triage_prepare_stall_skip_s`) | 86400 | how long a ticket that stalled twice is not started; 0 = never skip |
| `TRIAGE_PREPARE_BLAME_MAX` (`lane.run-triage[.<project>].triage_prepare_blame_max`) | 2 | the most tickets one tick may blame for a stall; 0 = never blame a ticket |
| `TRIAGE_SWEEP_SUPERSEDE` (`lane.run-triage[.<project>].triage_sweep_supersede`) | 1 | 0 = each result dir gets its own close-out, as before |
| `CLOSEOUT_OVERDUE_REMIND_S` (`lib.orphan-reconcile[.<project>].closeout_overdue_remind_s`) | 86400 | seconds between two ALERTS.log lines of one overdue key; floor 3600 |

`TRIAGE_SHARD_PREP_TIMEOUT_S` is removed. A row or env line with that name is now ignored.

## The one-time repair

Run on the box that owns the project, dry run first:

```bash
bin/lifecycle-stale-close.sh project-6-os            # prints would-close / would-abandon / keep per row
bin/lifecycle-stale-close.sh project-6-os --apply    # moves the rows; one audit row per run
bin/jobs-client.sh lifecycle-stuck project-6-os | jq '[.rows[] | select(.phase == "pr_open" or .phase == "in_queue")] | length'
```

It moves a row only when the PR in its history names the ticket, the PR is merged or closed, and the issue is closed. Each other row is kept with its reason.

## On a live box

- `grep TICK-STEPS logs/<project>.log | tail -3`: `pr_state` in seconds.
- `grep "prepare step made no progress" logs/<project>.log`: a stall stop.
- `grep "prepare stalled for" logs/<project>.log`: a stall that was blamed on no ticket.
- `grep "results sweep: .* PLANNED/CAPPED result dir" logs/<project>.log`: the supersede step.

## Rollback

Revert the PR. `TRIAGE_SWEEP_SUPERSEDE=0` turns the supersede step off with no deploy. `TRIAGE_PREPARE_STALL_S=0` removes the stall stop. A `COMMENTED` file that starts `superseded (BH-11584)` can be deleted to put that dir back on the sweep list.
