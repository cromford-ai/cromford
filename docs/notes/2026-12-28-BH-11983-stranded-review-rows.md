# BH-11983: a stranded `HEAD_MOVED` or `WAIT_REVIEW` row is re-checked too

Doc: PR-OWNERSHIP

## Cause

`po_enroll` (`bin/lib/pr-owner/enroll.sh`) re-checked a row stranded on an old
head only in `READY`, `WAIT_CI` or `WAIT_LEAD`. The conductor ignores a PR on a
hand-made branch until the `enrolled` attempt row is on its head. So a push to
such a PR in `HEAD_MOVED` or `WAIT_REVIEW` stopped it for good.

## Change

- `HEAD_MOVED` and `WAIT_REVIEW` join the stranded re-check. The grace window,
  the class rule and the branch rule are the same as before.
- Guard 1: if the row is already on the head that the hook reads, the hook
  writes nothing. Before, an old open list let it change a live `WAIT_LEAD` row
  to `WAIT_CI`.
- Guard 2: the hook reads the row again under the per-PR lock. If a conductor
  moved it to that head, or to a hand-off state, the hook writes no conductor
  row and logs `enroll-deferred <key> row-moved`.
- Both guards apply to all five states, and only to a stranded row.

## Race with a head-bound review

The conductor writes the row on the current head before it starts a review, and
it holds the per-PR lock for that pass. A review of the new head therefore means
that the row is not stranded. A review of the old head cannot approve the new
one.

## Check

`tests/pr-owner-stranded.bh-11983-test.sh` runs the real sweep for each case. On
the hub: `grep -E 'enrolled |row-moved' logs/pr-owner-sweep.log`.
