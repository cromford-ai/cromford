# BH-11620: the blocked resolver and the split watchdog move onto the tracker seam (slice C2)

Doc: GH-REST

Ticket: #11620 (slice C2 of #11453, "resolver and split watchdog"). Parent
rule: #7923 comment 7189551257, "remove every entry this child moves" from
`tests/fixtures/tracker-direct-allowlist.txt`.

## What moved

| File | Before | After |
|---|---|---|
| `config/blocked-resolver.d/` 1000, 1100, 1200, 5300, 5500 (render `bin/blocked-resolver.sh`) | `fleet-conf.sh <p> board_prefix` | `br_board_prefix` (`bin/lib/br/keys.sh`), which calls `tracker_board_prefix` on `$H`'s own fleet-conf.sh |
| 1100 `br_board_status`, 1200 `br_ticket_id` | `curl -s -m 20 ... <base><prefix>/boards` | `trk_board_boards_raw` with `TRK_BOARD_MAX_TIME=20` |
| 1200 `br_merged_prs_for` | `gh_rest GET search/issues -f q=<q> -F per_page=20` | `trk_gh_pr_search <q>` |
| 5000 `br_findings` | `gh_rest GET repos/<slug>/issues/<n>/comments -F per_page=100` | `trk_gh_pr_comments <n>` with `TRK_SLUG=<slug>` |
| `bin/blocked-resolver.d/bh-9282-decline-next.sh` `bdn_human` | `fleet-conf.sh <p> board_prefix` | `br_board_prefix` |
| `bin/split-watchdog.sh` `run_project` | `fleet-conf.sh <p> board_prefix` | `tracker_board_prefix` with `HARNESS` set to the lane's own root |
| `bin/split-watchdog.sh` `inapp_families` | `curl -s -m 30 -o ... -w '%{http_code}' ... /boards`, then "200 or unknown" | `trk_board_boards_raw` with `TRK_BOARD_MAX_TIME=30`, then a board-list shape check |

The three files left `tests/fixtures/tracker-direct-allowlist.txt`. The
resolver's row in `tests/fixtures/gh-reason-allowlist.tsv` went from 9 to 7.

## The new helpers

- `bin/lib/tracker/gh-pr-reads.sh` holds `trk_gh_pr_search` and
  `trk_gh_pr_comments`. Each sends the exact request the resolver sent before,
  so the gh-rest ledger path and the ETag key do not change. The existing
  `trk_gh_search_issues` sends `per_page=100`, and `trk_gh_comments_page` puts
  the page in the path, so neither fits. The helpers pass the caller's
  `GH_REASON` through. rc 1 and no call on a bad argument or no `gh_rest`.
- `bin/lib/br/keys.sh` holds `br_trk` (loads `tracker.sh`, `tracker/board.sh`
  and `tracker/gh-pr-reads.sh` out of `$H`, each only when its function is not
  defined) and `br_board_prefix`. `br_trk` loads into the calling shell, so a
  read inside `$( )` calls `br_trk` inside the same `$( )`.

## Behavior

- A seam that cannot load gives the same exit as an unreadable fleet.conf did:
  "not a board project" for the prefix reads, "no board id" for the boards
  read, and the existing UNVERIFIABLE rc 75 for the two GitHub reads. Nothing
  is read as "absent" or "done".
- The board adapter runs curl with `-f`, so an HTTP error on `/boards` is a
  failed read. In the resolver the result is the same (no board id). In the
  split watchdog, a 2xx answer that is not a board list now defers the project
  (`echo 1`), as a non-200 did. Before, it counted as zero families.

## Not moved here

- The three `/boards/<id>/tickets` reads (resolver 1100 and 1200, watchdog
  `inapp_families`). They branch on the HTTP status (BH-1007: only a 2xx with a
  ticket list counts), and the adapter returns only curl's rc. The ratchet does
  not match them, because the URL is on a line with no `curl`.
- The allowlist class comments and the final pin: C3 (#11621).

## Neighbours

- C1 (#11619) edits the GitHub Issues adapter file. This slice puts its
  helpers in a new file, so the two slices do not touch the same file.
- PR #11181 edits other lines of `config/blocked-resolver.d/5500-br-abandon-rebuild.txt`.
  The second PR to merge runs `bin/render-split.sh --write` on the union.

## Tests

`tests/tracker-resolver-watchdog.bh-11620-test.sh` (H, K, B, F, M, D, W, R
cases). `tests/lib/br-modules.sh` installs the three seam files into a scratch
root. Setup lines only in `tests/blocked-resolver-done-ticket.bh-4438-test.sh`,
`tests/blocked-resolver.bh-1007-test.sh`, `tests/br-review-block.bh-9260-test.sh`
and `tests/split-watchdog-lane.bh-1793-test.sh` (its curl double honours `-f`).
