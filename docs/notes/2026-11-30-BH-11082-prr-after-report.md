# BH-11082: the rest of BH-10351 (fixture clock for the wake mirror, the after-report lane)

Doc: OPERATOR-SETUP

#11082 carries the four items of #10351 that its merged slices (C0 #10379, C1 #10816)
did not prove. This change does two things and proves two things.

## T1: a fixture clock for the wake mirror

`bin/lib/pr-snapshot-wakes.sh` has a new function `_prsw_now`. It returns
`PR_SNAPSHOT_WAKES_NOW` (epoch seconds) only when `HARNESS_TEST_SANDBOX=1` is set
and the value is all digits. In every other case it returns `date +%s`.
`_prsw_summary_fresh`, `_prsw_refresh` and `prs_wake_seen` read `_prsw_now`.
No cron line and no env template sets the variable, so production keeps the box clock.

`tests/prr-read-on-change-psr-br.bh-10351-test.sh` now uses only fixture clocks:
`PR_RECORD_NOW`, `PR_SNAPSHOT_WAKES_NOW` and `WAKE_BACKSTOP_NOW`, all on one epoch.
The suite exports `HARNESS_TEST_SANDBOX=1` itself, so the result is the same
with or without the variable from the caller. `tests/pr-snapshot-wakes-clock.bh-11082-test.sh`
pins the seam.

## T2: the `prr-after-report` hub lane

`bin/prr-after-report.sh` is a hub one-shot (cron `23 * * * *`,
`cron/lanes/787-prr-after-report.cron`, behind `hub-lease.sh check`).

1. If `state/prr-after-report/posted` exists, it logs `done: posted <url>` and stops. No call.
2. It waits until `PRR_AFTER_REPORT_WINDOW_H` (24) hours after the merge of #10816 (2026-11-30T11:37:17Z).
3. It runs `bin/gh-ledger-report.sh --last 24h --top 0` and the same with `--by-reason`.
   If the report fails, or the window has fewer than 24 hour files, it posts nothing.
4. Per lane (merge-conductor, tickets-snapshot-push, wake-loop, scheduler,
   pr-state-reconcile, blocked-resolver) it counts the counted GET reads on a
   `repos/<o>/<r>/pulls` path whose ledger caller is the lane, and divides by 24.
5. It reads every page of the #11082 thread. If the hidden marker
   `<!-- harness-status: prr-after-report-bh-11082 -->` is there, it records that URL and stops.
6. It posts ONE comment: the before numbers (hub, 2026-11-27 06Z), the after numbers and the top 3 reasons per lane.

A failed step writes one ALERTS line (`prr-after-report: due since <ISO>, not posted: <why>`)
once, and the next hourly tick tries again. Every path exits 0. It makes no model call.

- Preview: `bin/prr-after-report.sh --dry-run` (no thread read, no POST, no state write).
- Off: `bin/harness-ctl.sh off prr-after-report` (flag `lane-off-prr-after-report`).
- Re-arm: delete the #11082 comment AND `state/prr-after-report/posted`.
- Knobs (`catalog/lanes.d/prr-after-report.json`): `PRR_AFTER_REPORT_WINDOW_H` (24, 1 to 47),
  `PRR_AFTER_REPORT_MAX_PAGES` (30). Test seams, not settable: `PRR_AFTER_REPORT_NOW`,
  `PRR_AFTER_REPORT_LEDGER_REPORT`.
- State: `catalog/state-paths.d/11082-prr-after-report.json` (box-local, two files at most).

## Items 1 and 2: proof for the merged slices

- Item 1 (each new knob has type, default and zero_means): C0 and C1 add no knob. They read
  `BR_READMEMO_MAX_AGE_S`, `PRR_SEEN_BACKSTOP_S` and `PR_RECORD_FIELD_MAX_AGE_S`, which exist.
  The new knobs of this change carry all three fields; case A9 of
  `tests/prr-after-report.bh-11082-test.sh` checks them.
- Item 2 (a raw `state/` write needs a fragment): C0 added `catalog/state-paths.d/10351-prr-memo.json`.
  C1's record memo writes under `${TMPDIR:-/tmp}/br-read-memo.<pid>`, not under `state/`.
  This change adds `catalog/state-paths.d/11082-prr-after-report.json`.
