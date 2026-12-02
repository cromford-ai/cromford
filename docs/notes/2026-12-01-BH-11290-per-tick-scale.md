# BH-11290 slice C0: the resolver's rung budget scales with the backlog it left waiting

Doc: BLOCKED-RESOLVER

## What changed

- A resolver tick that stops on its rung budget (`reason=budget`) or its wall
  budget (`reason=tick-budget`) now counts the PRs it left waiting. The count
  is the distinct `<project>/<rkey>` past the break that the tick did not act
  on. The count goes into the saturation file as one more line,
  `waiting<TAB><n><TAB><stopreason>`, and into the log:
  `SATURATED_WAIT: waiting=<n> reason=<stop> rungs=<N>/<budget> streak=<k>`.
  The fleet file is `state/blocked-resolver/.saturation.tsv`. A project run
  writes `.saturation-<project>.tsv`. Any other tick end rewrites the file
  without the line.
- The next tick of the same scope reads that line. If the last tick stopped on
  `budget`, it adds `ceil(waiting / BR_PER_TICK_SCALE_PER)` rungs to this
  tick's budget, capped at `BR_PER_TICK * BR_PER_TICK_SCALE_X`. It writes one
  line: `PER_TICK_SCALE: the last tick left <w> park(s) waiting (reason=budget);
  rung budget <old> -> <new> (...)`. The `tick:` line shows the scaled budget
  in `rungs=N/<budget>`.
- The code is the fragment `bin/blocked-resolver.d/bh-11290-per-tick-scale.sh`
  (`brps_scale`, `brps_wait_line`, `brps_knob`). The driver calls it on two
  guarded lines. `BR_OPT_OFF=bh-11290-per-tick-scale` turns the fragment off.

## When it does not scale

- The last tick stopped on `tick-budget` (wall-bound). More rungs buy latency
  there (BH-1457). The carry covers it.
- Nothing waited, the file is missing, or the line does not parse.
- `BR_PER_TICK=0`, a one-PR run (`BR_ONLY_PR`), or `BR_PER_TICK_SCALE_X=0`.
- A fleet tick never reads a project file, and a project run never reads the
  fleet file.

## Knobs (lane blocked-resolver)

| Env | Row | Default | Range | Meaning |
|---|---|---|---|---|
| `BR_PER_TICK_SCALE_X` | `lane.blocked-resolver.br_per_tick_scale_x` | 3 | 0..10 | Cap: at most X times `BR_PER_TICK`. 0 = off (the kill row). |
| `BR_PER_TICK_SCALE_PER` | `lane.blocked-resolver.br_per_tick_scale_per` | 2 | 1..50 | Waiting parks per added rung. |

A bad value uses the default and writes one `PER_TICK_SCALE:` line.

## What did not change

`BR_PER_TICK`, the per-project share (`br_per_tick_for`), the carry clamp,
`BR_REBUILDS_PER_TICK`, the SATURATED alert text and the conductor's
`.saturated` marker.

## Why

#9557 item 4: PRs red on CI were parked to the resolver, and the ci-red ladder
starts a fix round for them. Every tick ended `reason=budget` with a fixed
budget, so the round did not reach them. Test:
`tests/resolver-per-tick-scale.bh-11290-test.sh`.

## Operator check

`grep -E 'SATURATED_WAIT|PER_TICK_SCALE' /root/harness/logs/blocked-resolver.log | tail`
and `cat /root/harness/state/blocked-resolver/.saturation.tsv`.
