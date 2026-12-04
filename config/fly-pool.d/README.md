# config/fly-pool.d/ — the fragments of bin/fly-pool.sh (BH-7454)

`bin/fly-pool.sh` is a committed render. Do not edit it by hand. Edit the
fragments here, then run `bin/fly-pool-build.sh --write` and commit the
fragments and the render together.

## Format

- Each fragment is verbatim shell. The generator adds no banner and trims
  nothing.
- The render is the `cat` of every `[0-9][0-9][0-9][0-9]-*.sh` file here, in
  `LC_ALL=C` name order. The generator sets `LC_ALL=C` itself, so the order is
  the same in every caller locale (`x-y.sh` sorts before `x.sh`).
- A fragment name must match `^[0-9]{4}-[a-z0-9][a-z0-9-]*\.sh$`. `README.md`
  is the only other file allowed here. Any other name, a dotfile or a
  subdirectory is refused (rc 2).
- Each fragment must pass `bash -n` alone, must not be empty and must end in a
  newline.

## The fragments

The head is 19 fine fragments (BH-7545), line 1 up to the line before the
`# <<< pool terminal / spawn cap / hold gate` line. Each one starts at its
`# >>>` marker, at its heading paragraph, or at the `#` block above its
function. The "holds" column names code that the fragment name does not say:

| fragment | holds |
|---|---|
| `0100-header.sh` | the shebang, the lane header, and the flag, lock and env setup |
| `0200-log-and-queue-order.sh` | `STAMP()`, `say()`, `POOL=`/`PDIR=`, `job_is_hot()`, `job_is_now()`, `hotfix_first()`, `pool_walk_rotate()` |
| `0300-lane-failure-and-spawn-hold.sh` | `pool_lane_failure()`, the spawn hold, and `pool_key_live()` |
| `0400-rows-only-queue.sh` | the rows-only queue (BH-1026.3): `pool_unclaim()` |
| `0500-machines-rows.sh` | the first `# >>> machines rows (BH-1035)` block, and `fp_mc_lib_load()` |
| `0600-gh-default-auth.sh` | both `# >>> gh default auth` blocks, the `# >>> issue record (BH-11117)` block (`pool_hold_check_issue()`, `pool_rearm_gh()`), the `pool-sync-streak.sh` source line, `gh_rotate_armed()` |
| `0700-builders-app-profile.sh` | the builders App profile (BH-1578) |
| `0800-pr-verify-rest.sh` | the PR verify REST block (BH-709) |
| `0900-terminal-and-pr-reads.sh` | `pool_rest_read()` up to the open-PR reads, with `pool_open_list_load()` and `pool_pr_other_for_key()` (BH-10730) |
| `1000-hold-check.sh` | `pool_hold_check()`, `pool_hold_read()` |
| `1100-pr-bulk-read.sh` | the per-tick open-PR read: `pool_pr_bulk_read()`, `pool_pr_bulk_prime()` |
| `1200-hold-cache.sh` | the hold cache (BH-6549), `pool_newest_rearm_at()` and the `POOL_REARM_RE` knobs |
| `1300-spawn-cap.sh` | the per-project spawn cap (BH-7190): `pool_spawn_cap_*()` |
| `1400-terminal-check.sh` | `pool_terminal_rearm_row()`, `pool_terminal_check()`, and the doc block of `pool_pr_comment_once()` |
| `1500-hold-markers.sh` | the held-skip markers (BH-1461): `pool_hold_marker_path()` to `pool_hold_comment_once()` |
| `1600-terminal-skip-noted.sh` | the terminal skip note (BH-5006), `pool_pr_comment_once()`, `pool_gates_applicable()` |
| `1700-after-release.sh` | the after-release gate (BH-5967): `pool_after_*()`, `pool_cheap_list()` |
| `1800-sibling-stack.sh` | the one-line doc of `pool_spawn_decision()`, then `pool_sibling_stack()` |
| `1900-spawn-decision.sh` | `pool_spawn_decision()` |

The tail is 21 fine fragments, one per top-level unit (BH-8740). Each one
starts at its `# >>>` marker, or at the `#` block above its function:

