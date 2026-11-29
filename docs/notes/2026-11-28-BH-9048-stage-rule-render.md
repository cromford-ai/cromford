# BH-9048 slice C0: per-stage rule renders

Date: 2026-11-28.
Doc: STAGE-RULES

## What changed

- Each `rules/topics/*.md` starts with a `stages: <list>` line and an empty
  line. `bin/render-rules.sh` strips the two lines, so `rules/CLAUDE.md` is
  byte-identical.
- `bin/render-rules.sh --stage <name>` prints one stage render. `--write` also
  writes `rules/stages/<stage>.md` for the 7 declared stages. `--check` also
  compares every stage file that is present, and reports `ORPHAN` and
  `TRACKED` stage files.
- `rules/stages/.gitignore` keeps the stage renders out of git.
- `tests/rules-stages-lint.bh-9048-test.sh` is red on a topic with no valid
  `stages:` line.
- `bin/compact-recheck.sh` strips the front matter from the iron guardrails
  topic before it injects the rules block.

## Why

A stage session reads only the rules that apply to it (the ticket's idea 3).
No lane reads a stage render yet. Slice C1 adds the switch, with knob
`rules.stage_render.<project>.enabled` (default 0). Slice C2 runs the A/B
replay.
