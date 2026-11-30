stages: preplan plan execute fix review lead-review

SCHEMA AND HOT FILES (iron law, BH-9925, 2026-11-23). Full rules: the "Schema and hot files" section of ~/.claude/CLAUDE.md.
PLAN: a plan that adds a table or a model carries a `## Tables looked at` list; bin/plan-gate.sh refuses one without it.
REVIEW: `[BLOCK schema-shape]` for a new table with no such list or no reader.
