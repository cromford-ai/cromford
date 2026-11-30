# BH-10730: an open PR on any branch of the key stops the pool spawn and the resolver rebuild

Date: 2026-11-28. Ticket: #10730.
Doc: FLY-POOL, BLOCKED-RESOLVER

## What was wrong

- project-3 TK-934: the Mac opened PR #2402 from `ticket/TK-934-r4` and released its lock. The pool's self open-PR gate read only `head=<owner>:ticket/TK-934`, answered "no PR", and spent a machine on finished work (build 52539).
- The blocked-build resolver then queued `rescue-giving-up rebuild 1 of 3` (branch suffix `-r1`) while #2402 was still open. A person ended both rows by hand.

## What changed

### Pool gate 2b (`config/fly-pool.d/0100-head.sh`, render `bin/fly-pool.sh`)

- After the exact `head=` read answers "no PR", `pool_pr_other_for_key <key> <job-file>` looks in the tick's open-PR list (`pool_open_list_load`: paged, at most 10 pages, read once per tick and shared with the BH-6671 parent-done check and the bulk prime).
- A head ref belongs to the key under the merge conductor's grammar (`to_pr_identity`, `bin/lib/ticket-ownership.sh`): `ticket/<key>`, `-r<n>`, `-mac`, `-local` and any `-<letter...>` suffix, any case. A split child (`-<digit>`, `.<digit>`) and `ticket/<key><digit>` are other tickets. A title that only names the key is no hit. Only this repo's own branches count, as in the exact `head=<owner>:<branch>` read: a fork PR is no hit.
- A hit takes the exact hit's exit: one `SKIP <KEY> open PR #<n> (<ref>)` line, one board comment that names the PR and branch, the row `failed` with `an open PR already exists for <ref> (#<n>) — no build started`, the queue file removed, no machine.
- An unreadable or capped list fails OPEN: one `<KEY>: wide PR check unreadable — spawning as before` line.
- When the tick's bulk listing is off (`POOL_PR_BULK=0`) or was tried and failed, the wide check reads no list of its own that tick and the row spawns as before. Rows are decided in background workers that cannot share a cache, so each one would read up to 10 pages again. The `PR bulk read: off (<why>)` line says why. With fewer than 2 queued rows there is no bulk listing, and the one row reads the list itself.
- Never a hit: the PR a rebuild row supersedes (`supersedes_pr` in the job file), and the stack-foreign stop draft of BH-9598 when that array exists. A rebuild row with no `supersedes_pr` (queued before this change) keeps the exact read only.

### `supersedes_pr` (row meta and job file)

- `br_enqueue_fresh` (`bin/blocked-resolver.sh`) adds `supersedes_pr:<n>` to the queue row meta when its url is `https://github.com/<o>/<r>/pull/<n>`. The CI and stale re-plans (`bin/lib/br/opt/cirepair.sh`, `bin/lib/br/opt/stale.sh`) enqueue beside their parked PR on purpose; this is how the pool tells that PR from a duplicate.
- `queue_row_job_file` (`bin/lib/queue-row-job.sh`) carries it to the job file when it is 1 to 9 digits.

### Resolver gate (`bin/blocked-resolver.d/bh-10730-open-pr-gate.sh`)

- `bopg_open_pr_gate` runs in `br_rebuild_fresh` and `br_rebuild_retry` right after `br_board_done_gate`. It reads `br_open_prs` (the tick's cached list). An open PR whose head ref belongs to the ticket key, other than the record's own PR url, stops the rung: no queue row, nothing closed, no counter spent, one line `<p>/<rkey> [<reason>]: open PR #<n> (<ref>) for <KEY> — no rebuild row, nothing closed, no counter spent (BH-10730)`. The rung is offered again next tick.
- When that PR merges, `br_already_merged` closes the record. When it closes unmerged, the gate answers 0 and the ladder runs as before.
- An unreadable list: one line, and the rung runs as before.
- A fork PR counts in this gate: `br_open_prs` rows carry no head owner.

## Not changed

- The lock-release hook in the ticket body (Expected bullet 1) is replaced by the smaller fix the operator asked for on 2026-11-28 15:58Z. After a release with an open PR, the row ends `failed` on the next pool tick, before any claim.
- `pool_after_open` (parent-done) keeps its BH-6671 grammar.

## Check on the hub

1. `grep 'SKIP .* open PR #' /root/harness/logs/fly-pool.log`
2. `grep 'open PR #.*no rebuild row' /root/harness/logs/blocked-resolver.log`
