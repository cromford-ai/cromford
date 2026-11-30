# BH-10643: queue-solo sources, the batch-victim label end, a fragment-aware score, the solo share line

Doc: MERGIFY, OPERATING

## Operator rule (the operator, 2026-11-28)

- Sessions do not add the `queue-solo` label by hand. A PR is queued with `merge-queue` only.
- Exception paths: `.github/`, the Mergify config (`.mergify.yml`, `config/mergify/`), and the merge conductor and queue code (`bin/merge-conductor.sh`, `bin/merge-conductor.d/`, `config/merge-conductor.d/`, `bin/lib/mc/`, `bin/lib/merge-conductor-lib.sh`, `bin/lib/queue-risk.sh`, `bin/mergify-template.sh`).
  These paths are the settings row `queue_risk.globs.solo_paths`. A PR that touches one routes solo by its score (`solo_paths:+0(<path>)` in the reasons).
- The rule is in the fleet rules pack: `rules/topics/21-queue-solo.md`.

## What changed

All of it is in `bin/lib/queue-risk.sh`, called by `mc_enqueue_mergify` on each enqueue. `queue_risk.mode` stays `shadow`.

1. **Label source.** When the PR carries `queue-solo`, the step records who put it on, in the order:
   - `QR_KEEP_SOLO=1` (the solo requeue: `mc_bv_solo`, BH-9253, and dequeue-watch `_dqw_requeue_solo`, BH-9557), or `PQ_SOLO_HEAD` equal to this head (BH-10645): `batch-victim`, kept.
   - a `batchvictim <slug>#<n> <head>` ledger line, or the newest earlier row says `batch-victim` (and that row does not say `queue:+0(batch)`): `batch-victim`, ended (item 2).
   - the newest earlier row says `scorer`, or `enforce` routes this head solo: `scorer`.
   - the earlier-row read (`GET /api/queue-risk?repo=&pr=&limit=20`) answered: `manual`, with the login of the newest `labeled` event for the label (one `GET repos/<slug>/issues/<n>/events?per_page=100`), else `unknown` as the actor.
   - the read failed: `unknown` (the behaviour before this change).
   No new column and no new route. The source rides in the existing `reasons` text of the `queue_risk_scores` row, as two weight-0 tokens after the score reasons:
   `queue:+0(solo|batch)` (the label state after the step) and `solo-source:+0(<scorer|batch-victim|manual|unknown|none>[ by <actor>])`.
   They keep the `signal:+N(text)` shape that the Mission Control badge parses. A row from before this change has no `queue` token.
2. **Batch-victim end.** A batch-victim label is removed at the next enqueue that is not the requeue itself: a new head (`QRISK_BV_END <slug>#<n>@<head12> (new head)`) or the same head after its one solo try (`(solo try spent)`). This runs in `shadow` and `enforce`. Mode `off` does nothing. A failed DELETE logs one line and the record says `queue:+0(solo)`.
   Before this change, nothing removed that label in `shadow`, so a batch-victim PR stayed solo on every later head.
3. **Score.** `registry` and `shared_lib` skip the paths of `queue_risk.globs.fragment` (`catalog/lanes.d/*.knobs.d/* catalog/*.d/* bin/*.d/* config/*.d/*`). A `bin/lib/` path counts `shared_lib` only when `queue_risk.shared_lib_min_lanes` (3) top-level `bin/*.sh` lanes source it. With no harness root, any `bin/lib/` path counts (as before).
4. **Enforce.** The stale-label DELETE on a batch route runs for a `scorer` or `unknown` label only. A `manual` label is never removed.
5. **Manual alert.** A `manual` label on a PR whose files match no `solo_paths` glob sends one `QRISK_MANUAL_SOLO` warn alert per PR (ledger mark `qrmanual <slug>#<n>`, put before the send). With `MERGES` not 1 it logs `WOULD alert` only. It removes nothing.
6. **Share line.** Once per UTC day, one `GET /api/queue-risk?limit=<queue_risk.share_read_limit>` (all repos, newest first) and one log line:
   `QRISK_SHARE solo=<n> batch=<n> scorer=<n> batch_victim=<n> manual=<n> unknown=<n> would_solo=<n> untagged=<n> window=<h>h truncated=<0|1>`.
   A row counts when its `updated_at` is inside the last `queue_risk.solo_share_hours` and it has a `queue` token. `would_solo` is the counted rows the score routes solo. `untagged` is rows in the window with no token. `truncated=1` means the read hit its limit while the oldest row read was still inside the window, so the line counts only the rows read.
   When the solo share is strictly above `queue_risk.solo_share_max` (40%), one `QRISK_SOLO_SHARE` warn alert (key `queue-risk`). It stops nothing. Ledger marks: `qrshare <date>` (before the line), `qrshare-fail <date>` (one failure line a day; the next enqueue asks again).

