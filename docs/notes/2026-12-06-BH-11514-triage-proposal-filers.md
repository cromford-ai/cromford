# The main-red, Sentry, discovery and proposal filers search first (BH-11514)

Doc: DISCOVERY-DAILY, GH-REST

## What changed

Slice C4 of #11450. Three filers now file a ticket through the filer seam
`trk_file_once` (`bin/lib/trk-file.sh`). The seam searches the project's
tracker first. It reuses an open ticket whose title holds the query and whose
body holds the filer's marker. It creates the ticket only when there is none.

1. `bin/lib/mrb-act.sh` `_mrb_file_new`. The open-issue list read (up to 1000
   rows) and the direct POST are gone. The query is a title prefix by kind:
   `Re-land #<pr>`, `Impact map gap: #<pr>`, `Fix <suite>`. The marker is the
   one each kind already wrote (`<!-- main-red-<kind>: <key> -->`). The ledger
   detail `issue` is the number of a `#<n>` key, else the key string. A
   rate-limited search or read is rc 75. A create that did not land is rc 1,
   as THE RC CONTRACT says for a write that did not answer.
2. `bin/lib/sentry-triage.sh` `_st_create` takes an optional 4th arg, the
   marker. The query is the title before the first `: `. It sets
   `ST_FILE_ACTION` (created or existing) and `ST_FILE_ERR`. Only a GitHub
   `#<n>` key is recorded. A ticket on another tracker is rc 1, and the item
   stays `diagnosed`; the next tick finds the same ticket as existing.
   `_st_comment_once` reads the comment page through the github-issues
   adapter (`trk_gh_comments_page`). `bin/lib/discovery-daily.sh` passes its
   `<!-- discovery: <src>/<id> -->` marker.
3. `bin/post-proposal.sh`, GitHub arm. The issue body gets the line
   `<!-- proposal: prop:<project>:<slug> -->`, and that line is the marker.
   The ledger `ticket_key` is the tracker key (it was always `#<n>`). The
   seam's first `trk-file:` stderr line decides a failure: a failed or id-less
   create is an unknown outcome (the row stays `posting`); any earlier failure
   is refused, nothing created (the row goes back to its prior status).
   `pp_seam_class` holds that rule. A GitHub 4xx at the create is now an
   unknown outcome, not refused: the seam does not pass the HTTP status on.
4. `tests/fixtures/tracker-direct-allowlist.txt` loses
   `bin/lib/sentry-triage.sh`. `bin/lib/mrb-act.sh` (the revert PR label POST)
   and `bin/post-proposal.sh` (the board arm) stay on it.

## Why

#7923: a filer dedupes with `tracker_search`, then `tracker_create`, so a
project on Linear or Jira gets its tickets on its own tracker, and a second
run creates nothing.

## Test

`HARNESS_TEST_SANDBOX=1 bash tests/filers-dedupe-create.bh-11514-test.sh`
(the Linear stub; each filer searches first and creates once; the marker
near misses; the post-proposal classifier).
