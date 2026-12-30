# 2026-12-29 BH-12020: Mr Red keeps a paid fix, and a push stays in its limits

Doc: docs/notes/2026-11-28-BH-9541-mr-red-fix.md

Status: built and tested on local fakes, not yet exercised in production.

This note corrects the BH-9541 note. Where the two disagree, this one is true.
Nothing here is a new table, knob, route, cron line or model call.

## A paid fix is not lost

- **Sweep.** `mrr_stale_sweep` ends a row that holds its fix as `failed stale`, also when it has a spend claim. The next tick makes `:r<k>`. A row holds its fix when `evidence.kept` is an object or `evidence.branch` is a name. A billed row with neither still ends `agent-interrupted`, which is final. Case `sweep-kept`.
- **Own PR.** The row gets `branch` and `branch_sha` right after the push of Mr Red's own branch and before `POST /pulls`. When the POST fails, the next try opens the PR from that branch: no call, no claim, no check run, no push. It reads the PRs of the branch first. Cases `post-422`, `post-none`, `post-died`.

  | What the retry finds | End |
  |---|---|
  | an open PR of the branch | `done` with that PR, no POST |
  | no PR | POST, then `done` |
  | only a closed PR | `declined own-pr-closed` (final: a person closed it) |
  | the list cannot be read | `failed own-pr-unread` (transient), no POST |
  | the tip of the branch cannot be read | `failed unread` (transient) |
  | another tip, or no branch | `failed own-branch-moved` (final) |
  | a name that Mr Red does not make | `failed own-branch-bad` (final) |

- **Order.** The fix is committed and kept in the row before the green run. So `check-could-not-run` after the fix has `:r1` and `:r2`, which run the checks on the kept commit. `still-red` is final and drops the kept fix. When an end state is too long for the row, `mrf_patch` first sends less text and keeps the fix. Only when that is refused too does it drop the fix. Case `keep-early`.

## A push stays in its limits

- **Force-push.** A kept fix that replaces the tip is restored only while `staff.mr-red.authority.force_push` is `on` at the retry. Else the row is `failed kept-fix-force-push-off` (final), and no push is made. Case `restore-parent`.
- **Merge state.** After the agent, `MERGE_HEAD` must be the base that was merged before the call. Else `failed merge-state-lost`, no push. No `MERGE_HEAD` before the call = `failed merge-failed`, no spend. Case `merge-head`.
- **New file of a check.** In merge-conflict mode the commands run once on the PR head before the merge. A new file that they write there does not go into the merge commit, also when the agent staged it. Case `merge-junk`. Not covered: a file that only another suite writes, and a tracked file that a check changes.
- **Clone config.** Each git command of the work is a shell function (`_mrf_git_safe`) that turns off the commands in the clone's config: hooks, fsmonitor, signatures, `filter.*`, `merge.*.driver`, and with the token header also the credential helper, askpass and the ssh command. It reads the names on each call, because an agent or a check can add one. Patch diffs have `--no-ext-diff --no-textconv`. git cannot override `remote.*.uploadpack` and `receivepack`: with one of them in the clone, a command that can hold a token is refused (rc 128). The GitHub tokens and the lane secret are not in the environment of a git command that does not need them. Cases `clone-config`, `clone-config-merge`. A repo with Git LFS keeps its pointer files in Mr Red's worktree, and they are committed unchanged.

## Two reads

- **`held` waits.** While the hold is on the ticket, or cannot be read, `mrr_next_try` answers `held` or `hold-unread`. The tick makes no lever row and no lane run, and the item gets one `observe` row (`wait:held` or `wait:hold-unread`). A `held` row does not count in `transient_retry_max`. There is no deadline: a person ends a hold. Cases `held-waits`, `held-budget`.
- **Partial search.** An approved-PR search page with `incomplete_results: true` makes that repo unread: no items, and its name in `incomplete=`. Case `search-partial`.

## Tests

`tests/staff-mr-red-fix-notes.bh-12020-test.sh` has the cases above, each with its count of agent calls, claims and pushes. Three cases of `tests/staff-mr-red-fix-next.bh-9541-test.sh` changed, because their premise did: `billed-norun`, `own-retry` and `own-unread`.

## Proven only after deploy

- One `mr_red_actions` row of the code-fix lever on a real PR is `done`.
- `GET pulls?head=<owner>:<branch>&state=all` gives the PRs of Mr Red's branch on GitHub (source: GitHub REST docs).
