# BH-12040: a finished lead-review part survives its machine, and the reviewer has its own time

Doc: OPERATING, CALL-GUARD

## Cause

- `lpr_run` kept the whole answer of a part only on the machine that paid for
  it. The ledger row holds 4000 characters. On another machine the part was
  `part-lost`, and its BLOCK was not on the request.
- All parts wrote one artifact kind, `lead_review_part`, so the last part
  replaced the others, and that copy was cut too.
- One unreadable head read after the last part ended a run that was paid.
- The reviewer got the time that the rules pack and the host suite left.
- A call that was stopped after it wrote its verdict was bought again.

## Change

**Part store.** Each part answer goes scrubbed and whole into the job artifacts
of its run: `lead_review_part_p<k>of<N>`, then `..._c2`, `..._c3`. A piece is at
most 4000 UTF-16 units, because the jobs worker cuts there. The ledger row names
the job. The kind `lead_review_part` is no longer written.

**Read back.** A run with a cut ledger row and no local file reads the pieces.
It uses them only when all pieces are there, the partition is the same and the
verdict equals the ledger row. An unreadable store releases the claim.
`part-lost` stays for a part that no store has.

**Last head read.** After the last part the head is read up to
`LEAD_REVIEW_PART_HEAD_READS` times (3), `LEAD_REVIEW_PART_HEAD_BACKOFF_S` (5 s)
apart, each time with a fresh token.

**`part-lost` detail.** The request detail is now one line, for example
`part-lost: part 4 of 5 has no full stored answer; part 3 BLOCK: - [BLOCK wrong-data] x; readable: 1 MERGE, 2 MERGE; 5 unknown`.
The outcome is still `failed` with no verdict.

**Reviewer time.** Each reviewer call, also each part, gets
`LEAD_REVIEW_REVIEWER_MAX_S` (14400 s) from its own start. The real stop is the
session idle stop (2400 s with no activity, row
`lib.execute-no-progress.session_idle_stop_s`). The lead review arms it outside a
git worktree with `AGENT_CALL_IDLE_NO_TREE=1`. `LEAD_REVIEW_DEADLINE_S` still
bounds the rules pack, the host suite and the lenses after the reviewer, and
still closes starts. `LEAD_REVIEW_PART_MIN_LEFT_S` is removed.

**Stopped and finished.** `AGENT_CALL_DONE_RE` names the last line of a finished
answer. A call that was stopped (rc 124, 137 or 143, the idle stop or the context
kill) with a success envelope whose last line matches is rc 0. Its cost row note
has `stopped_rc=<rc>`. A caller that does not set it sees no change.

## Limits

- A ledger row written before this change names no job. It ends `part-lost`,
  as before, with the new detail.
- The in-build review may now run for the deadline plus the reviewer time plus
  120 s. `bin/lane-reaper.sh` can end a box build before that.
- A runner that is not claude has no session meter: only the 14400 s stop it.

## After the release

The settings row `lane.lead-review.lead_review_deadline_s` = 5400 was a stopgap.
An operator can set it back to 3600.

Tests: `tests/lead-part-review.bh-12040-test.sh`,
`tests/reviewer-time.bh-12040-test.sh`.
