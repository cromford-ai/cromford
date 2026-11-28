# BH-9957 (BH-9924.2 to .7): the flow agent triggers, gates and six causes

Date: 2026-11-25. Parent: BH-9924. Contract slice: BH-9956 (#10025).

## What changed

- `bin/lib/flow-agent/trigger.sh`: `flow_trigger <p> [event:<id>]` answers
  `underuse | ready | skips | event | none`. A 20 min floor
  (`state/flow-agent/<p>/last-pass`). The pool's skipped keys are counted per
  distinct pool tick in `state/flow-agent/<p>/skips.json`. An event id that
  starts `flow:` or `flow-agent` is the agent's own output: `none`.
- `cron/lanes/779-flow-agent.cron`: `tick` every 10 min on the hub, behind
  `hub-lease.sh check`, `timeout 540`. Registry row
  `catalog/lanes.d/flow-agent.json` and 8 knob files in
  `catalog/lanes.d/flow-agent.knobs.d/`.
- `bin/lib/flow-agent/gates.sh`: holds (ticket_holds rows, a HOLD comment, a
  paused in-app board ticket), the 24 h cap (3), one escalation per ticket per
  UTC day (claim `sha256(esc:<p>:<KEY>:<day>)`, then one `lane-alert.sh --severity
  warn --id flow-esc-<key12>`), at most 5 messages per pass. Every read fails
  closed. `flow_gate_reread`: the one fact each arm re-reads before it acts.
- `bin/lib/flow-agent/common.sh` (new): the helpers the seams share, so a test
  that replaces one seam keeps the others working.
- Collectors `collect.d/{comments,archived,blockers,slices}.sh`, rules and arms
  for `answered_not_retriaged`, `ready_not_queued` (arm), `row_for_archived_ticket`,
  `waits_behind_green_pr`, `waits_behind_dead_blocker`,
  `dependency_not_done_but_on_staging` (rule only, report) and
  `parent_slices_not_filed`.

## Facts the plan text did not have

- `GET /api/queue?project&key` answers 200 `{queue: []}` for no row, not 404.
- `ticket_holds.state` is `hold | resume`, and the route takes a numeric
  ticket only: an in-app ticket skips that read and uses its board status.
- `POST /api/waiting/state` answers hard edges only. The soft-edge report reads
  `GET /api/ticket-edges?project=` once per pass.
- `hold_check` answers `held closed` for a closed issue before it reads the
  comments. For `row_for_archived_ticket` the gate classifies the issue as
  open and labelled, so only a HOLD word holds the drop.
- `collect.sh` drops a record whose turn is the client's, so
  `answered_not_retriaged` sees only tickets whose triage row is not waiting
  on the client (an in-app board that flips `waitingOn` when the client
  answers; a GitHub ticket whose triage row says team).

## How to turn it off

`bin/harness-ctl.sh off flow-agent "<reason>"` (flags/lane-off-flow-agent), or the
settings row `flow_agent.enabled = 0`. A project runs log mode unless
`flow_agent.project.<p>.mode = act` (seeded for project-3 only).
