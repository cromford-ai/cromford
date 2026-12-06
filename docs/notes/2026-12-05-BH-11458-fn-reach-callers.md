# A changed function selects its callers, not every suite that can load the file (BH-11458)

Doc: TESTING, MERGIFY

## What changed

`bin/lib/test-impact-fn-reach.sh` (BH-7288) narrows a changed shell file to
the suites that reach a caller of the changed functions. BH-11458 makes this
the normal path. A new env knob, `TI_FN_NARROW`, controls it. Unset, empty or
`1` is on. `0` is the kill switch: the output is byte-identical to the
BH-7288 rule. Any other value is off and logs one
`fn-narrow: off (TI_FN_NARROW=<v>)` line.

With the knob on:

1. Rule E also covers `bin/*.sh` (not `bin/test-impact.sh`, the selector's own
   code). The caller pass parses a narrowed `bin/*.sh` by function blocks, as
   it parses a lib.
2. A suite that only names a directory above the changed file (a `grep -r` or
   `find` over `bin/lib/`) is not kept. That directory keep was the source of
   most of the excess.
3. New fallbacks keep the file-wide rows for that path:
   `function added <n>`, `function removed <n>` (a rename is both), and, for a
   `bin/*.sh` file, `dynamic call at line <n>` (`eval`, or a command word that
   holds a `$`, such as `"cmd_$1"` dispatch).
4. Each kept suite gets one `--why` row per changed function:
   `<suite>\tfn\t<path>#<function>`.
5. The impact line gets the suffix `; fn-reach left out <n>` when at least one
   path was narrowed. `n` counts the suites in the why file before fn-reach ran
   that are not in it after. The suffix is inside the parentheses, so every
   `^impact: N of M suites \((.*)\)$` parser still matches.

`TI_FN_REACH=0` still turns all of fn-reach off.

## Measured

Probe: one line added inside `ao_pair_judge` (`bin/lib/additive-overlap.sh`),
committed on top of the tree, then
`bin/test-impact.sh select HEAD~1..HEAD --why --map <map>` on the real map of
the same tree. Non-always = distinct suites with a row of a kind other than
`always`.

| Tree | Map rows | Sourcer suites kept | Non-always suites | All suites |
|---|---|---|---|---|
| origin/main c8ceb548d | 317,868 | 144 of 801 | 152 | 211 |
| PR head, `TI_FN_NARROW=0` | 318,210 | 145 of 802 | 153 | 212 |
| PR head, knob on (default) | 318,210 | 20 of 802 | 30 | 96 |

The impact line with the knob on:
`impact: 96 of 3895 suites (selected: 1 changed path(s); fn-reach left out 765)`.
765 is the count against the why file before fn-reach ran (all 802 sourcer
suites and the other file-wide rows), not against the knob-off answer (212).

With `TI_FN_NARROW=0` on main's map, the PR head prints the same stdout as main.
stderr differs only in the corpus size (3895 against 3894: the PR adds one
suite).

## Not in scope

`bin/lib/queue-partition.sh#qp_impact` runs `--changed` with no base. fn-reach
cannot diff with no base, so that form stays file-wide (`fallback (no base)`).
The lane rule owns that path.

## Backstops

The nightly full corpus, `bin/impact-learn.sh` (a red merge-queue batch teaches
a `learned` row, and fn-reach keeps learned rows) and the left-out count on
every narrowed select.
