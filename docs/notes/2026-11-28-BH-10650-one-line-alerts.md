# BH-10650: one ALERTS line per alert; a closed Mergify draft GitHub no longer serves is "gone"

Doc: ALERTS-STATE-MACHINE, MCP

## Two causes of alert noise

1. `bin/lane-alert.sh` wrote BODY into `logs/ALERTS.log` with its newlines.
   A Tackler card (`bin/lib/unblock/card.sh`) has 3 or more lines. The log got
   one line per card line, and `bin/poll-commands.sh` re-beat each line as its
   own `alert:auto-<hash>` row. One card made 3 alerts.
2. The queue collector (`bin/lib/unblock/collectors/queue.sh`) made one
   `queue-unreadable` record per draft whose `batch_failure` read failed. The
   subject held the draft number (`queue:<repo>:batch_failure:<draft>`), so
   U12 made one decision key, one card and one alert per draft.

## Three changes

1. `bin/lane-alert.sh`: every ALERTS.log write uses `LINE`, a one-line copy of
   BODY. CRLF, CR and LF fold to ` | `. A trailing newline adds nothing. The
   text-to-id alias records `LINE`, because `poll-commands.sh` derives its key
   from the logged text. The `fleet_alert` beat and the `--critical` DM keep the
   full BODY.
2. `mcp/tools/batch-failure.mjs`: the tool answers `{gone:true, repo, draft,
   reason}` (not an error) in two cases:
   - `GET /repos/<repo>/pulls/<draft>` answers 404 (`reason: draft_not_found`);
   - the draft's check-runs read answers 404, and the pull is `closed` and
     authored by `mergify[bot]` (`reason: head_not_found`).
   In both cases a probe `GET /repos/<repo>` must answer 200 first.
3. `bin/lib/unblock/collectors/queue.sh`:
   - a `{gone:true}` reply drops the draft with one log line
     `UBQ_GONE <repo> draft <n> (<reason>)` (through `ubt_log`, stderr without
     it). No record, no card, no model call.
   - per-draft unreadable reads are collected per reason. After the drafts loop
     the collector prints ONE record per reason: subject
     `queue:<repo>:batch_failure:<reason>`, input `batch_failure:<first draft>`,
     `drafts` and `count`, and head `window:<UTC bucket start>`
     (`UNBLOCK_UNREAD_BUCKET_H`, default 24 = the UTC day). One reason gives
     one U12 key and one card per bucket, whether the draft set grows, shrinks
     or moves within it; the next bucket is a new key, never 180 days of
     silence.

## How "gone" and BH-8748's "token refused" split a 404

BH-8748 (00da2bba) found that a 404 on a draft the closed list just returned is
usually a refused token: GitHub answers 404 when the token cannot see the repo.
This ticket says a 404 on a closed Mergify draft is a gone draft. Both happen.

- Repo probe answers 200: the token sees the repo, so the 404 is about the
  draft. The tool answers `gone`.
- Repo probe answers anything else: the tool keeps `github_http_404`. The
  collector takes the BH-8748 path: one `token-refused:github_http_404` record,
  folded into one ALERT per project and cause.
- An open draft whose check-runs answer 404 is never gone.
- A 500, a rate limit or any other error makes no probe.

## Assumptions

- When `pulls/<draft>` itself answers 404, the tool cannot read the author.
  The collector's draft list (`ubq_batch_drafts`: mergify[bot], `closed_at`
  set, `merged_at` null) is the proof that the draft was a closed Mergify draft.
- "One open alert carries a count": `count` and `drafts` ride on the one record
  per reason, so the card evidence shows both. The alert text format in
  `card.sh` did not change.
- Only the per-draft `batch_failure` unreadable records change key. Other
  `queue-unreadable` inputs (closed-pulls, signals, verdicts) keep theirs.
- Old split `alert:auto-<hash>` rows that are open now stay until their own
  stale rule closes them.

## Tests

- `tests/lane-alert-oneline.bh-10650-test.sh` (L1-L7)
- `tests/mcp-batch-failure-gone.bh-10650-test.sh` →
  `mcp/test/batch-failure-gone.bh-10650.test.mjs` (D1-D9)
- `tests/unblock-draft-gone.bh-10650-test.sh` (G1-G7)
- `tests/unblock-seam-defect.bh-8748-test.sh` S10 now expects one record for 3
  drafts with one reason (premise change).
