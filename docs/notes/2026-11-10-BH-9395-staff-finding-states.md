# Staff agents: one row per finding, a state row per state change (BH-9395)

Doc: DB-COORDINATION-SPEC

## Why

the operator asked (#9127, comment 6694061987) that a staff agent that finds the same
thing again updates the row it already has, and writes a new row only when the
state changes. BH-9187 (#9389) already built `staff_finding_seen`
(seen_count, first_seen_at, last_checked_at). This ticket adds the state rows,
the clear, the severity change, the screen line and a quieter timeline.

## What changed

### Table staff_finding_states (schema.d/202611102131-bh-9395-staff-finding-states.sql)

One row per state span. The open row (`closed_at IS NULL`) is the current
state. `ux_staff_finding_states_open` keeps one open row per fingerprint
("unique while open").

| Event | Write |
|---|---|
| new finding (claim 200) | close any leftover open row, insert `on`/`new` |
| repeat, same state and severity | one UPDATE of `last_checked_at`, no row |
| owner repeat, other severity | close, insert `on`/`severity` |
| owner repeat of an `off` finding | close, insert `on`/`reopened`; the seen count restarts |
| repeat with no state row (pre-BH-9395) | insert `on`/`new`, opened_at = claimed_at |
| another agent's repeat | `last_checked_at` only, never a transition |
| sweep: not in keep | close the `on` row (closed_by = tick_key), insert `off`/`cleared` |

### Claim (POST /api/staff/findings/claim)

Takes an optional `severity`: a slug `^[a-z][a-z0-9-]{0,19}$` or null. Else
400 `severity`. The answer adds `state` (the open row), or
`state: "unrecorded"` when the state write failed.

### Sweep (POST /api/staff/findings/sweep)

`{agent, tick_key, keep: [fp, ...]}`. Clears the agent's open `on` rows that
are not in keep. keep longer than settings row `staff.sweep.keep_max`
(seed 200) is 400. A replay clears 0. Answers `{cleared, fingerprints}`.

### bin/staff.sh step 7a

After the claim loop and before any model call, the tick sweeps ONLY when:
the collector exists, ran with rc 0 and wrote `$STAFF_COLLECT_COMPLETE`; no
line was malformed or deferred; every claim answered 200 or a known 409 with
a fingerprint and no `state: "unrecorded"`. keep = every fingerprint the
claims answered, suppressed and other agents' items too. The summary line
carries `cleared=<n>` or `sweep=skipped(<why>)` / `sweep=failed` /
`sweep=not-run`, before `notes=`. A tick that cleared something logs a summary line.

### bin/staff/dispatcher-collect.sh

Writes the marker at its final rc 0 only when every declaration was valid,
every probe read and every check ran. It is the only collector that writes
the marker in this PR. Watchman scans git history incrementally, so "not
printed" does not mean "fixed". Quartermaster items are day-keyed.

### Timeline (GET /api/staff/agent/:name/activity)

Tick events are WORK ticks only (the predicate in `WORK_TICK`, served by the
partial index `idx_staff_ticks_agent_work`). An empty tick is still a
`staff_ticks` row, so `last_tick` and the roster's `last_tick_at` move. New
event kind `finding.state` (reason cleared, severity, reopened) with the
finding id and title.

### Screens

- `/staff/<agent>` OPEN FINDINGS: the TITLE cell adds the state line.
- LAST HEARTBEAT adds `last checked HH:MMZ`.
- ACTIVITY: KIND `state` rows.
- `/staff/finding/<id>`: STATE HISTORY, capped by settings row
  `staff.finding_states_max` (seed 50).

### Retention (retention.d/bh-9395-staff-finding-states.js)

- `staff_finding_states.closed`: a closed row older than
  `retention.staff_finding_states.closed_days` (365).
- `staff_finding_states.orphan`: an open row whose finding is gone, checked
  longer ago than `retention.staff_finding_states.orphan_days` (1).

Existing retention rules do not change. `retention.dry_run` applies.

## Not in this ticket

- The fingerprint stays agent-core `fingerprint(item)` (BH-5560 contract).
- No collector sends `severity` yet.
- Watchman and quartermaster do not clear.
