# bin/schema-check: one deterministic schema check for every project (BH-9928)

`bin/schema-check` is one Python 3 file (stdlib only). It uses no model and no
network: it reads files and local git only. Each project runs it in CI as a
required check, and every project build runs it before the review and the
first push.

Input is a project checkout:

- a Prisma schema, one `.prisma` file or a folder of them (`source: prisma`),
  plus optional SQL migrations whose `CREATE INDEX` statements add raw indexes;
- or SQL migrations that are the complete schema (`source: sql`), SQLite/libSQL
  or Postgres dialect (project-6);
- the source tree, for the reader and writer index.

The script judges the whole tree. Today's violations are in the project's
baseline, so a finding that is not in the baseline is new by construction.

## Usage

```
bin/schema-check [--root DIR] [--config PATH] [--base REF] [--write-baseline] [--only RULE[,RULE]] [--list-rules]
```

| flag | meaning |
|---|---|
| `--root DIR` | the project checkout (default `.`) |
| `--config PATH` | default `<root>/.schema-check/config.json`; `baseline.tsv` and `allow.tsv` live next to it |
| `--base REF` | the ratchet: a baseline row that is not in the baseline at REF is the finding `baseline-grew` |
| `--write-baseline` | write today's findings, minus the allow list, to `baseline.tsv` (temp file and rename). It does not take `--only` |
| `--only RULE[,RULE]` | run only these rules |
| `--list-rules` | print the 12 rule ids |

Exit codes: `0` clean, `1` findings, `2` could not run (no or bad config, an
unknown config key, a missing path, 0 models parsed, a `--base` that is not a
commit). Exit 2 is never a pass.

## Output

One line per finding, sorted by file, line and rule:

```
schema-check: <rule-id>: <model>: <file>:<line>: <what> — fix: <fix>
```

Then one summary line:

```
SCHEMA_CHECK: clean (<m> models, <i> indexes, <f> code files, <s>s)
SCHEMA_CHECK: red <n> finding(s) — <rule>(xN) ... (<m> models, <i> indexes, <f> code files, <s>s)
SCHEMA_CHECK: could-not-run (<reason>)
```

A `schema-check: note: ...` line (a rule that is off, a baseline row that is
fixed) does not change the exit code.

## The rules

Each rule is one function in `RULES`, with a stable id and a stable key (no
line numbers). The key is what `baseline.tsv` and `allow.tsv` hold.

### `no-reader-or-writer`
Key `Model`. The code index finds no reader or no writer for the model. Reads:
Prisma `find*`, `count`, `aggregate`, `groupBy`; Supabase `.from('t').select`;
`selectFrom`; raw `FROM`/`JOIN`; a relation field inside `include:`/`select:`.
Writes: Prisma `create*`, `update*`, `upsert`; Supabase `insert`/`upsert`/`update`;
`insertInto`/`updateTable`; raw `INSERT INTO`/`UPDATE ... SET`; a nested
`create`/`createMany`/`connectOrCreate`/`upsert`. A view needs a reader only.
Fix: write and read the model in code in the same PR, or drop the model.

### `prefix-duplicate-index`
Key `Model(c1,c2)`. A non-unique, non-partial index whose columns are a left
prefix of another index, unique or primary key on the same table, or equal to
an earlier index (the later one is reported). A unique prefix is not reported.
Fix: drop this index; the longer index or unique already serves its queries.

### `flag-only-index`
Key `Model(col)`. A non-unique, non-partial 1-column index on a boolean column
or on a column whose name matches `flag_column_regex`.
Fix: index the flag together with the column the query filters or sorts by, or
use a partial index.

### `no-retention-entry`
Key `Model`. A word of the model name (CamelCase and snake_case split, plural
folded) is in `growing_words`, and neither the model name nor its table name
is a whole word in any `retention_registry` file. No registry configured: the
rule is off, with a note.
Fix: add the table to the retention registry with its window and its job.

### `per-feature-shared-kind`
Key `Model`. The model name matches a `kind_words` kind (audit, change_log,
run_log, once_ledger), the kind's `shared_tables` model exists, and this model
is not it.
Fix: write these rows to the shared table of that kind, with a feature or kind
column.

