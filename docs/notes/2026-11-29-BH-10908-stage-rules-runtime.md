# BH-10908: the stage rules runtime switch (slice C1 of BH-9048)

Ticket: example-org/cromford#10908. Parent: #9048.
Doc: STAGE-RULES

## What changed

- `bin/lib/stage-rules.sh` (new): `sr_resolve <stage> <project>` picks the
  full `~/.claude/CLAUDE.md` or the stage render of `bin/render-rules.sh
  --stage`, cached in `state/stage-rules/` by a hash of the topic tree.
  `sr_exclude_settings` writes the `claudeMdExcludes` settings file.
- `bin/agent-call.sh`: one resolve per call. With the knob on, `$OUT.rules`
  records the outcome. The claude arm puts the stage text first on the one
  `--append-system-prompt` and adds the exclude file to the settings merge.
  `rules_append` uses `sync-agent-rules.sh render --file` for the other runners.
- `bin/sync-agent-rules.sh render --file <path>`: the same header and footer
  around `<path>`.
- Seed `rules.stage_render.stages` = `plan review`
  (`worker/jobs/schema.d/202611291037-bh-10908-stage-render-knobs.sql`).
- State path class `stage-rules` = `cache`.

## Why

A stage session reads only the topics for its stage. C2 (#10909) measures if
the verdicts stay the same.

## Default

No `rules.stage_render.<project>.enabled` row is seeded. With no row every call
runs as before: the same argv and the same `sync-agent-rules.sh render` call.
