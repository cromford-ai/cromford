# BH-8845: frames, so the model sees the screen of a ticket's video

Doc: VIDEO-CONTEXT

## The case

BH-10112 cut stills from a ticket's video, with no limit on their number.
BH-8844 let any box replay a paid video with no download, but the stills stayed
on the box that made them. A pool machine and triage had the words and no image.

## The rule

- A video keeps at most `video.frames_per_video` stills. Near-identical scene
  cuts are dropped. Floor stills are not, so a static video keeps them. Each still
  left out is recorded in `framesOmitted` with its time and reason.
- The kept JPEGs go to the fleet table `video_frames` after the paid transcript
  is stored. A box that replays the video reads them from there. The once-ledger
  stays the only claim, and a failed push or pull never changes a video's status.
- The plan, review and preview-QA notes and the triage prompt block end with
  `## Video frames`: the path of each image with its time, inside the caps
  `video.frames_per_ticket` and `video.frames_ticket_max_bytes`. Each frame left
  out is named.
- A cut time is rounded up to 0.1 s. Before, it was rounded to the nearest, so the
  still of a cut at 3.04 s showed the screen before the cut.

## Knobs

Settings rows, seeded in `worker/jobs/schema.d/202612242030-bh-8845-video-frames.sql`:
`video.frames_per_video` (12), `video.frames_per_ticket` (20),
`video.frames_ticket_max_bytes` (6000000), `video.frame_max_width` (1280),
`video.frame_dedupe_max_diff` (16), `video.frame_store_max_chars` (1000000),
`video.frame_list_max` (200), `retention.video_frames.days` (180).

The ticket asks for "TK-301-style" image caps. The repo of that board is not
readable from this build, so 20 images and 6 MB per ticket are assumed values.

## Not verified here

- That a live model opened the images.
- A real row in `video_frames` in production.

Code: `bin/lib/video-frames.sh`, `bin/lib/video-context.sh`,
`bin/lib/video-points-prompt.sh`, `bin/ticket-video-context.sh`,
`worker/jobs/src/routes/video-frames.js`.
Tests: `tests/video-frames.bh-8845-test.sh`,
`worker/jobs/test/video-frames.bh-8845.test.js`.
