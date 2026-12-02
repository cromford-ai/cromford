# BH-11124: CI repair cost per round, success rate, and the stop rule

Ticket: example-org/cromford#11124 (slice C1 of #9045). Slice C0 (#10812)
shipped the CI log handle with the knob off, and tags the cost row of every
ci-red fix round's execute call `cilh=off|handle|raw.<why>`.
Doc: COST

## What is measured

`GET /api/metrics/ci-repair?since=<iso>&until=<iso>` (bearer,
`worker/jobs/src/routes/ci-repair.js`) answers one object per project:

- `cost.off`, `cost.handle`, `cost.raw`: `{calls, usd}` of the execute cost
  rows with that `cilh=` tag in the window. `cost.reader`: the rows of stage
  `ci-log-reader` (the cheap log reader call). An execute row with no `cilh=`
  tag is not a CI repair round and is not counted.
- `rounds`, `green`, `red`, `failed`, `pending`, `decided`, `success_rate`:
  from the `br_attempt` ledger rows (`bra_put`) whose reason is a ci-red rung
  (`red-ci-twice`, `red-twice`, `queue-ejected-twice`, `provenance-ci-red`,
  `queue-dequeued`). A round is a `fix-round` row in the window.
  - failed: the detail does not start with `pushed <sha>`. No fix was pushed.
  - red: a later row of the same resolver record ran on the pushed head. The
    pushed fix needed another ci-red rung. A round is also red when it is
    the last pushed round before a ci-red CI-exhaustion row of the same
    record (`ci-replan`, `ci-parked`, `ci-park-superseded`, `abandoned`).
    These rows carry no head. `resolved-merged` is not one of them.
  - pending: pushed, and younger than `metrics.ci_repair.settle_hours`.
  - green: pushed, older than the settle time, and no such later row.
  - `success_rate` = green / (green + red + failed) x 100, one decimal, or
    null when no round is decided.
- `truncated_attempts`, `truncated_cost`: true when a read hit its cap.

The rate is not split by tag: a cost row carries no PR or record, so it
cannot be joined to a round. "Before vs after" is the cost per round by tag,
and the rate of the last window against the window before.

Route knobs (settings rows, seeded by
`worker/jobs/schema.d/202612020407-bh-11124-ci-repair-knobs.sql`):
`metrics.ci_repair.max_window_days` (15), `.settle_hours` (24),
`.attempt_cap` (20000), `.group_cap` (500).

## The lane

`bin/ci-repair-measure.sh`, daily at 06:50Z on the hub. It reads the route for
CUR = the last W days and PREV = the W days before, and writes one line per
project to `logs/ci-repair-measure.log`: decided rounds, green, both rates,
pending, `off_usd_per_round` = off.usd / off.calls, and `on_usd_per_round` =
(handle + raw + reader usd) / (handle + raw calls).

On the report weekday it sends one warn line per project with the knob on
(`ci-repair-report-<p>-<YYYYMMDD>`).

## The stop rule

For a project in CUR with the knob on (`cim_on`, the same rule as `cilh_on`):
when both windows have at least `CI_REPAIR_STOP_MIN_ROUNDS` decided rounds,
neither read was truncated, and the PREV rate minus the CUR rate is more than
`CI_REPAIR_STOP_DROP_PTS` points, the lane:

1. writes `ci_log_handles.<p>.enabled` = 0 (the project row only; the global
   row is never written);
2. reads the row back;
3. on a readback of 0, sends one warn line `ci-repair-stop-<p>-<YYYYMMDD>`.
   Otherwise it sends `ci-repair-stopfail-<p>-<YYYYMMDD>` (at most one a day),
   which asks for the hand step, and the next run tries the write again.

When the stop line fails to send, the lane keeps it as
`state/ci-repair-measure/pending.<id>` and sends it on the next run. With the
row at 0 the rule does not fire again.

Lane knobs (`catalog/lanes.d/ci-repair-measure.json`):
`CI_REPAIR_MEASURE_WINDOW_DAYS` 14, `CI_REPAIR_STOP_DROP_PTS` 5,
`CI_REPAIR_STOP_MIN_ROUNDS` 10, `CI_REPAIR_MEASURE_REPORT_WEEKDAY` 1
(0 = no report). Kill switch: `flags/lane-off-ci-repair-measure`.

## How to read it

    curl -s -H "Authorization: Bearer $HARNESS_SECRET" \
      "$JOBS_URL/api/metrics/ci-repair?since=<14d ago>&until=<now>" \
      | jq '.projects[] | {project, decided, success_rate, cost}'
    tail logs/ci-repair-measure.log
