# BH-9928: bin/schema-check, one deterministic schema check for every project

Doc: RUN-BUILD-GRAPH, SCHEMA-CHECK

## Cause

The 7 database reviews of 2026-11-23 found the same schema defects in every
project: prefix-duplicate indexes, per-feature audit tables, settings as
columns, `_ext` clone tables, growing tables with no retention rule. No
mechanical check found them. A project PR that added one passed every harness
gate, and only a model review could catch it.

## Change

- `bin/schema-check` (Python 3, stdlib only, no model, no network) reads a
  project's Prisma schema (file or folder) or its complete SQL migrations, plus
  its source tree. It runs 12 rules with stable ids (`--list-rules`). It prints
  one line per finding: rule, model, file:line, fix. Exit 0 is clean, 1 is
  findings, 2 is could not run.
- Each project opts in with `.schema-check/config.json`. Today's violations go
  in `.schema-check/baseline.tsv` (`--write-baseline`). With `--base REF` the
  baseline can only shrink. `.schema-check/allow.tsv` rows need a reason and an
  owner.
- `catalog/rules-pack.tsv` row `schema-check` runs the fixture suite in this
  repo's CI and build.
- `rb_execute_gates` (`bin/lib/rb/execute.sh`) calls `scg_gate_note`
  (`bin/lib/schema-check-gate.sh`) after MINED CHECKS. A checkout with no
  `.schema-check/config.json` is "not applicable". The gate never stops the
  build. A red result goes to the review in `GATES_NOTE` as `[BLOCK red-build]`.
  Knobs: `lib.schema-check-gate.schema_check_timeout_s` (default 120) and
  `lib.schema-check-gate.schema_check_note_max_lines` (default 40).
- `prompts/lead-review-checklist.md` item 15: a `SCHEMA CHECK: RED` block is
  `[BLOCK red-build]`, quoted, not re-judged.

## Still owed

The per-project rollout (one PR per project repo, project-3 first) is in child
tickets. `docs/SCHEMA-CHECK.md` has the steps.
