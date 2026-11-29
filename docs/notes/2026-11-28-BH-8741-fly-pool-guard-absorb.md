# BH-8741: fly-pool merge guard, regenerate row and --absorb

Date: 2026-11-28.
Doc: MERGE-CONDUCTOR

## What changed

- `bin/lib/fly-pool-build-guard.sh`: `fpb_merge_guard [root]` is built. It acts
  only when `bin/fly-pool.sh` is unmerged in the index. Each side's stage blob
  (ours = stage 2 vs HEAD, theirs = stage 3 vs the first of `MERGE_HEAD`,
  `CHERRY_PICK_HEAD`, `REBASE_HEAD`) must equal the render of that side's own
  `config/fly-pool.d/`. Else rc 1 and `--write` writes nothing. The sides are
  read from git objects (`ls-tree` + `cat-file`), so no side's code runs.
- `bin/lib/fly-pool-build-absorb.sh`: `fpb_absorb` is built. It diffs the
  render of the fragments with `bin/fly-pool.sh` and gives each hunk to the
  fragment that holds its first old line. A hunk across two fragments, a hunk
  that empties a fragment, conflict markers, a missing final newline or a cut
  that fails `bash -n` is refused (rc 1) with nothing written.
- `config/regenerated-paths.conf` and `MC_REGENERATED_PATHS_DEFAULT`: the row
  `bin/fly-pool.sh<TAB>bin/fly-pool-build.sh --write`. Two PRs that each add
  a fragment now settle by a re-render over the merged tree.
- `bin/lib/archie-fm-repair.sh`: `afm_rr_regen_guard` runs the harness's own
  copy of the guard before `afm_rr_resolve_path` takes main's side of
  `bin/fly-pool.sh`. A refusal leaves the path for a person (`AFM_RR_NOTE`).

## Why

PR #8785 (closed) added the row with no archie-fm check. archie-fm then took
main's side of a conflicted `bin/fly-pool.sh` and dropped the PR's own hand
edit, and its test A1 recorded that loss as a pass (the operator, comment
6560637708). The row stays, because ask 1 ("`mc_resolve_generated` exits 0")
needs it. The guard closes the hole on both paths: the conductor's
`mc_resolve_by_regen` restores the markers on a refusal, and archie-fm does not
take a side.

## Tests

- `tests/fly-pool-merge.bh-8741-test.sh`: R1, G1-G9, M1, M2, A1, A1b, A1c, A2, M3.
- `tests/fly-pool-absorb.bh-8741-test.sh`: B1-B10, M4, on the real fragments
  and on a 3-fragment set.
- `tests/fly-pool-split.bh-7542-test.sh` C5: `--absorb` on an in-sync tree is
  rc 0 and writes nothing (it was rc 2 "not built yet").
