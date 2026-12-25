# BH-11804: a supported path into the parallel queue for a PR that is not a harness PR

Doc: MERGIFY

## Cause

Since the queue went to parallel mode with manual scopes (#11278), Mergify waits
for `scopes-available` on every queue rule. Only the merge conductor uploads
scopes (`qp_enqueue_step`). The conductor ignores a PR with no `ticket/*`
branch, no build record and no `harness build` marker (`mc_is_harness_pr`). So
PR #10275 (`mac/bh-10235-combined-typecheck`) had a lead verdict and green CI
and waited 4 days, until an operator ran `qp_upload` by hand.

## Change

- `bin/queue-scopes-put.sh <owner/repo> <pr>` (operator tool, no cron line).
  It refuses with no usable `MERGIFY_CI_KEY` (rc 2, no call), a repo with no
  `queue_mode=` conf line, the row `queue_partition.mode` = `off`, a PR that is
  not open, or a head with no `lead-verdict` / `harness-verdict` clearance
  (`vs_clear_row`). Else it reads the file list (bounded by `QP_MAX_FILES`),
  computes the scopes with `qp_impact`, the lane-red rule and
  `qp_scopes_json`, and uploads them with `qp_upload` and the conductor's
  ledger. It logs the conductor's `PARTITION` lines and one
  `PARTITION-PUT <slug>#<n>@<head12> by=<actor> uploaded|failed (<why>)` line.
- `bin/merge-conductor.d/bh-11804-not-harness-scopes.sh` (`mc_nhs_alert`),
  called from the not-harness arm of `pr_worker`: one `NOT_HARNESS_UNQUEUED`
  warn alert per (PR, head) when the head has a clearance older than the knob
  `MC_NH_SCOPES_ALERT_MIN` (row `lane.merge-conductor.mc_nh_scopes_alert_min`,
  fallback 60 minutes, 0 = off), the repo's queue reads scopes, and
  `mc_queue_state` says `nowitness` or `ejected`, or says `queued` only for our
  `merge-queue` label or a "Waiting for queue conditions" check. Dedup: the attempts line
  `nhscopes <KEY> <head>`, put before the send.
- The design choice: an operator tool, not an automatic upload by the
  conductor. The ticket puts a change to which PRs the conductor acts on out of
  scope, and a person stays in the decision for code no build lane owns.
- Rules: item 4 of `rules/topics/21-queue-solo.md`.
- Suites: `tests/queue-scopes-put.bh-11804-test.sh`,
  `tests/mc-not-harness-scopes.bh-11804-test.sh`.

## Command

```bash
bin/queue-scopes-put.sh example-org/cromford <pr>
grep PARTITION-PUT /root/harness/logs/merge-conductor.log
```
