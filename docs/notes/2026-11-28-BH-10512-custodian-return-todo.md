# 2026-11-28 — BH-10512: the custodian's return_todo rung

Doc: CUSTODY

Ticket #10512 carries rows 12, 18 and 19 of the #9554 plan. Contract: `docs/CUSTODY.md`, section "The return_todo rung".

## What changed

- New hub lane `bin/custodian.sh tick`, every 5 minutes (`cron/lanes/787-custodian.cron`, registry `catalog/lanes.d/custodian.json`).
- The lane reads `GET /api/custody/due`. It runs only `return_todo`. Each returned ticket gets one reason comment and goes back to todo (board) or loses `ai-build` (GitHub Issues). Then its custody row settles `closed`.
- Three new settings rows: `custody.kill.return_todo` (1), `custody.return_todo.retry_min` (60), `custody.return_todo.max_per_tick` (20).
- No existing lane script changed. Every lane still writes its legacy file markers (row 19).

## Operator

- Stop the lane: `bin/harness-ctl.sh off custodian` (writes `flags/lane-off-custodian`).
- Stop only the action: set `custody.kill.return_todo` to `0`. Each due row then gets one `skipped` action row and waits `retry_min` minutes.
- Read: `grep CUSTODIAN logs/custodian.log | tail`.
- Alerts: `custodian-settings-unreachable`, `custodian-return-cap`, `custodian-kill-return_todo`, `custodian-return-<project>-<KEY>`.

## Production today

No production lane writes custody rows yet (C2 is not built). The lane reads 0 `return_todo` rows and writes nothing until a later slice writes such rows.

## Two facts found in the build

1. The settle route refuses the actor name `custodian` (`laneOf` in `worker/jobs/src/routes/custody.js`). The lane settles as `custodian-lane`.
2. `act` does not clear an ended lane lease, so `due_at` stays in the past after an act. The lane returns a row only after its `deadline_at` passed. A row due only because its lease ended is counted `waiting`. C1 must handle the same fact for the other rungs.
