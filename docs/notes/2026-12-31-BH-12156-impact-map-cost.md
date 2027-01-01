# The impact map build skips work that cannot change the result (BH-12156)

Doc: TESTING

## What was wrong

Mr Red found `tests/test-impact-test.sh` red on plain main `441dcf62d4c0`: rc 124, the 1200 s limit. No assertion failed. The suite builds the map of the real tree several times, and the corpus grew to 4,184 suites. Four steps of `bin/test-impact.sh` did work that had no effect on the map:

- The always-run scan and the whole-directory scan masked the quoted text of every line, one character at a time.
- One `grep` process per suite looked for `os.walk`.
- A directory row was expanded again for each suite that has it.

## What changed

- Each scan skips a line that does not hold a literal its patterns need. A new signal in `TI_ALWAYS_AWK` or `TI_TREEDIR_AWK` must add its literal to the filter above it.
- One `grep -l` finds the `os.walk` suites.
- `ti_build_map` lists the targets of a directory once.
- Case A2 of `tests/test-impact-test.sh` audits the map that case A built, and one audit covers both removed rows. All 80 results stay.

No time limit, knob or selection rule changed. `tests/test-impact-scan-cost.bh-12156-test.sh` counts the work, not the time.

## Numbers

CPU time (user + sys) on the build box, the same tree, 2026-12-31:

| command | before | after |
|---|---|---|
| `bin/test-impact.sh map` | 54.8 s | 20.2 s |
| `bin/test-impact.sh always-why` | 13.0 s | 1.2 s |
| `tests/test-impact-test.sh` | 321.1 s | 108.9 s |

The two maps have the same bytes (352,989 rows).

## Not known

The time on the Mr Red box is not known until its next proof. If the suite still passes the limit there, the next costs are the main path scan and `tdr_rows`.

`bin/test-impact.sh inputs` still costs several minutes of CPU. Most of it is the escalation check of each `tests/lib/` and `catalog/` path in `ti_inputs_infra`, which this change does not touch.
