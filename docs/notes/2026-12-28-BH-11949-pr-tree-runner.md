# BH-11949: code from a PR's tree runs in one unprivileged runner

Doc: MERGE-CONDUCTOR, RUN-BUILD-GRAPH, OPERATING

## Cause

The merge conductor, the conflict resolvers, the rebase train and the fix rounds
ran scripts, hooks, npm tasks and Python from an unreviewed PR tree. They ran
them as root, with the fleet's secrets in the environment.

## Change

`bin/lib/pr-tree-run.sh` is the one runner for that code. It runs a command as
`nobody`, with an emptied environment, on a snapshot of the tree that carries an
open merge. Root reads back only declared plain files. Its header has the
contract of each function.

- Generators and lint drivers come from `origin/main`, never from the PR.
- If a PR changes or adds a generator, the regenerate does not run. A clean
  merge keeps the PR's own render, and CI checks it. A conflict stays a real
  conflict.
- A declared output keeps the PR's bytes in the snapshot, also when it is code
  beside the generator (`bin/fly-pool.sh`). The generator's merge guard then
  sees a hand edit and refuses. The edit stays in the PR.
- If main does not ship a lint driver, the fix round skips that step, also when
  the PR adds the driver.
- Repo hooks are off in `mc_rebase`, `mc_restack`, the README repair and the
  rebase train.
- The rebase train does not rebase a head that is not the reviewed sha. It
  spends no strike and no budget on it. With no recorded sha, it rebases and
  pushes, and moves no approval.

There is no off switch.

## What an operator sees

- `ptr: could not run: <why>` in a lane log: this box could not isolate the
  code, so the code did not run. It is never a pass. The conductor pushes and CI
  is the gate. The train does not push. A fix round prints `could-not-run`.
- `the gates could not run here, CI is the gate` in `logs/merge-conductor.log`:
  a steady stream of these lines means that `nobody` cannot reach `node` or
  `npm`, or that `setpriv` is missing.
- Prisma generation and the unit tests do not see the project's environment. If
  a repo needs `DATABASE_URL` there, the train gives its PR a strike or does not
  push it. Give the script a default value in the repo.

Knobs (`catalog/lanes.d/_lib.pr-tree-run.json`): `PTR_GEN_TIMEOUT_S` 600,
`PTR_GATE_TIMEOUT_S` 3600, `PTR_OUT_MAX_MB` 256.

## Limits

- A generator that reads code of its own top directory as data sees main's copy
  of a file that the PR changed there. The PR's CI drift check finds a stale
  render. The review saw no row of this repo's table that does this.
- The network stays open in the runner.
- Concurrent runs share the user `nobody` (F320, slice C1).
- On a box with no PID namespace, a background child that also clears its
  environment can outlive its command.
- Not verified on the hub itself: `setpriv`, PID namespaces, and that `nobody`
  can reach `node` and `npm`.

## Findings

BH-11949 lists 46 findings. This PR is slice C0 and answers each one: 12 are
`fixed`, and 34 are `owned by C<n>`, a later slice in the plan of this build.
None is answered `not a flaw`.

- F33 HIGH: fixed. `frpk_verify_lines` runs main's `bin/rules-pack.sh` through the runner.
- F24 HIGH: fixed. `archie-fm-union.py untar` refuses a symlink and a `.git` component before the first write.
- F26 HIGH: fixed. `cl_run_tree` and `frcl_scan` run main's lint drivers through the runner.
- F3 HIGH: fixed. `mc_rebase` runs the typecheck and unit gates through the runner.
- F4 HIGH: fixed. `mc_regen_generated` runs main's generators through the runner.
- F12 HIGH: fixed. `mc_schema_drop_safe` uses the harness's own `schema-build.sh` and `d1-schema.sh`.
- F15 HIGH: fixed. Every `python3` call in `bin/lib/mc/rebase.sh` and `bin/rebase-train.sh` has `-I`.
- F18 HIGH: fixed. `mc_resolve_by_regen` runs main's generator, and refuses one that the PR changed.
- F25 HIGH: fixed. The clean-merge README repair runs the harness's own `verification-map-build.sh`.
- F19 HIGH: fixed. The rebase train runs Prisma, the typecheck and the unit tests through the runner, on a copied `node_modules`, and refuses a head that is not the reviewed sha.
- F39 HIGH: fixed. The conflict-path README repair runs the harness's own `verification-map-build.sh`.
- F46 MEDIUM: fixed. The train moves an approval only when the head it rebased was the reviewed sha.
- F49 MEDIUM: owned by C3.
- F65 MEDIUM: owned by C3.
- F257 MEDIUM: owned by C4.
- F239 MEDIUM: owned by C3.
- F291 MEDIUM: owned by C4.
- F128 MEDIUM: owned by C1.
- F494 MEDIUM: owned by C1.
- F319 MEDIUM: owned by C1.
- F320 MEDIUM: owned by C1.
- F495 MEDIUM: owned by C1.
- F260 MEDIUM: owned by C4.
- F242 MEDIUM: owned by C5.
- F111 MEDIUM: owned by C5.
- F45 MEDIUM: owned by C2.
- F105 MEDIUM: owned by C2.
- F280 MEDIUM: owned by C2.
- F352 MEDIUM: owned by C2.
- F289 MEDIUM: owned by C2.
- F64 MEDIUM: owned by C3.
- F243 MEDIUM: owned by C3.
- F48 MEDIUM: owned by C3.
- F109 MEDIUM: owned by C4.
- F110 MEDIUM: owned by C4.
- F279 MEDIUM: owned by C4.
- F71 MEDIUM: owned by C5.
- F255 MEDIUM: owned by C5.
- F100 MEDIUM: owned by C6.
- F341 MEDIUM: owned by C6.
- F531 LOW: owned by C1.
- F519 LOW: owned by C6.
- F515 LOW: owned by C6.
- F533 LOW: owned by C6.
- F363 LOW: owned by C6.
- F369 LOW: owned by C6.

### Still open, with no finding id and no slice

These places run code from a PR's tree without the runner. The scan did not
list them, and this PR does not change them.

- The fix round's verify block, after the agent: the PR's `bin/fast-lints.sh`
  (`frfl_verify_lines`), the PR's `bin/selection-gate.sh` (`br_sg_verify`), and
  the PR's npm `postinstall`, typecheck and unit scripts (`brvp_prepare`,
  `brvp_typecheck_step`, `brrv_unit_step`).
- `bin/lead-review.sh`, the `cl_run` call: the harness's own `bin/ci-local.sh`
  runs the lint steps that the PR's workflow file holds. A step gets an emptied
  environment, but it keeps the lane's user.

call-guard.sh not touched: no fix in this slice needs a change there.
