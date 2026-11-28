# BH-9919: stop the red-batch causes `first-run` and `main-red` before the batch

Doc: MERGE-CONDUCTOR

## Cause

The `--causes` report of #9523 (`bin/ci-batch-red-report.sh --causes`) names
why a Mergify batch went red. This build had no batch records to rank, so it
picked the two causes with a gap in the conductor on main:

- `first-run`: a pre-queue gate record `could-not-run` was a pass. `pq_gate`
  fell through on it and answered proceed, `pq_settle` answered proceed after
  it wrote one, a refused dispatch answered proceed, and the reuse loop took an
  older main's `could-not-run` as a candidate. The alert said "enqueued without
  it, the batch is the backstop".
- `main-red`: the freeze read only `flags/$MAIN_RED` (main's CI red as a
  whole). A suite the hourly prime (`bin/selection-gate-prime.sh`) found red on
  the main tip held nothing, so a PR whose batch selected that suite went in.

## Change

1. `could-not-run` holds (knob `MC_PREQUEUE_CNR_HOLD`, row
   `lane.merge-conductor.mc_prequeue_cnr_hold`, default 1). The default is not
   in the shared `PQ_KNOB_DEFAULTS` list (BH-10022 conflicted on that line):
   `pq_knob` reads an unset knob as "", which is not 0, so on.
   `bin/lib/mc-prequeue.sh` `pq_gate` answers hold on a cached
   `could-not-run` for (PR, head, main). `mc-prequeue.d/dispatch.sh`:
   `pq_settle` and a refused dispatch answer hold, and an older main's
   `could-not-run` is never a reuse candidate. The row stays READY with
   ready-why `prequeue-pending` and this why:
   `prequeue gate could not run on head <h8> main <m12> (<why>): not queue-ready; asked again when main moves`.
   The one alert per key keeps its prefix; its tail is now
   `: held, not queue-ready; asked again when main moves`. The group-refused
   alert (`mc-prequeue.d/group.sh`) says the same. The next main is a new key
   and a new run. There is no re-dispatch for the same key: the dispatch
   dedup by title (BH-8152) would only read the failed run again.
2. A suite red on main holds the enqueue of each PR whose batch would select
   it (fragment `bin/merge-conductor.d/bh-9919-main-red-suite-hold.sh`,
   `mc_mrs_hold`). The fragment wraps `pq_gate`: when the original answers
   `proceed` and the hold applies, the answer becomes `hold` with a why that
   starts `main-red-suite: `. The conductor driver has no edit (comment
   7122644808: the driver is BH-9438's). Both callers of `pq_gate` see the
   hold: pr_worker's READY arm, and `ec_requeue_gate` (an ejected head is not
   requeued into a batch that selects the red suite).
   Knobs `MC_MAIN_RED_SUITE_HOLD` (row
   `lane.merge-conductor.mc_main_red_suite_hold`, default 1) and
   `MC_MAIN_RED_SUITE_WINDOW_S` (row
   `lane.merge-conductor.mc_main_red_suite_window_s`, default 7200, the value
   of `CI_BATCH_RED_MAINRED_WINDOW_S`). Only `HARNESS_REPO`. Red on main is
   `state/selection-gate/baseline/<sha>/<suite, / as _>` = `red` or a
   `prime.tsv` row `<sha> TAB <suite> TAB red`, for the main tip, else for the
   newest primed sha inside the window. The reach is `bim_reach` (batch-mode
   select, always-suites included) on the head's files. Ways out: a green
   pre-queue verdict on the head and that main that ran the suite, the
   `fix-main-red` label or a tests-only diff (`main_red_exempt`), or a later
   prime that finds it green. Missing evidence never holds.
   Log lines: `MAIN_RED_SUITE_HOLD <key> <head12> main=<m12> suites=<hit>`
   (one per PR, head, main), `MAIN_RED_SUITE_QUEUE_HELD <slug> main=<m12>
   red=<suites>: ...` (one per repo, main), `MAIN_RED_SUITE_UNREAD` and
   `MAIN_RED_SUITE_EXEMPT` (one per PR, head, main). Ready-why kind
   `prequeue-pending`, why `main-red-suite: held: <suites> red on main <m12>; ...`.

Rollback for each: its row to 0.

## Not changed

`unchanged-requeue` (a red head with no new commit is re-queued) already has
its guards on main: `mc_ejected_hold` never re-queues a culprit head
(BH-5819), `EJN >= 2` parks a row `queue-ejected-twice`, and a bystander is
re-queued once per head on purpose (BH-9253, BH-9695). `MC_EJECTED_REQUEUE=never`
holds every ejected head if that is wanted.

## Owed hub steps

1. Before or after the deploy, rank the causes: `bin/ci-batch-red-report.sh --causes --days 7`.
   If `unchanged-requeue` or `gate-green-batch-red` is in the top 2, file a follow-up.
2. After 7 days: `tail -1 logs/ci-batch-red-week.log`. Paste the line on #9919.
   Target: under 25%, and `main-red` and `first-run` each under 3 batches. If it
   is not met, the comment names the cause that is left.
3. Checks: `grep -c MAIN_RED_SUITE_HOLD logs/merge-conductor.log`;
   `grep 'prequeue gate could-not-run' logs/ALERTS.log | tail -3` ends `held, not queue-ready ...`.