| fragment | holds |
|---|---|
| `2000-qrow-and-machine-io.sh` | `QROW()` (queue done, failed or requeue) |
| `2100-mput-error-note.sh` | the mput error note (BH-7174) |
| `2200-machine-destroy.sh` | machine destroy (BH-660) |
| `2300-pool-cost-rows.sh` | the pool cost rows |
| `2400-fly-cost-row.sh` | the fly cost row (BH-3989) |
| `2500-preplan-relay.sh` | the preplan relay |
| `2600-reroute-relay.sh` | the reroute relay (BH-584) |
| `2700-build-note-relay.sh` | the build-note relay |
| `2800-bake-evidence-relay.sh` | the bake-evidence relay (BH-6259) |
| `2900-app-token-rotation.sh` | App-token rotation and `mq_touch()` |
| `3000-pool-full-push.sh` | the pool full push (BH-1041) |
| `3100-pool-relay-retry.sh` | the pool relay retry (BH-1041) |
| `3200-pool-custody-sweep.sh` | the pool custody sweep (BH-5006) |
| `3300-next-job-or-destroy.sh` | `next_job_or_destroy()`, and `pool_job_stamp()` / `pool_stage_reoffer()` (BH-9065) |
| `3400-pool-listing-and-reap.sh` | the pool listing (BH-660) and the whole REAP loop |
| `3500-dead-machine-sweep.sh` | the dead-machine sweep (BH-660) and the SPAWN preamble |
| `3550-fleet-alloc-clamp.sh` | the fleet slot clamp (BH-7877): `pa_clamp` lowers `BUDGET` to the grant |
| `3600-bundle-reason.sh` | the bundle reason (BH-4859) |
| `3700-warmup-note.sh` | the warmup note (BH-7215) and the machine pull (BH-7430) |
| `3800-spawn-one.sh` | `spawn_one()` |
| `3900-spawn-loop.sh` | the second `# >>> machines rows (BH-1035)` block to EOF |

## Adoption state

The set is complete since BH-8740. `bin/fly-pool.sh` is edited only through
the fragments. `catalog/list-files.tsv` holds a `rendered config/fly-pool.d/`
row for it, so `bin/list-file-lint.sh` refuses a PR that changes
`bin/fly-pool.sh` with no change under `config/fly-pool.d/`.

## A new entry

Name it `NNNN-bh-<n>-<name>.sh`, where `<n>` is the ticket number and NNNN
sits between the two fragments the code must go between. Example: a function
that must render after `3700-warmup-note.sh` and before `3800-spawn-one.sh` is
`3750-bh-9001-alpha.sh`. Then run `bin/fly-pool-build.sh --write`.

`bin/state-paths-guard.sh` does not check a new fragment here (BH-7542): a
fragment is a source of `bin/fly-pool.sh`, an existing writer, and the guard
does not check an edit of an existing writer. A reviewer must read a new
`state/` write in a fragment as an edit to `bin/fly-pool.sh`.

## Verbs

- `bin/fly-pool-build.sh --check`: validate the names and `bash -n`, then
  compare the render with `bin/fly-pool.sh`. rc 0 equal, rc 1 stale or a
  `bash -n` failure, rc 2 a bad name, no dir or no fragment.
- `bin/fly-pool-build.sh --write`: the same validation, then the merge guard
  (`bin/lib/fly-pool-build-guard.sh`, BH-8741), then a temp file in `bin/`,
  `chmod 755` and `mv` over `bin/fly-pool.sh`. The guard acts only when
  `bin/fly-pool.sh` is unmerged in the index (a merge, rebase or cherry-pick
  stopped on it). It refuses (rc 1, nothing written) when a side's stage of
  `bin/fly-pool.sh` is not the render of that side's own fragments: a hand
  edit, a side cut before the split, no `MERGE_HEAD`/`CHERRY_PICK_HEAD`/
  `REBASE_HEAD`, or a modify/delete. Then the conflict stays and the edit is
  kept. Two branches that each only add a fragment pass the guard, and the
  merge conductor re-renders the merged fragments
  (`config/regenerated-paths.conf`). archie-fm runs the same guard before it
  takes main's side.
- `bin/fly-pool-build.sh --absorb`: move a hand edit of `bin/fly-pool.sh` into
  the fragments (`bin/lib/fly-pool-build-absorb.sh`, BH-8741). Each hunk goes
  to the fragment that holds its first old line; an insertion at a boundary
  goes to the earlier fragment. Only the changed fragments are rewritten,
  then the `--check` path runs. rc 0 absorbed or already in sync; rc 1
  refused with nothing written (a hunk across two fragments, a hunk that
  would empty a fragment, conflict markers, no final newline, a fragment that
  would fail `bash -n`); rc 2 a malformed fragment set or no `bin/fly-pool.sh`.

## A hand edit of bin/fly-pool.sh

To move the edit into the fragments, run `bin/fly-pool-build.sh --absorb`:

1. Run `bin/fly-pool-build.sh --absorb`. It must return rc 0.
2. Run `bin/fly-pool-build.sh --check`. It must print nothing and return rc 0.
3. Commit the changed fragments and the render together.

If `--absorb` refuses a hunk across two fragments, move the edit by hand:

1. Find the fragment: `grep -lF '<a line next to the edit>' config/fly-pool.d/*.sh`.
2. Make the same edit in that fragment.
3. Run `bin/fly-pool-build.sh --write`.
4. Run `bin/fly-pool-build.sh --check`. It must print nothing and return rc 0.
