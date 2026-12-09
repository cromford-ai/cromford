# BH-11453: six thread readers move onto the tracker contract (slice C0)

Doc: GH-REST

Ticket: #11453 (slice C4 of #7923, "thread readers and the final allowlist"),
the C0 part. Parent rule: #7923 comment 7189551257, "remove every entry this
child moves" from `tests/fixtures/tracker-direct-allowlist.txt`.

## What moved

The direct tracker lines of six libraries now go through the tracker
contract. Every request path and argument list is the same as before, so the
gh_rest ETag cache key and the gh-rest ledger path column do not change.

| File | Before | After |
|---|---|---|
| `bin/lib/plan-thread.sh` `ptg_check` | `fleet-conf.sh <p> board_prefix`, `gh_rest GET` of each thread page | `tracker_board_prefix`, `trk_gh_comments_page` |
| `bin/lib/untrusted-input.sh` `ui_check`, `_ui_gh_text` | `fleet-conf.sh <p> board_prefix`, `gh_rest GET` of the issue and of each comment page | `tracker_board_prefix`, `trk_gh_issue_raw`, `trk_gh_comments_page` (in the same `gh_auth_for` subshell) |
| `bin/lib/spec-repos.sh` `spec_repos_load` | `gh_rest GET` of the issue with the spec token | `trk_gh_issue_raw` with the same `GH_TOKEN` |
| `bin/lib/perf-ticket.sh` `_pt_read` | `gh_rest GET` of the issue | `trk_gh_issue_raw` |
| `bin/lib/gate-self-comments.sh` `gate_self_absorb` | `gh_rest GET .../comments -f since= -F per_page=100 -F page=` | `trk_gh_comments_since_form` |
| `bin/lib/stall-alerts.sh` `stall_hold_candidates`, `stall_parent_judge` | `gh_rest GET` of the HOLD search and of the parent issue | `trk_gh_hold_search_raw`, `trk_gh_issue_raw` (in the same `_stall_arm` subshell) |

Each lib sources the adapter (and plan-thread and untrusted-input the seam)
inside the function, after its own guards, with `declare -F` first. A gh_rest
double that a caller or a test defined is never replaced. `_pt_read` sources
the adapter itself, so `bin/lib/lead-outcome-cap.sh`, which calls `_pt_read`
directly, gets it too.

## New adapter helpers (`bin/lib/tracker/github-issues.sh`)

- `trk_gh_comments_since_form <n> <since-iso> <page>`: a thread page since a
  time, sent as form args. Caller: gate-self-comments.sh.
- `trk_gh_hold_search_raw`: the open ai-build issues with HOLD in a comment,
  oldest update first. Caller: stall-alerts.sh.

Each one sends `GH_REASON="${GH_REASON:-}"`, so the caller's reason passes
through. Each one answers rc 1 with no call on a bad slug, number, since time
or page (page 1..9999).

## Behaviour at the edges

- A missing adapter file is the same exit as a failed read: plan-thread
  `unreadable` rc 2 (`no tracker adapter`), untrusted-input rc 2 (UI_NOTE
  `tracker adapter missing`), spec-repos rc 2, perf-ticket rc 3, gate-self-comments
  a failed read (fail-open), stall-alerts rc 1 or `unknown	parent state unreadable`.
- A bad slug, number or since time now sends no request and is a failed read.
  Before, the request went out and failed at GitHub.
- An empty board prefix in untrusted-input is still the no-board answer
  (rc 0, `no-board (nothing to scan)`), as before.

## Allowlists

- `tests/fixtures/tracker-direct-allowlist.txt`: the six files are removed.
- `tests/fixtures/gh-reason-allowlist.tsv`: plan-thread, spec-repos,
  perf-ticket, gate-self-comments and untrusted-input removed (0 left);
  stall-alerts 3 to 1 (the commits read stays). The adapter line stays at 6:
  the scan counts 7 there on main already, and both new helpers are reasoned.

## Left for later slices

- C1: the triage-state, prebuild-repro thread and stop, plan-blocked and
  trigger-actor libs, and the dep-verify pair.
- C2: the blocked-resolver script, its bh-9282 fragment and the split-watchdog.
- C3: the final allowlist pin (blocked by #11452, which is paused).

Test: `tests/tracker-thread-readers.bh-11453-test.sh`.
