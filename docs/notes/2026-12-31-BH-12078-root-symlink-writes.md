# BH-12078: root does not write through a link that a PR can plant

Doc: MERGE-CONDUCTOR, OPERATING

## Cause

Git can commit a symlink, and code that runs as `nobody` can make one in a
directory that `nobody` owns. Four places then wrote to such a path as root:
the rules pack, the lane render, the guardrail promotion and break-it. A PR
could send one of those writes to any file on the box, or make root copy a
root-only file into a place that the PR's code can read.

## Change

The rule: root does not write in a tree after PR code could write to it, and
root does not write to a path that a PR can turn into a link. This is slice C4
of BH-11949.

- **Rules pack, isolated runner.** The snapshot is in `<work dir>/snap`. The
  work dir stays root's. `run/` and the default `out/` are mode 700.
- **The three renders** (`lanes-build.sh`, `llm-sites-build.sh`,
  `context-budgets-build.sh`) run as `nobody` from a root-owned copy. A symlink
  at `catalog`, or in one of its three source folders, is refused in both
  runners.
- **The base re-run** uses a new tree, `<work dir>/rerun`. Root builds it after
  the head's processes are gone, and gives it to `nobody` as the last step. Its
  base sha is a commit of that tree. A green pack builds no base tree.
- **No background gc.** The snapshot commits turn git's auto-gc off. It detaches,
  so a root process could write in the tree after `nobody` got it.
- **Head processes.** Each component gets its own PID namespace. Where the box
  has none, the pack ends the processes of `nobody` that have this run's `HOME`.
- **`lanes-build.sh --write`** publishes with a rename. The file is mode 644.
  Before, a new file was mode 600, and `nobody` could not read a root render.
- **Guardrail promotion** writes the PR body outside the clone. It refuses a
  target repo that has a symlink at or above a path it writes.
- **Break-it** checks the syntax outside the review worktree. It refuses a head
  that has a symlink at or above the test path, or a directory at the test path.
  `cp` puts a file in a directory, and follows a link that has the file's name.

There is no off switch.

## What an operator sees

- `rules-pack: could-not-run: route-fragments: <path> is a symlink`: the PR has
  a link in the catalog sources. The other components still run.
- `rules-pack: could-not-run: route-fragments on the base tree: <why>`: main's
  sources did not render, so the head's red stays a finding.
- `refused drafted check '<slug>': <repo> has a symlink at or above <path>` in
  `logs/ALERTS.log`, one line per draft. Nothing was pushed.
- `cannot load .../pr-tree-run.sh` in `logs/ALERTS.log`: the promotion lane
  stopped for this run.
- `break-it: <sha> has a symlink at or above <path>`, or `<path> is not a
  regular file in <sha>`: could-not-run, with `why=snapshot`. The model call is already paid, so that head is not paid again.

## Limits

- On a box with no PID namespace, a background child that also clears its
  environment can outlive its command. It can change the base tree, so it can
  change a verdict. It cannot make root write.
- The build box has no PID namespace. There the tests drive that branch with a
  stub `unshare`. The real one is not verified.

## Findings

- F109 MEDIUM: fixed. The renders run as `nobody`, and a symlinked source is refused.
- F110 MEDIUM: fixed. The base tree is new, and no head code ran in it before the render.
- F279 MEDIUM: fixed. `nobody` owns only the snapshot, not the work dir, `run/` or `out/`.
- F291 MEDIUM: fixed. `lanes-build.sh --write` renames, and the base re-run has its own tree.
- F257 MEDIUM: fixed. The PR body is outside the clone, and a symlinked target path is refused.
- F260 MEDIUM: fixed. Root writes no test file in the worktree, and a
  symlinked path or a directory at the test path in the snapshot is refused.

## Still open

- The isolated runner of `bin/test-impact-gate.sh` (`iso_seg`) copies its suite
  list as root into a directory that `nobody` owns, once per segment. It is the
  same class. The scan did not list it, and an open PR edits that file.
- The pre-queue fast lints copy cache files that `nobody` wrote. Root only reads
  them there, and it checks that the content is a number.
