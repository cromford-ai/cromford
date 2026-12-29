# BH-10692: the typed cost row, and shadow mode for cost and budget

Doc: COST

Wave 3 of #10660. Nothing changes by default: `HC_COST_IMPL` and
`HC_BUDGET_IMPL` stay on `shell`. Wave 4 owns the change to `shadow`.

## Change

- `harness-core/src/commands/cost-row.js` prices one row: 4 token counts, the
  cache TTL and a price row in, USD out. The sum is exact and is rounded one
  time to whole micro-dollars. A model with no price row is exit 2.
- `harness-core/src/commands/shadow-report.js` counts the recorded verdicts and
  lists the 5 largest differences.
- `bin/lib/harness-core.sh` is new. `ac_cost_row_write` calls it when
  `HC_COST_IMPL` is `shadow` or `typed`.
- `_budget_for` takes a 4th argument, `shadow-record`. `run_attempt` uses it
  after the paid call when `HC_BUDGET_IMPL=shadow`.
- New knobs: `HC_COST_IMPL` (default `shell`) and `HC_SHADOW_DIFF_USD` (default
  0.005), one file each in
  `catalog/lanes.d/_lib.harness-core.knobs.d/`.

## The store

A verdict is a token in the `note` column of the cost row. There is no new
table and no new file. `harness-core/README.md` has the token table and the
report command.

## Limits

- A row priced from a claude transcript is not a case.
  `bin/transcript-cost.sh` sums it per message, with other code.
- A killed OpenRouter call always uses the shell price, so that its row is on
  disk before a SIGKILL.
- `cost_csv_field` cuts a note at 200 characters. In shadow, the end of a long
  note can be lost.
