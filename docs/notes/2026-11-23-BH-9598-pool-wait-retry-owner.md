# 2026-11-23 — BH-9598 (slice C1 of BH-9283): a wait never parks on a count, the pool owns wait rows, a child with an open parent's commits opens as a draft

Doc: FLY-POOL

Slice C0 (`docs/notes/2026-11-11-BH-9283-pool-wait-gates.md`, PR #9528) made
the pool's spawn gate hold a stack-wait or Blocked-by row with no machine. This
slice carries the three fixes C0 left out.

## What happened

project-6 TK-3660 waited on TK-3659 (PR #3661). On 2026-11-06 the pool parked
the row FAILED at the 6th stand-down (about 50 minutes). The blocked-resolver
rebuilt it while #3661 was still open (deferral 7 at 04:30Z on 2026-11-07).
The child opened #3662 as a normal PR that carried TK-3659's commits; the
`foreign-commits` refusal was only a body section.

## Rule 1: a wait deferral does not count toward JOBS_QUEUE_DEFER_MAX

`bin/fly-pool.sh` (reap) and `bin/jobs-watchdog.sh` (deferral sweep) park a
row at the cap only when its RESULT names no wait. The wait is
`defer_wait_key` (`bin/lib/deferral-after.sh`): `After: <KEY>`, a
`stack-wait:` line that names another key's `ticket/` branch, or
`Blocked-by #<n>`. The park test reads it as `DWAIT`. The `after` meta stays
After-only, so `pool_after_gate` and its 360-minute ceiling do not hold a stack
row; `dfs_stop_check` holds it with `STACK_WAIT_CAP_H`.

## Rule 2: the blocked-resolver skips a row whose blocker PR is open

`br_from_queue` (`bin/lib/br/discovery.sh`), the `deferred N times` arm only:
the blocker is the meta's `after`, else `defer_wait_key` of the reason. When
the blocker has an open PR (`wb_open_pr`, `bin/lib/wait-blocker.sh`), the row
is not a candidate, and one line goes to `logs/blocked-resolver.log`:
`skip queue <p>/<k>: waits on <blk> (PR #<n> open) — the pool owns wait rows`.
An unreadable open-PR list skips the row this tick. A `died N times` row and a
spawn-cap row are not waits and are not checked. The `.failed.json` fallback
loop does not offer a skipped key.

`wb_open_pr` reads the repo's open-PR list once per process (pages of 100, at
most `WAIT_BLOCKER_LIST_PAGES`). The match rule is `pr_open_for_key_any_rest`'s:
head `ticket/<key>` or `ticket/<key>-r<N>`, or a title that starts `<KEY>:`.

## Rule 3: a child that carries an open parent's commits opens as a draft and waits

`_pr_self_check_prepush` (`bin/lib/rb/pr.sh`), open phase only. When the
`foreign-commits` rule refuses and one of its foreign keys has an open
PR, the build:

1. adds `## Held: this branch carries an open parent's commits` and the marker
   `<!-- stack-foreign-stop: <KEY> parent=<PKEY> -->` to the body;
2. opens the PR as a draft (`GPC_DRAFT=1`, `bin/lib/gh-pr-create.sh`: `--draft`
   on rung graphql, `draft=true` on the REST post; `gh pr ready --undo` on an
   adopted PR);
3. writes the RESULT line below and exits 3. Labels, the board comment, the
   in-build lead review and the merge-queue step do not run. Drafts are skipped
   by every review and queue reader already.

An unreadable open-PR list stops too, with `PR #?` (fail closed). A foreign key
whose PR merged or closed keeps the old path (the refusal goes in the body).

The RESULT line (`wb_stop_line`):

```
BUILD_DEFERRED stack-wait: parent branch <parent ref> (PR #<parent pr> open) is not merged and this branch carries its commits (foreign-commits) — draft PR #<n>; Blocked-by #<parent pr>; the child is rebuilt on <base> after the parent merges
```

With no PR URL the draft part is `no PR opened`. Its readers:

| reader | reads |
|---|---|
| `defer_wait_key` (pool reap, watchdog, resolver) | `<PARENT KEY>\tstack` |
| `_dfs_blocker` (`dfs_stop_check`) | the parent key and the parent PR (it comes first) |
| `wb_stop_record` (the pool's self open-PR gate) | the `(foreign-commits)` token |

## The rebuild

`dfs_stop_check` holds the row while the parent PR is open. When it releases
the row, the pool's self open-PR gate (`pool_spawn_decision`) sees the stop
draft on `ticket/<key>`. When the key's newest record is the stop line, the
gate logs `<KEY>: the open PR is the stack-foreign stop draft — rebuilding on
main` and spawns; any other newest record keeps the old `an open PR already
exists` arm. The rebuild builds on main as `ticket/<key>-r<N>`. When its PR
opens, `# >>> stack foreign supersede` closes each open DRAFT on
`ticket/<key>` whose body carries this key's marker, with a comment. A
non-draft PR or a PR with no marker is not touched.

## Knobs

| knob | lane | default | 0 means |
|---|---|---|---|
| `BR_SKIP_OPEN_BLOCKER` | blocked-resolver | 1 | the resolver rebuilds a wait row whatever its blocker |
| `STACK_FOREIGN_DRAFT` | _lib.stale-parent | 1 | a foreign-commits refusal opens the PR as before |
| `WAIT_BLOCKER_LIST_PAGES` | _lib.stale-parent | 10 | (min 1) pages of 100 open PRs read |

## Tests

`tests/pool-wait-gates.bh-9598-test.sh`: O (the open-PR rule), S (the stop
line round trip), W (the reap park rule), P (the self gate), J (the watchdog),
R (the resolver), G (`GPC_DRAFT`), F (`bin/lib/rb/pr.sh` on a git fixture of
the #3662 case, and the rebuilt branch after the parent merges).
