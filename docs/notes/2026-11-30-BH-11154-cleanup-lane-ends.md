# Cleanup lanes that ran and did no work (BH-11154)

Doc: OPERATING, SECRETS-ENVELOPE

## Why

On `bh-hub-2`, 2026-11-27..30, `builds-retention` moved 1098, then 31, 44 and 0
dirs while `dirs` rose from 24,375 to 25,491. `tracker-unreadable` rose from
1,290 to 1,757 with `tracker_reads=0`, and `relay_deferred` rose from 1,437 to
1,595. The hourly `secret-envelope-sweep` answered `events=0 archive=not-bound`
on 94 live runs.

## What each kept class waits for, and its end

| Kept as | Waits for | End |
|---|---|---|
| `tracker-unreadable`, no ticket id | nothing: no read can settle a group with no `job.json` ticket id | moves once its newest name stamp is older than `builds_retention.unreadable_age_days` + 1 days (seed 30, 0 = off). Counted `no-ticket-aged` in the `ends` line. |
| `tracker-unreadable`, failed read or rate limit | the next run's read | none by age. The group is read again next run. |
| `relay-parked` | the box consumes its relay json (`rr-consumed` row) | unchanged (BH-8364). |
| `relay-deferred` (new) | a relay read under `relay_reads_max` | a later run reads it. The read is now the LAST check, so a read goes only to a group that no other rule keeps, oldest group first. |
| `remote-json` | staging consumes `state/remote-results/<p>/<K>.json` (`rrc_json_consume`) | kept with no end. See below. |
| `unswept` | a close-out marker (COMMENTED, RELAYED, DEFERRED; SUPERSEDED or TERMINAL for rule 2) from the results sweep or `bin/orphan-reconcile.sh` | kept with no end. See below. |
| `no-stamp` | nothing | kept with no end. See below. |

`remote-json` is kept with no end. Staging consumes a json it stages, so a json
that is still there is a result that staging has not consumed. The build dir
and its `<p>-<K>-remote*` dir are the dedupe evidence that staging reads before
it stages again (`bin/lib/rt/staging.sh`). With that dir moved, a later stage
can post a second close-out comment on a client ticket, and that comment has no
undo. `bin/remote-results-retention.sh` never deletes a json. The keep ends
when staging consumes the json.

`unswept` is kept with no end. An unswept dir is a close-out comment that is
still owed to a client. A move would hide that debt from the results sweep and
from `bin/orphan-reconcile.sh`. The keep ends when one of them writes the
close-out marker.

`no-stamp` is kept with no end. A hand-made dir name (for example
`cost-rows-db-20260902`) has no build stamp, so it has no age and no group. The
count is flat (45 on the hub). A hand delete under `builds/` is an operator's
call, and the ticket puts it out of scope.

An r1 build of this ticket gave `remote-json` and `unswept` an age end. Its
review found the second-comment risk above, so this change removes both ends.

## The relay read

- `relay_reads_max` does NOT go up. It stays 200 (seed row of BH-8364).
- The read does NOT become one batch read.
- The fix is the order. Before, the read ran before the live, collision,
  superseded, all-terminal and tracker checks. The 200 reads of each day went to
  the 200 oldest pool groups, which a later rule (mostly `tracker-unreadable`)
  then kept. The same reads repeated every day.
- A group past the cap was "no keep" (BH-8364 fail-open). Now it is kept as
  `relay-deferred`, so the count is a real backlog.
- The `relay` line adds `relay_deferred_dirs` (the pool dirs of the deferred
  groups that were NOT read this run) and
  `relay_days = ceil(relay_deferred_dirs / relay_reads_max)`: the daily runs the
  backlog needs at the cap. `-` when the cap is 0.
- Groups kept as `relay-parked` (a relay json still owed) are read again each
  run, oldest first. If 200 or more of them exist on a box, `relay_deferred`
  does not go down, and the growth alert fires. A fix needs cross-run state and
  is not part of this change.

## The growth alert

`builds-retention:growth`, warn, one per box. It fires when the last 3 run
lines are real (`dry=0`), all at most `builds_retention.growth_span_days` old
(seed 4), `dirs` strictly rises, and each `moved` is under
`builds_retention.growth_moved_min` (seed 10, 0 = off). The alert state machine
(`bin/lane-alert.sh`) sends it once while open. A real run where the condition
is false resolves it. A dry run does neither. The hub's log already holds
rising lines, so the first real hub run after deploy can open one warn.

## The envelope sweep

