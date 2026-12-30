# BH-11934: a closed blocker rebuilds its ticket

Doc: CUSTODY, OPERATING

## Why

A `plan_blocked` ticket often waits for a blocker, not for a person. Nothing
read the blocker again after it closed, so the ticket waited for a reply that
nobody owed. This is the first slice of BH-11922 (check facts before asking).

## What changed

- `bin/human-gate-sweep.sh` (every 15 minutes) has a facts step before its
  default step. For each GitHub-Issues project it reads the `plan_blocked`
  tickets of `lifecycle-stuck` that name a blocker. If all the blockers are
  closed and the ticket is open, the step moves the ticket to `planned` and
  runs `bin/launch-fastpath.sh` once.
- `bin/lib/human-facts.sh`: `hf_parse`, `hf_check`. The question must hold one
  of these forms, at its start or after `. ` or `; `:
  - `Blocked-by #N (hard) is OPEN`
  - `hard dependency not merged ... "Blocked-by: #N (hard)"`
  - `depends on open PR #N`
  - `already in an open PR — PR #N`
- `bin/lib/human-facts-act.sh`: `hfa_run`. Return codes: 0 done, 1 failed,
  2 bad arguments, 3 not claimed, 4 the claim did not answer, 5 the action is
  not built (`close`).
- `bin/lib/human-facts-end.sh` (`hfe_tick`) and `bin/lib/human-gate-defaults.sh`
  (`hg_topic`, `hg_default`) are no-ops for BH-11922.1. `hg_ask` calls the last
  two for the lanes `plan`, `tackler` and `needs-human`. Its POST body does not
  change.

## Rules of the step

- An unreadable blocker or ticket is `unknown`. The ticket waits, and one log
  line gives the HTTP status.
- The record is a `ledgers` row: kind `human_facts`, key
  `<project> <KEY> blocker <N[,M]>`. A `done` row is final, so a planner that
  blocks again on the same blockers does not loop. A `failed` row is tried
  again on the next tick.
- A launch that is declined after the move is `done`. The detail holds the
  reason, and the normal queue owns the planned ticket.
- A closed ticket is counted and not touched.
- `lifecycle-stuck` lists a ticket after `lifecycle.stuck.plan_blocked_min`
  (1,440 minutes), so a ticket waits at least one day before the step sees it.

## Knobs (settings rows)

| Row | Default | Meaning |
|---|---|---|
| `human_facts.enabled` | 1 | 0 = the step does not run |
| `human_facts.scan_max` | 50 | tickets that name a blocker, checked per tick, oldest first (1 to 200) |
| `human_facts.claim_stale_s` | 1800 | seconds until a dead run's `started` row can be claimed again (30 to 86400) |
| `human_facts.launch_timeout_s` | 300 | seconds one launch can take (1 to 1800) |

## What to look for

`logs/human-gate-sweep.log`, one line per tick:

    facts: checked N, yes Y, no W, unknown U, rebuilt R, failed F, repeat S, closed-ticket T, left L

`left` is the number of tickets past `scan_max`.

## Tests

`tests/human-facts-tracer.bh-11922-test.sh`
