# BH-9425: why PRs go RED_TWICE, and no RED_TWICE for a red main or a flake

Doc: RED-TWICE

## What changed

1. `bin/red-twice-report.sh` (new hub lane `red-twice-report`, daily 06:47)
   marks each `-> RED_TWICE` event `main-red`, `flaky` or `real`, groups the
   causes, and writes one summary line a day to `logs/red-twice.log`.
2. The merge conductor's excuse gate
   (`bin/merge-conductor.d/bh-9425-red-excuse.sh`, call site
   `config/merge-conductor.d/1450-bh-9425-red-excuse.txt`) holds a rung-2 red
   whose cause is main or a known flake in WAIT_CI. It waits while main is
   red, then re-runs the failed jobs, at most `MC_RED_EXCUSE_MAX` (2) times
   per head. A real red and a red on two consecutive heads still go RED_TWICE.
3. Every excused rerun goes through BH-10008's gate. `crg_check` takes a new
   hint `main-red:<workflow>` beside `known-flake:<names>`: a deterministic
   red may then be re-run once (class `main-red`). Other callers pass no hint
   and see no change.
4. `rtc_mark` (`bin/lib/red-twice-cause.sh`) is the one rule both use.

## What did not change

The red ladder's rung 0 and rung 1, `mc_flake_rerun`, `mc_red_rerun`, the
`cirerun` mark, the RED_TWICE reason text and the resolver's input are the
same.

## Not in this slice

Scope item 2 of #9425 (fix the top 2 causes for project-6) needs the report's
output from the hub's live log. The ticket stays open for it.
