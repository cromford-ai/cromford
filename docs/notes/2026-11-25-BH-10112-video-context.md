# BH-10112: every build lane reads a ticket's video

Doc: VIDEO-CONTEXT, PROMPTS

Date: 2026-11-25. Ticket: #10112.

## What changed

- New reader `bin/ticket-video-context.sh` and lib `bin/lib/video-context.sh`.
  They write `$BUILD/video-context.json` (transcript with time marks, stills,
  the client's point list) from the board's `videoCheck`/`videos[]` fields, or
  make it on the box from a Loom, YouTube or uploaded video when the board has
  no such fields. `docs/VIDEO-CONTEXT.md` has the format, the knobs and the
  alerts.
- New vendor seams `bin/lib/vendor/deepgram.sh` and `bin/lib/vendor/ytdlp.sh`
  with seed fakes; contract suite `tests/contract/deepgram.bh-10112.contract-test.sh`
  (secret `DEEPGRAM_API_KEY` in `.github/workflows/vendor-contract.yml`).
- `bin/transcribe.sh --segments` prints `atSec<TAB>text` lines. The plain mode
  is unchanged.
- The build hook (block `video context` in `bin/lib/rb/plan.sh`,
  `bin/lib/rb/video.sh`) runs before the plan prompt.
- Four new `sp_render` variables in `SP_VARS` (`bin/lib/stage-prompt.sh`):
  `SP_PLAN_VIDEO`, `SP_EXEC_VIDEO`, `SP_REVIEW_VIDEO`, `SP_QA_VIDEO`, each one
  slot in its `prompts/stages/*.md` file. Each is empty with no
  `$BUILD/video-context.json`, so a ticket with no video renders the same bytes.
- `bin/plan-gate.sh` with `PLAN_GATE_VIDEO` refuses a plan with an unmapped
  video point (`bin/lib/plan-validate.py --video-points`).
- The PR body gets a `## Video points` table with a `built / not built`
  column from `$BUILD/video-points-built.tsv`.
- `bin/triage-gate.sh --buildable`: `videoCheck=processing` is `BLOCKED
  video-processing`; `needs_confirmation` blocks only with the row
  `video.needs_confirmation_blocks.<project>` = 1.
- `bin/board-fetch.sh` keeps comment attachment metadata (name, type, id, url).
- Seed rows `video.*` and the model route `video.points` in
  `worker/jobs/schema.d/202612110736-bh-10112-video-knobs.sql`.

## Why

A client explained TK-813 and TK-816 (project-3 OS) in videos. The lanes read only
the ticket text, so the plan missed points that were only in the video.

## Real-video run

The fallback and alert suites ran once with a real ffmpeg (a static build on
the build box only, not shipped). Two finds, both fixed in this PR:

- ffmpeg read the still loop's stdin and ate the rest of the still times, so
  every video with a cut ended `status problem`, reason `stills`. Every
  ffmpeg call in `bin/lib/video-context.sh` now runs with `-nostdin`.
  A fast ffmpeg call does not always read stdin in time, so case F12 runs the
  fallback through an ffmpeg wrapper that always reads stdin without
  `-nostdin`. With `-nostdin` removed from the still loop, F12 fails.
- An encoded mp4 is a little longer than its frames (the AAC tail: 12.02 s,
  not 12 s). Case F5 now uses steps of 7 s, so the 12.02 s video is still 2
  steps. The reader still reads the tail; nothing is cut.

Rerun on 2026-11-26 on main 8b974ffd, 76873fdb, b50c688f and f12fc2dc, with a static ffmpeg n9.0.2 (from the
`imageio-ffmpeg` 0.8.1 wheel) on the build box only: `tests/video-fallback.bh-10112-test.sh` 80 passed, 0 failed;
`tests/video-alerts.bh-10112-test.sh` 12 passed, 0 failed; no SKIP. No new
find, so `bin/lib/video-context.sh` is unchanged.

Rerun on 2026-11-27 on main 81b576c2, with a static ffmpeg 7.0.2 (from the
`imageio-ffmpeg` 0.7.0 wheel) on the build box only: video-fallback 81 passed,
0 failed; video-alerts 12 passed, 0 failed; no SKIP. A mutation run found one
gap: no case covered a floor still before a scene cut (F7 covers only the floor
after the last still). New case F13 (9 s with no cut, a cut at 9 s, floor 4 s:
stills 0, 4, 8, 9) closes it. No code change.

Rerun on 2026-11-27 (build r15) on main 81b576c2, with a static ffmpeg n9.0.2
(from the `imageio-ffmpeg` 0.8.1 wheel) on the build box only: video-fallback
81 passed, 0 failed; video-alerts 12 passed, 0 failed; no SKIP. Five mutants
(scene cut ignored, min gap off, time floor off, cache never hits, alert key
not stable) each turned a case red. No new find. No code change.

Rerun on 2026-11-27 (build r16) on main 087a38ea, with a static ffmpeg n9.0.2
(from the `imageio-ffmpeg` 0.8.1 wheel) on the build box only: video-fallback
81 passed, 0 failed; video-alerts 12 passed, 0 failed; no SKIP. Three mutants
(cache key new on each run, cache fast path skipped, alert id new on each
call) each turned a case red. No new find. No code change.

Rerun on 2026-11-27 (build r17) on main b7b85e79, with the same static ffmpeg
n9.0.2: video-fallback 81 passed, 0 failed; video-alerts 12 passed, 0 failed;
no SKIP. Four mutants (min gap off, scene cuts dropped, cache-hit branch
skipped, alert id new on each call) each turned a case red. With the cache-hit
branch skipped, only F3's `cache-hit` log check goes red: the per-step cache
files still give 0 downloads and 0 model calls. No new find. No code change.

Rerun on 2026-11-27 (build r18) on main a26581fc, with a static ffmpeg 7.0.2
(from the `imageio-ffmpeg` 0.7.0 wheel): video-fallback 81 passed, 0 failed;
video-alerts 12 passed, 0 failed; no SKIP. Four mutants (min gap off, time
floor off, scene cuts dropped, alert id new on each call) each turned a case
red. No new find. No code change.

Rerun on 2026-11-27 (build r19) on main ceb50a09, with a static ffmpeg n9.0.2
(from the `imageio-ffmpeg` 0.8.2 wheel): video-fallback 81 passed, 0 failed;
video-alerts 12 passed, 0 failed; no SKIP. Four mutants (min gap off, scene
cuts dropped, cache-hit branch skipped, alert id new on each call) each turned
a case red. No new find. No code change.

Rerun on 2026-11-27 (build r21) on main 37f4141c, with a static ffmpeg n9.0.2
(from the `imageio-ffmpeg` 0.8.2 wheel): video-fallback 81 passed, 0 failed;
video-alerts 12 passed, 0 failed; no SKIP. Three mutants (min gap off, scene
cuts dropped, time floor off) each turned a case red. No new find. No code
change.

Rerun on 2026-11-27 (build r22) on main f9a6bf0c, with the same static ffmpeg
n9.0.2: video-fallback 81 passed, 0 failed; video-alerts 12 passed, 0 failed;
no SKIP. Four mutants (min gap off, scene cuts dropped, time floor off, alert
id dropped) each turned a case red. No new find. No code change.

## Not done here

- `docs/boards-video-audit-2026-11-25.md` is owed from the owner's copy.
- The proof run (project-3 OS TK-813 and TK-816 rebuilt after the project-3 board repair
  is live) is a step after merge.
- Slice C1 (filed after this PR merges, Blocked-by this PR) bakes ffmpeg and
  a pinned yt-dlp into `fly/Dockerfile` and `bin/bootstrap-machine.sh`, and
  installs ffmpeg in the CI test job. Until then the fallback on a pool box
  ends `tool-missing:ffmpeg` with one alert per video
  (`docs/VIDEO-CONTEXT.md`, `## Tools on the box`).
