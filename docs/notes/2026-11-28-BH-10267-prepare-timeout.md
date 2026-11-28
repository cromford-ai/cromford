# BH-10267 follow-up: a prepare worker can not hold a triage tick

Date: 2026-11-28. Follows PR #10281 (ticket #10267).

## The risk

PR #10281 made a triage tick run the checks for its tickets in parallel
workers and wait for them. The wait had no limit. A worker with a read that
never answers held the tick, and the tick holds the project lock, so each
later tick stopped at "previous run still active". A worker also inherited
the tick's lock descriptors: if the tick was killed, a worker that was still
alive kept the project lock.

On 2026-11-28 project-3 had no triage shard for more than 100 minutes after
07:19Z. The cause was not confirmed from the box when this was written; this
change removes the 2 ways the new code could cause it.

## The change (`bin/lib/rt/shards.sh`)

- Each batch of prepare workers gets `TRIAGE_SHARD_PREP_TIMEOUT_S` seconds
  (default 300; 0 = no limit; rows
  `lane.run-triage[.<project>].triage_shard_prep_timeout_s`).
- A worker over the limit is stopped with its child processes (TERM, then
  KILL). Its ticket has no prepare answer, so the dispatch loop leaves it in
  scope and re-arms it: the next tick offers it again. Log line:
  `triage shards: <KEY> prepare step ran over <N>s and was stopped`.
- A worker closes descriptors 8 and 9 at its start, so it never holds the
  project lock or a key lock.
- The project lock itself is a `flock` on a descriptor of the tick process.
  The kernel releases it when that process ends; no file is left to clean.

## Proof

`tests/triage-shard-concurrency.bh-10267-test.sh`, cases H1 to H10: the work
for one ticket sleeps for 600 seconds; with a 3 second limit the tick ends,
the 5 other tickets get their shard, the hung ticket is logged, left in scope
and re-armed, no process of the hung worker stays, and the project lock is
free. H9 kills the tick while a worker hangs: the lock is free.
