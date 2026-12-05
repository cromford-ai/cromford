# BH-11260 (BH-9925 slice C3): the rule section in each project CLAUDE.md, and the schema-split tickets

Doc: OPERATING

## What changed

- New operator tool `bin/repo-rule-section.sh`. It keeps one rule section in
  the committed `CLAUDE.md` of each project repo. The section text is rendered
  from `rules/topics/19-schema-and-hot-files.md` only, between the markers
  `<!-- cromford:rule-section schema-and-hot-files begin|end -->`.
- New section conf `catalog/repo-rule-sections.d/schema-and-hot-files.conf`:
  the topic, the heading, the hand-added marker line, the PR branch
  `rules/bh-9925-schema-hot-files`, the title and the 9 targets. A later
  section is a new file in that folder.
- New operator tool `bin/schema-split-tickets.sh`. It files one
  `Split or generate <path>` ticket per row of
  `catalog/schema-split-tickets.d/` through `bin/lib/tracker.sh`. The rows are
  project-4 (376 models), project-2 (320), project-1 (254) and project-5
  (173 models in 23 files; `misc.prisma` holds 86). The body is
  `catalog/schema-split-tickets.d/ticket-body.md`, not a file in `prompts/`:
  it goes to a client board, so it is not a lane prompt and holds no lane
  block (BH-9028). A rendered body that holds `<!--` is `FAILED` and nothing
  is filed. `--all` reads only `*.json`. No label: a person starts the split
  in a quiet window. No row for project-3 (TK-849 exists) or project-6-os (no hot
  schema file).
- No cron line, no lane, no table, no knob. Nothing runs until an operator
  runs it.

## Operator run, in order (on the hub, after this PR merges)

1. `bin/repo-rule-section.sh check --all`
   One line per target: `<project> <STATE> schema-and-hot-files[ <why>]`.
   - `PRESENT`: the section is there and equals the render.
   - `STALE`: the section is there, but the topic changed since.
   - `HAND_ADDED`: the rule is there without markers (cromford today).
     The tool leaves it alone.
   - `MISSING`: no section and no hand copy. `open` adds it.
   - `NO_FILE`: the repo has no `CLAUDE.md`. The tool does not create one.
   - `UNREADABLE <why>`: the read failed, or the markers are malformed. Look
     at `<why>`; the tool writes nothing for it.
2. `bin/repo-rule-section.sh open --all` prints the diff for each MISSING or
   STALE target and writes nothing.
3. `bin/repo-rule-section.sh open --all --push` opens one PR per MISSING or
   STALE repo, on branch `rules/bh-9925-schema-hot-files`. Lines:
   `PR <url>`, `NOCHANGE <STATE>`, `REFUSED <why>` (an open PR or the branch
   already exists, or the clone's origin is not the repo), `FAILED <why>` (one
   ALERTS line each). rc 0, 3 refused, 1 failed. It never merges.
4. `bin/schema-split-tickets.sh --dry-run --all`, then
   `bin/schema-split-tickets.sh --all`. Lines: `FILED <url>`, `SKIP <url>`
   (a ticket with that title exists, open or closed), `ALREADY_SPLIT` (the
   path is gone from the default branch), `DRYRUN <title>`,
   `UNREADABLE <why>`, `FAILED <why>`. A second run files nothing.
5. After the PRs merge, `bin/repo-rule-section.sh check --all` exits 0.

## Tests

- `tests/repo-rule-section.bh-11260-test.sh`: every classifier state, the
  render against every topic line, the dry run, the push to a scratch bare
  origin, the origin check, the refusals and the MISSING -> PRESENT -> STALE
  -> PRESENT round trip.
- `tests/schema-split-tickets.bh-11260-test.sh`: FILED, SKIP on an open and a
  closed match, the longer-title near miss, `--all` scope, an unreadable
  search, ALREADY_SPLIT, the dry run, a missing tracker context, no lane
  text in any filed body, the `<!--` refusal (s9) and `ticket-body.md` is not
  a row (s10). The
  tracker seam is a local fake; no call leaves the box.
