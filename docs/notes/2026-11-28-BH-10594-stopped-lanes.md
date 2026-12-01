# Stopped lanes and the harness-ctl list (BH-10594, slice C3 of BH-10211)

This note records what stopped the Archie lanes and post-merge QA, the
decision for each, and the display defect that made an old box's stop file
mark every lane OFF.

What was searched, from the pool build box `pool-cromford-*` on
2026-11-28 at 11:32Z:

- `git log -S lane-off-archie`, `git log --grep` for archie stop, off, pause
  and disable, and the history of `cron/lanes/*archie*.cron` and
  `cron/lanes/600-postmerge-qa.cron`. The clone is shallow: its oldest commits
  are from 2026-10-27 and 2026-10-28. A stop before that date is not in this
  history.
- `docs/notes/` for each lane name.
- The read-only jobs API reads `GET /api/lanes/status`,
  `GET /api/lanes/status?project=<p>` and `GET /api/flags`. They did not run:
  the build box egress proxy refused `harness-jobs` (four DENY lines in the
  build's `egress.log`, curl rc 56).
- The hub's `flags/` and `logs/` directories. They are not on this box.

[NOTE] not verified here: the actor, reason and `updated_at` of each
`lane-off-archie*` row and sighting, the per-project `postmerge-qa` tick
times, and whether the live hub `bh-hub-2` is a `registry_boxes` row. An
operator reads them with the commands in "Operator steps".

## Post-merge QA

- Cause: by design, not a stop. `cron/lanes/600-postmerge-qa.cron` tags each
  line `# @box project-4|project-1|project-3|project-2|project-5`, and
  `catalog/lanes.d/postmerge-qa.json` lists `boxes` of the same five project
  boxes. The hub crontab renders 0 post-merge lines on purpose.
- The tags are in the history from `d3f93f89` (2026-10-27, the shallow root).
  The commit that moved the lane off the hub is older than this clone.
- A stale `logs/postmerge-qa.log` on the hub is not the lane's log any more.
  Each project box writes its own.
- Earlier notes on the lane: `2026-09-19-BH-1022-postmerge-qa-deploy-age.md`,
  `2026-09-26-BH-2547-postmerge-qa-agent-on-failure.md`,
  `2026-10-13-BH-5909-console-postmerge-qa.md`.
- Decision: no change. The lane runs on the five project boxes. Its off
  switch is `flags/postmerge-qa-disabled` on each project box.

## Archie lanes

The lanes are `archie`, `archie-fm`, `archie-fm-queue` and `archie-fm-watch`.
Each one has an empty flag file `flags/lane-off-<lane>` on the hub, with no
reason.

- Cause found: not found from this box. No commit in this history writes or
  names a `flags/lane-off-archie*` file as a stop. A flag file is runtime
  state on the hub, not a file in git. The `lane-off-archie*` names in the repo
  are the off switches that each `catalog/lanes.d/archie*.json` declares.
- An empty file with no reason is the shape that `touch flags/lane-off-<lane>`
  gives. `bin/harness-ctl.sh off` always writes a reason, and it writes the
  `pause_flags` row with actor and reason. So the stop was most likely a hand
  `touch`, but this box has no record that proves it.
- A second cause for `archie-fm-watch`:
  `docs/notes/2026-10-26-BH-8417-repo-truth-in-pages.md` line 100 records
  that `logs/archie-fm-watch.log` stopped on 2026-10-19. `_jobs_req` answered
  rc 2 on every 404, and the lane read a row miss as "route absent". BH-8417
  fixed that read.
- Decision: the lanes stay stopped. This PR writes no flag, no settings row,
  no `archie.manage` row and no cron fragment. A restart writes prod
  `pause_flags`, which guardrail 2 forbids from a build box. Removal of the
  cron fragments and lane rows is not reversible in one step. The owner takes
  one of the two steps below.

## The display defect

- `GET /api/lanes/status` read every `lane_flag_sightings` row with
  `active=1`. The old hub `box-hub` left the fleet with its
  `flags/all-off` sighting still active. Every lane read OFF, held by
  `all-off`, and `bin/harness-ctl.sh status` printed
  "FLEET STOP as a FILE on box-hub".
- Fix: the route reads `registry_boxes` in parallel with the sightings. A
  sighting counts only when its box is a registry row whose role is not
  `retired`. The left-out rows are in the new field `ignored_flag_sightings`,
  and `harness-ctl.sh status` prints one line for each:
  `ignored: flags/<name> on <box> (not a fleet box in the registry)`.
- Fail open: when the registry read fails, gives 0 rows or gives more than
  200 rows (`MAX_ROWS` of `box-ssh.js`), the route keeps every sighting and
  writes one log line.
- `bin/harness-ctl.sh off <lane> "<reason>"` now refuses a reason of only
  white space.

## Operator steps

1. On the hub, read the current state:
   `bin/harness-ctl.sh status` and `bin/harness-ctl.sh show archie`.
2. Confirm that the live hub is a registry box:
   `bin/registry.sh show` must list `bh-hub-2`. If it is absent, add the hub
   row with `bin/registry.sh add-box ... --role hub` before you trust the
   filter. Without that row, a real `flags/all-off` on the hub is ignored.
3. To restart an Archie lane:
   `bin/harness-ctl.sh on <lane> "<reason>"`, with `<lane>` one of
   `archie`, `archie-fm`, `archie-fm-queue`, `archie-fm-watch`. Then remove
   the empty file `flags/lane-off-<lane>` on the hub, and check one real tick
   in `logs/<lane>.log`.
4. To keep an Archie lane stopped with a recorded reason:
   `bin/harness-ctl.sh off <lane> "<reason>"`.
5. To clear the old hub's stale sighting for good, retire it in the registry
   (`bin/registry.sh set-box-role box-hub retired`) or leave it absent. `status` then shows it on an
   `ignored:` line.
