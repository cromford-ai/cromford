# BH-10644: an approved PR whose head moved re-enters the queue in the same tick

Doc: MERGE-CONDUCTOR

## What changed

From 2026-11-21 to 2026-11-28, the time from PR open to the first queue entry
had a median of 5.2 h. On 2026-11-28, 11 approved PRs were not in the queue
for 89 to 1,665 min. This change closes three gaps.

### 1. Every harness-verdict clearance dismisses the lead lane's older BLOCK

`vs_publish` (bin/lib/verdict-status.sh) calls `_vs_after_success` after each
2xx answer. When `bin/lib/lead-stale-review.sh` is loaded (bin/lib/lead-required.sh
now loads it), that calls `lsr_after_publish`. It acts only on a
`harness-verdict` success whose target url is the PR url. It runs
`lsr_dismiss_on_enqueue <repo> <n> <sha> <url> harness-verdict-clear`, so the
same filter as BH-8337 applies: a CHANGES_REQUESTED review on an older head,
with the `<!-- lead-review:` marker, by a Bot login of the lead lane. A
person's review is never dismissed.

This covers the conductor's rebind (`mc_rebind_publish`), the TTL republish
(bin/lib/mc/classify.sh) and the review lane's builder clearance
(`rvs_publish`). The enqueue publish in `mc_enqueue_mergify` sets
`LSR_AFTER_PUBLISH=0` on its call, because it already dismisses after the
publish (BH-8337), so the enqueue dismisses once.

Log lines (one per review): `<owner/repo#n> dismissed <id> <old12> (head <S12>,
<word>, verdict row harness-verdict-clear)` or `... NOT dismissed ...`. The
review lane writes them to its own log (`_rvs_log`), the conductor to its log
(`mc_log`). The vs_publish rc, stdout, stderr and `GH_REST_STATUS` do not change.

Off: `MC_DISMISS_STALE_LEAD=0` (the existing switch).

### 2. A moved head with a lead MERGE on an older head

`mc_mh_moved_head` (bin/merge-conductor.d/bh-10644-moved-head.sh) runs in
`pr_worker` right after `MC_MEMO_FP` is computed. When the live head has no
`lead-verdict` or `harness-verdict` status, and the newest non-retracted,
non-replay lead row on another head is MERGE or MERGE-WITH-NOTES:

- If `lead_carry` (bin/lib/patch-same.sh proves the same patch) carries the
  word, the conductor sets VERDICT=APPROVE and REVIEWED=HEAD for this tick.
  The same tick classifies READY and `mc_enqueue_mergify` enqueues it.
  Line: `<key> MOVED_HEAD rebound from=<G12> to=<H12>`.
- Else ONE lead re-review request per head (`bin/lead-verdict.sh request`).
  The attempts mark `mhreq <key> <head>` is written before the send. Lines:
  `<key> MOVED_HEAD rereview-requested on <H8> (lead <word> on <G12>)`,
  `<key> MOVED_HEAD rereview-already-requested on <H8>` (HTTP 409),
  `<key> MOVED_HEAD_REQUEST_FAILED rc=<n> on <H8>: <first line>` (not retried
  on this head; a new head gets its own request).

The arm does nothing on a builder BLOCK or CONTRADICTION, `blocked@HEAD`, a
DIRTY PR, a newest lead BLOCK, a verdict row already on the head, or any
verdict status on the head. A head must be `MC_MOVED_HEAD_MIN` minutes old in
the conductor's view, so the normal paths (rebind arms, gate-50 replay, a lead
review in flight) land first. Each head is checked at most once per
`MC_MOVED_HEAD_MIN` minutes: one verdict history read and one status read
(the PR record first; GitHub only on a record miss). A
terminal answer writes `mhdone <key> <head>`.

State: `state/merge-conductor/moved-head/<id>` (`<head>\t<first_seen>\t<last_check>`),
pruned after `MC_HEAD_CLOCK_KEEP_D` days.

### 3. HOLD_REASON

`mc_mh_hold_reason` runs at the same place. A stored row that is still READY on
this same head at the start of a tick is a READY row the conductor did not
enqueue (an enqueue moves the row to QUEUED). It logs one line per (PR, head):

    <owner/repo#n> HOLD_REASON <code> on <head8>: <text>

`<code>` is the ready-why note's kind for this head (`[a-z0-9-]`), else
`unrecorded`. `<text>` is the note's text, else the row's reason, cut to
`MC_LIFECYCLE_REASON_MAX`. The line comes one tick after the hold. The dedupe
file is `state/merge-conductor/hold-reason/<id>` and not the attempts ledger,
because an attempts row changes `read_memo_fp`.

## The knob

`MC_MOVED_HEAD_MIN` (catalog/lanes.d/merge-conductor.knobs.d/MC_MOVED_HEAD_MIN.json,
row `lane.merge-conductor.mc_moved_head_min`): minutes, default 20, 0..1440.
0 turns off items 2 and 3: no read, no state file, no line. Item 1 keeps
`MC_DISMISS_STALE_LEAD`.

## Why the call site is in fragment 1300

The ticket named a new `config/merge-conductor.d/NNNN-moved-head.txt`. A new
fragment fails C2 of `tests/merge-conductor-split.bh-10226-test.sh` (the
re-cut renumbers it). The two call lines are code-only lines at the end of
`config/merge-conductor.d/1300-the-audit-of-a-base-conflict-rebase-whos.txt`,
rendered into `bin/merge-conductor.sh` by `bin/render-split.sh --write`.

## Why #10609 waited

Read from GitHub on 2026-11-30 (REST: the PR, its timeline, the combined
status of two heads):

- 09:27Z: `lead-verdict` success (MERGE-WITH-NOTES, verdict #7261) on head
  `46acb3ee`, the head at that time. The PR was `clean` and had no
  `merge-queue` label.
- 10:41Z and 10:43Z: two new commits (`81d92224`, `06c92bab`). Head
  `06c92bab` has no status at all, so the 09:27 approval no longer clears it.
  On 2026-11-30 the PR is still open, `clean`, with no label.

So #10609 has two waits. From 10:43Z it is the moved-head case of gap 2: a
lead MERGE on an older head and no verdict status on the live head. This
change rebinds it (patch same) or asks for one lead re-review of `06c92bab`.
The 09:27Z to 10:41Z wait (READY on a cleared head and not enqueued) is in the
hub conductor log only, which this build cannot read. Not verified: its code.
From this change on, the hub log names it, one line per (PR, head):

    example-org/cromford#10609 HOLD_REASON <code> on <head8>: <text>

To read it on the hub: `grep 'example-org/cromford#10609 ' /root/harness/logs/merge-conductor.log | grep -E 'HOLD_REASON|READY not merged|MERGE_HELD'`
and `cat /root/harness/state/merge-conductor/ready-why/example-org_cromford_10609`.

## Tests

- tests/harness-verdict-dismiss.bh-10644-test.sh
- tests/moved-head-requeue.bh-10644-test.sh
- tests/moved-head-hold-reason.bh-10644-test.sh
