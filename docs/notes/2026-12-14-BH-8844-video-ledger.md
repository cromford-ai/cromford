# BH-8844: the fleet video ledger, Deepgram nova-3 and the `## Video context` block

## The case

BH-10112 made every lane read a ticket's video. Its only dedup was the box
cache `state/video-cache/`. A Fly pool machine starts with an empty cache, so
each pool build of the same ticket downloaded the video again and paid
Deepgram again. Triage did not see the transcript. A private Loom failed as an
ordinary download error, three times per build.

## The rule

- The fleet once-ledger (`ledgers`, kind `video_media`, key = the media key)
  is read and claimed before the download and before Deepgram
  (`vl_prepare`, `bin/lib/video-ledger.sh`).
- The paid result lives in `video_contexts` (one row per media key,
  `GET`/`PUT /api/video-contexts`). A box that finds `ok` or `empty` replays it:
  0 downloads, 0 Deepgram calls, 0 model calls.
- A box with the jobs config whose ledger does not answer makes no Deepgram
  call (fail closed on spend). It still downloads and uses the free local
  transcriber, and alerts reason `ledger`.
- Deepgram asks `nova-3` with `diarize`. The raw answer is `dg-<step>.json` and
  the plain transcript is `transcript.txt`, both beside the media.
- Each Deepgram call writes one `video-transcript` cost row, priced from
  `video.deepgram_usd_per_min`.
- `video.deepgram_cap_s` limits Deepgram spend, not the transcript: the steps
  after it go to the local transcriber, and the block says so.
- yt-dlp rc 4 = `unavailable` (private, password, removed, missing). It is
  terminal at once and is not an alert. Triage asks the requester once per
  media key (`--ask-claim`, ledger kind `video_media_ask`).
- PLAN gets the `## Video context` block through `vpp_render plan`. Triage runs
  `--replay-only --prompt-block triage` from its contract line and never spends.

## Knobs

Settings rows, seeded in `worker/jobs/schema.d/202612150028-bh-8844-video-contexts.sql`:
`video.max_attempts` (3), `video.claim_stale_s` (7200),
`video.deepgram_cap_s` (3600), `video.deepgram_usd_per_min` (0.0063),
`video.block_budget_pct` (25), `video.context_max_chars` (1500000).

## Not verified here

The live run on project-2 TK-257 needs `DEEPGRAM_API_KEY` in
`env/project-2.env` on the hub. The build machine has no key. The PR body
`## Live proof` gives the operator command.

Code: `bin/lib/video-ledger.sh`, `bin/lib/video-block.sh`,
`bin/lib/video-context.sh`, `worker/jobs/src/routes/video-contexts.js`.
Tests: `tests/video-ledger.bh-8844-test.sh`, `tests/video-block.bh-8844-test.sh`,
`tests/video-seams.bh-8844-test.sh`, `worker/jobs/test/video-contexts.bh-8844.test.js`.
Docs: `docs/VIDEO-CONTEXT.md`.
