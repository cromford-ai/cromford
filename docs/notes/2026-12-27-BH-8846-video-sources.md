# BH-8846: every video source on every board

Doc: VIDEO-CONTEXT

## The case

The fallback read Loom, YouTube, GitHub assets and video attachments. Clients
also send Drive, Zoom, Fathom and Vimeo links and voice memos. An attachment was
keyed by its id, so the same file attached twice was paid twice, and two boards
with the same id shared one key.

## The rule

- The scan and the yt-dlp branch take Google Drive files, Zoom recordings, Fathom
  shares and Vimeo videos. A Drive folder is an entry with the reason
  `folder, not a video` and no download.
- An attachment is `att:<sha256 of the bytes>`. The ledger kind
  `video_media_alias` maps `<project>/upload:<attachment id>` to it. A result paid
  under the old `upload:<id>` key is used again only when its stored URL names the
  same file.
- A Zoom passcode goes to yt-dlp on stdin. It is in no argv, log, alert, `source`,
  store or prompt block that this code writes.
- Audio with no picture stream gets a transcript and points and no stills.
- The hub lane `video-dedup-audit` alerts when the billed Deepgram requests per
  distinct (media key, step) of one day are above 1.2.
- A change to a lib that writes the cost note starts the worker job, because the
  worker test runs the real writer (`catalog/ci-batch-escalate.d/bh-8846.tsv`).

## Knobs

`lane.video-dedup-audit.video_dedup_ratio_max` (fallback 1.2). No other new knob
and no new switch.

## Not verified here

- A real Zoom, Drive or Fathom recording, and that Zoom puts the plain passcode in
  `pwd=`. If it does not, the video is `unavailable` with the reason.
- A real board attachment.

Code: `bin/lib/video-sources.sh`, `bin/lib/video-context.sh`,
`bin/lib/video-ledger.sh`, `bin/lib/vendor/ytdlp.sh`,
`bin/ticket-video-context.sh`, `bin/video-dedup-audit.sh`,
`worker/jobs/src/routes/video-dedup.js`.
Tests: `tests/video-sources.bh-8846-test.sh`,
`tests/video-dedup-audit.bh-8846-test.sh`,
`worker/jobs/test/video-dedup.bh-8846.test.js`,
`tests/contract/ytdlp.bh-8846.contract-test.sh`.
