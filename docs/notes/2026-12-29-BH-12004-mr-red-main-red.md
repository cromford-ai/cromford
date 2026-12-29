# 2026-12-29 BH-12004: Mr Red's code-fix lever takes a red main from the freeze lever

Status: built and tested on local fakes, not yet exercised in production.

## Before

The freeze lever (`bin/staff/mr-red.d/40-freeze.sh`) found a red main with a real merge since the last green sha. It asked for `mrr_codefix_main_red`. No lever defined it, so the row ended `not-configured no-codefix-lever` and a person had to fix main.

## Now

1. The freeze lever records one `codefix` row in `mr_red_actions`: target `main`, target_kind `main`, the fingerprint of the freeze item. The fingerprint holds the red sha, so one red head has one such row and one paid call at most.
2. It sets that row to `dispatched`, then sends the payload with `mrf_dispatch`. The freeze row ends `dispatched`, never `done`.
3. On the pool, `mrr_codefix_work` sends a payload of kind `fix-main-red` to `mrr_codefix_main_red` (`bin/staff/mr-red.d/30-codefix.sh`). That function maps the fields and calls `_mrr_cf_work1`. The gates, the red and green runs, the spend claim, the kept fix and Mr Red's own PR are the code that a red PR uses.
4. The fix goes to a PR from `mr-red/main-<fp12>`. Its body starts with `Red main: #<hotfix issue>`. Nothing is pushed to `main`.

## The payload

`lever, action_key, approach, project, repo, target, target_kind, kind, fingerprint, head, red, green, checks, failed_runs, run_url, merges, tests, bisect`.

- `action_key` is the key of the codefix row, not of the freeze row.
- `target` is the hotfix issue (`#<n>`). It is not a PR. The row's target is `main`. A slim argument (payload in the row, over 4,096 bytes) carries `main`, so the pool finds the row.
- `merges` and `tests` hold at most `staff.mr-red.payload_runs_max` (fallback 60) entries. `merges_total` or `tests_total` then gives the full count.

## What the next tick does

| The codefix row | The freeze lever |
|---|---|
| none (the jobs list did not read, or the row was not recorded) | the freeze row is `failed`; the next try is `lift:<red12>:t2` |
| ended for a transient reason, not billed or with a kept fix | `lift:<red12>:r<k>` hands over `codefix:r<k>`, at most `transient_retry_max` times |
| `dispatched` | no second dispatch; a payload queued in the row is offered again by the tick |
| final `failed`, `declined`, or billed with no kept fix | nothing; evidence `codefix: spent` when the lever acts |

A row that a lost machine left open is closed by `mrr_stale_sweep`, as for a red PR.

New ends of the row: `failed bad-payload` (final), and `failed logs-unread` for a red main (transient): the hub does not read the job logs of a red main for this lever, so the pool must not call an unread log "no repro command".

## Assumptions

- The PR does not get the label `fix-main-red`, so the freeze holds it until a person adds the label (a PR with only test files is exempt). An agent that exempts its own PR from the freeze is a new authority, and the ticket does not give it.
- The loop check over earlier heads does not apply to a red main. It has no time window, so three old failures of one shard would turn the lever off for good. The limit is one paid call per red head.
- A failed fix files no second issue. The hotfix issue is already open.
- The payload has no ticket. The PR trailer says `none`, and the text of the hotfix issue can never justify a test edit.
- Any other head of main ends the work (`declined head-moved`). A new red head is a new item.

Test: `tests/staff-mr-red-main-red.bh-12004-test.sh`.
