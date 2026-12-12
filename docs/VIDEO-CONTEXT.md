# Video context (BH-10112)

A client often explains a ticket with a video. Every build lane reads that
video: the words (a transcript with time marks), a still at each screen change,
and the client's list of points.

## The reader

`bin/ticket-video-context.sh <project> <ticket> [--build DIR] [--json-in FILE] [--no-fallback]`

1. It reads the ticket from the board (`GET <prod><board_prefix>/tickets/<ticket>`,
   the same token resolver as `TICKET_FP`), or from `--json-in FILE`.
2. Board fields `videoCheck` and `videos[]` normalize to `source: "board"`.
   With `--build`, each still is downloaded to `DIR/video/<n>/still-<atSec>.jpg`.
   A still that fails keeps its URL and `file: null`.
3. No board fields, and `--build`: the fallback below makes the context on this
   box (`source: "fallback"`).
4. Nothing: the empty block, and `no video data from this board` on stderr.

Exit 0 on every board answer (no fields, a 404, a 500, bad JSON). Exit 2 on bad
arguments only. With `--build`, a block whose source is not `none` is written to
`DIR/video-context.json`.

## Format: `video-context.json`

```json
{"source": "board|fallback|none", "videoCheck": "...", "listConfirmed": false, "note": "",
 "videos": [{"n": 1, "id": "...", "status": "ready|problem|...", "statusReason": "",
   "lines": [{"atSec": 0.5, "text": "..."}], "transcript": "...",
   "frames": [{"file": "DIR/video/1/still-3.0.jpg", "url": null, "atSec": 3.0}],
   "points": [{"id": "V1-P1", "boardId": "p1", "atSec": 3.0, "text": "...", "kind": "look|behavior|data|copy|other"}],
   "listVersion": null, "confirmed": false, "corrections": []}]}
```

Point ids are always `V<n>-P<k>` (video n, point k), so a plan maps one id to one
point. `boardId` keeps the board's own id. One writer (`vc_normalize` and
`vc_fallback` in `bin/lib/video-context.sh`); readers: `vpp_render` (plan,
execute, review, QA, PR body) and `bin/lib/plan-validate.py --video-points`.

## The fallback (no video fields on the board)

`vc_fallback` in `bin/lib/video-context.sh`:

- Links: `vc_scan_links` reads the title, the body, the description, each
  comment body and each attachment (ticket and comment; `bin/board-fetch.sh`
  keeps comment attachment metadata). It finds `loom.com/share|embed/<id>`,
  `youtube.com/watch?v=<id>`, `youtu.be/<id>`, `youtube.com/shorts/<id>`,
  `github.com/user-attachments/assets/<uuid>`, and attachments of type
  `video/*` or named `.mp4 .mov .webm .mkv`. Fenced code and bot comments are
  skipped. Keys: `loom:<id>`, `youtube:<id>`, `upload:<attachment id>`,
  `ghasset:<uuid>`, never a signed URL.
- Cache: `state/video-cache/<sha256 of the key>/`. Each step writes its own
  file (temp + rename), so a rerun resumes at the failed step. A finished
  video (`context.json`) is a cache hit: 0 downloads, 0 transcript calls,
  0 model calls. Dirs older than `video.cache_retention_days` are removed at
  each run (`video-cache: pruned <n> dirs` in `logs/video-context.log`).
- Download: Loom and YouTube through `bin/lib/vendor/ytdlp.sh` (no cookies, no
  sign-in); uploads by curl with the board token; GitHub assets with the `gh`
  token.
- Transcript: in steps of `video.step_s` seconds, every step, nothing cut.
  Deepgram (`bin/lib/vendor/deepgram.sh`) when the project env has
  `DEEPGRAM_API_KEY`, else `bin/transcribe.sh --segments`. A Deepgram failure
  alerts `transcript-deepgram` and then tries the local tool.
- Stills: ffmpeg scene detection above `video.scene_threshold`. The frame at
  0 s is always kept, a cut closer than `video.min_gap_s` to the last still is
  dropped, and a gap longer than `video.time_floor_s` gets one still.
- Points: one model call per video (`bin/agent-call.sh`, stage `video-points`,
  model route `video.points`, prompt `prompts/video-points.md`). A long
  transcript goes in steps of `video.points_step_chars` characters; the lists
  merge in order. A cost over `video.cost_alert_usd` alerts; it never stops.
- A fallback list is `listConfirmed: false`. The notes say `list not confirmed`.

## The lanes

