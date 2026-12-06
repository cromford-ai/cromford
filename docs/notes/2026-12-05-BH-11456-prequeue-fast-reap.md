# BH-11456: the prequeue fast run no longer leaks processes that hold PR locks

Doc: MERGE-CONDUCTOR

## Cause

The conductor's PR worker holds the per-PR lock on fd 9
(`bin/merge-conductor.sh`, `exec 9>"$(mc_pr_lock "$P" "$NUM")"`) for the whole
READY arm. `pq_gate` calls `pq_fastlint` inside that arm. `pq_fastlint` started
the fast lint runner with every fd of the worker open, in the conductor's
session, and killed nothing after the run.

A suite that started a fixture server and did not stop it left a process with
ppid 1, cwd `<w>/repo (deleted)` and an open fd on the PR lock. On the hub five
such processes held the locks of two PRs from 2026-11-24 to 2026-12-05. Every
tick skipped those PRs with "lock held".

GNU `timeout` (the runner wraps each item in `timeout -k 2`) calls
`setpgid(0,0)`. A leftover is in the item's process group, not the runner's. A
kill by process group misses it. A kill by session does not.

## Change

1. `_pq_fl_session_run` (`bin/lib/mc-prequeue.d/fast-lints.sh`) runs the
   runner in a subshell. The subshell closes every fd above 2 first.
2. The runner starts under `setsid -w`. The session leader writes its pid to
   `<w>/home/.pq-session`.
3. On every exit path (rc 0, rc != 0, a TERM from the call bound or the step
   watchdog) `_pq_fl_reap` sends TERM, then KILL after the grace, to every
   process of the run uid (nobody when the conductor is root) that is in that
   session or has its cwd at `<w>` or under `<w>/`.
4. On a fleet-sweep tick, `mc_tick_main_red` calls `mc_orphan_lock_sweep`
   (`bin/lib/mc/orphan-lock-sweep.sh`). It reports a per-PR lock held ONLY by
   processes whose cwd is a deleted prequeue fast-run work dir. It kills
   nothing.

## Knobs

- `MC_PREQUEUE_FAST_LINTS_KILL_GRACE_S` (default 2, 0..30): seconds between
  TERM and KILL. Row `lane.merge-conductor[.<project>].mc_prequeue_fast_lints_kill_grace_s`.
- `MC_ORPHAN_LOCK_SWEEP` (default 1): 0 turns the sweep off. Row
  `lane.merge-conductor.mc_orphan_lock_sweep`.

## Log lines and the alert

- `<key> PREQUEUE_FAST_LINT_REAP killed=<n> pids=<list> session=<sid|none>`:
  the run left `n` processes, and the reap stopped them. A run that left
  nothing writes no line.
- `ORPHAN-LOCK <lock> pids=<list> cwd=<path> (alert only, nothing killed)`:
  one line per orphan lock on that tick.
- Alert id `mc-orphan-pr-locks`: one alert for all orphan locks of a tick.
  `bin/lane-alert.sh` counts a repeat and does not send it again. A tick with
  no orphan lock sends `--resolve`.

## What to do on the alert

1. Read the pids from the alert or the `ORPHAN-LOCK` line.
2. Check each one: `ls -l /proc/<pid>/cwd` must show a `prequeue-fast` path
   with ` (deleted)`.
3. Stop them: `kill <pid>`.
4. The next tick takes the lock and sends `--resolve`.

## Tests

- `tests/mc-prequeue-fast-reap.bh-11456-test.sh`: F1, R1-R6, X1-X3, H9.
- `tests/mc-orphan-lock-sweep.bh-11456-test.sh`: S1-S11.
