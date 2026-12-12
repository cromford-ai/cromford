# BH-11694: dep-verify and the in-app repro stop move onto the tracker contract (slice C1)

Doc: GH-REST

Ticket: #11694 (the remaining slice C1 of #11619). Slice C0 (#11647) moved
the GitHub arm of `bin/lib/prebuild-repro/stop.sh`. This slice moves the
in-app arm of that file and the dep-verify pair.

## What moved

Each request keeps its URL, method, JSON body and token.

| File | Before | After |
|---|---|---|
| `bin/dep-verify.sh` §1 | `gh_rest GET repos/<slug>/issues/<child>` | `TRK_SLUG=<slug> trk_gh_issue_raw <child>` |
| `bin/lib/dep-verify-lib.sh` `dep_repo_for` | `fleet-conf.sh <p> board_prefix` | `tracker_board_prefix <p>` |
| `bin/lib/prebuild-repro/stop.sh` `_prs_posted` (in-app) | `curl GET <prod><prefix>/tickets/<id>` | `trk_board_ticket_raw <id>` |
| `bin/lib/prebuild-repro/stop.sh` `_prs_send_app` | `curl POST .../tickets/<id>/comments -d {"body":...}` | `trk_board_comment <id> <body file>` |
| `bin/lib/prebuild-repro/stop.sh` `_prs_turn` | `curl POST .../tickets/<id>/turn -d {"to":"client"}` | `trk_board_turn <id> client` |

The three files left `tests/fixtures/tracker-direct-allowlist.txt` and its
class table. `bin/dep-verify.sh` left `tests/fixtures/gh-reason-allowlist.tsv`.

## The new board verb

`trk_board_turn <id> <client|team>` in `bin/lib/tracker/board.sh`. It sends
`POST <base>/tickets/<id>/turn` with `{"to":"<side>"}` and prints the raw
answer. curl's rc is the rc. Any other side is rc 3, and a bad id or an empty
base is rc 1. Neither sends. A dry run prints the command and sends nothing.
`bin/post-proposal.sh` and `bin/merged-ticket-advance.sh` still send their own
turn; they can use this verb in a later ticket.

## Why the stop's base stays prod + prefix

The stop hands the adapter `TRK_BOARD_BASE=<fleet-conf prod><board prefix>` and
`TRK_BOARD_TOKEN=<internal-token-for.sh>`, the same values its curl used. It
does not call `tracker_context`, which reads the base from
`env/<project>.env` and can name a different host. `TRK_BOARD_MAX_TIME=25`
carries the old `--max-time 25`.

Two changes come from the adapter's curl. It adds `-f`, so an HTTP error is a
curl failure: a failed comment stays a failed send (rc 11 and the ALERT). A
refused turn logs "the turn to client was refused" with an empty excerpt. The body goes as
`--data-binary @<file>`, not `-d`.

## Absent seam or adapter

- dep-verify-lib: no `tracker.sh` beside the lib is an empty prefix: no repo, rc 1.
- dep-verify: no `tracker/github-issues.sh` is `UNKNOWN ... tracker adapter
  missing`, and no cache row is written.
- stop: no seam or no `tracker/board.sh` sends nothing. `_prs_posted` is "not
  there" (rc 1), `_prs_send_app` is a failed send (rc 11), and `_prs_turn`
  gives an empty `_PRS_TURN`.

## Suites

- New: `tests/tracker-dep-verify-stop.bh-11694-test.sh`.
- One setup line each, for the seam or the adapter in their hand-copied trees:
  `tests/dep-verify-test.sh`, `tests/issue-reads-rest.bh-1641-test.sh`,
  `tests/prebuild-repro-stop.bh-2043-test.sh` and
  `tests/prebuild-repro-self-comment.bh-2133-test.sh`. The two repro curl
  doubles also read a `--data-binary` body.
- `tests/tracker-thread-readers.bh-11619-test.sh`: R1-R3 now expect stop.sh
  off the allowlist and the class table.
- `tests/launch-gate-unknown.bh-782-test.sh` gets one setup line for the seam
  and the GitHub-Issues adapter. Round 1 missed this suite: its sweep matched
  only a `cp ... dep-verify` line, not the loop form `for f in ...; do cp`.