## Rows (seeded by `worker/jobs/schema.d/202611301149-bh-10643-queue-risk-globs.sql`)

| Row | Seed | Reader |
|---|---|---|
| `queue_risk.globs.fragment` | `catalog/lanes.d/*.knobs.d/* catalog/*.d/* bin/*.d/* config/*.d/*` | `_qr_first_kept` |
| `queue_risk.globs.solo_paths` | the exception paths above | `qr_score`, the manual alert |
| `queue_risk.shared_lib_min_lanes` | 3 | `_qr_lib_lanes` |
| `queue_risk.solo_share_max` | 40 | `qr_share_daily` |
| `queue_risk.solo_share_hours` | 24 | `qr_share_daily` |
| `queue_risk.share_read_limit` | 200 (the route maximum; a value outside 1..200 is unreadable) | `qr_share_daily` |
| `queue_risk.source_read_limit` | 20 (rows of the per-PR read; a value outside 1..200 is unreadable) | `_qr_label_source` |

An unreadable row uses the code fallback of the same name and adds `rows-unreadable` to the reasons.

## Batch-victim evidence

The `batchvictim <slug>#<n> <head>` ledger line never expires. So the lib uses it only where no tagged row can be newer:

- The read answered with a tagged row: that row says `batch-victim`, or a ledger line names that row's head or this head.
- The read answered with no tagged row: any ledger line.
- The read failed: a ledger line for this head only. An older-head line gives `unknown`, and shadow removes nothing.

A manual label added after a batch-victim end is recorded as manual and stays.

## Seven-day solo share

Replay of the 192 PRs merged to example-org/cromford from 2026-11-21 to 2026-11-28 (`gh pr list --state merged --search 'merged:2026-11-21..2026-11-28'`) through `qr_score`, once with main's `bin/lib/queue-risk.sh` and once with this branch's, `HARNESS` = the branch worktree, seed rows (= hub values: threshold 50, size_lines 400/1000, size_files 15, shared_lib_min_lanes 3), no attempt ledger. Replayed 2026-11-29.

- old rules: 134 of 192 solo (70%)
- new rules: 100 of 192 solo (52%)

Of the 100, 82 score at or over the threshold and 18 route solo only through `solo_paths`. Top 3 reasons that still send a PR solo: `size` (92), `size_files` (61), `schema` (48). Among solo PRs, `registry` fell from 111 to 28 and `shared_lib` from 109 to 32. `gh` lists at most 100 files per PR; the largest PR here had 65, so no file list was cut.

The new share (52%) is above `queue_risk.solo_share_max` (40), so in shadow the daily `QRISK_SOLO_SHARE` alert would fire on a week like this one. Size, not path, is now the main solo reason: review `queue_risk.weight.size` and `queue_risk.weight.size_files` before `queue_risk.mode` goes to `enforce`.

## Other readers of the score

`bin/lib/risk-tier.sh` `rt_evidence_load` reads `RT_EVIDENCE_SCORE` for rule 2c (`risk_tier.low_score_max`). The hub has no such row, so the fallback 0 keeps rule 2c off. If an operator sets it, the lower fragment and lib scores make more `bin/lib` heads "evidence low".

`PQ_SOLO_HEAD` is a hook for BH-10645's solo try. Nothing in this tree sets it yet; unset, it has no effect.

## Kill switch

`queue_risk.mode=off`: no read, no label write, no record, no share line.

## Tests

`tests/queue-risk-globs.bh-10643-test.sh`. `tests/queue-risk.bh-5430-test.sh` seeds 3 sourcing lanes for each `bin/lib/` path it routes.
