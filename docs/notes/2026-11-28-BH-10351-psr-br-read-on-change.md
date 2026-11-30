# BH-10351 (slice C1): pr-state-reconcile and blocked-resolver read a PR only after a change

Slice C0 (#10379) closed tickets-snapshot-push, scheduler, wake-loop and the
conductor list and flake reads. This slice closes the two lanes C0 listed as
owed: pr-state-reconcile and blocked-resolver. Slice C2 does merge-conductor.

Every change acts in step record only (`lane.<id>.gh_source = record`). Steps
off and shadow make the same GitHub calls as before (test R16, B14).

## Inventory (hub, hour 06Z 2026-11-27; code reading)

| Lane | Before /h | Read | Path | Miss class | Closed by |
|---|---|---|---|---|---|
| pr-state-reconcile | 98 | `pulls/<n>` of a due PR | `prs_pr_get`, outside the seam, no reason | the record list head lags GitHub, so the PR is due `head` on every tick | the GitHub head is written back (`prr_note_pull`) |
| pr-state-reconcile | | `pulls/<n>` of a due PR | same | a jobs-read skip (builder verdict, headbound, standing verdict) blocked the mark | a jobs-only skip marks the PR (`JSKIP`) |
| pr-state-reconcile | | `pulls/<n>` of a due PR | same | no reason on the ledger | `GH_REASON` from the due word, `due=` on the summary |
| pr-state-reconcile | | `#open` list | `psr_read <repo>#open` | stale / no-sync / unknown: nothing written back | `psr_list_note`: the whole REST open list is synced |
| pr-state-reconcile | | `pulls/<n>` closed sweep | `psr_read <repo>#<n>@state` | unknown (no row): nothing written back | `psr_state_note` (one PUT) |
| blocked-resolver | 327 | `pulls/<n>` before dispatch | `br_pr_field`, outside the seam, reason `none` | outside the seam; the record holds every field the filters read | `brpf_read` through `prr_read`, `brs_pr_record`, `brs_pr_note` |

## Reasons on the ledger (column 16)

| Due word (`prr_seen_due`) | `GH_REASON` |
|---|---|
| `no-state` | `first-seen` |
| `backstop` | `backstop` |
| `head` | `record-miss:due-head` |
| `wake:pr:*` | `record-miss:due-wake-pr` |
| `wake:checks:*` | `record-miss:due-wake-checks` |
| `no-feed` | `record-miss:due-no-feed` |
| `off` | `record-miss:due-off` |

A blocked-resolver miss reads with `GH_REASON=record-miss:<why>` (set by
`prr_read`) and logs `PRR_MISS lane=blocked-resolver key=<repo>#<n>@pr`.
Count on the hub with `bin/gh-ledger-report.sh --last 1h --by-reason`.

## Reads that stay on GitHub

| Lane | Read | Why it stays |
|---|---|---|
| pr-state-reconcile | `pulls/<n>` of a due PR (a `pr` or `checks` wake, a head change, first seen, or the 1800 s `PRR_SEEN_BACKSTOP_S` backstop) | a change is behind it, or the bounded backstop |
| pr-state-reconcile | CI (`frp_ci`) on a due PR | check runs decide red or green |
| blocked-resolver | every `br_pr_field` inside a rung (`BR_READMEMO_LIVE=0`) | the rung reads the head and state just before a write |
| blocked-resolver | `br_pr_field` under a close path (`br_close_pr`, `br_abandon`, `zr_close_gate`, `prh_close_gate`, `br_head_gate`), even before dispatch | a close is decided on a live read |
| blocked-resolver | a filter the record does not hold (`.mergeable_state`, `.title`, `.head.repo.full_name`, any filter not on the exact list in `_brpf_filter_ok`) | the record has no such field |
| blocked-resolver | `br_pr_ref`, `br_findings`, reviews, diffs | rung reads before a push; reviews decide a write; a diff is not in the record |

## One change from the plan

The plan wrote the open list back from `harness_pr_list`. That list holds only
our authors. The worker marks every open record that is not in a synced list
`unknown` (state NULL, `routes/pr-record-lists.js` ABSENT_SQL), so that write
would null every other author's open PR. After a list miss in step record,
`psr_list_github` now reads the WHOLE REST open list once (`_gh_rest_list`),
keeps it for `psr_list_note` (synced when it is under the 1000-row cap), and
maps the lane's own rows from it with `harness_pr_list`'s author filter
(`_hpl_map_rows`). Test R18.

## Fixture numbers after

`tests/prr-read-on-change-psr-br.bh-10351-test.sh`:

| Case | Before (main) | After |
|---|---|---|
| R2: a lagging list head, tick 2, no wake | 4 GitHub calls | 0 |
| R5: a jobs-only skip, next tick | 4 GitHub calls | 0 |
| R10: a stale list, next tick | 1 list read | 0 |
| B12: `br_pr_state` + `br_pr_field .head.ref`, fresh row | 2 `pulls/<n>` | 0 |
| B16: a miss, the same call again | 1 `pulls/<n>` | 0 |
| B18: 3 PRs, one changed | 3 `pulls/<n>` | 0 |
