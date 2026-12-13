# BH-11755: the conductor looped HEAD_MOVED -> WAIT_REVIEW when head == reviewed

## The case

project-1 #903 (2026-12-11 18:25Z to 2026-12-12 16:01Z, 24 loops). The PR had
no build record and no jobs-ledger row. Each tick:

1. `mc_verdict` read the ledger (rc 2, no row) and no record. It returned `-`.
2. `mc_classify` answered `HEAD_MOVED no verdict bound to head <h8>`, even with
   reviewed == head.
3. `headbound_review` consumed the lead MERGE-WITH-NOTES on that head
   (`BOUND_VERDICT consumed`) and called `hb_approve_bind`.
4. `hb_approve_bind` wrote the approval to the record (absent), the ledger row
   (absent) and the pr-state row (WAIT_REVIEW). The next tick reads none of these
   as a verdict, so it started again at step 1.

`mc_lead_ready` turns a lead MERGE into an APPROVE only on a governed repo.
project-1 is not governed.

## The rule

- `hb_approve_bind` writes the attempts line `bvapprove <key> <head>` before its
  WAIT_REVIEW transition (`config/mc-classify.d/4900-*.txt`). The line is bound
  to the head.
- The verdict-read step of `pr_worker` calls `mc_bva_bound` right after
  `mc_lead_ready` (`config/merge-conductor.d/1300-*.txt`). When the line for the
  live head exists, the tick uses VERDICT=APPROVE, REVIEWED=HEAD. A builder BLOCK,
  a CONTRADICTION or `blocked@HEAD` is never overridden. A push makes a new head,
  and the old line does not bind it.
- The log says `BOUND_APPROVE on <h8>` once per (PR, head).
- Loop guard: `mc_transition` calls `mc_stl_note` on each state change. When one
  PR makes the same (from, to) transition N times on one head, the conductor
  sends ONE `SAME_TRANSITION_LOOP` alert that names the PR. It sends no more for
  that (PR, head). It never changes the transition.

Code: `bin/merge-conductor.d/bh-11755-bound-approve.sh`. Test:
`tests/mc-head-moved-loop.bh-11755-test.sh`.

## The knob

`lane.merge-conductor.same_transition_max` (env `SAME_TRANSITION_MAX`), default
and code fallback 3, range 0..100, 0 = off. Catalog:
`catalog/lanes.d/merge-conductor.knobs.d/SAME_TRANSITION_MAX.json`.

## State

- `state/merge-conductor/bound-approve/<id>`: the head of the last BOUND_APPROVE
  log line (log dedupe only).
- `state/merge-conductor/same-transition/<id>`: `<head>\t<from>\t<to>\t<count>`
  lines and one `alerted\t<head>` line. A new head resets the file.
- Both dirs are pruned after `mc_headclock_keep_d` days (fallback 14).

## Check after merge

`grep 'example-org/project-1#903' /root/harness/logs/merge-conductor.log | tail`
shows `BOUND_APPROVE`, then READY or MERGED, and no new `HEAD_MOVED -> WAIT_REVIEW`
on the same head.