### `audit-cascade`
Key `Model.field`. A model of the audit, change_log or run_log kind, or with
the word `log` in its name, has a relation or FK with `onDelete: Cascade` /
`ON DELETE CASCADE`.
Fix: use `onDelete: SetNull` or `Restrict`; audit and log rows outlive their
subject.

### `wide-table-field`
Key `Model.field`. The model has more than `limits.wide_table_fields` (40)
scalar fields, and the field (not the id) has no `area:` note in its `///` or
trailing `//` comment (`-- area:` on the column line in SQL).
Fix: put the field in an area side table, or add an `area:` note.

### `setting-as-column`
Key `Model.field` or `Model`. (a) Any column (not the id or an FK) of a
`config_tables` model. (b) A model named with setting, config or preference
words, or a key/value model with `limits.settings_kv_max_fields` (5) or fewer
scalar fields, while
`settings_table` exists and is not this model.
Fix: store the setting as a row in the shared settings table.

### `step-as-columns`
Key `Model.prefix*`. On a model that is not an audit/log kind,
`limits.step_group_min` (3) or more fields share a prefix that ends in a step
or day marker (`day30`, `step2`, `week4`, `touch3`; an ordinal word plus the
next word, as in `secondTouch`) and have one more word after it.
Fix: store one row per step in a child table.

### `one-to-one-side-table`
Key `Model`. The model has exactly 1 relation, it is the owning side, its FK
is unique, there is no back-relation on the model, and it has fewer than
`limits.side_table_own_fields` (5) own fields (not the id, the FK,
`createdAt`, `updatedAt`).
Fix: put these fields on the parent model.

### `clone-suffix`
Key `Model`. The model name is an existing model name (case-insensitive) plus
`_ext`, `_ext<n>`, `Ext`, `Ext<n>`, `_v<n>`, `V<n>`, `_new`, `New`, `_<n>` or
`<n>`.
Fix: add the columns to the base model, or name the new model for what it
holds.

### `misc-file`
Key `file:Model`. A model in a schema file whose stem is in
`misc_file_names`, or (folder schema only) model 26 or later
(`limits.area_file_models`) in one area file. A single-file schema is not an
area file: that part is off, with a note. `sql` mode: the rule is off, with a
note.
Fix: move the model to an area schema file of 25 models or fewer.

## `.schema-check/config.json`

The project's registry. It is committed with the schema, so the check needs no
network. An unknown key, at any level, is exit 2, so a typo never turns a rule
off. Paths are relative to `--root`.

| key | default | meaning |
|---|---|---|
| `source` | required | `prisma` or `sql` |
| `prisma` | required for `prisma` | a `.prisma` file or a folder (a `migrations/` subfolder is skipped) |
| `migrations` | `[]` (required for `sql`) | dirs of `*.sql`, read in byte order of the path |
| `code` | `["."]` | dirs the code index reads |
| `code_exclude` | `node_modules .git .next dist build coverage` | dir names skipped |
| `code_ext` | `.ts .tsx .js .jsx .mjs .cjs .sql .py` | file endings read |
| `retention_registry` | `[]` (rule off) | files that name every table with a retention rule |
| `growing_words` | `log run event snapshot mirror` | name words of a growing table |
| `kind_words` | audit: `audit`; change_log: `change log`, `changelog`, `history`; run_log: `run log`, `run`; once_ledger: `once`, `dedup`, `idempotency` | word patterns per kind |
| `shared_tables` | `{}` | kind -> the project's shared model of that kind |
| `config_tables` | `[]` | models that hold settings as columns today |
| `settings_table` | none | the shared settings model |
| `flag_column_regex` | `^(is\|has)[A-Z_]\|(^\|_)(status\|state\|flag\|enabled\|active\|archived\|deleted)$\|(Status\|State\|Flag)$` | flag column names |
| `misc_file_names` | `misc other` | catch-all schema file stems |
| `limits` | `wide_table_fields` 40, `area_file_models` 25, `side_table_own_fields` 5, `step_group_min` 3, `settings_kv_max_fields` 5 | the rule limits |

## `baseline.tsv` and `allow.tsv`

