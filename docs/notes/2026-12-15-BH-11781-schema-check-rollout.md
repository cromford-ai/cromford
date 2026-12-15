# BH-11781: the schema-check rollout tickets, project-3 first

Doc: SCHEMA-CHECK

## Cause

BH-9928 shipped `bin/schema-check` and the rollout steps. The rollout is one PR
in each project repo. A cromford build pushes only to
example-org/cromford, so each project PR starts from a ticket on that
project's board.

## Change

- `bin/schema-check-rollout-tickets.sh [--dry-run] <project>|--all` (operator
  tool, no cron line) files one `Add the schema check to CI` ticket per row of
  `catalog/schema-check-rollout.d/`. It copies the design of
  `bin/schema-split-tickets.sh` (BH-11260).
- 7 rows: project-3 (order 1, no `after`), and project-2, project-4,
  project-1, project-6-os, project-5 and project-8 (order 2,
  `"after": "project-3"`). A row with `after` prints `WAITING project-3` until
  project-3 has `.schema-check/config.json` on its default branch.
- The project-3 ticket carries the acceptance line "`prefix-duplicate-index`
  reports 61". The project-6-os ticket carries the line "`clone-suffix` reports
  `report_choice_ext` and `report_choice_ext2`".
- A 403 or other failed read is `UNREADABLE` with one ALERTS line, never
  `WAITING` and never a go. `FILED` prints only with the URL the create
  returned.
- Suite: `tests/schema-check-rollout-tickets.bh-11781-test.sh`.

## Command

```
bin/schema-check-rollout-tickets.sh --dry-run --all
bin/schema-check-rollout-tickets.sh --all
```

Run it again after the project-3 rollout PR merges.
