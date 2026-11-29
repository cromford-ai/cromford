# 2026-11-28 BH-10756: a fix round runs the pre-push fast lints; a required could-not-run refuses the push

What changed:

- A blocked-resolver fix round runs `bin/fast-lints.sh --run --set catalog/prepush-fast-lints.d` right after the BH-10018 rules pack, on the head it pushes (`bin/blocked-resolver.d/bh-10756-fixround-fastlints.sh`, one call line in `bin/blocked-resolver.sh`).
- `FAST_LINTS_EXIT: 1` refuses the push. Its findings reach the next round's brief through `frpk_round_brief`.
- A could-not-run of a component that `FRFL_REQUIRED` names refuses the push. The default is `rules-pack,fast-lints`. The verify output then holds `REQUIRED_COULD_NOT_RUN: <id> (<exit line>)`. Before this change, a rules-pack could-not-run refused nothing.
- `skipped` never refuses. Product repos have no `bin/rules-pack.sh` and no `bin/fast-lints.sh`, so their rounds do not change.
- `brvb_tail_skip` (BH-9906) and `brlad_vb_rescore` (BH-9437) read `FAST_LINTS_EXIT: 1` and `REQUIRED_COULD_NOT_RUN:` as this branch's red.

Why: fix rounds pushed heads that CI then failed on a fast always-suite (#9477, #9569, #9920; the second red runs of #9526 and #9917). The round's ci-local skips CI's "fast always-lints" step.

Knobs: `FRFL_BUDGET_S` (300 s, 0 = off), `FRFL_REQUIRED` (empty = the BH-10018 behavior).

No CI durations fetch: with `--set`, fast-lints reads no durations file (BH-10014).

Test: `tests/fixround-fastlints.bh-10756-test.sh`.
