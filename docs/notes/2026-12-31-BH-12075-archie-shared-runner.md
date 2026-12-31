# BH-12075: Archie runs PR code on the shared runner

Doc: MERGE-CONDUCTOR, OPERATING

## Cause

Archie's repair and restack playbooks had their own copy of the isolation code.
It copied `node_modules` as root into the PR's tree, and it ran every PR as the
one user `nobody`. Git in those playbooks, and in the red map, ran the repo's
hooks as root. With a relative `core.hooksPath`, a hook is a file that the PR
commits. The SQL check of a resolved union ran the PR's SQL as root, with no limit.

## Findings

| Id | State | Where |
|---|---|---|
| F128, F494 | fixed | `afm_rr_act` calls the repair playbook through `ptr_nohooks` |
| F495 | fixed | `afm_act` calls the restack playbook through `ptr_nohooks` |
| F319 | fixed | `_afm_ptr_open` gives the runner the hub clone's `node_modules`; a PR that tracks a root `node_modules` is refused |
| F320 | fixed | `_ptr_who` in `bin/lib/pr-tree-run.sh`: one free uid for each snapshot, and a work dir with mode 710 |
| F531 | fixed | `_bounded` and `_tool` in `bin/lib/archie-fm-union.py` |

The red map (`bin/lib/mr-red-map.sh`) had the same hook flaw. It is fixed too.
call-guard.sh not touched.

## Change

- Each snapshot of `bin/lib/pr-tree-run.sh` runs as a uid that no other process
  holds, from `PTR_UID_BASE` (1900000000) and `PTR_UID_SPAN` (100000000). This
  covers the conductor, the rebase train and the fix rounds also.
- `ptr_close` ends every process of that uid.
- `afm_isolated` and `afm_rr_regen` use the runner. The `ARCHIE_FM_SUITE_AS` seam
  is removed.
- A resolved `.sql` is checked in a child that is not root, with a deadline
  (`archie.fm.validator_s`, 10) and a memory limit (`archie.fm.validator_mb`,
  512). Recursive SQL is refused. `node --check` and `bash -n` have the deadline.

There is no off switch.

## What an operator sees

- `ptr: could not run: <why>` in `logs/merge-conductor.log`: this box did not run
  the PR's code. The row is deferred, never done.
- `did not finish in <N> s` or `needs more than <N> MB of memory` in the why of a
  row: the validator was stopped. The file was not written. The PR goes to its
  fix round.

## Limits

- On a box with no mount namespace the run's uid has no name. `id -un` prints the
  number and exits 1, and `os.userInfo()` in node fails.
- The network stays open in the runner.
- `mrm_proof_run` still uses the user `nobody`.
- The hub was not tested. The first Archie log lines after the merge show if its
  `setpriv` accepts a uid in the range.
