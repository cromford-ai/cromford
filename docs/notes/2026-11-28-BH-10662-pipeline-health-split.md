# 2026-11-28 BH-10662 (C0 of #10648): the pipeline-health lane is a declared split

What changed:

- `config/pipeline-health.d/` holds 48 `NNNN-<slug>.txt` fragments and a
  README. They were cut once with
  `bin/render-split.sh --cut bin/pipeline-health.sh --min-lines 60 --at '^ *# '`.
  The largest fragment has 113 lines.
- `catalog/splits.d/bh-10648-pipeline-health.tsv` registers
  `bin/pipeline-health.sh` as the render of `config/pipeline-health.d/`, mode 755.
- `docs/verification-map/index/tail.md` declares `bin/pipeline-health.sh` as a
  committed Generated files row, command `bin/render-split.sh --write`.

Why: `bin/pipeline-health.sh` has 3,432 lines in one file. Two PRs that each
add a fragment now add two files instead of editing one, and
`tests/split-overlap.bh-9704-test.sh` (P5) shows the overlap gates do not
defer them.

No byte of `bin/pipeline-health.sh` changed, and `bin/render-split.sh` is not
edited. To change the lane, edit a fragment and run
`bin/render-split.sh --write bin/pipeline-health.sh`. An open PR that edited the
lane by hand is red on `bin/render-split.sh --check` until its edit moves into a
fragment; `--write` refuses to write over that hand edit (rc 4).

Tests: `tests/pipeline-health-split.bh-10648-test.sh` (P1 golden to P5
not-deferred, M1 mutant). The next slice of #10648 is BH-10663 (mc-classify).
