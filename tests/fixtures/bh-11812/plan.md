# BH-11340 — reduced replay fixture for BH-11812

Reduced by hand from the BH-11340 r5 plan (branch ticket/bh-11340-r5 at
1fc2ba4541). Only the sections the evidence scorer reads are kept, and the
claim texts are shortened. Claim 4 and the `## Tests that must change` line
are the ones that scored REFUTED `staged: assertions 179->178`.

## Files to touch

- `console-ui/src/lib/log-period.js` (modify)
- `console-ui/tests/log-period.bh-9120-4.test.js` (modify)

## Tests that must change

- `console-ui/tests/log-period.bh-9120-4.test.js`: the `next_cursor` check on the
  old range moves into the new paging case, so the file has one assert line fewer.

## Acceptance tests

- The range path keeps its order (prose claim, no test path named).
- The knob source is reported (prose claim).
- The CSV export has the same columns (prose claim).
- `console-ui/tests/log-period.bh-9120-4.test.js` H2 still pins the old range path with no range clause.

## Size

FILES: 2
