# BH-11942: a PR that a Fly worker returns to the hub rings the conductor

Doc: MERGE-CONDUCTOR, EVENTS

## The defect

The conductor gives a PR to a Fly worker as a `merge-conductor-pr` row. When
the worker cannot finish the PR, the row ends with
`PROF mc-pr state=<S> reason=<r> deferred=<word>`. Nothing told the hub. The hub
read the row only on its next tick of that PR, up to 1 hour later (#11810 and
#11813 on 2026-12-28).

## The change

The minute lane `bin/merge-conductor-wake.sh` gets one more input, `mdw_pass` in
`bin/lib/mc-deferred-wake.sh`. Each tick it does these steps:

1. It reads its cursor, the `wake_cursors` row of box `merge-conductor-deferred`.
   The value is epoch seconds of `finished_at`, not a wake id.
2. It reads the rows that finished since then:
   `GET /api/lane-runs/finished?lane=&since=&settle_s=&window_s=&limit=`. This is
   a new route. It is one statement on the existing index
   `idx_lane_runs_finished_at`.
3. It writes the new cursor. If the write fails, it rings nothing and the next
   tick reads the same rows.
4. For each row with a `deferred=` word other than `-`, it checks that the PR is
   open at that head, then starts one keyed tick (`kw_conductor`).

The first tick only plants the cursor. The rings share `MC_WAKE_BUDGET` with the
webhook wakes. A ring that the budget or the `kw_conductor` limit refuses goes to
`state/merge-conductor-wake/carry.tsv`, and the next tick checks the head again
and pays it.

One rule of the carry file changed. A deferral names one head, so it does not
stand for another event of its PR. That event gets its own carry line. Before
this rule, a push could fold into the line of an old head and then be skipped
with it.

There is no new table, no new index and no new cron line.

## The log line

One line per decision in `logs/merge-conductor-wake-cron.log`:

```
WAKE pr=11810 event=fly-deferred head=<head12> deferred=prequeuegroup latency_s=<s> repo=<slug> wake=run<id> action=tick reason=started
```

`latency_s` is the seconds from the end of the row to this line. `action=tick`
says that the keyed tick was started or queued, not that the PR moved.

| action and reason | meaning |
|---|---|
| `tick started` | the conductor was rung |
| `tick head-unread` | the head could not be read, so the PR was rung |
| `skip head-moved` | the PR has another head, or it is closed |
| `skip unowned-repo` | no `fleet.conf` project has that name |
| `skip no-key` | the row's project is not a run key |
| `skip done-this-tick` | this tick already rang that PR |
| `skip deferred-off` | a carried ring, and the switch is off |
| `skip stale` | a carried ring older than `MC_WAKE_MAX_AGE_S` |
| `carry deduped`, `carry budget`, `hold budget` | the next tick pays it |

A line that starts `deferred:` says that the pass could not read or write, or
that a read was cut. The lane still ends rc 0.

## Knobs

Settings rows `lane.merge-conductor-wake.<name>`:

| row | default | meaning |
|---|---|---|
| `mc_wake_deferred` | 1 | 0 = no read and no ring |
| `mc_wake_deferred_rows` | 100 | rows read per tick (1 to 500) |
| `mc_wake_deferred_settle_s` | 5 | rows newer than this wait for the next tick (0 to 60) |

The window is the existing `mc_wake_max_age_s` (900). Rows older than that are
left to the full tick.

## Deploy order

Until the jobs worker has the route, the read fails. The lane then writes one
`deferred: finished rows unreadable` line a minute and works as before.

## Proof after release (owed)

For 3 real PRs, the hub must start its first step on the head in under 2 minutes
from the end of the deferred row. On the hub:

```
grep 'event=fly-deferred' logs/merge-conductor-wake-cron.log | grep 'action=tick' | tail -3
grep '<slug>#<pr> ' logs/merge-conductor.log | tail -20
```

The end of the row is the time of the first line minus its `latency_s`. Compare
it with the first line of the second command after that time.

## Off

Set `lane.merge-conductor-wake.mc_wake_deferred` to 0. The cursor stays. When the
switch is on again, the pass starts from that cursor, at most 900 s back.
