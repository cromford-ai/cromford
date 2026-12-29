# BH-11923: approved PRs queue themselves, and a failed head does not come back

Doc: MERGE-CONDUCTOR, MERGIFY

## Cause

- A cleared lead PR waited for a person to run `bin/lead-enqueue.sh`. No lane ran it.
- On 2026-12-27, #11807 got the `merge-queue` label at 22:40Z and Mergify did
  nothing. A person posted `@mergifyio queue` at 23:39Z, and Mergify queued the PR
  5 seconds later.
- Mergify changed the format of its queue report. Four parsers did not read the
  new format, so no failed batch could be tied to a PR.
- The iron-law scan counted the model names in the two model catalogs.
- The adjudicator's answer `**ACCEPT**` did not count as a verdict. A refused call
  counted as a silent answer.
- The `iron-law` hold comment named a way out that no code reads.

## Change

### Rule A: the conductor queues a cleared lead PR

`mc_lead_enqueue_step` (`bin/merge-conductor.d/bh-11923-lead-enqueue.sh`) runs
`bin/lead-enqueue.sh` for a `lead-unpinned` PR, with every gate of that tool. The
tool now adds the label, posts `@mergifyio queue` if it is needed, and waits for
Mergify. It prints QUEUED (rc 0) only after Mergify confirms. With no confirmation
it prints UNCONFIRMED (rc 4), and the next tick tries again. A person can still run
the tool on the hub.

### Rule B: a failed head returns only if the failure is not its own

`bin/merge-conductor.d/bh-11923-same-head.sh` judges a head that left the queue
after a failed batch.

| Word | Proof | Result |
|---|---|---|
| culprit | Mergify named the PR or tested it alone; the solo re-run failed again; or only this PR reaches the failed test | Parked `queue-dequeued: checks (...)`, one fix round. No lane queues this head again. A new approved head goes in. |
| innocent | The solo re-run is clean; only other PRs reach the test; a sibling is the culprit; main was red; or a CI shard left no verdict | The same head goes back, with no pre-queue run |
| main | The main-red freeze is on, or 2 or more PRs tested alone failed the same check on that base | Waits, then goes back once |
| wait | The solo re-run is pending | Waits for `MC_SHR_SOLO_WAIT_MIN`, then it is unclear |
| unclear | None of these | Tested alone one time. Red alone makes it the culprit. |

An answer that cannot be read gives no word. The next tick asks again.

- **Guard.** `mc_same_head_hold` refuses a culprit head (rc 4) in both queue
  writers of `bin/lib/mc/queue.sh`. The batch train and a console merge by the operator are
  exempt. A person who posts `@mergifyio queue` by hand is not stopped.
- **Command.** `mc_requeue_mergify` posts `@mergifyio queue`. It posted
  `@mergifyio requeue` before. This replaces the default of `MC_MERGIFY_REQUEUE_CMD`
  that sections 4 and 8 of `docs/MERGE-CONDUCTOR.md` give.
- **Confirmation.** The mark `rqwait <key> <head>` stands until Mergify confirms.
  Our own label is not a confirmation. `mc_rqc_retry` asks again on later ticks.
- **Report reader.** `bin/lib/mc-dequeue-report.sh` reads the
  `<!-- mergify:report {json} -->` line. The old text format still works.
- **Fix brief.** It holds the tail of the failed run's log. If the log cannot be
  read, the brief says so.
- **One owner.** The rule `U14-REQUEUE` is removed. The Tackler makes no record for
  an ejected ticket whose PR is open. `MC_SAME_HEAD_RULE=0` does not bring it back.

### Rule C: the model catalogs may hold model names

The iron-law scan in `bin/lib/mc/classify.sh` does not count a model name in
`catalog/model-prices.json` or `catalog/model-slugs.json`. No other path is skipped.
Native dialogs and the Vercel URL variable still count in these two files.

### Verdict format

