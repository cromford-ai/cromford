# BH-11924: account faults stop at the intake, and green nightly tickets close

Doc: FLY-POOL

## The pool intake

A project starts a ticket only while one Claude account that it may use can
serve. An account cannot serve when its login probe answers `DEAD`, it is
cooling, it has an empty mark, or its meter is capped. An unknown never holds
work: the tick logs one line and starts the ticket.

- `bin/lib/pool-intake.sh` decides. It makes no network call. `pi_account_ok` is
  the one account filter of the intake, the lease and the reap.
- `bin/pool-intake-sweep.sh` runs once a pool tick, before the project ticks. It
  probes each account at most once per `pool_intake_probe_ttl_s` and owns the
  alerts.
- While closed, ticket and `FXR-` rows stay queued. Nothing is claimed and no
  count changes. `RB-`, `RR-`, `LR-`, `CP-` and `OG-` rows run.
- When `default` cannot serve and each good account is at its lease cap, a ticket
  row waits for a free lease. The spawn loop holds it before the claim. If another
  project takes the last lease first, `spawn_one` starts no machine and hands the
  row back with its counts. The log line is `intake: <n> ticket(s) of <project>
  wait for a free account lease`.
- An exhausted `default` sets no project hold while another account can serve.
- An API-key project, or one whose first `build.execute` rung is not Claude, is
  never held.
- A shared project never leases an account that another project is pinned to.
- The `default` login probe uses the token in the hub's `global.env`.

Look for `intake closed for <project>` and `intake open for <project>` in
`logs/fly-pool.log`. The alerts are `pool-intake-login-<account>` and
`pool-intake-capacity-<shared or label>`. They close by themselves.

State, box-local, in `state/quota/pool-intake/`: `login-<name>` (word, epoch),
`empty-<name>` (end, written), `sync-<id>` (last alert state sent). A lost file
means unknown, so work starts.

## Expiry dates

`bin/expiry-alert.sh` runs hourly from `bin/claude-auth-check.sh`. It reads each
`*_EXPIRES` and `*_EXPIRES_AT` line of the env dir, `accounts.d` and `tokens.d`.
It sends one alert at 7 days and one at 1 day. The once-ledger kind is
`expiry-alert`. To cover a credential, add its `<NAME>_EXPIRES=<epoch or ISO
date>` line beside it. A date that is only prose in `docs/KEY-ROTATION.md` is
not covered.

## Nightly tickets

- `bin/nightly-close.sh` closes the ticket of each suite that passed on main.
  A skipped suite is not a pass: the gate prints `SUITE-SKIP <suite>`.
- `bin/nightly-ticket.sh` opens the same ticket again on the next red night. A
  ticket that a person or a merged PR closed gets a new issue, as before.
- `bin/lib/nightly-recheck.sh` runs the suite of a nightly ticket on current main
  before the plan, and again when the execute session changed nothing. Green
  closes the ticket: `BUILD_DEFERRED nightly-green <suite> on <sha12>: ticket closed`.

## Switches

| Row | Default | 0 means |
|---|---|---|
| `lane.fly-pool[.<project>].pool_intake_check` | 1 | no hold, no probe, no alert |
| `lane.claude-auth-check.expiry_alert` | 1 | no expiry alert; the test-host daily alert works again |
| `lane.ci-plan-settings.nightly_auto_close` | 1 | no close and no reopen |
| `lane.prebuild-repro[.<project>].nightly_recheck` | 1 | no recheck |

Tests: `tests/pool-intake.bh-11924-test.sh`, `tests/expiry-alert.bh-11924-test.sh`,
`tests/nightly-close.bh-11924-test.sh`, `tests/nightly-recheck.bh-11924-test.sh`.
