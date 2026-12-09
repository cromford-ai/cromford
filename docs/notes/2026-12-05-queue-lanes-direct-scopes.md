# 2026-12-05 queue lanes: direct scopes

Follows [BH-10987](2026-11-30-BH-10987-queue-lanes-flip.md) (the `queue_partition.lanes` switch) and [BH-4979](2026-10-07-BH-4979-queue-impact-lanes.md).

## Problem

With `queue_partition.lanes=on`, a scope was every suite `bin/test-impact.sh select --why` returned (minus `always`). One small `bin/lib/*.sh` file selected about 970 suites through the source closure, so every scoped PR shared scopes with every other one and the lanes never ran side by side (2026-12-05: 894, 885 and 1,110 scopes on three unrelated PRs).

## Direct mode (default)

`QP_SCOPE_MODE=direct`. A scoped PR gets:

- one AREA key per changed file: the path itself; the render path for a rendered file or any file in its fragment folder (`catalog/splits.d/*.tsv`, the `rendered` rows of `catalog/list-files.tsv`); otherwise the innermost `*.d` folder that holds the file; `_docs` for `docs/`, `*.md` and `.harness/specs/`.
- the suites that reach a changed file directly: `--why` kinds `self`, `named`, `reads`, and `regression` rows that name a path.

`source` and `closure` rows are left out. A `source` row does not say whether the suite names the file or copies its whole directory, so direct and transitive cannot be told apart.

The batch still runs the full impact selection. Only the grouping of PRs into lanes is coarser. The nightly full corpus is the backstop for a cross-lane interaction.

All serial rules are unchanged (labels, train, risk tier, `serial_re`, `full:` rows, files-unavailable, too-many-files, lane red). The log line keeps its format; the reason reads `direct: <n> area(s), <m> suite(s)`.

## Knob and rollback

Knob `QP_SCOPE_MODE` (`catalog/lanes.d/merge-conductor.knobs.d/QP_SCOPE_MODE.json`, settings row `lane.merge-conductor.qp_scope_mode`): `direct` or `impact`, fallback `direct`. A value that is neither reads as `impact`.

Rollback: set the row to `impact`. The scopes are then the old ones.

A scope name over 100 characters is now 91 characters, `_` and 8 hex of the sha256 of the raw name, in both modes, so two long paths never collapse into one scope.

Suite: `tests/queue-lanes-direct.bh-11464-test.sh`.

## Callers of qp_impact (added 2026-12-08, lead review)

- `bin/lib/mrb-act.sh` `_mrb_mapgap` reads the lines after `lane=scoped` as the suites the batch ran. It pins `QP_SCOPE_MODE=impact` on its call, so the map-gap verdict does not change.
- `bin/lib/mc-batch-reset.sh` `_bres_side` classifies a batch reset over the lane scopes. From the merge day, BATCH_RESET verdicts shift toward `disjoint` because lanes are narrower. Do not read that shift in the queue-waste ledger as an improvement by itself.
- `bin/lib/queue-lane-red.sh` `qlr_hit` names a lane through `_qp_scope_name`, the same name `qp_scopes_json` uploads.
- A changed `tests/lib/` helper (BH-11461) keeps the suites that load it as direct scopes.
