# @example-org/harness-core

Typed ports of harness shell arithmetic, behind one CLI. Waves 1 and 3 of
#10660 (BH-10690, BH-10692). The shell stays the default: a caller
runs the CLI only when its knob says `typed` or `shadow`. It uses the CLI's
answer only on `typed`, and falls back to its own shell answer on any failure.

No runtime dependency. Node 22. `typescript` is the only dev dependency. Types
are JSDoc, checked by `tsc --noEmit` with `checkJs` and `strict`.

## CLI contract

```bash
echo '{"cap_tokens":2000000,"floor_usd":25,"prices":{"prompt_per_mtok":15,"completion_per_mtok":75,"output_share":0.15}}' \
  | node harness-core/bin/hc.mjs budget-for
# {"budget_usd":"52.50"}
```

- stdin: one JSON object. stdout: one JSON object and a newline.
- exit 0: the answer.
- exit 2: bad input, an unknown command, or a command that is not built.
  stdout is `{"error": "<what>", "field": "<dotted input path>"}`, and stderr
  has the same message.
- exit 70: an internal error. stdout is `{"error": "internal: <error name>"}`,
  and stderr has the stack.

## Commands

| Command | File | Status |
|---|---|---|
| `budget-for` | `src/commands/budget-for.js` | the manifest-cap branch of `_budget_for` in `bin/agent-call.sh` |
| `cost-row` | `src/commands/cost-row.js` | `cost_price_tokens` in `bin/lib/cost-row.sh`: token counts and a price row to USD |
| `shadow-report` | `src/commands/shadow-report.js` | reads the shadow verdicts from cost rows |
| `classify` | `src/commands/classify.js` | not built (waves 3 and 4 of #10660), exit 2 |

To add a command, add one file to `src/commands/` that exports
`run(input)` (see `CommandModule` in `src/errors.js`). `bin/hc.mjs` finds it by
directory listing. A bad input throws `InputError(field, message)`.

## The `budget-for` caller

`_budget_for` in `bin/agent-call.sh` calls the CLI only when
`HC_BUDGET_IMPL=typed` (settings row `lib.harness-core.hc_budget_impl`,
default `shell`). The prices are the `budget_basis` block of
`catalog/model-prices.json`. The call has a timeout of `HC_TIMEOUT_S` seconds
(row `lib.harness-core.hc_timeout_s`, default 5). On any failure it prints the
shell answer and appends one line to `logs/harness-core.log`.

## The `cost-row` caller

`ac_cost_row_write` in `bin/agent-call.sh` calls the CLI through
`hc_cost_apply` in `bin/lib/harness-core.sh`, only when `HC_COST_IMPL` is
`shadow` or `typed` (settings row `lib.harness-core.hc_cost_impl`, default
`shell`). Production stays on `shell` until wave 4 of #10660.

- It runs only for a row whose dollars come from `cost_price_tokens`. A
  transcript, envelope or vendor figure is not this arithmetic.
- `typed`: a valid answer replaces the shell price. On any failure the shell
  price stays and one line goes to `logs/harness-core.log`. A price that the
  shell left blank stays blank.
- A model with no price row is exit 2, with the model name in the error. It is
  never priced at 0.
- `cash_usd` is the list value for `metered`, zero for `subscription` and
  `null` for `unknown`. The cost row holds only `cost_usd`.

## Shadow mode

`HC_COST_IMPL=shadow` and `HC_BUDGET_IMPL=shadow` run both versions and use the
shell result. The verdict is kept in the `note` column of the cost row, which
goes to `logs/cost.csv` and to D1 `cost_rows`. The tokens go at the front of
the note (after `sub_usd:`), joined with `;`:

| Token | Meaning |
|---|---|
| `hc_cost:eq` | both ran, and the difference is not above the threshold |
| `hc_cost:diff:typed=<usd>` | the shell value is the row's `cost_usd`; the inputs are the row's own columns |
| `hc_cost:fail:<why>` | the typed side gave no answer: `no-node`, `no-cli`, `no-table`, `rc=<n>`, `bad-output` |
| `hc_budget:eq` | as above |
| `hc_budget:diff:shell=<usd>:typed=<usd>:cap=<n>:floor=<n>` | the budget is not a column, so the token carries both values and the inputs |
| `hc_budget:fail:<why>` | as above, and `no-prices` |

The threshold is `HC_SHADOW_DIFF_USD` (row
`lib.harness-core.hc_shadow_diff_usd`, default 0.005 USD). The budget
comparison runs after the paid call, so it does not delay it.

`shadow-report` reads the answer of `GET /api/metrics/cost-rows` as it is:

```bash
curl -s -H "Authorization: Bearer $HARNESS_SECRET" \
  "$JOBS_URL/api/metrics/cost-rows?limit=2000&since=2026-12-28T00:00:00Z" \
  | node harness-core/bin/hc.mjs shadow-report
# {"rows":..,"cases":..,"differences":..,"failed":..,"unreadable":..,"largest_difference_usd":..,"largest":[..]}
```

`cases` counts `eq` and `diff`. A `fail` is counted only in `failed`. `largest`
holds the 5 largest differences with their inputs. One page holds at most
2,000 rows. For a wider window, ask again with `until` set to the oldest `ts`
of the page.

## Test

```bash
cd harness-core && npm ci && npm run typecheck && npm test
```

`npm run typecheck` also runs `test/typecheck-negative.mjs`, which requires
tsc to refuse `test/typecheck-negative/bad-fixture.js` (a string for a number
field). CI runs both. `tests/harness-core.bh-10690-test.sh` runs the node suite
and drives the real `_budget_for` against the real CLI.
`tests/harness-core-cost.bh-10692-test.sh` drives the real `bin/agent-call.sh`
in each mode. CI runs each suite that names `ac_cost_row_write` with
`HC_COST_IMPL=shell` and `typed`.
