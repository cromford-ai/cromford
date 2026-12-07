# BH-11526: three GitHub readers move onto the tracker contract (slice C0)

Ticket: #11526 (slice C2 of #11451, "GitHub list and thread readers"), the
C0 part. Parent rule: #7923, "remove every entry this child moves" from
`tests/fixtures/tracker-direct-allowlist.txt`.

## What moved

The 8 direct tracker lines of three hub lane libraries now go through the
tracker contract. Every request path is the same string as before, so the
gh_rest ETag cache key and the gh-rest ledger path column do not change.

| File | Before | After |
|---|---|---|
| `bin/lib/stuck-work/facts-ticket.sh` | `gh_rest GET` of the ai-build list page, the blocker issue, the comment pages | `trk_gh_issue_page_oldest`, `trk_gh_issue_raw`, `trk_gh_comments_page` / `trk_gh_comments_since_page` |
| `bin/lib/utilization/section-tickets.sh` | `fleet-conf.sh <p> board_prefix`, `gh_rest GET` of the thread page, two `curl` board GETs | `tracker_board_prefix`, `trk_gh_comments_page`, `trk_board_boards_raw` / `trk_board_tickets_raw` |
| `bin/lib/dequeue-watch/gather.sh` | `gh_rest GET` in `dqw_gh_label_list` and `dqw_gh_comment` | `trk_gh_label_open_page`, `trk_gh_issue_comment_get` (same names and signatures) |

## New adapter helpers (`bin/lib/tracker/github-issues.sh`)

- `trk_gh_issue_page_oldest <page>`: open ai-build issues, oldest first. Caller: facts-ticket.sh.
- `trk_gh_comments_since_page <n> <since-iso> <page>`: a thread page since a time. Caller: facts-ticket.sh.
- `trk_gh_label_open_page <label>`: open issues and PRs with a label. Caller: gather.sh. Slice C1 reuses it.
- `trk_gh_issue_comment_get <comment-id>`: one comment by id. Caller: gather.sh.

Each one sends `GH_REASON="${GH_REASON:-}"`, so the caller's reason passes
through and an unset reason is logged as `none`, as before. Each one answers
rc 1 with no call on a bad slug, page, since time, label or id.

## Behaviour changes at the edges

- `dqw_gh_comment` with an empty or non-digit id is rc 1 with no call. Before,
  it sent a GET of `.../issues/comments/`. The caller already reads any
  non-zero rc as "no payload" (return 3).
- `_ut_board` sends no tickets call for a board id that is not one path
  segment (for example `b/1`); the buckets are null. No live board sends one.
- The board GETs use the board adapter's curl form (`-sS -f --max-time 30`).
  The URL, the bearer, the User-Agent and the 30 s limit are the same.

## Allowlists

- `tests/fixtures/tracker-direct-allowlist.txt`: the three files are removed.
- `tests/fixtures/gh-reason-allowlist.tsv`: gather.sh 6 to 4, facts-ticket.sh
  removed (0 left), section-tickets.sh 2 to 1 (the `_ut_pages` GET stays).

## Left for slice C1

`bin/readiness-report.sh` and `bin/pipeline-health.sh` (through
`config/pipeline-health.d/`) call raw `gh api`, and `bin/orphan-reconcile.sh`
reads `board_prefix` and one issue. Their scratch suites must be re-pinned
when they move. C1 uses `trk_gh_label_open_page` from this slice.

Test: `tests/tracker-github-readers.bh-11526-test.sh`.
