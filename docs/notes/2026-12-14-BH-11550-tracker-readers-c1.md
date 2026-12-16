# BH-11550: three lanes read the tracker through the seam (slice C1)

Ticket: #11550 (slice C1 of #11526). Parent rule: "a wave that moves a file
onto the seam removes its line" from `tests/fixtures/tracker-direct-allowlist.txt`.
Doc: GH-REST

## What moved

The last five direct tracker calls in three files now go through
`bin/lib/tracker.sh` and its GitHub adapter `bin/lib/tracker/github-issues.sh`.

| File | Before | After |
|---|---|---|
| `bin/orphan-reconcile.sh` | `fleet-conf.sh <p> board_prefix` | `tracker_board_prefix <p>` |
| `bin/orphan-reconcile.sh` | `gh_rest GET repos/<slug>/issues/<n>` (the blocker read, under `cnr_retry`) | `or_blocker_read <slug> <n>`, which calls `trk_gh_issue_raw` |
| `config/pipeline-health.d/1800-merged-rows-live.txt` (starved block) | `fleet-conf.sh <p> board_prefix` | `tracker_board_prefix <p>` |
| `config/pipeline-health.d/2000-no-progress.txt` (`ph_sdl_list`) | `gh api repos/<slug>/issues?labels=merge-queue&state=open&per_page=100` | `trk_gh_label_open_page merge-queue` (one gh_rest page) |
| `bin/readiness-report.sh` (spec trace) | `gh api repos/<slug>/issues?state=open&labels=ai-build&per_page=100` | `trk_gh_label_open_page ai-build` (one gh_rest page) |

`bin/pipeline-health.sh` is the render of its fragments (`bin/render-split.sh --write`).

## Behavior

- The blocker GET path is the same string as before. The two label lists now
  send `labels=<l>&state=open&per_page=100` (the adapter's order). GitHub
  answers both orders the same. The ETag cache key of these two reads changes
  once.
- `ph_sdl_list` and the readiness list were raw `gh api` calls. They are
  gh_rest reads now, so a 403/429/5xx is rc 75 (unverifiable) and is counted
  in the gh-rest ledger.
- The adapter loads on first use in `or_blocker_read` and `ph_sdl_list`. A run
  that reads no blocker or no merge-queue list never needs it.
- Missing seam, the fail-closed meaning in each lane:
  - orphan-reconcile with no `bin/lib/tracker.sh`: one log line
    `reconcile: bin/lib/tracker.sh is missing — cannot read the board prefix, enqueued nothing`, exit 0.
  - `or_blocker_read` with no adapter: rc 75, `GH_REST_STATUS=000`. The loop
    reads the blocker as unverifiable, never as absent.
  - the starved block with no seam: no project reads as issue-driven, so
    nothing pages.
  - `ph_sdl_list` with no adapter: rc 1, the repo is skipped.
  - readiness-report with no adapter: `spec.trace unknown`, never an empty list.

## Lists

- `tests/fixtures/tracker-direct-allowlist.txt`: the three files are removed.
- `tests/fixtures/tracker-direct-allowlist.classes.tsv`: their three
  `owned-by #11550` rows are removed.
- `tests/fixtures/gh-reason-allowlist.tsv`: the `bin/orphan-reconcile.sh` row
  is removed (its one unreasoned `gh_rest GET` was the blocker read).

## Tests

`tests/tracker-readers-c1.bh-11550-test.sh` (X1, O1-O6, P1-P5, R1-R3).
