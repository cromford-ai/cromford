# BH-11964: a lane run starts only a registered command

Doc: PROJECT-LANES

## Cause

Finding F11 of BH-11948. A `lane_runs` row carries its own argv, and any holder
of the jobs bearer can insert a row. `bin/lane-run-worker.sh` ran any executable
under `bin/` that the row named, with any arguments. `bin/project-lane-run.sh`
runs the command it is given, so a row with
`["bin/project-lane-run.sh","a","b","0","/bin/bash","-c","..."]` ran any shell
text as the worker's user.

## Change

`catalog/lane-run-commands.d/<lane>.json` names the one command of each lane:

```json
{"lane": "fly-pool", "command": "bin/fly-pool-project.sh",
 "args": ["[A-Za-z0-9_-][A-Za-z0-9._-]*"], "optional": 1}
```

| key | meaning |
|---|---|
| `lane` | the file name without `.json` |
| `command` | the path that `args[0]` of the row must equal |
| `args` | one ERE per argument after the command. It must match the whole value. The project that `bin/project-lane-run.sh` appends is not in the row and not here |
| `optional` | how many trailing arguments a row may leave out (default 0). Only `fly-pool` uses it: the batch tick sends no argument, the single enqueue sends the project |

`lrcmd_check` (`bin/lib/lane-run-commands.sh`) checks a claimed row before the
heartbeat, the clone and the input fetch. A refused row starts nothing. The
worker reports it rc 127 with `reason=command-refused err=<word>`, so it is
terminal, and writes one log line.

| word | cause |
|---|---|
| `no-entry` | the lane has no file |
| `bad-entry` | the file is not a valid entry, or its command is `project-lane-run.sh` |
| `command` | `args[0]` is missing or is not the entry's command |
| `arg-count` | too few or too many arguments |
| `arg-<n>` | argument n does not match its ERE |

The worker sends one warn alert, `lane-run-command-refused-<lane>`, at most one
per lane per process and per `lane_run.command_missing_alert_s` (fallback 3600).
A `no-entry` lane name comes from the row, so all of them share the id
`lane-run-command-refused-unregistered`. The log line and the alert never hold
the row's arguments.

There is no observe mode and no off switch.

## Add a lane, or change its argv

1. Add or change the call site and `catalog/lane-run-commands.d/<lane>.json` in
   the same PR.
2. If the lane or an argument is computed, add the call site to `COMPUTED` in
   `tests/lane-run-command-registry.bh-11948-test.sh` and drive it in D2.
3. Run that suite. It fails on a call site that has no passing entry.

If an argument is added, accept the old and the new argv for one deploy
(`optional`): a queued row and a hub on the older code still send the old one.

## Limits

- F11 also asks for a separate enqueue token. That is not in this change. A
  bearer holder can still start a legal lane run early, with any arguments the
  registry accepts.
- The jobs worker names the reason of every rc 127 row `command-missing` in its
  list answer. The stored prof line has `reason=command-refused`.
- The sync to a named box copies `catalog/` with no delete. A registry file that
  is removed from the repo stays on that box until a person removes it. A Fly
  machine gets the exact folder from its code sync.
- `alert-triage`, `alerts-medic` and `watchdog-responder` dispatch as
  `bash <script>`, which is not under `bin/`, so they run on the hub today. They
  have entries for the day they are enqueued.

## Rollback

Revert the PR. An empty or missing registry folder refuses every row.
