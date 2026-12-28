# @example-org/harness-core

Typed ports of harness shell arithmetic, behind one CLI. Wave 1 of #10660
(BH-10690). The shell stays the default: a caller uses the CLI only when its
knob says `typed`, and it falls back to its own shell answer on any failure.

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
| `cost-row` | `src/commands/cost-row.js` | not built (wave 2 of #10660), exit 2 |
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

## Test

```bash
cd harness-core && npm ci && npm run typecheck && npm test
```

`npm run typecheck` also runs `test/typecheck-negative.mjs`, which requires
tsc to refuse `test/typecheck-negative/bad-fixture.js` (a string for a number
field). CI runs both. `tests/harness-core.bh-10690-test.sh` runs the node suite
and drives the real `_budget_for` against the real CLI.
