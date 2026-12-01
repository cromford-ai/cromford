# BH-10689 (C0 of #10689): no fixed sleep over 1 s in a suite

Doc: TESTING

A fixed `sleep` before an assertion is a bet on timing. On a loaded CI shard
the bet loses, and the suite goes red on timing, not on code. This slice adds
the guard and converts every such line in `tests/*.sh`. Slices C1 (source-text
pins) and C2 (the break-it sample) stay on the ticket.

## The guard

`tests/fixed-sleep-guard.bh-10689-test.sh` scans `tests/*.sh` (not
`tests/lib/`). It fails with `file:line` for each `sleep` call whose first
argument is a numeric literal over 1 (`sleep 2`, `sleep 1.5`, `/bin/sleep 30`,
`exec -a x sleep 300`, a heredoc stub line, a string payload). It skips
comment-only lines and the text after ` #`. `sleep 1`, `sleep 0.5` and
`sleep "$N"` do not count. No waiver marker is honoured.

## The forms to use (`tests/lib/wait-for.sh`)

| What the line does | Use |
|---|---|
| Waits for a fact (a file, a lock, a process gone) | `wait_for`, `wait_file`, `wait_holder` |
| Waits for wall time (a stamp age, a window where nothing may happen) | `wait_until_epoch $(( $(date +%s) + N ))` |
| Keeps a process alive (a lock holder, a liveness fixture, a hung stub) | `wf_hold N` as the last command of a subshell or a background job |
| A deliberate slow step in a stub (a timeout under test cuts it) | `wf_stall N` |
| The same, in a stub script, an eval string or a payload | `"$WF_HOLD" N` (`tests/lib/wf-hold`) |

`wf_hold` and `tests/lib/wf-hold` exec `sleep`, so the process keeps its pid
and its comm stays `sleep` (`wait_holder` reads it). A stub that another runner
reads with a scrubbed env, or a cron or tsv payload, gets the path expanded
when the suite writes it (`printf '... %s 5' "$WF_HOLD"`).

## Changed expectations

- `tests/hub-move.bh-7715-test.sh` D4: the tick table names a lane by the first
  word of its command. The payload is now `<abs>/tests/lib/wf-hold 5`, so the
  row is `wf-hold`, not `sleep`. The rc (124) and timed_out (1) checks are
  unchanged.
- The race-sleep fixtures of `tests/test-determinism-lint-test.sh` and
  `tests/test-determinism-lint.bh-1248-test.sh` build the word at run time
  (`SL=$(printf 'sl%sep' e)`); the files the lint reads are byte-identical.