| Lane | Where | What |
|---|---|---|
| Build hook | `bin/lib/rb/video.sh` `rbv_prepare`, block `video context` in `bin/lib/rb/plan.sh` | Writes `$BUILD/video-context.json` before the plan prompt. One `video:` line in `pipeline.log`. Never stops the build. A GitHub issue goes in through `gh_rest` as `--json-in`. |
| Plan | `SP_PLAN_VIDEO` | Every point, the stills and the rule: `plan.md` carries `## Video points` with one row per point. |
| Plan gate | `bin/plan-gate.sh` with `PLAN_GATE_VIDEO` | `plan-validate.py --video-points`: a point with no row, or a row that names no task, is `UNTRACED: video point — <id>`; one repair pass, then `PLAN_MALFORMED`. |
| Execute | `SP_EXEC_VIDEO` | The points mapped to a task, each with its still and the transcript lines within `video.context_window_s`. The builder writes `$BUILD/video-points-built.tsv` (`<id>\tbuilt|not built\t<file:line or reason>`). |
| PR body | `PR_BODY_FOR` in `bin/lib/rb/pr.sh` | `## Video points` table with a `built / not built` column, read only from the tsv. |
| Review | `SP_REVIEW_VIDEO` | `VP <id>: done|partial|missing <file:line>`. A mapped point that is missing is `[BLOCK wrong-data]`. |
| QA | `SP_QA_VIDEO` | Each `look` point with its still. No screenshot is `not checked`, never `pass`. |
| Triage gate | `bin/triage-gate.sh --buildable` | `videoCheck=processing` is `BLOCKED video-processing`. `needs_confirmation` is blocked only when `video.needs_confirmation_blocks.<project>` is `1` (no row reads 0). `problem` goes on and rides the signal digest (`video` key). |

## Knobs

Settings rows (seed: `worker/jobs/schema.d/202612110736-bh-10112-video-knobs.sql`).
`vc_knob` reads env `VIDEO_<NAME>` (the project env file), then
`video.<name>.<project>`, then `video.<name>`, then the code fallback, which
equals the seed.

| Row | Seed | Meaning |
|---|---|---|
| `video.scene_threshold` | 0.30 | scene score for a new still |
| `video.min_gap_s` | 2 | no still closer than this to the last one |
| `video.time_floor_s` | 30 | longest gap with no still |
| `video.step_s` | 600 | transcript step, seconds |
| `video.points_step_chars` | 40000 | point-list step, characters |
| `video.download_timeout_s` | 900 | one download |
| `video.transcript_timeout_s` | 900 | one transcript step |
| `video.points_timeout_s` | 600 | one point-list call |
| `video.context_window_s` | 15 | transcript lines shown per point in execute |
| `video.cache_retention_days` | 30 | cache dir age before prune |
| `video.board_timeout_s` | 30 | one board read (ticket or still) |
| `video.cost_alert_usd` | 5 | point-list cost per video that alerts |
| `video.needs_confirmation_blocks.<project>` | no row (0) | 1 = an unconfirmed board list blocks a build |

No knob is a ceiling: a long video is read in steps, never cut.

## Tools on the box

Only the fallback needs ffmpeg and yt-dlp. The board path (the board's
`videoCheck`/`videos[]` fields) needs neither.

- ffmpeg reads the duration, finds the scene cuts and writes the stills.
- yt-dlp downloads Loom and YouTube videos. Uploads and GitHub assets use curl.
- A box without a tool gives `status problem`, reason `tool-missing:<tool>`,
  and one alert per video (see `## Alerts`). The build goes on without that
  video's transcript and stills.
- Fix: install the tool on the box. The tools come from these places:
  - The pool image bakes both in the final stage of `fly/Dockerfile`
    (blocks `bake-ffmpeg` and `bake-ytdlp`).
  - `bin/bootstrap-machine.sh` installs both on a box that lacks them.
  - The yt-dlp version and sha256 pin is in `bin/lib/ytdlp-pin.sh`.
    The image and the bootstrap read the same pin.
  - The CI tests-shard job installs ffmpeg when its shard runs a suite that
    names ffmpeg (guard `bin/ci-tool-present.sh ffmpeg`).

## Alerts

`bin/lane-alert.sh --severity warn --id video.<project>.<sha12 of key>.<reason> video "<project> <ticket>: <reason> for <key>"`.
Reasons: `download`, `tool-missing:ffmpeg`, `tool-missing:yt-dlp`, `probe`,
`transcript`, `transcript-deepgram`, `stills`, `points`, `no-model`,
`prompt-missing`, `points-cost`. The id holds the condition open, so a repeat
is not sent again. A later success resolves the open ids of that video. No
`DEEPGRAM_API_KEY` is not an alert: the local transcript is the documented
path.

## Tests

`tests/video-context.bh-10112-test.sh`, `tests/video-fallback.bh-10112-test.sh`,
`tests/video-alerts.bh-10112-test.sh`, `tests/video-lane.bh-10112-test.sh`,
`tests/video-prompts.bh-10112-test.sh`, `tests/plan-validate-video.bh-10112-test.sh`,
`tests/triage-gate-video.bh-10112-test.sh`,
`tests/board-fetch-attachments.bh-10112-test.sh`; contract suite
`tests/contract/deepgram.bh-10112.contract-test.sh`. The fallback and alert
suites need ffmpeg for the cases that cut a real video; without it they print
SKIP for those cases.
