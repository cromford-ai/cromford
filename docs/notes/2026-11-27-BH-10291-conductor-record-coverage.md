# BH-10291: merge-conductor record reads, coverage of BH-10257

BH-10257 asked the merge conductor to read PR facts, merge state, reviews and
check-runs from the PR record, with GitHub as the fallback when the record is
stale or missing. The close-out of BH-10257 did not prove the scope was built.
This note maps each read class to the code, the change and the test.

## Coverage table

| Read class | Function (file) | Delivered by | Test |
|---|---|---|---|
| Open list (state, head, labels, draft) | `mc_open_record` (`bin/lib/prr-shadow.d/merge-conductor.sh`) | BH-9938 C1 (e98ca63c) | `tests/mc-record-tick.bh-9938-test.sh` |
| External-PR list | `mc_xe_record` (same seam) | BH-9938 C1 | `tests/mc-record-seam.bh-9938-test.sh` |
| Merge state of a row | `prr_serve_state` in `_hpl_state_get` (`bin/lib/gh-pr-list.sh`) | BH-8457 | `tests/mc-pulls-quota.bh-8457-test.sh` |
| CI word of a head (green, pending) | `mc_ci_record` -> `prr_ci_state` (`bin/lib/prr-ci-state.sh`) | BH-9936 (BH-9926 wave 4) | `tests/mc-ci-record.bh-9936-test.sh`, `tests/prr-ci-state.bh-9936-test.sh`, BH-10291 W1 |
| Flake list of a head | `mc_flake_record` (seam) | BH-9938 C1 (e98ca63c) | `tests/mc-record-seam.bh-9938-test.sh`, BH-10291 W2 |
| QUEUED queue word (PR facts + Mergify queue checks) | `mc_queue_state_rec`, `mc_qs_record` | BH-10257 slice 1 (5ec4470c, 319606fd) | `tests/mc-record-reads.bh-10257-test.sh` |
| QUEUED view (state, head ref, head sha) | `mc_queued_view_rec`, `mc_qv_record` | BH-10257 slice 2 (50e083af, c579993d) | `tests/mc-record-reads-s2.bh-10257-test.sh` V1-V8, BH-10291 W1 |
| QUEUED CR read (reviews) | `mc_cr_standing_rec`, `mc_cr_record` + `reviews_sync` | BH-10257 slice 2 (50e083af, c579993d) | `tests/mc-record-reads-s2.bh-10257-test.sh` R1-R11, BH-10291 W1 |
| GitHub fallback reads `actions/runs` once per head per tick | `_mc_ci_state_github` keeps the body, `mc_ci_flake_runs` reuses it (`bin/lib/mc/classify.sh`) | BH-10291 T1 | `tests/mc-ci-runs-reuse.bh-10291-test.sh` R1, U1-U8, W2 |
| One seam file per read | `bin/lib/prr-shadow.d/merge-conductor.sh` | BH-9938, BH-10257 | this table |
| No shadow step (owner comment 7200036008) | no read adds a shadow step | BH-10257 slices 1-2, BH-10291 | BH-10291 W1-W3 run steps `record` and `off` only |

Before BH-10291, a row whose CI word missed the record read
`repos/<slug>/actions/runs?head_sha=<head>` two times in one tick: the CI word
(`_mc_ci_state_github`) and then the flake list (`mc_ci_flake_runs`), for CI
`none` or green with BLOCKED/UNSTABLE. Now the flake read uses the CI read's
body when the slug, the sha and the tick dir (`MC_TICK_DIR`) are the same.

## Reads that stay live, and why

Each of these guards a write, so it must see GitHub now:

- The block gate `bg_scan` before an enqueue or a merge (BH-762, thread recency).
- The pre-merge state guard `NOWST` in `bin/merge-conductor.sh`.
- `mc_pr_live_head` before a rerun (project-4 #1815).
- Settle reads and landing reads (deduped once per key, head and mode).
- The READY re-entry CR read (only after a crdequeue mark or a `dequeued` label).
- The parked-merged read.
- Red CI: `actions/runs` holds the run ids that the red ladder needs.
- `mc_enrolled_rows`: a keyed PR that is not in the open list. It can settle MERGED or CLOSED, and it is rare.

Known extra read, not changed here: when `prr_ci_state`'s missed-event guard
(`bin/lib/prr-ci-state.sh`) reads `actions/runs` and the answer is `unknown`
or `red`, `mc_ci_github` reads the same page again. The guard runs in a
`$( )` subshell, so its body cannot reach the CI read. This happens only for a
pending check older than `PRR_CI_PENDING_MAX_S`.

## Shadow step

The BH-10257 body said "shadow first, then record". The owner's comment
7200036008 voided that: reads go straight to `record`, and GitHub is the
fallback. No shadow step was added, and the shadow-step acceptance (a forced
mismatch logs PRR_SHADOW) does not apply.

## Rollback

Set the settings row `lane.merge-conductor.gh_source` to `off`. Every read then
goes to GitHub. The BH-10291 reuse stays on in `off`; it reads the same page
that the CI read got seconds before, in the same tick.

## Measure after deploy

On the hub, per hour:

```bash
awk '/merge-conductor/' logs/gh-calls/<yyyymmddhh>.log | wc -l
```

Target: under 1,500 calls an hour. This box has no hub `logs/gh-calls/`, so the
number is owed after deploy.