Before: with no `ARCHIVE` binding, a real sweep deleted no event and answered
`events=0 archive="not bound"`. An event past
`secret_envelope_events_retention_days` was kept with no end, and `events=0`
read the same for "nothing old" and "cannot sweep".

Decision: these events need no archive. Their detail is a fixed word or a
count, never a value. Binding `ARCHIVE` needs `wrangler d1 create` and a real
`database_id` in `worker/jobs/wrangler.jsonc`, an operator step on the
Cloudflare account. When an operator binds it later, the archive path wins
and the new row is not read.

- New settings row `secret_envelope_events_unarchived_delete`: seed 1, code
  fallback 0. With 1 and no archive bound, a real sweep deletes the old events
  (up to `secret_envelope_sweep_batch`) and answers `unarchived_delete:true`.
  With 0, a missing row or a bad value, it keeps them, as before. A settings
  outage deletes nothing.
- The delete NEVER removes two rows of an envelope: its newest event and its
  `stored` event (`EVENTS_OLD_UNARCHIVED_SQL`). Every reader that gives an AI
  account or an envelope its state reads one of them:
  `accountStateFrom` over the newest event (`GET /api/ai-accounts`),
  `NEWEST_EVENT_SQL` (the status route), fleet-accounts `STATE_SQL`, and
  `STORED_SCOPE_SQL` (`stored`). The r1 build deleted the only `applied`
  event of an account after 90 days. The account became `unknown`, the status
  route answered 404 and the account left the console picker. So at most 2 rows
  per envelope are kept with no end. The `sweep` audit rows (no envelope) are
  deletable.
- The guarded select is not correlated. Its inner `GROUP BY envelope_id` runs
  once per call on `ix_secret_envelope_events_env`; the outer filter and order
  use `ix_secret_envelope_events_at` (EXPLAIN in the worker test at 5,000
  events).
- A dry run is unchanged: it counts every event past retention
  (`EVENTS_OLD_SQL`), so it can count more than the real run deletes.
  `old_events_left` on the real run shows the kept rows.
- The archive path (ARCHIVE bound) is unchanged. It also deletes the newest
  event after its copy, which would turn an account `unknown`. That is latent
  while ARCHIVE is not bound. Before an operator binds ARCHIVE, add the same
  guard to the archive path.
- The one `sweep` event per run is the audit row. Its `events` is the DELETE's
  changed count.
- The answer and the `sweep` event add `unarchived_delete`, `retention_days`,
  `table_envelopes`, `table_events`, `old_events_left`,
  `oldest_envelope_days`, `oldest_event_days`. The table fields are read after
  the deletes, in one statement (`TABLE_COUNTS_SQL`; `MIN(at)` and the old
  count use `ix_secret_envelope_events_at`). An empty table gives `null`.
- `envelopeEvent` takes `{ whole: true }` for the sweep detail, which is now
  longer than the 200-char cut. The sweep detail holds only numbers, booleans
  and fixed words.
- The lane log line adds `table_envelopes=<n> table_events=<n>
  old_events_left=<n|-> oldest_envelope_days=<n|-> oldest_event_days=<n|->`
  after `more=`.

## Settings rows

`worker/jobs/schema.d/202612012208-bh-11154-cleanup-lane-ends.sql` seeds four
rows. Each code fallback names its row.

| Row | Seed | Fallback |
|---|---|---|
| `builds_retention.unreadable_age_days` | 30 | 30 |
| `builds_retention.growth_moved_min` | 10 | 10 |
| `builds_retention.growth_span_days` | 4 | 4 |
| `secret_envelope_events_unarchived_delete` | 1 | 0 |

## Tests

- `tests/builds-retention-unreadable-age.bh-11154-test.sh`
- `tests/builds-retention-relay-backlog.bh-11154-test.sh`
- `tests/builds-retention-kept-ends.bh-11154-test.sh`
- `tests/builds-retention-growth-alert.bh-11154-test.sh`
- `tests/secret-envelope-sweep-counts.bh-11154-test.sh`
- `worker/jobs/test/secret-envelope-sweep-ends.bh-11154.test.js`

Changed premises: `tests/rr-relay-readers.bh-8364-test.sh` B7 (a group past the
cap is kept and read on a later run), `tests/builds-retention-settled.bh-7931-test.sh`
(seeds `unreadable_age_days=3650` so S4 still tests the no-id keep), and
`worker/jobs/test/secret-envelope-apply.bh-7965.test.js` S4 (sets the new row
to 0 so it still tests the keep path).

## Proof owed after deploy

One hub run line where `tracker-unreadable` < 1,757 and `relay_deferred` <
1,595, and one sweep line with the new fields. Not run here: it needs the hub.
