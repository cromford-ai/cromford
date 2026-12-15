On 2026-11-23 we reviewed the database schema of each project. We now have a check that reads the schema and stops new schema problems from getting in. This ticket adds that check to this project's CI.

{{NOTE}}

The change is done when all of these are true:

- [ ] Copy `bin/schema-check` from example-org/cromford at `{{SHA}}` to `scripts/schema-check`. Write that sha in the first comment line of the copy.
- [ ] Add `.schema-check/config.json`: `source`, the schema path, the migrations folders, and the registry rows (`shared_tables`, `config_tables`, `settings_table`, `retention_registry`).
- [ ] Run `python3 scripts/schema-check --root . --write-baseline` and commit `.schema-check/baseline.tsv`.
- [ ] Run `python3 scripts/schema-check --root .` and make sure it prints `SCHEMA_CHECK: clean`.
- [ ] Add the required CI step `python3 scripts/schema-check --root . --base origin/<default branch>`. The CI job must fetch the base branch (`fetch-depth: 0`).
- [ ] Put the baseline row counts for each rule in the PR body.
{{ACCEPTANCE}}

Out of scope:

- Do not fix the existing violations in this PR. They go in the baseline, and each has its own ticket.
- Do not change the rule text in prompts or CLAUDE.md files.

Project: {{PROJECT}}. Rule: "Schema and hot files" (BH-9925). Tool: BH-9928.
