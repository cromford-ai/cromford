# BH-11723: the restamp step repairs a commit missing from the hub copy once, then alerts

## The fault

The hub copy `/root/repos/cromford` is a `blob:none` partial clone. It lost two ancestor
commits of main, `e72124a2e3` and `cbb2c52824`. Its commit-graph still named them. Every history
walk failed:

```
error: commit e72124a2e397fc71eb6091a0717c1baca652eb93 exists in commit-graph but not in the object database
```

`git merge-base` does not fetch a commit on demand for this error (seen with git 2.43 on a fixture).
So `sr_plan` (bin/lib/schema-restamp.sh) refused with `no merge-base of <main> and <head>`. The merge
conductor held the READY PR and raised a SCHEMA_RESTAMP alert that blamed a stale fragment. The log
has 35 such refusals from 2026-12-02 to 2026-12-11.

## What changed

1. `sr_plan` keeps git's stderr of the merge-base read. When it names a missing commit, the refusal
   line ends `: commit <sha> is missing from the object database`. `sr_plan` still makes no fetch.
2. The restamp hook (`_pq_rs_run`, bin/lib/mc-prequeue.d/restamp.sh) runs `sr_plan` with the ambient
   `credential.helper` list cleared (`GIT_CONFIG_COUNT`). Only the GIT_ASKPASS that `mc_funnel_repo`
   armed answers an on-demand fetch.
3. When the refusal names a commit, the hook writes the attempts line `gitrepair <key> <head> <sha>`,
   fetches that one commit (`gmc_fetch`, bin/lib/git-missing-commit.sh) and asks `sr_plan` again.
   The fetch is `git -c core.commitGraph=false -c credential.helper= cat-file -t <sha>`, bounded by
   the knob `MC_GIT_REPAIR_FETCH_SECS` (default 60). After it, the commit-graph is written again.
   A later tick with the same line does not fetch again. One log line:
   `<key> GIT_REPAIR <fetched|failed> repo=<path> commit=<sha12> reason=<text>`
4. If `sr_plan` still refuses, the PR is held and one `GIT_OBJECT_MISSING` alert names the copy and the
   commit. The held answer names the full sha. Other refusals keep the SCHEMA_RESTAMP alert text.
5. `bin/git-copy-check.sh` checks every copy under `/root/repos`:
   `<name> partial=<y|n> git=<ver> walk=<ok|missing <sha12>|error> risk=<y|n> gclog=<first line|none>`.
   `--repair` fetches each missing commit once with the conductor credential, under the project's git lock.

## The cause (source: assumed, not proven here)

The build ran on a Fly pool box. It could not read the hub's `.git/gc.log`. Two local tests with
git 2.43 did not lose a commit: a URL fetch into a partial clone, and a non-promisor commit behind a
promisor commit followed by `gc --prune=now`.

The assumed cause: git's repack of a partial clone can drop an object that only promisor objects
reach (fixed upstream in git 2.48). The copy's own on-demand fetch had no working credential
(`could not read Password`), so git could not fetch the commit back. The commit-graph kept the
names, so each walk failed on the graph check.

What this build does about it:

- The conductor heals the fault, or alerts on it, instead of a silent hold.
- `bin/git-copy-check.sh` prints the git version and the first gc.log line per copy. It flags
  `risk=y` for the combination partial clone + git older than 2.48 + a gc.log that names a commit.
  `risk=y` stays until git removes gc.log (a later gc that succeeds).
- Not done: `gc.auto=0` on the hub (the pack count would grow with every conductor fetch), and a git
  upgrade (a box step, not repo code).

## On the hub, after deploy

1. Run `bin/git-copy-check.sh`. Read each line. A `walk=ok` line needs no action.
2. If a line says `walk=missing`, run `bin/git-copy-check.sh --repair`.
3. If a line says `risk=y`, read that copy's `.git/gc.log` and record the commits it names on the ticket.
4. If `--repair` says `failed`, read the reason. A credential reason means `mc_git_auth` found no token
   for that repo.
