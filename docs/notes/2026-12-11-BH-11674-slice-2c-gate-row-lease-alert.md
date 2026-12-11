# Gate run row, account lease renewal, watchdog read alert (BH-11674)

Doc: FLY-POOL, CHECKPOINTS

Status: built and tested, not yet deployed. No pool machine or hub run was
exercised in this build.

## Why

Slice 2c of BH-11583 (PR #11604 and PR #11609 "Not built") had four parts. This
slice builds three of them. Owner comment 7529350093 on #11583, item 3, asks for
"one row per gate run (project, key, files completed, files total, seconds,
outcome) for the console". The note `2026-12-09-BH-11583-progress-stop-rule.md`
names two gaps: a live machine's account lease is not renewed, and a running-jobs
read that keeps failing holds a claim with no signal.

## 1. One GATE_RUN row per gate run

`gate_run_row <phase> <rc> <outfile>` (`bin/lib/rb/gates.sh`, in the
`# >>> harness suite run` block) posts one stage event through `LIVE` on the
build's job: stage `gate`, verdict `GATE_RUN`, detail
`phase=<p> files=<done>/<total> secs=<s> outcome=<o> rc=<rc>`. Project and key
are the job's own columns. No new table and no new route.

- `HARNESS_SUITE_RUN` and `HARNESS_IMPACT_GATE_RUN` call it after each
  `HARNESS_EXIT:` line they write: the run, `no-test-script` and the
  preflight `could-not-run`.
- The value is the LAST `HARNESS_EXIT:` line of the record. `0` is `green`,
  `could-not-run*` is `could-not-run`, `no-test-script` is `no-suite`, no value
  at all is `unknown`, any other value is `red`. Spaces in rc become `_`.
- files and secs are what `sgp_run` measured. They are `?` when `sgp_run` did
  not run (the Postgres, serial or no-lib path). Both runners reset
  `SGP_DONE`, `SGP_TOTAL` and `SGP_SECS` at their start, so a value of an
  earlier run is never reported.
- No `JOB_ID`: no event. A failed POST loses one event and never changes the
  gate result (`LIVE`: 4 s, no retry, rc 0).

## 2. Account lease renewal

`pool_account_prune` (`bin/lib/pool-account.sh`, one call per hub tick from
`config/fly-pool.d/0600-gh-default-auth.sh`) first runs
`pool_account_renew_live`. A lease file `state/quota/leases/<account>/<mid>` is
renewed when all of these are true:

- the names are in `[A-Za-z0-9._-]`, do not start with `.`, and mid is 64
  characters or less;
- the hub tracks the machine: `state/fly-pool/*/<mid>.json` exists (the
  witness `bin/fly-idle-reaper.sh` `held_pool` uses);
- the file is `ACCOUNT_LEASE_RENEW_S` seconds old or older.

Renew = `touch` the file, then `account_lease_claim <account> <mid> <project>
<key> 0 <ttl>` (cap 0: a renew by the same machine is always rc 0). Project and
key come from the JSON lease or the `project key ts` line. A claim rc 2 stops
the shared calls for this process (`_PA_DB_DOWN`). `POOL_ACCOUNT_DB_LEASES=0`
touches the file and sends no POST. A lease with no tracking file is not
renewed and expires at `ACCOUNT_LEASE_TTL_SECS`, as before.

Knob `ACCOUNT_LEASE_RENEW_S` (row `lane.fly-pool.account_lease_renew_s`,
fallback 3600, 0 = off; a value at or above the TTL is clamped to TTL/2). Cost:
at most 1 POST per live machine per hour.

## 3. Watchdog alert after failed running-jobs reads

In the stale-claim loop of `bin/jobs-watchdog.sh`, each tick writes one line
per project whose running build jobs it read for a stale claim:
`<stamp> live-read <project> ok|fail held=<n>` in `logs/jobs-watchdog.log`.
One failed read makes the tick `fail`; held is the count of claims held this
tick for a failed read.

`jw_live_read_note` reads that log newest first, only as far as N+2 lines of
the project (an exact field match on the project, never a prefix):

- The newest N lines are `fail` and the line before them is not (or there is
  none): one alert, `alert-line.sh --id jobs-watchdog-live-read-<project>
  --project <project>`, text `RUNNING JOBS UNREAD`, with N and the held count.
- The newest line is `ok` and the N lines before it are all `fail`: one
  `--severity resolved` line with the same id.

Knob `JOBS_LIVE_READ_ALERT_TICKS` (row
`lane.jobs-watchdog.jobs_live_read_alert_ticks`, fallback 3, 0 = off). The
claim hold does not change. A rotated log loses the history: at worst one late
alert or one missed resolve.

## Not built

- Item 3 of #11583 (the call guard count key) is not built. the operator's commit
  `7a493a624` (2026-12-09) removed it from #11604: a change to
  `bin/lib/call-guard.sh` or the call-guard lines of `bin/agent-call.sh` needs
  an exception that the owner approves by name and date
  (`tests/triage-repeat-refused.bh-9818-test.sh` V2). No approval is in any
  thread. NEEDS-HUMAN: the operator approves or refuses a V2 exception for the
  BH-11583 part B count key.
- The lens skip (slice 2c part H: restore the review artifacts from the pool
  record) is not built here. It touches other files and is larger than the
  three parts above together. The next child of #11674 builds it.

## Suites

`tests/gate-run-row.bh-11674-test.sh`,
`tests/account-lease-renew.bh-11674-test.sh`,
`tests/watchdog-live-read-alert.bh-11674-test.sh`.
