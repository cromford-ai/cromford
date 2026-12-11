# BH-11619: five thread readers move onto the tracker contract (slice C0)

Doc: GH-REST

Ticket: #11619 (slice C1 of #11453, "thread readers with wide suites"), the C0
part. Parent rule: #7923 comment 7189551257, "remove every entry this child
moves" from `tests/fixtures/tracker-direct-allowlist.txt`.

## What moved

The direct tracker lines of five libraries now go through the tracker
contract. Every request path and argument list is the same as before, so the
gh_rest ETag cache key and the gh-rest ledger path column do not change.

| File | Before | After |
|---|---|---|
| `bin/lib/triage-state.sh` `_ts_fetch_refs` | `gh_rest GET repos/<slug>/issues/<n>` | `trk_gh_issue_raw` |
| `bin/lib/prebuild-repro/thread.sh` `pr_fetch_thread`, `_prt_gh` | fleet-conf `board_prefix`; issue GET; comments `-F per_page=100 [-F page=N]` | `tracker_board_prefix`; `trk_gh_issue_raw`; `trk_gh_comments_form` |
| `bin/lib/prebuild-repro/stop.sh` `_prs_posted`, `_prs_send_gh`, `_prs_send_app`, `pr_stop` | comments pages; `gh_rest POST ... -F body=@<file>`; fleet-conf `board_prefix` | `trk_gh_comments_form`; `trk_gh_comment_raw`; `tracker_board_prefix` |
| `bin/lib/plan-blocked.sh` `_pb_answers_since`, `pb_notice` | `_gh_rest_field repos/<repo>/issues/<n>/comments?since=...`; fleet-conf `board_prefix` | `trk_gh_comments_since_field`; `tracker_board_prefix` |
| `bin/lib/trigger-actor.sh` `ta_gh_trigger`, `_ta_rearm_at`, `_ta_post`, `ta_gate` | events pages; comments `?per_page=100&since=...&page=N`; the nightly issue GET; fleet-conf `board_prefix` | `trk_gh_events_page`; `trk_gh_comments_page_since`; `trk_gh_issue_raw`; `tracker_board_prefix` |

## The four new adapter helpers

All four are in `bin/lib/tracker/github-issues.sh`. Each passes the caller's
`GH_REASON`, has gh_rest's rc (or `_gh_rest_field`'s), and is rc 1 with no
call on a bad slug, number, page or since.

- `trk_gh_comments_form <n> [<page>]`: comments as form args. No page sends no page arg.
- `trk_gh_events_page <n> <page>`: the events list. GitHub only.
- `trk_gh_comments_page_since <n> <since> <page>`: comments in the query order
  `per_page, since, page`. `trk_gh_comments_since_page` sends `since` first,
  which is a different ETag key.
- `trk_gh_comments_since_field <n> <since> <jq>`: one value through
  `_gh_rest_field`. No `_gh_rest_field` is rc 1 with no call.

## Absent seam or adapter

Each lib sources the seam and the adapter lazily from its own directory.
A missing file gives the exit that a missing gh_rest gives today:

- triage-state: no fetch, refs.json unchanged.
- prebuild-repro thread: no adapter is rc 1, no seam is rc 3.
- prebuild-repro stop: the read is "not there", the send fails (rc 11 and
  the existing ALERT), the prefix is empty.
- plan-blocked: the read is rc 75, `pb_notice` is rc 4.
- trigger-actor: the events and re-arm reads are rc 2 (`tracker adapter
  missing`). A missing seam in `ta_gate` is rc 2 (`tracker seam missing, the
  board kind cannot be read`): the gate defers, it never allows.

## Two message texts

The ratchet matches text, so two trigger-actor messages that named the API
changed. No test or script reads either text.

- `gh_rest refused repos/<slug>/issues/<n>` is now `the GitHub adapter refused <slug>#<n>`.
  It also covers the adapter's own rc 1 (a bad number or slug).
- `allow no-board (no board_prefix for <p>)` is now `allow no-board (no board prefix for <p>)`.

## Why stop.sh stays on the allowlist

`_prs_turn` posts the in-app turn with curl to `<board>/tickets/<id>/turn`.
The board adapter has no turn verb. The in-app comment GET and POST of the
stop lib also stay as they are. So `bin/lib/prebuild-repro/stop.sh` keeps its
allowlist line, with a class comment above it.

## Allowlists

- `tests/fixtures/tracker-direct-allowlist.txt`: four lines removed
  (triage-state, prebuild-repro/thread, plan-blocked, trigger-actor), one class
  comment added above `bin/lib/prebuild-repro/stop.sh`.
- `tests/fixtures/tracker-direct-allowlist.classes.tsv`: the four rows of
  those paths removed. The stop.sh row stays `owned-by #11619`. Its reason now
  names the in-app board arm (ticket GET, comment POST, /turn POST) and slice C1.
- `tests/fixtures/gh-reason-allowlist.tsv`: the triage-state,
  prebuild-repro/thread, prebuild-repro/stop and trigger-actor lines removed
  (each now has 0 unreasoned GETs).

## Not in this slice

Slice C1: the dep-verify pair (`bin/dep-verify.sh` child issue GET through
`trk_gh_issue_raw`, `bin/lib/dep-verify-lib.sh` `dep_repo_for` prefix through
`tracker_board_prefix`), the in-app arm of `bin/lib/prebuild-repro/stop.sh`
(ticket GET, comment POST and `/turn` POST through the board adapter, with a
new board turn verb), and the setup line in each suite that copies the
dep-verify lib by hand. Slice C1 removes the stop.sh allowlist line and its
class row.

## Tests

`tests/tracker-thread-readers.bh-11619-test.sh`. Case R3 checks the class
table: no row for the four moved paths, the stop.sh row, and one row per
allowlist path. Three suites that copy the
prebuild-repro libs by hand got one setup line that copies the tracker seam
and its adapter: the prebuild-repro stop, self-comment and skip suites. The
prebuild-repro contract suite passes with no edit. The triage-trigger-facts
suite copies `bin/lib/trigger-actor.sh` by hand for its triage cases, and got
the same setup line.

`ta_gh_trigger` and `_ta_rearm_at` load the adapter themselves when it is not
loaded, so a caller that skips `_ta_deps` (the trigger-actor retry suite) still
reads through it.
