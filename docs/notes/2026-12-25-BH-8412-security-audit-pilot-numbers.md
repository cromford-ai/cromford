# The security audit pilot on project-2: the measured numbers (BH-8412)

Doc: OPERATING

This note fills in the values marked `OWED (C1)` in
`docs/notes/2026-10-21-BH-7910-security-audit-pilot.md`. An operator ran
`bin/security-audit-launch.sh project-2` on bh-hub-2 on 2026-12-24. The
values come from the operator's comment on #8412 (2026-12-25), which quotes
`bin/security-audit-launch.sh --status project-2`. The build that wrote this
note did not read the artifacts.

| item | value |
|---|---|
| run | 4 |
| target sha | `582bf0325ade` |
| stopped | completed |
| cost, API-equivalent (the agent's own result file) | $64.70, 68 turns |
| cost, runner `cost_usd` | 0.000000 (not a usable measurement, see below) |
| duration (minutes) | 24.00 |
| confirmed / needs_validation / rejected | 0 / 39 / 3 |
| sandbox used | docker |
| validators (findings, ledger) | 0, 0 |
| caps | 100 USD, 240 minutes |

- The run used a subscription account. $64.70 is what the call would cost at API
  prices. It is not a cash charge.
- There is no top 3 of `confirmed` findings and no share to act on, because the
  run confirmed 0. The 39 `needs_validation` items are leads, not proven defects.
- No finding is copied here. The artifacts are on the hub, in
  `state/security-audit/project-2/run-4/`.
- Attempt 1 (2026-10-31) stopped at the clone, before any model call (#8841).
  Runs 2 and 3 were stopped by hand within 3 minutes and have no summary file.
- The settings row `security_audit.cap_usd` is 100 since 2026-12-24. The
  fallback in `catalog/security-audit.conf` is still 60.
- The context size of the session was not reported. The ceiling in
  `catalog/context-budgets.d/7910-security-audit.json` is still a placeholder.

## The runner's dollar cap did not protect this run

The runner read a cost of 0, so its dollar cap could not stop the session. Its
minute cap still applied. The runner also passes the dollar cap to the CLI as
`--max-budget-usd`. This run does not show whether the CLI enforces that flag,
because $64.70 is below the cap of 100.

The operator's comment gives the subscription account as the cause of the 0. The
code points to another cause:

- `bin/transcript-cost.sh` counts a model with no price row as 0 dollars and
  names it in its `unpriced` field. `bin/lib/security-audit.sh` does not read
  that field.
- The committed `catalog/model-prices.json` has no row for the pilot's model.
- The synced price table on the build box got that row on 2026-12-24 at 18:55Z,
  the day of the pilot.

This cause is likely, not proven: the hub's price table at the time of the run
was not checked.

Before the next run, make sure that the hub's `state/model-prices.json` has a row
for the model of the route `stage.audit`.

## Lane cadence

Projection for one project, from the API-equivalent cost of one full run:

- weekly: 4.3 x $64.70 = $278.21 per month
- monthly: 1 x $64.70 = $64.70 per month

Recommendation: monthly. The first run confirmed 0 findings and left 39 leads
that a person must validate before a second run adds more. The cost of a later
additive run is not measured. This note adds no cron line.
