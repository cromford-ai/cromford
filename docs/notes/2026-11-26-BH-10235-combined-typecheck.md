# BH-10235: a combined type check before the merge queue

Doc: MERGE-CONDUCTOR

## What changed

- The merge conductor type-checks a project's READY PRs together before it enqueues them into the Mergify queue. The tree is main + the project's QUEUED PRs + the READY candidates in queue order.
- On a red, `bin/prequeue-combined.sh` bisects in queue order. The first candidate that turns the check red is held out. It gets one PR comment with the error lines and the PR it collides with. The rest enter.
- A candidate that is red merged onto main alone goes to `BLOCKED_HUMAN` with the reason `combined-typecheck-red: ...`. The blocked-resolver owns it.
- A candidate that does not merge cleanly in the set is held (`hold-conflict`), and its comment names the conflicted paths.
- No LLM call. One detached run per change of the candidate set. The fingerprint is main + the prefix + the candidates.
- Fail open: a run that cannot happen (no checkout, a failed setup, a missing command, a timeout) or a red that main + the QUEUED PRs already have lets every member enter. A merge that fails with no conflicted path is could-not-run too, never `hold-conflict`.
- A busy git lock at the tick end does nothing: main and every verdict stay, the next tick tries again. A failed fetch keeps main, so a hold stays held, and only heads with no verdict proceed. If the fetch fails for longer than `mc_combined_typecheck_timeout_s`, the whole set proceeds. A head with no verdict proceeds after the same bound (`COMBINED_TYPECHECK_WAIVED`).

## Why

project-3 #1712 added a test that imports a module that #1706 moved. Each PR was green on main. Mergify's batch run was the first check of the pair, so the whole batch failed. project-3 has no pre-queue check of its own.

## Turn it on for another project

1. Add `catalog/combined-typecheck.d/<project>.json`: `{"setup": "<install command>", "cmd": "<type check command>", "runner": "local"}`. `runner: remote` sends each check through `bin/remote-gate.sh`.
2. Set the settings row `lane.merge-conductor.<project>.mc_combined_typecheck` to `1`.

The conductor must be able to run the command on its box (for project-3: `pnpm`). If it cannot, every run is `could-not-run` and the PRs enter as before.

## Roll back

Set `lane.merge-conductor.<project>.mc_combined_typecheck` to `0`. The next tick enqueues as before.

## Knobs (settings rows, `lane.merge-conductor[.<project>].<name>`)

| Row | Default | Meaning |
|---|---|---|
| `mc_combined_typecheck` | 0 (project-3 row: 1) | on/off |
| `mc_combined_typecheck_timeout_s` | 1200 | wall clock of one run |
| `mc_combined_typecheck_max_probes` | 12 | checks per run; past it, `incomplete` and the rest enter |
| `mc_combined_typecheck_max_set` | 10 | candidates per run; the rest wait (`deferred=<n>`) |
| `mc_combined_typecheck_err_lines` | 20 | error lines quoted in a hold comment |
| `mc_combined_typecheck_keep_days` | 7 | age at which run state is deleted |

## Where to look

- Conductor log: `<slug> COMBINED_TYPECHECK_START set= main= candidates= prefix= deferred=` when a run starts, and `<slug> COMBINED_TYPECHECK set= main= candidates= prefix= result= runs= secs= held=` once per finished run.
- State: `state/merge-conductor/combined/<owner>_<repo>/runs/<fingerprint>/` (`summary`, `verdict.tsv`, `<num>.errors`, `engine.log`).
- `setup_paths` in the catalog file (a list of git pathspecs, default the lockfiles): a probe whose tracked files under those paths differ from the last setup runs the setup again. project-3 uses `["*lock*", "prisma"]`, because its setup generates the Prisma client and the type check is red on main without it (measured on the hub, 2026-11-26: 2,073 errors without `prisma generate`, 0 with it).
- project-3 is seeded with `mc_combined_typecheck_max_probes = 4`. One probe on the hub is 2.5 to 4 minutes, so 4 probes stay under the 1200 s timeout. For a new project, measure one setup + check on the hub and keep probes x time under the timeout.
- A held PR's ready-why kind is `combined-typecheck` (decided) or `combined-typecheck-pending` (no finished run yet for its head on the current main).
- The wait bound: a head is `combined-typecheck-pending` for at most `mc_combined_typecheck_timeout_s` seconds (one run's maximum). After that it proceeds with one `COMBINED_TYPECHECK_WAIVED` log line, and the queue's own run is the proof. The start of the wait is the mtime of `pending/<num>_<head>` in the state folder.
