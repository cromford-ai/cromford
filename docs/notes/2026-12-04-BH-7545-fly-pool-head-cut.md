# BH-7545: the fly-pool head fragment is cut into 19 fine fragments

Doc: FLY-POOL

BH-7545 is slice 4 of 5 of BH-7454. It cuts `config/fly-pool.d/0100-head.sh`
(2855 lines on main 84d3b13d2) into 19 fragments, `0100-header.sh` to
`1900-spawn-decision.sh`, and removes `0100-head.sh`. It is a pure byte move:
`bin/fly-pool.sh` does not change, and `bin/fly-pool-build.sh --check` is rc 0.

## Why r3

PR #8909 (r1) died on a modify/delete conflict: main kept editing
`0100-head.sh`. The r2 build stopped at GATE_RED and opened no PR. the operator's comment
of 2026-12-04 asked for a re-cut of today's file on a new branch, as a pure byte
move that can merge before main edits the file again.

## The anchors

Each fragment starts at a fixed anchor, the first match after the previous one:

- a `# >>>` marker line (0400 to 0900, 1600, 1700);
- a heading paragraph prefix (0300, 1100, 1200, 1500, 1800);
- the `#` block above a function (1000, 1300, 1400), or the function line when
  a blank line is above it (0200, 1900);
- line 1 (0100).

The heading anchors keep a heading paragraph and its top-level variables with
the code below them. No anchor was gone and no fragment failed `bash -n`, so no
row was merged into another.

## Mixed spans

A byte move keeps code where it is, so some fragments hold code their name does
not say. `config/fly-pool.d/README.md` lists each one in its "holds" column.
Examples: `0600-gh-default-auth.sh` holds the BH-11117 issue-record block and
the `pool-sync-streak.sh` source line; `1800-sibling-stack.sh` starts with the
one-line doc of `pool_spawn_decision`.

## Tests

- `tests/fly-pool-cut-head.bh-7545-test.sh` pins the 19 names, line 1 of each,
  the fragment of each function anchor, and the line sum.
- `tests/fly-pool-split.bh-7542-test.sh` (C2, C3, C9),
  `tests/fly-pool-cut-tail.bh-8740-test.sh` (K4),
  `tests/fly-pool-sync-streak.bh-8780-test.sh` (S1) and
  `tests/fly-pool-merge.bh-8741-test.sh` (`NHEAD`) read the head fragments
  instead of `0100-head.sh`.
- The C3 row of `catalog/selection-gate-host-notes.d/bh-8725.tsv` matches the
  old and the new C3 fail text.

## A branch cut before this change

A branch that edits `0100-head.sh` conflicts modify/delete with this change.
Move its edit into the fine fragment that holds the lines, or edit
`bin/fly-pool.sh` and run `bin/fly-pool-build.sh --absorb`.