The adjudicator ends its answer with
`{"verdict": "ACCEPT" or "REJECT", "reason": "<text>"}`.
`bin/blocked-resolver.d/bh-11923-adj-verdict.sh` validates it. A last line of ACCEPT
or REJECT, with or without Markdown marks, still counts for open runs. A refused or
failed call is "not asked": no PR comment and no silent answer.

### Hold comments

`mc_hold_comment_clears` names only ways out that code reads. Three texts changed:
`iron-law`, `lead-mergify` and `ticket-hold`.

## Knobs

The settings row of each knob is `lane.<lane>.<knob in lower case>`.

| Knob | Lane | Default | Meaning |
|---|---|---|---|
| `MC_LEAD_ENQUEUE` | merge-conductor | 1 | Rule A. 0 = a person runs the tool |
| `MC_LEAD_ENQUEUE_ALERT_N` | merge-conductor | 6 | Failed tries in a row on one head before one warn alert |
| `MC_SAME_HEAD_RULE` | merge-conductor | 1 | Rule B and the report reader. 0 = off |
| `MC_SHR_SOLO_WAIT_MIN` | merge-conductor | 60 | Minutes to wait for a pending solo re-run |
| `MC_REQUEUE_REASK_S` | merge-conductor | 240 | Seconds between two queue commands on one head |
| `MC_REQUEUE_CONFIRM_ALERT_MIN` | merge-conductor | 60 | Minutes with no confirmation before one warn alert. After it, the command goes out only every `MC_MERGIFY_REASK_S` |
| `MC_IRONLAW_CATALOG_SKIP` | merge-conductor | 1 | Rule C. 0 = off |
| `BR_ADJ_NOTASKED_MAX` | blocked-resolver | 3 | "Not asked" calls in a row on one head before one warn alert |
| `BR_EJECT_LOG_BYTES` | blocked-resolver | 6000 | Bytes of the failed log in the fix brief. 0 = none |

No knob turns the confirmation off. `MC_MERGIFY_REQUEUE_CMD` changes the command.

## Evidence in logs

`logs/merge-conductor.log`:

- Rule A: `LEAD_ENQUEUED`, `LEAD_ENQUEUE_FAILED rc=<n>`, `LEAD_ENQUEUE_HELD`,
  `LEAD_ENQUEUE_WOULD`. The tool also writes `logs/lead-enqueue.log`.
- Rule B: `SAME_HEAD_CULPRIT`, `SAME_HEAD_INNOCENT`, `SAME_HEAD_UNCLEAR`,
  `SAME_HEAD_WAIT`, `SAME_HEAD_MAIN_RED`, `SAME_HEAD_REFUSED`.
- Requeue: `REQUEUE_CONFIRMED`, `REQUEUE_UNCONFIRMED`, `REQUEUE_OUT_AGAIN`,
  `REQUEUE_RETRY_HELD`.

`logs/blocked-resolver.log`: `adjudication was not asked`.

## Limits

- `bin/merge-sweep.sh` and `bin/lib/ironlaw-carry.sh` hold their own copy of the
  iron-law pattern. Rule C does not cover them.
- The ticket phase stays `ejected` while an ejected PR is back in the queue. It
  moves to `merged` after the merge. `U14-REQUEUE` moved it to `in_queue` before.

## Tests

- Rule A: `tests/lead-auto-enqueue.bh-11923-test.sh`,
  `tests/lead-auto-gates.bh-11923-test.sh`,
  `tests/lead-tool-confirm.bh-11923-test.sh`
- Rule B: `tests/same-head-rule.bh-11923-test.sh`,
  `tests/same-head-requeue.bh-11923-test.sh`,
  `tests/same-head-classify.bh-11923-test.sh`
- Rule C: `tests/ironlaw-catalog-skip.bh-11923-test.sh`
- Verdict format: `tests/adj-verdict-format.bh-11923-test.sh`
- Hold comments: `tests/hold-exits.bh-11923-test.sh`
