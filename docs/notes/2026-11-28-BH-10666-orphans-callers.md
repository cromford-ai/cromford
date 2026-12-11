# Caller orphans: `orphans --callers`, OPERATOR-TOOL, bin/oneoff/ expiry (BH-10666)

Doc: OPERATING, ALERT-REMEDIATION

## The gap

`bin/test-impact.sh orphans` lists scripts that no SUITE names. Nothing listed
the other kind of dead script: a script in `bin/` that only its own suite
names, so nothing in production runs it. On main at f99de844 the new rule
finds 29 such scripts. After this change it finds 28 (`hb-unreach.sh` is
deleted).

## What changed

- `bin/test-impact.sh orphans --callers` prints `<path>\t<reason>` for each
  `bin/` script (`.sh`, `.py`, `.mjs`) that no production file reaches. The
  rule is in one file, `bin/lib/orphans-callers.py`; its header is the spec.
  - Production files: everything under `bin/ catalog/ config/ fly/ prompts/
    rules/ .github/ worker/ mcp/ cron/`. `tests/` and `docs/` never count.
  - R1: a production file names the script's file name as a whole token.
    Comment lines count.
  - R2: a glob or variable path (`"$SELF/lib"/wake-class-*.sh`,
    `"$H/bin/lib/qrf/$g.sh"`) reaches the files it matches. In `bin/` and
    `bin/lib/` the glob needs a literal prefix of 3 or more characters.
  - R3: a subdirectory of `bin/` passed whole (`"$HARNESS/bin/alert-verify"`,
    `"$SELF"/mr-red.d/*.sh`) reaches every file in it.
  - R4: a handler `bin/remediations/<f1>-<f2>.sh` is reached when one
    production file emits both akey tokens `<f1>:` and `<f2>:` on a code line.
  - R5: `# OPERATOR-TOOL: <who runs it and when>` in the first 30 lines takes
    a script off the list. Blank text is the row `operator-tool-no-reason`.
  - R6: a script in `bin/oneoff/` is judged only by `# EXPIRES: <YYYY-MM-DD>`:
    none is `oneoff-no-expires`, a bad date is `bad-expires`, a past date is
    `expired:<date>`. An `EXPIRES` line outside `bin/oneoff/` has no effect.
  - `TI_TODAY` pins the date for tests.
- `orphans --callers --expired` prints the `expired:` rows only.
- `orphans --callers --check` compares this branch with its merge base. It
  fails (rc 1) when the diff adds a row (not an `expired:` row), or when a
  changed `bin/oneoff/` file has an `EXPIRES` more than
  `ORPHANS_ONEOFF_MAX_DAYS` (default 30) days after its commit date. The
  message gives the 3 fixes: a production caller, an `OPERATOR-TOOL` line, or
  a move to `bin/oneoff/` with an `EXPIRES` date. rc 2 = could not answer.
- `bin/fast-lints.sh --callers-check [--base REF]` runs that check against
  `git merge-base REF HEAD`. CI runs it as the PR lint step "no new
  caller-orphans (BH-10666)".
- The weekly lane `hotspot-split-ticket` (hub, Monday 04:53Z) has a new step
  1b, `bin/lib/oneoff-expire.sh`. It runs before the hotspot steps. With 0
  expired scripts it makes no GitHub call. With 1 or more it opens at most 1
  PR (branch `oneoff-expire/<date>`) that deletes each expired script and its
  suite, with one `TEST-CHANGE:` line per suite. It never merges. A failure is
  `pr=failed` and one warn alert, id `oneoff-expire`. Summary line:
  `oneoff-expire repo=… expired=… pr=… dry_run=…`.
- Knobs: `ORPHANS_ONEOFF_MAX_DAYS` (default 30) and `ONEOFF_EXPIRE_ENABLED`
  (default 1), in `catalog/lanes.d/hotspot-split-ticket.knobs.d/`.

## The two remediation scripts

`bin/beat.sh` `rem_try` does not list `bin/remediations/`. It composes
`<f1>-<f2>.sh`, then `<f1>.sh`, from the akey's first two fields. A handler is
therefore reached only when some production code emits its akey (rule R4).

- `health-hungmachine.sh`: reached. `bin/pipeline-health.sh` sends
  `health:$key` with key `hungmachine:$MID`.
- `hb-unreach.sh`: not reached. Its only producer,
  `bin/fleet-heartbeat.sh`, was deleted by BH-1031. `bin/fly-dispatch.sh`
  sends `unreach:$p`, another namespace. No file in `docs/`, `cron/` or the
  crontab renders names it. This change deletes it, its 3 cases in
  `tests/remediation-hook-test.sh` and its row in `docs/ALERT-REMEDIATION.md`.

## Not in this change

The decision for each of the other 28 scripts the report lists (delete,
`OPERATOR-TOOL`, or `bin/oneoff/`) and the "0 rows on the repo" test come in
the next slices of BH-10666.
