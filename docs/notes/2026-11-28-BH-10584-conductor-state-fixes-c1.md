# BH-10584 (C1 of #9438): the rest of the conductor state fixes, items 2, 3, 6, 7, 8

Doc: MERGE-CONDUCTOR

Slice C0 (PR #9493) built items 1 and 4 of #9438. This slice carries items 2,
3, 6, 7 and 8.

## Items 2 and 3 were on main before this slice

- Item 2 (a red report-only check never makes a head red). 66acb1a2b (BH-9210,
  PR #9216) counts only Mergify-required checks in the red rule
  (`bin/lib/mc-ci-advisory.sh`). de6cae4a5 (BH-9368) adds the
  `MC_CI_REPORT_ONLY_SUFFIX` knob for a repo whose required set cannot be read.
  Pinned by `tests/mc-ci-advisory-red.bh-9210-test.sh` and
  `tests/mc-park-ci-recheck.bh-9368-test.sh` (PR3, PR3a).
- Item 3 (a gate-only ledger failure goes to the migration hold). de6cae4a5
  (BH-9368, `bin/merge-conductor.d/bh-9368-migration-gate.sh`) answers
  `WAIT_MIGRATION`: 0 reruns, no strike, no resolver hand-off. Pinned by
  `tests/mc-migration-gate.bh-9368-test.sh` MG1.

This slice changes no code for items 2 and 3.

## Item 6: a DIRTY PR that Mergify only waits on gets the conductor rebase

A `@mergifyio queue` request on a PR that conflicts with main leaves one check,
"Waiting for queue conditions to match", and no label. `mc_mergify_holds` reads
that as a hold. A DIRTY PR can never match its queue conditions, so the gate
logged `LAND_SKIP mergify-queue … no needs-rebase rebase` on every head.

- `bin/lib/mc-dirty-rebase.sh` (new): `mc_mergify_waiting_only`,
  `mc_dirty_unheld`, `mc_dirty_push_ok`.
- `mc_rebase_gate`: a DIRTY (or CONFLICTING) PR whose only live Mergify check is
  a queue-conditions wait, with no `queued`/`checking` label, is not held. One
  `<key> REBASE_DIRTY_UNHELD <h8> …` line per (PR, head), and the attempt mark
  `dirtyunheld <key> <head>`. The migration hold check still runs after it.
- Hub push (`mc_rebase`): with the mark and a fresh wait-only read, the push
  goes (`rebase: PUSH_DIRTY_UNHELD …`). Else `SKIP_PUSH` as before.
- Pool push: the row meta carries `mergify:"dirty"` when the mark exists.
  `rebase_job_run` then pushes unless a running batch appeared during the job.
  A machine with the old `rebase-job.sh` reads `dirty` as "not true" and pushes
  with no push-time read.
- A running batch stays a hold: a `queued`/`checking` label, or any other live
  queue check ("In merge queue", "The pull request is embarked for merge").
- Knob `MC_DIRTY_REBASE` (default 1; 0 = the BH-8021 hold as before).

## Item 7: the lead verdict carries across a conductor merge of main

The conductor rebase is `git merge origin/main`, and `mc_regen_generated` may
add one non-merge `regenerate <paths> after rebase onto <ref>` commit. The
`patch_same` main-merge rung refuses any non-merge commit, so the carry was
refused with `patch changed`.

- `bin/lib/lead-carry-tree.sh` (new): `lc_tree_same`. G's patch is merged onto
  H's newer main base with `git merge-tree --write-tree` (a conflict is never a
  pass). An equal tree is `tree-merge`. A tree that differs only in paths the
  main side's generated-files table declares (`mc_regen_table`, read at the
  merge base of main and H) is `tree-merge-regen`.
- `lead_carry` asks it last, after `patch_same`, `restamp_same` and
  `patch_same_restamp`, and only outside merge-only mode (gate 07 is unchanged).
- Knobs `MC_LEAD_CARRY_TREE` and `MC_LEAD_CARRY_REGEN` (default 1 each).
- `bin/lead-carry-refusals.sh [--log <file>] [--fetch]` (new, read-only) counts
  the `LEAD_CARRY refused … reason=patch changed` lines and classifies each pair
  against the project clone. On the hub:

  ```bash
  /root/harness/bin/lead-carry-refusals.sh --fetch
  ```

  It prints `refused=<n> unresolved=<n> patch_same=<n> tree_merge=<n>
  tree_merge_regen=<n> other=<n>`. `--fetch` fetches main and
  `refs/pull/<num>/head` into each clone; it does not call `patch_same_fetch`,
  because the log holds 12-char shas only.

## Item 8: the closer and the successor PR in the CLOSED row

The closed-unmerged settle in `tick_project` (fragment
`config/merge-conductor.d/5200-…`) now calls `mc_closer_note`
(`bin/lib/mc/settle.sh`, beside `closed_watch_dir`; map row in
`tests/mc/expected-map.d/BH-10584.tsv`). Each GET carries `GH_REASON=first-seen`. It reads `GET issues/<n>`
(`.closed_by.login`) and one timeline page (the newest same-repo PR
cross-reference) and caches the answer in `<closed-watch dir>/<n>.closer`. The
row reason becomes `closed without merging — closed by <login>; successor <url>`
(or `closed-unmerged-issue-open — …`). A failed first read gives
`— closer unread (HTTP <s>)` and no cache file. The alert condition is unchanged;
its text gets the same suffix. Knob `MC_CLOSER_READ` (default 1). The closed-watch
30-day prune is the cache retention, and `closed_unmerged_rows` skips the
non-numeric file name.
