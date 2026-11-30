# BH-9958 (BH-9924.8 to .12): flow agent PR causes, the unknown diagnosis, the FLOW panel, the digest line and retention

Doc: OPERATING, DB-COORDINATION-SPEC

## Why

The contract slice (BH-9956, note `2026-11-24-BH-9924-flow-agent.md`) left
seams for this ticket. They did nothing: the two PR causes never matched, an
`unknown` ticket got one `diagnose ... not-built` log line, the panel route
family was empty, and `flow_actions` and `flow_waiting` had no retention rule.
This change fills those seams. The contract note stays as it was written. This
note records what is true now.

## What changed

### PR causes (BH-9924.8)

- `bin/lib/flow-agent/collect.d/pr.sh` (`flow_collect_pr`): one
  `pulls/<n>` read per open-PR record, in sequence, at most
  `FLOW_AGENT_MAX_TICKETS` records. A `dirty` PR gets 2 more reads
  (`pulls/<n>/files` and `compare/<head>...<base>`); the files both sides
  changed are `conflict_files`. Once per pass: `mrs_verdict_get`, the live
  `GET /api/main-red` row, and `mrs_pr_errors_get` for the heads. It adds
  `pr_facts`, `main_red` and `pr_error_unread` to each open-PR record. A failed
  read is a flag on the record, so the PR rules answer rc 2 for that record
  only. The function returns 1 only when it cannot read or write the records
  file.
- `rules/pr_conflict.sh`: a match only on an open PR with
  `mergeable_state == "dirty"`. `unknown`, `blocked`, `behind`, `clean`,
  `unstable` and `draft` never match.
- `rules/pr_red_same_test_as_main.sh`: a match only when the verdict is `red`
  and the failed job of the PR head is one of the jobs of the live main-red row
  (exact name after trim).
- `arms/pr_conflict.sh`: re-reads the PR (a closed PR, a new head or a state
  that is not `dirty` is `refused state-moved`). It reads the queued and the
  claimed `fix_round_jobs` rows; a `cap_key` that holds `-<pr>-<head12>` is
  `done marker-found <cap_key>`. Then `pr_attempt_put`, then
  `fix_round_enqueue` with cap_key `flow-<pr>-<head12>-pr_conflict`, reason
  `flow-agent` and `record_in.flow.brief` = `merge conflict in <files>`. A
  duplicate answer is `done marker-found duplicate`.
- `arms/pr_red_same_test_as_main.sh`: re-reads the PR and the verdict. It reads
  the PR comments (at most `flow_agent.pr_comment_max`) for the marker
  `<!-- flow-agent:<key12> -->`, key12 = sha256 of
  `pr_red:<repo>#<n>:<head sha>`. With no marker it posts ONE comment that
  names the job, the first error line, the red main sha, since when and the
  main run URL. No label.

### The unknown diagnosis (BH-9924.9)

`bin/lib/flow-agent/diagnose.sh` (`flow_diagnose`) runs in every mode, because
act.sh calls it before the mode check. Order: the per-pass cap
(`<pass-dir>/diagnose.msgs`, `FLOW_AGENT_MAX_MESSAGES_TICK`, the rest log
`outcome=deferred` and are not claimed), the claim on
`sha256(unknown:<p>:<KEY>:<evidence fingerprint>)` BEFORE any model call, at
most one `agent-call.sh flow-diagnose` call (model route role `flow.diagnose`,
prompt `catalog/prompts/flow-diagnose.md`), then ONE
`lane-alert.sh --severity warn --id flow-unknown-<dk12>` message. The row is
`escalated` with detail `reported model_calls=<n> answer=<a>`, because the
outcome CHECK has no `reported` value. A lane-alert failure records `failed`.
`LLM_LANE_ENABLED=0` on the flow-agent lane stops the model call before the
spend; the fallback text still goes out.

The log line changed from `diagnose <p> <KEY> not-built` to
`diagnose <p> <KEY> outcome=<reported|failed|deferred|already|could-not-claim> ...`.

### The FLOW panel (BH-9924.10)

`GET /api/flow-agent/panel?project=` and
`GET /api/flow-agent/actions?project=&ticket=`
(`worker/jobs/src/routes/flow-agent-panel.js`, fragment
`worker/jobs/test/route-table.d/bh-9924-flow-agent-panel.txt`). The console
Project page `/p/<project>` has a FLOW section after QUEUES
(`console-ui/src/screens/FlowPanel.js`, reads through
`console-ui/src/lib/flow-api.js`). The verification-map entry is
`docs/verification-map/entries/flow-agent.md`.

### The digest line (BH-9924.11)

`GET /api/metrics/daily-digest` has a `flow` key
(`worker/jobs/src/lib/daily-digest/flow-section.js`, its own
`guardSections(["flow"], ...)`). `dd_render` prints
`flow: <project> unblocked <n> (<code> <n>, ...)`, or
`flow: no tickets unblocked`, or `Flow agent: unreadable (<error>)`. Only
`done` rows count. `SECTION_KEYS` and `empty` do not change.

### Retention (BH-9924.12)

`worker/jobs/src/routes/retention.d/bh-9924-flow-agent.js`: `flow_actions`
rows older than `retention.flow_actions.days` (180) are archived, then
deleted; a `claimed` row stays. `flow_waiting` rows with `seen_at` older than
`retention.flow_waiting.days` (7) are deleted. `ARCHIVE_TABLES` has a
`flow_actions` row. `worker/jobs/schema.d/202611242153-bh-9956-flow-retention-pending.sql`
is deleted, as that file asked.

## Knobs

Settings rows in `worker/jobs/schema.d/202611281530-bh-9958-flow-agent-seeds.sql`:
`flow_agent.diagnose_timeout_s` (120), `flow_agent.pr_comment_max` (500),
`flow_agent.panel_limit` (200), `flow_agent.actions_limit` (50),
`retention.flow_actions.days` (180), `retention.flow_waiting.days` (7). The
same file seeds the model routes `flow.diagnose` and `stage.flow-diagnose`
from `stage.execute` rung 0. The lane knob
`catalog/lanes.d/flow-agent.knobs.d/LLM_LANE_ENABLED.json` (default 1) turns
the diagnosis model call off.

## Tests

`tests/flow-agent-pr.bh-9924-test.sh`, `tests/flow-agent-diagnose.bh-9924-test.sh`,
`tests/flow-agent-console.bh-9924-test.sh`,
`worker/jobs/test/flow-agent-panel.bh-9924.test.js`,
`worker/jobs/test/daily-digest-flow.bh-9924.test.js`,
`worker/jobs/test/flow-agent-retention.bh-9924.test.js`,
`console-ui/tests/flow-panel.bh-9924.test.js`.
