# BH-10649: a suite red in the nightly, not changed in the night's range, opens a suite_quarantine row

Doc: FLAKY-TESTS, GATES-VS-REPORTS

## What changed

- `bin/lib/suite-quarantine-hub.sh`:
  - New `sqh_nightly <slug>`. It opens one active `suite_quarantine` row for each suite that is red in the newest scheduled nightly run on main (N), is not protected, has an open nightly ticket (`<!-- harness-nightly-red:<suite> -->`), and is not reached by a path changed in P..N (P = the run listed after N). The row has `main_sha_red` = N's sha and `repair_issue` = the nightly ticket.
  - New `_sqh_protected`: `tp_protected`, or a suite file name that holds `ratchet` or `lint`. `sqh_project` uses it, so a gate row for a ratchet or a lint is not projected either.
  - `_sqh_fetch` takes an optional first-N limit and writes the listed runs to `$TMPD/sq-listed`. The `sqh_release` call is unchanged.
  - `sqh_file` links a NULL row to an open nightly ticket for the same suite before it looks for a `[suite-quarantine]` issue. So one red suite has one ticket.
- `bin/flaky-tier.sh` step 4b calls `sqh_nightly` before `sqh_read`, so the new rows are read, released and projected like a gate row.
- New knob `SUITE_QUARANTINE_NIGHTLY` (flaky-tier lane, default 1, 0 = off).
- `docs/gates/prequeue-fresh-main.md` describes the nightly source.

## Release

No new code. `sqh_release` releases a row when the newest cached nightly run newer than the row, on a sha other than `main_sha_red`, has the suite green.

## Assumptions

- The night's range is P..N: the run before the red run, to the red run. It is not "last green nightly to now".
- "The files its impact map names" = `bin/test-impact.sh select --root <checkout> --changed <paths> --map-only`. The always-run set is in that output, so an always-run suite is never quarantined by this source. A `full` answer or a failed select opens nothing.
- The checkout is `${REPOS_ROOT:-/root/repos}/<repo>`. A sha it lacks gets one `git fetch -q origin main`.
- The cache marks a suite red when any shard line failed, even if a retry passed. Such a suite needs an open nightly ticket to get a row.
- The per-tick cap is `SUITE_QUARANTINE_MAX_NEW` (3), all or nothing.

## Tests

`tests/suite-quarantine-nightly.bh-10649-test.sh` (cases N1-N15).