`baseline.tsv`: `rule<TAB>key` rows, sorted in byte order, `#` comments.
`--write-baseline` writes it. It only shrinks: with `--base REF`, a row that is
not in the baseline at REF is the finding `baseline-grew` (exit 1). A row that
no longer matches prints `schema-check: note: fixed, remove from baseline`. A
row with an unknown rule is `baseline-invalid` (exit 1). If REF has no
`.schema-check/config.json`, the ratchet is off with a note (first adoption).

`allow.tsv`: `rule<TAB>key<TAB>owner<TAB>reason` rows, for real exceptions. A
person writes it. A row with fewer than 4 non-empty fields or an unknown rule
is `allow-invalid` (exit 1).

## In a project build

`rb_execute_gates` (`bin/lib/rb/execute.sh`) calls `scg_gate_note`
(`bin/lib/schema-check-gate.sh`) after the mined checks. If the checkout has
`.schema-check/config.json`, it runs `$HARNESS/bin/schema-check --root .
--base $BASE` under `timeout`, writes `$BUILD/schema-check.txt`, and appends
one paragraph to the review's gate evidence:

- `SCHEMA CHECK: not applicable to <repo>` when there is no config;
- `SCHEMA CHECK: clean — <summary>` on exit 0;
- `SCHEMA CHECK: RED. ...` and the finding lines on exit 1: the review quotes
  each line as `[BLOCK red-build]` and does not re-judge it
  (`prompts/lead-review-checklist.md` item 15);
- `SCHEMA CHECK: could not run (rc=<n>)` on any other exit, never clean.

It never stops the build: the review BLOCK and the fix round are the path. The
knobs are settings rows: `lib.schema-check-gate.schema_check_timeout_s`
(default 120) and `lib.schema-check-gate.schema_check_note_max_lines`
(default 40), declared in `catalog/lanes.d/_lib.schema-check-gate.json`.

In cromford itself, the rules pack row `schema-check` runs the fixture
suite `tests/schema-check.bh-9928-test.sh`.

## Rollout: one PR per project repo (project-3 first)

Each project PR does these steps:

1. Copy `bin/schema-check` from cromford main to `scripts/schema-check`.
   Write the cromford sha in the first comment line of the copy.
2. Add `.schema-check/config.json`: `source`, the schema path, the migrations
   dirs, and the registry rows (`shared_tables`, `config_tables`,
   `settings_table`, `retention_registry`).
3. Run `python3 scripts/schema-check --root . --write-baseline` and commit
   `.schema-check/baseline.tsv`.
4. Run `python3 scripts/schema-check --root .` and make sure it prints
   `SCHEMA_CHECK: clean`.
5. Add the required CI step:
   `python3 scripts/schema-check --root . --base origin/<default branch>`.
   The CI job must fetch the base branch (`fetch-depth: 0`).
6. Put the baseline row counts per rule in the PR body. For project-3, the
   `prefix-duplicate-index` count must be 61 (the 2026-11-23 review). For
   project-6, `clone-suffix` must list the `report_choice_ext*` tables.

An operator files the project tickets for these steps with
`bin/schema-check-rollout-tickets.sh [--dry-run] <project>|--all`. It files
one ticket titled `Add the schema check to CI` for each row of
`catalog/schema-check-rollout.d/<project>.json`. The body is
`catalog/schema-check-rollout.d/ticket-body.md`, with the cromford sha of
`bin/schema-check` and the row's acceptance lines. project-3 is the only row
with no `after`. Each other row has `"after": "project-3"` and prints
`WAITING project-3` until project-3 has `.schema-check/config.json` on its default
branch. Run the tool again after the project-3 PR merges. A project that has the
config already prints `ALREADY_DONE`, and a ticket with the same title prints
`SKIP`. The tool adds no label: a person starts each build.

Recorded project-6 run (example-org/project-6 at c51906820477, 2026-12-14, config
`{"source":"sql","migrations":["prisma/sql"],"code":["src"]}`): `clone-suffix`
reported `report_choice_ext` (`prisma/sql/0023_report_choice_ext.sql:13`) and
`report_choice_ext2` (`prisma/sql/0423_report_choice_ext2.sql:31`), and no other
`report_choice_*` table. Summary line: `SCHEMA_CHECK: red 2 finding(s) —
clone-suffix(x2)`.
